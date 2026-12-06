#!/usr/bin/env bash
#
# jobs-load-check.sh
#
# Measures what a logging managed process costs the control channel's state. Every
# chunk a process writes moves its row's log_end, so it changes the jobs part (each
# session sends a change of log_end alone at most four times a second). In a
# sandbox of 12 workspaces (each with two rows, git state, 3 processes, 4 tests and
# 2 checks) one process writes, with 1 and then 3 clients of a real
# LocalControlServer connected: 20 lines a second for 10 seconds (steady-20), 200
# lines a second for 10 seconds (steady-200), and 20 MB as fast as it comes (flood).
#
# Each prints one line starting with JOBSLOAD: how many state rounds ran, how often
# each part was encoded and the main actor time that took, how many jobs messages
# each client received and their bytes, how often an observer of the client's jobs
# was told of a change, the main thread's CPU share and how late a main actor task
# that sleeps 5 ms wakes. An idle line comes first; an encode-cost line gives what one encode of
# each part takes and its size, and a frontend line last what a section's body
# does per jobs part.
#
# It never fails on the timings. It fails when a writer does not finish, when the
# clients never connect, or when the run prints fewer than nine JOBSLOAD lines.
#
# The normal suite cannot do this, so the test this runs
# (JobsLoadMeasurementTests) is skipped unless WIETTY_JOBS_LOAD_CHECK=1 is set. Run
# it after changing how the state source encodes its parts, how a session sends
# them, or how a section reads the jobs part.
#
# Wietty itself must not be running: the test host is the app.
#
# Usage: scripts/jobs-load-check.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

if pgrep -x Wietty >/dev/null; then
  echo "Wietty is running. Quit it first: the check launches the app as its test host." >&2
  exit 1
fi

# The project file is generated and not tracked, so it can be stale.
xcodegen generate

LOG="$(mktemp -t wietty-jobs-load-check)"
# Keep the log only when the run failed: it is what the error message points at.
KEEP_LOG=0
trap '[ "${KEEP_LOG}" = 1 ] || rm -f "${LOG}"' EXIT
echo "Building and running the jobs load check. Full log: ${LOG} (removed when the run passes)"

# TEST_RUNNER_ is how xcodebuild passes a variable through to the test host.
set +e
TEST_RUNNER_WIETTY_JOBS_LOAD_CHECK=1 xcodebuild \
  -scheme Wietty \
  -destination 'platform=macOS' \
  -only-testing:WiettyTests/JobsLoadMeasurementTests \
  test >"${LOG}" 2>&1
STATUS=$?
set -e

grep -E '^JOBSLOAD|^(✔|✘) |recorded an issue|\*\* TEST' "${LOG}" || true

if [ "${STATUS}" -ne 0 ]; then
  KEEP_LOG=1
  echo "The jobs load check FAILED (xcodebuild exited ${STATUS}). See ${LOG}" >&2
  exit "${STATUS}"
fi
if [ "$(grep -c '^JOBSLOAD' "${LOG}")" -ne 9 ]; then
  KEEP_LOG=1
  echo "The run did not print nine JOBSLOAD lines, so it measured nothing. See ${LOG}" >&2
  exit 1
fi
echo "The jobs load check finished."
