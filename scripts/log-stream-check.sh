#!/usr/bin/env bash
#
# log-stream-check.sh
#
# Measures what a busy managed process's log costs a terminal's keystroke echo.
# The echo of one keystroke on a quiet terminal is measured as stream-baseline.sh
# measures it, three times: with no managed process writing (quiet), while a
# managed process writes 100 MB through a real PTYProcessLauncher with nobody
# subscribed to its log (output), and the same with a client of a real
# LocalControlServer subscribed to that log and reading it (subscribed). Each
# prints one line starting with LOGSTREAM; the subscribed line also gives how many
# log messages the client received and the largest one in bytes.
#
# Every line gives how long the echo took (echo=); output and subscribed also give
# the share of the echo during which the writer ran (beside=).
#
# The run fails when a log message is over ControlProtocol.maxLogMessageSize, when
# the client's lines differ from the buffer's once it has caught up (in their
# numbers or their texts), or when beside is under 90 % in output or subscribed. It
# never fails on the timings: subscribed more than 20 % worse than output at the
# median is a stop of the step 4 design (section 12), for a person to read.
#
# The normal suite cannot do this, so the test this runs
# (LogStreamMeasurementTests) is skipped unless WIETTY_LOG_STREAM_CHECK=1 is set.
# Run it after changing how a job's log reaches the control channel.
#
# Wietty itself must not be running: the test host is the app.
#
# Usage: scripts/log-stream-check.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

if pgrep -x Wietty >/dev/null; then
  echo "Wietty is running. Quit it first: the check launches the app as its test host." >&2
  exit 1
fi

# The project file is generated and not tracked, so it can be stale.
xcodegen generate

LOG="$(mktemp -t wietty-log-stream-check)"
# Keep the log only when the run failed: it is what the error message points at.
KEEP_LOG=0
trap '[ "${KEEP_LOG}" = 1 ] || rm -f "${LOG}"' EXIT
echo "Building and running the log stream check. Full log: ${LOG} (removed when the run passes)"

# TEST_RUNNER_ is how xcodebuild passes a variable through to the test host.
set +e
TEST_RUNNER_WIETTY_LOG_STREAM_CHECK=1 xcodebuild \
  -scheme Wietty \
  -destination 'platform=macOS' \
  -only-testing:WiettyTests/LogStreamMeasurementTests \
  test >"${LOG}" 2>&1
STATUS=$?
set -e

grep -E '^LOGSTREAM|^(✔|✘) |recorded an issue|\*\* TEST' "${LOG}" || true

if [ "${STATUS}" -ne 0 ]; then
  KEEP_LOG=1
  echo "The log stream check FAILED (xcodebuild exited ${STATUS}). See ${LOG}" >&2
  exit "${STATUS}"
fi
if [ "$(grep -c '^LOGSTREAM' "${LOG}")" -ne 3 ]; then
  KEEP_LOG=1
  echo "The run did not print three LOGSTREAM lines, so it measured nothing. See ${LOG}" >&2
  exit 1
fi
echo "The log stream check finished."
