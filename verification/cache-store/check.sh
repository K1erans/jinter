#!/bin/bash
# Checks jinter's SQLite answer cache model (CacheStore.tla) against cache/sqlite.go.
#   check.sh            anchors, then every property; exit 0 when results match expected.tsv
#   check.sh --mutants  also prove each property fails on a broken variant
#   check.sh --confirm  record the covered files as confirmed in sync (run only after reading them)
# Exit: 0 matches expected.tsv, 1 a property differs, 2 out of sync, 3 setup problem.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
JAR="$HERE/.tools/tla2tools.jar"
JAR_URL="https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar"
JAR_SHA="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
COVERED=(cache/sqlite.go)

ANCHORS="$HERE/anchors.tsv"
EXPECTED="$HERE/expected.tsv"
SYNCED="$HERE/synced.sha256"

MUTANTS=0 CONFIRM=0
for arg in "$@"; do
  case "$arg" in
    --mutants) MUTANTS=1;;
    --confirm) CONFIRM=1;;
    *) echo "unknown option $arg (use --mutants, --confirm)"; exit 3;;
  esac
done

sha256_files() {
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$ROOT" && sha256sum "$@")
  else
    (cd "$ROOT" && shasum -a 256 "$@")
  fi
}

if [ $CONFIRM = 1 ]; then
  sha256_files "${COVERED[@]}" > "$SYNCED"
  echo "Recorded ${#COVERED[@]} covered file(s) as in sync in $(basename "$SYNCED")."
  exit 0
fi

command -v java >/dev/null || { echo "java is needed (pacman -S jre-openjdk-headless, apt install openjdk-21-jre, or brew install openjdk)"; exit 3; }
if [ ! -f "$JAR" ]; then
  mkdir -p "$(dirname "$JAR")"
  curl -sL -o "$JAR" "$JAR_URL" || { echo "could not download TLC from $JAR_URL"; exit 3; }
fi
if command -v sha256sum >/dev/null 2>&1; then GOT_SHA="$(sha256sum "$JAR" | awk '{print $1}')"; else GOT_SHA="$(shasum -a 256 "$JAR" | awk '{print $1}')"; fi
[ "$GOT_SHA" = "$JAR_SHA" ] || { echo "tla2tools.jar has the wrong checksum ($GOT_SHA); delete $JAR"; exit 3; }

echo "== CacheStore.tla (group commit, INSERT OR IGNORE, last_used touch and cleanup, Close) =="

# 1. Anchors.
drift=0
while IFS=$'\t' read -r file count text mirrors; do
  case "$file" in ''|'#'*) continue;; esac
  found=$(grep -cF -- "$text" "$ROOT/$file" 2>/dev/null || true)
  if [ "${found:-0}" != "$count" ]; then
    echo "OUT OF SYNC  $file: expected $count, found ${found:-0}: $text"
    echo "             model element to re-read: $mirrors"
    drift=1
  fi
done < "$ANCHORS"
if [ $drift = 1 ]; then
  echo "The code the model describes has changed. Update CacheStore.tla and anchors.tsv to match it, then rerun."
  exit 2
fi
if [ -f "$SYNCED" ] && ! diff -q <(sha256_files "${COVERED[@]}") "$SYNCED" >/dev/null; then
  echo "NOTE  covered files changed since the model was last confirmed (anchors still match):"
  diff <(sha256_files "${COVERED[@]}") "$SYNCED" | grep '^<' | awk '{print "      " $3}'
  echo "      Read the changes for new write, read, touch, cleanup or close paths, then run check.sh --confirm."
fi

mkdir -p "$(dirname "$JAR")"
WORK="$(mktemp -d "$(dirname "$JAR")/work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp "$HERE/CacheStore.tla" "$WORK/"

run_tlc() {
  local label="$1" inv="$2"; shift 2
  local queues=TRUE doneafter=TRUE handoff=TRUE ignore=TRUE touches=TRUE stale=TRUE toucherr=FALSE chkclosed=TRUE closechk=TRUE
  for kv in "$@"; do
    case "$kv" in
      QueuesWhenActive=*)      queues="${kv#*=}";;
      DoneAfterCommit=*)       doneafter="${kv#*=}";;
      FinishHandsOffQueue=*)   handoff="${kv#*=}";;
      InsertOrIgnore=*)        ignore="${kv#*=}";;
      TouchesStale=*)          touches="${kv#*=}";;
      CleanupUsesStaleAfter=*) stale="${kv#*=}";;
      TouchErrorFailsRead=*)   toucherr="${kv#*=}";;
      ChecksClosed=*)          chkclosed="${kv#*=}";;
      CloseChecksClosed=*)     closechk="${kv#*=}";;
    esac
  done
  cat > "$WORK/$label.cfg" <<CFG
