#!/usr/bin/env bash
# install_mesa.sh — Slurm batch job: check out and build MESA, report the
# build result to testhub, then signal success or failure via exit code.
#
# Do not invoke directly. Submit via run_mesa_tests.sh, which sets the
# required environment variables.
#
# Required environment variables (set via --export when submitting):
#   STATUS_FILE    Path to a file where the MESA_TEST_DIR will be written on
#                  a successful build. Read later by launch_tests.sh.
#
# Optional environment variables:
#   VERSION        A git commit SHA or branch name to test. If unset or empty,
#                  mesa_test defaults to the HEAD of MESA's main branch.
#
# Exit codes:
#   0   Build succeeded; MESA_TEST_DIR written to STATUS_FILE.
#   1   Build failed; STATUS_FILE is not written. The --dependency=afterok
#       on launch_tests.sh will prevent tests from being submitted. The
#       worktree is removed (no cleanup job will run for it); build.log is
#       kept under MESA_TMP_DIR/logs/.
#
# Note on MESA_DIR: `module load mesa` sets MESA_DIR to the system MESA
# installation. We deliberately use MESA_TEST_DIR for the per-commit worktree
# to avoid any collision with that variable.

#SBATCH --nodes=1
#SBATCH --no-requeue
#SBATCH --job-name=mesa_install

set -euo pipefail

SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
source "${SCRIPT_DIR}/config.sh"

: "${STATUS_FILE:?STATUS_FILE must be set (passed via --export)}"

load_mesa_env
# After load_mesa_env, MESA_DIR is set to the system MESA installation by the
# mesa module. We do not touch it. All per-commit paths use MESA_TEST_DIR.

export OMP_NUM_THREADS="${INSTALL_CPUS}"

# ── Mirror worktree lock ──────────────────────────────────────────────────────
# Every install prunes the mirror's worktree list, and each successful one
# renames its worktree to mesa_<sha8>. `git worktree move` renames the
# directory a moment before it updates the mirror's record of it; a prune by
# another install in that gap would make the mirror forget the worktree, and
# `git rev-parse HEAD` (which mesa_test runs to claim and to submit every
# test) would then fail in it. Holding this lock around both closes the gap.
# If the lock can't be taken (no flock, or a filesystem without locks), carry
# on without it: the gap is only milliseconds wide.
MIRROR_DIR="${HOME}/.mesa_test/mirror"
WORKTREE_LOCK="${HOME}/.mesa_test/mirror.worktree.lock"
with_worktree_lock() {
    (
        if ! flock -w 300 9; then
            echo "WARNING: could not lock ${WORKTREE_LOCK}; continuing without it." >&2
        fi
        "$@"
    ) 9>>"${WORKTREE_LOCK}"
}

# ── Create a temporary build directory ───────────────────────────────────────
# We use mktemp to guarantee uniqueness across concurrent runs. After a
# successful build we resolve the commit SHA and rename to mesa_<sha8> for
# human-readable identification.
mkdir -p "${MESA_WORK_DIR}"
MESA_TEST_DIR=$(mktemp -d "${MESA_WORK_DIR}/mesa_XXXXXX")
echo "Temporary build directory: ${MESA_TEST_DIR}"

# ── On failure, remove the worktree ──────────────────────────────────────────
# Only a worktree handed to the launcher (via STATUS_FILE, at the very end)
# gets a cleanup job. If this job fails anywhere before that, nothing else
# will ever remove the worktree, so remove it here, keeping build.log (if the
# build got that far) in the run's log directory.
HANDED_OFF=""
remove_unused_worktree() {
    local status=$? sha log_dir name
    if [[ -z "${HANDED_OFF}" && -d "${MESA_TEST_DIR}" ]]; then
        if [[ -f "${MESA_TEST_DIR}/build.log" ]]; then
            name="${MESA_TEST_DIR}"
            sha=$(git -C "${MESA_TEST_DIR}" rev-parse HEAD 2>/dev/null) && name="mesa_${sha:0:8}"
            log_dir=$(mesa_log_dir "${name}")
            mkdir -p "${log_dir}" && cp "${MESA_TEST_DIR}/build.log" "${log_dir}/" \
                && echo "Kept the build log: ${log_dir}/build.log" >&2
        fi
        echo "Removing the unused worktree: ${MESA_TEST_DIR}" >&2
        rm -rf "${MESA_TEST_DIR}" || echo "WARNING: could not remove ${MESA_TEST_DIR}." >&2
    fi
    exit "${status}"
}
trap remove_unused_worktree EXIT

