#!/bin/bash
# Checks jinter's adaptive rate limiter model (RateLimit.tla) against jev/limit.go.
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
COVERED=(jev/limit.go)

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

echo "== RateLimit.tla (adaptive rate limiter, epoch wakeups, bracket convergence, and state persistence) =="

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
  echo "The code the model describes has changed. Update RateLimit.tla and anchors.tsv to match it, then rerun."
  exit 2
fi
if [ -f "$SYNCED" ] && ! diff -q <(sha256_files "${COVERED[@]}") "$SYNCED" >/dev/null; then
  echo "NOTE  covered files changed since the model was last confirmed (anchors still match):"
  diff <(sha256_files "${COVERED[@]}") "$SYNCED" | grep '^<' | awk '{print "      " $3}'
  echo "      Read the changes for new throttle, probing, waiter, or persistence paths, then run check.sh --confirm."
fi

mkdir -p "$(dirname "$JAR")"
WORK="$(mktemp -d "$(dirname "$JAR")/work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp "$HERE/RateLimit.tla" "$WORK/"

run_tlc() {
  local label="$1" inv="$2"; shift 2
  local cutep=TRUE st429=TRUE bigb=TRUE clrgood=TRUE clamp=TRUE sentep=TRUE wake=TRUE saveseq=TRUE fixedmem=TRUE recallclr=TRUE refreshbad=TRUE
  for kv in "$@"; do
    case "$kv" in
      ChecksCutEpoch=*)       cutep="${kv#*=}";;
      ChecksStatus429=*)      st429="${kv#*=}";;
      IgnoresBigBurst429=*)   bigb="${kv#*=}";;
      ClearsGoodOn429=*)      clrgood="${kv#*=}";;
      ClampsScaleBounds=*)    clamp="${kv#*=}";;
      SentChecksEpoch=*)      sentep="${kv#*=}";;
      WakesWaitersOnChange=*) wake="${kv#*=}";;
      SaveChecksSeq=*)        saveseq="${kv#*=}";;
      FixedDisablesMemory=*)  fixedmem="${kv#*=}";;
      RecallClearsBadGood=*)  recallclr="${kv#*=}";;
      RefreshesBadAt=*)       refreshbad="${kv#*=}";;
    esac
  done
  cat > "$WORK/$label.cfg" <<CFG
SPECIFICATION Spec
CONSTANTS
  ChecksCutEpoch = $cutep
  ChecksStatus429 = $st429
  IgnoresBigBurst429 = $bigb
  ClearsGoodOn429 = $clrgood
  ClampsScaleBounds = $clamp
  SentChecksEpoch = $sentep
  WakesWaitersOnChange = $wake
  SaveChecksSeq = $saveseq
  FixedDisablesMemory = $fixedmem
  RecallClearsBadGood = $recallclr
  RefreshesBadAt = $refreshbad
INVARIANT $inv
CFG
  (cd "$WORK" && java -XX:+UseParallelGC -Djava.io.tmpdir="$WORK" -cp "$JAR" tlc2.TLC -config "$label.cfg" -metadir "$WORK/states-$label" -workers auto RateLimit.tla > "$label.out" 2>&1)
  if grep -q "No error has been found" "$WORK/$label.out"; then echo PASS
  elif grep -q "Invariant $inv is violated" "$WORK/$label.out"; then echo FAIL
  else echo ERROR; fi
}

trace() {
  awk '/^State [0-9]+:/{getline; a=""} /^\/\\ act = /{a=$4} /^\/\\ scale = /{sc=$4} /^\/\\ good = /{g=$4} /^\/\\ bad = /{b=$4} /^\/\\ epoch = /{ep=$4} /^\/\\ cutEpoch = /{ce=$4} /^$/{if(a!=""){printf "        %-20s scale=%s good=%s bad=%s epoch=%s cutEpoch=%s\n",a,sc,g,b,ep,ce; a=""}}' "$1" | tr -d '"'
}

status=0
echo "Properties on the code as it is (MinScale=1, StartScale=4, MaxScale=8, MaxEpoch=3):"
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
  expect FAIL mutant-unclamped-scale       ScaleInBounds            ClampsScaleBounds=FALSE
  expect FAIL mutant-no-clear-good-on-429  BracketOrderedAboveFloor ClearsGoodOn429=FALSE
  expect FAIL mutant-no-recall-sanitize    BracketOrderedAboveFloor RecallClearsBadGood=FALSE
  expect FAIL mutant-good-passes-bad       BracketCollapsesOnlyAtFloor ClearsGoodOn429=FALSE
  expect FAIL mutant-recall-keeps-good     BracketCollapsesOnlyAtFloor RecallClearsBadGood=FALSE
  expect FAIL mutant-stale-bad-at          BadAtTracksLatestThrottle RefreshesBadAt=FALSE
  expect FAIL mutant-no-cut-epoch-guard    NoStaleThrottleCut       ChecksCutEpoch=FALSE
  expect FAIL mutant-529-updates-bracket   Overload529TeachesNothing ChecksStatus429=FALSE
  expect FAIL mutant-bigburst-429-learns   BigBurst429TeachesNothing IgnoresBigBurst429=FALSE
  expect FAIL mutant-sent-ignores-epoch    BusyWindowEpochExact     SentChecksEpoch=FALSE
  expect FAIL mutant-change-no-wake        WaitersWokenOnEpochChange WakesWaitersOnChange=FALSE
  expect FAIL mutant-save-no-seq-guard     SavedSnapshotMonotonic   SaveChecksSeq=FALSE
  expect FAIL mutant-fixed-writes-memory   FixedCeilingIsolated     FixedDisablesMemory=FALSE
fi

[ $status = 0 ] && echo "Result: matches $(basename "$EXPECTED")." || echo "Result: DIFFERS from $(basename "$EXPECTED")."
exit $status
