#!/bin/bash
# Runs every TLA+ model under verification/ (each folder's own check.sh).
#   verification/check.sh            properties on the code as it is
#   verification/check.sh --mutants  also prove each property fails on a broken variant
# Needs java; each folder fetches its pinned tla2tools.jar into .tools/ on first run.
# Exit: 0 when every model matches its expected.tsv, else the first failing exit code.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
status=0
for dir in "$HERE"/*/; do
  [ -x "$dir/check.sh" ] || continue
  "$dir/check.sh" "$@"
  rc=$?
  [ $rc != 0 ] && [ $status = 0 ] && status=$rc
  echo
done
exit $status