# ── Install MESA ──────────────────────────────────────────────────────────────
echo "Pruning stale git worktree registrations..."
with_worktree_lock git -C "${MIRROR_DIR}" worktree prune
if [[ -n "${VERSION:-}" ]]; then
    echo "Installing MESA at version/branch: ${VERSION}"
    mesa_test install --mesadir="${MESA_TEST_DIR}" "${VERSION}"
else
    echo "Installing MESA at HEAD of main"
    mesa_test install --mesadir="${MESA_TEST_DIR}"
fi

# ── Report build result to testhub ───────────────────────────────────────────
# submit --empty must always run regardless of build outcome so that testhub
# receives a report. It always exits 0, so we check build.log ourselves.
mesa_test submit --empty --mesadir="${MESA_TEST_DIR}"

# ── Check whether the build actually succeeded ────────────────────────────────
BUILD_LOG="${MESA_TEST_DIR}/build.log"

if ! grep -q "MESA installation was successful" "${BUILD_LOG}"; then
    echo "ERROR: MESA build failed. See ${BUILD_LOG} for details." >&2
    exit 1
fi

echo "Build succeeded."

# ── Rename directory to include commit SHA ────────────────────────────────────
# Resolve the SHA from the checked-out repo. This works whether VERSION was a
# branch name, a tag, an abbreviated SHA, or empty (HEAD of main).
COMMIT_SHA=$(cd "${MESA_TEST_DIR}" && git rev-parse HEAD)
SHORT_SHA="${COMMIT_SHA:0:8}"
NAMED_DIR="${MESA_WORK_DIR}/mesa_${SHORT_SHA}"

# Guard against a collision from a previous run that didn't clean up.
if [[ -d "${NAMED_DIR}" ]]; then
    echo "WARNING: ${NAMED_DIR} already exists (leftover from a previous run?)." >&2
    NAMED_DIR="${MESA_WORK_DIR}/mesa_${SHORT_SHA}_$(date +%s)"
    echo "Using ${NAMED_DIR} instead." >&2
fi

# Rename with `git worktree move`, never plain mv: mv leaves the mirror's
# record pointing at the old path, so the next install's prune deletes it and
# this worktree stops being a git repository mid-run (see the lock above).
# The name is only cosmetic, so if git refuses, keep the temporary name
# rather than fail a good build.
if with_worktree_lock git -C "${MIRROR_DIR}" worktree move "${MESA_TEST_DIR}" "${NAMED_DIR}"; then
    MESA_TEST_DIR="${NAMED_DIR}"
    echo "Worktree renamed to: ${MESA_TEST_DIR}  (commit ${COMMIT_SHA})"
else
    echo "WARNING: could not rename the worktree to ${NAMED_DIR}; keeping ${MESA_TEST_DIR}." >&2
fi

# ── Record the built SHA in the tested-commit log ─────────────────────────────
# run_mesa_tests.sh guessed the SHA at launch (or couldn't); this is the commit
# that was actually checked out. Never fail the build over bookkeeping.
if [[ -n "${MESA_RUN_ID:-}" ]]; then
    LOGGED_SHA=$(run_log get --run-id "${MESA_RUN_ID}" commit_sha 2>/dev/null || true)
    if [[ "${LOGGED_SHA}" != "${COMMIT_SHA}" ]]; then
        [[ -n "${LOGGED_SHA}" ]] && echo "NOTE: launch resolved ${LOGGED_SHA}, but built ${COMMIT_SHA}; updating log." >&2
        run_log set --run-id "${MESA_RUN_ID}" commit_sha "${COMMIT_SHA}" \
            || echo "WARNING: could not record commit SHA in ${MESA_RUN_LOG}." >&2
    fi
fi

# ── Write the install path for the launcher job ───────────────────────────────
echo "${MESA_TEST_DIR}" > "${STATUS_FILE}"
HANDED_OFF="t"  # from here on, the launcher's cleanup job owns the worktree
echo "Wrote install path to ${STATUS_FILE}"