SPECIFICATION Spec
CONSTANTS
  QueuesWhenActive = $queues
  DoneAfterCommit = $doneafter
  FinishHandsOffQueue = $handoff
  InsertOrIgnore = $ignore
  TouchesStale = $touches
  CleanupUsesStaleAfter = $stale
  TouchErrorFailsRead = $toucherr
  ChecksClosed = $chkclosed
  CloseChecksClosed = $closechk
INVARIANT $inv
CFG
  (cd "$WORK" && java -XX:+UseParallelGC -Djava.io.tmpdir="$WORK" -cp "$JAR" tlc2.TLC -config "$label.cfg" -metadir "$WORK/states-$label" -workers auto -deadlock CacheStore.tla > "$label.out" 2>&1)
  if grep -q "No error has been found" "$WORK/$label.out"; then echo PASS
  elif grep -q "Invariant $inv is violated" "$WORK/$label.out"; then echo FAIL
  else echo ERROR; fi
}

trace() {
  awk '/^State [0-9]+:/{getline; a=""} /^\/\\ act = /{a=$4} /^\/\\ day = /{d=$4} /^\/\\ closed = /{cl=$4} /^\/\\ otherLock = /{ol=$4} /^\/\\ dbVal = /{sub(/^\/\\ dbVal = /,""); v=$0} /^\/\\ result = /{sub(/^\/\\ result = /,""); r=$0} /^\/\\ getRes = /{sub(/^\/\\ getRes = /,""); g=$0} /^$/{if(a!=""){printf "        %-12s day=%s otherLock=%s closed=%s dbVal=%s result=%s getRes=%s\n",a,d,ol,cl,v,r,g; a=""}}' "$1" | tr -d '"'
}

status=0
echo "Properties on the code as it is (3 callers, 2 keys, TouchAfter=1, StaleAfter=2, MaxDay=3):"
while IFS=$'\t' read -r inv expected note; do
  case "$inv" in ''|'#'*) continue;; esac
  got=$(run_tlc "code-$inv" "$inv")
  if [ "$got" = "$expected" ]; then
    if [ "$got" = FAIL ]; then
      echo "  KNOWN FINDING  $inv: $note"
      trace "$WORK/code-$inv.out"
    else
      echo "  ok             $inv"
    fi
  else
    echo "  CHANGED        $inv: expected $expected, got $got"
    [ "$got" = FAIL ] && trace "$WORK/code-$inv.out"
    [ "$got" = ERROR ] && tail -20 "$WORK/code-$inv.out"
    status=1
  fi
done < "$EXPECTED"

if [ $MUTANTS = 1 ]; then
  echo "Each property must fail on a broken variant:"
  expect() {
    local want="$1" label="$2" inv="$3"; shift 3
    local got
    got=$(run_tlc "$label" "$inv" "$@")
    if [ "$got" = "$want" ]; then
      echo "  ok             $label -> $got"
    else
      echo "  WRONG          $label: wanted $want, got $got"
      [ "$got" = ERROR ] && tail -20 "$WORK/$label.out"
      status=1
    fi
  }
  expect FAIL mutant-done-before-commit    AckedPutDurable     DoneAfterCommit=FALSE
  expect FAIL mutant-finish-drops-queue    QueueNeverOrphaned  FinishHandsOffQueue=FALSE
  expect FAIL mutant-no-group-commit       AtMostOneLeader     QueuesWhenActive=FALSE
  expect FAIL mutant-insert-or-replace     StoredValueStable   InsertOrIgnore=FALSE
  expect FAIL mutant-no-touch              RecordedUseKept     TouchesStale=FALSE
  expect FAIL mutant-cleanup-too-early     RecordedUseKept     CleanupUsesStaleAfter=FALSE
  expect FAIL mutant-close-not-idempotent  CloseIdempotent     CloseChecksClosed=FALSE
  expect FAIL mutant-touch-fails-read      ReadNotLostToTouch  TouchErrorFailsRead=TRUE
  expect FAIL mutant-no-closed-check       NoUseAfterClose     ChecksClosed=FALSE
fi

[ $status = 0 ] && echo "Result: matches $(basename "$EXPECTED")." || echo "Result: DIFFERS from $(basename "$EXPECTED")."
exit $status
