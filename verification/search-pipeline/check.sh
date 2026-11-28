#!/bin/bash
# Checks jinter's search pipeline model (SearchPipeline.tla) against search/search.go, search/load.go and jinter.go.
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
COVERED=(search/search.go search/load.go jinter.go)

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

echo "== SearchPipeline.tla (Run's workers, callbacks, cancellation and partial failure; Search's cache open, chunk-layout save and close) =="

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
  echo "The code the model describes has changed. Update SearchPipeline.tla and anchors.tsv to match it, then rerun."
  exit 2
fi
if [ -f "$SYNCED" ] && ! diff -q <(sha256_files "${COVERED[@]}") "$SYNCED" >/dev/null; then
  echo "NOTE  covered files changed since the model was last confirmed (anchors still match):"
  diff <(sha256_files "${COVERED[@]}") "$SYNCED" | grep '^<' | awk '{print "      " $3}'
  echo "      Read the changes for new goroutines, callbacks, cache writes, or error paths, then run check.sh --confirm."
fi

mkdir -p "$(dirname "$JAR")"
WORK="$(mktemp -d "$(dirname "$JAR")/work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp "$HERE/SearchPipeline.tla" "$WORK/"

run_tlc() {
  local label="$1" inv="$2"; shift 2
  local ParallelWaits=TRUE ReturnsCause=TRUE WorkerChecksCtx=TRUE CallbacksLocked=TRUE ReleasesOnCacheError=TRUE SaveBeforeShortError=TRUE CacheErrorReported=TRUE EngineCbMu=TRUE ChunkSaveOnce=TRUE ClearsPending=TRUE WaitsChunkSave=TRUE DrainsOpenOnWalkError=TRUE
  for kv in "$@"; do
    local k="${kv%%=*}" v="${kv#*=}"
    case "$k" in
      ParallelWaits|ReturnsCause|WorkerChecksCtx|CallbacksLocked|ReleasesOnCacheError|SaveBeforeShortError|CacheErrorReported|EngineCbMu|ChunkSaveOnce|ClearsPending|WaitsChunkSave|DrainsOpenOnWalkError) printf -v "$k" %s "$v";;
      *) echo "unknown switch $k" >&2; return 3;;
    esac
  done
  {
    echo "SPECIFICATION Spec"
    echo "CONSTANTS"
    for k in ParallelWaits ReturnsCause WorkerChecksCtx CallbacksLocked ReleasesOnCacheError SaveBeforeShortError CacheErrorReported EngineCbMu ChunkSaveOnce ClearsPending WaitsChunkSave DrainsOpenOnWalkError; do echo "  $k = ${!k}"; done
    echo "INVARIANT $inv"
  } > "$WORK/$label.cfg"
  (cd "$WORK" && java -XX:+UseParallelGC -Djava.io.tmpdir="$WORK" -cp "$JAR" tlc2.TLC -deadlock -config "$label.cfg" -metadir "$WORK/states-$label" -workers auto SearchPipeline.tla > "$label.out" 2>&1)
  if grep -q "No error has been found" "$WORK/$label.out"; then echo PASS
  elif grep -q "Invariant $inv is violated" "$WORK/$label.out"; then echo FAIL
  else echo ERROR; fi
}

trace() {
  awk '/^State [0-9]+:/{getline; a=""} /^\/\\ act = /{a=$4} /^\/\\ pc = /{p=$4} /^\/\\ wpc = /{w=$0; sub(/^\/\\ wpc = /,"",w)} /^\/\\ cause = /{c=$4} /^$/{if(a!=""){printf "        %-22s pc=%s cause=%s wpc=%s\n",a,p,c,w; a=""}}' "$1" | tr -d '"'
}

status=0
echo "Properties on the code as it is (W=2 workers, N=3 Jev calls of 2 chunks):"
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
  expect FAIL mutant-callbacks-unlocked      RunCallbacksExclusive        CallbacksLocked=FALSE
  expect FAIL mutant-no-cbmu                 UserCallbacksExclusive       EngineCbMu=FALSE
  expect FAIL mutant-parallel-no-wait        NoCallbackAfterRunReturn     ParallelWaits=FALSE
  expect FAIL mutant-returns-nil             SuccessMeansComplete         ReturnsCause=FALSE
  expect FAIL mutant-short-drops-answers     NoLostAnswers                SaveBeforeShortError=FALSE
  expect FAIL mutant-put-error-silent        NoLostAnswers                CacheErrorReported=FALSE
  expect FAIL mutant-no-ctx-check            BoundedWorkAfterFailure      WorkerChecksCtx=FALSE
  expect FAIL mutant-chunk-save-unguarded    ChunkLayoutsSavedOnce        ChunkSaveOnce=FALSE ClearsPending=FALSE
  expect PASS mutant-no-once-only            ChunkLayoutsSavedOnce        ChunkSaveOnce=FALSE
  expect FAIL mutant-no-chunk-save-wait      ChunkLayoutsSavedBeforeReturn WaitsChunkSave=FALSE
  expect FAIL mutant-close-before-save       NoWriteAfterClose            WaitsChunkSave=FALSE
  expect FAIL mutant-close-before-workers    NoWriteAfterClose            ParallelWaits=FALSE
  expect FAIL mutant-no-drain-on-walk-error  NoLeakedStore                DrainsOpenOnWalkError=FALSE
  expect FAIL mutant-cache-error-keeps-lock  NoDeadlock                   ReleasesOnCacheError=FALSE
fi

[ $status = 0 ] && echo "Result: matches $(basename "$EXPECTED")." || echo "Result: DIFFERS from $(basename "$EXPECTED")."
exit $status
