#!/bin/bash
# Checks the connection-sharing models (ConnGate.tla, Relay.tla, RelayServer.tla)
# against jev/firstconn.go and jev/relay.go.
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
COVERED=(jev/firstconn.go jev/relay.go)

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

echo "== ConnGate.tla, Relay.tla, RelayServer.tla (first-connection gate, relay fallback, relay idle shutdown and per-key pools) =="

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
  echo "The code the models describe has changed. Update the .tla files and anchors.tsv to match it, then rerun."
  exit 2
fi
if [ -f "$SYNCED" ] && ! diff -q <(sha256_files "${COVERED[@]}") "$SYNCED" >/dev/null; then
  echo "NOTE  covered files changed since the models were last confirmed (anchors still match):"
  diff <(sha256_files "${COVERED[@]}") "$SYNCED" | grep '^<' | awk '{print "      " $3}'
  echo "      Read the changes for new gate, fallback, shutdown or pool paths, then run check.sh --confirm."
fi

mkdir -p "$(dirname "$JAR")"
WORK="$(mktemp -d "$(dirname "$JAR")/work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp "$HERE"/*.tla "$WORK/"

# Each model's switches as they are in the code.
code_constants() {
  case "$1" in
    ConnGate)    echo "OpensOnReturn=TRUE GatesPerHost=TRUE ClosesBodyOnCancel=TRUE KeepsDialingGate=TRUE ReArmsWhenIdle=TRUE RetriesGateAfterFailedFirst=TRUE";;
    Relay)       echo "ChecksDown=TRUE ChecksCtxErr=TRUE Origin502KeepsRelay=TRUE ResendsWithGetBody=TRUE ResendsOnce=TRUE";;
    RelayServer) echo "IdleChecksActive=TRUE PerKeyPools=TRUE CountsArrivingCalls=TRUE";;
  esac
}

# run_tlc label model invariant [Name=VALUE ...]: overrides on top of the code's switches.
# -deadlock: every model ends once its callers are done; an end state is not an error.
run_tlc() {
  local label="$1" model="$2" inv="$3"; shift 3
  declare -A c=()
  local kv
  for kv in $(code_constants "$model") "$@"; do c[${kv%%=*}]="${kv#*=}"; done
  {
    echo "SPECIFICATION Spec"
    echo "CONSTANTS"
    for k in "${!c[@]}"; do echo "  $k = ${c[$k]}"; done
    echo "INVARIANT $inv"
  } > "$WORK/$label.cfg"
  (cd "$WORK" && java -XX:+UseParallelGC -Djava.io.tmpdir="$WORK" -cp "$JAR" tlc2.TLC -deadlock -config "$label.cfg" -metadir "$WORK/states-$label" -workers auto "$model.tla" > "$label.out" 2>&1)
  if grep -q "No error has been found" "$WORK/$label.out"; then echo PASS
  elif grep -q "Invariant $inv is violated" "$WORK/$label.out"; then echo FAIL
  else echo ERROR; fi
}

trace() {
  awk '/^State [0-9]+:/{getline} /^\/\\ act = /{sub(/^\/\\ act = /,""); gsub(/[<>"]/,""); printf "        %s\n", $0}' "$1"
}

status=0
echo "Properties on the code as it is:"
while IFS=$'\t' read -r model inv expected note; do
  case "$model" in ''|'#'*) continue;; esac
  got=$(run_tlc "code-$inv" "$model" "$inv")
  if [ "$got" = "$expected" ]; then
    if [ "$got" = FAIL ]; then
      echo "  KNOWN FINDING  $model.$inv: $note"
      trace "$WORK/code-$inv.out"
    else
      echo "  ok             $model.$inv"
    fi
  else
    echo "  CHANGED        $model.$inv: expected $expected, got $got"
    [ "$got" = FAIL ] && trace "$WORK/code-$inv.out"
    [ "$got" = ERROR ] && tail -20 "$WORK/code-$inv.out"
    status=1
  fi
done < "$EXPECTED"

expect() {
  local want="$1" label="$2" model="$3" inv="$4"; shift 4
  local got
  got=$(run_tlc "$label" "$model" "$inv" "$@")
  if [ "$got" = "$want" ]; then
    echo "  ok             $label -> $got"
  else
    echo "  WRONG          $label: wanted $want, got $got"
    [ "$got" = FAIL ] && trace "$WORK/$label.out"
    [ "$got" = ERROR ] && tail -20 "$WORK/$label.out"
    status=1
  fi
}

if [ $MUTANTS = 1 ]; then
  echo "Each property must fail on a broken variant:"
  expect FAIL mutant-no-open-on-return       ConnGate    NoStuckWaiter             OpensOnReturn=FALSE
  expect FAIL mutant-one-gate-for-all-hosts  ConnGate    HostsIsolated             GatesPerHost=FALSE
  expect FAIL mutant-cancel-leaks-body       ConnGate    CancelledWaiterClosesBody ClosesBodyOnCancel=FALSE
  expect FAIL mutant-drops-dialing-gate      ConnGate    OneDialPerBurst           KeepsDialingGate=FALSE
  expect FAIL mutant-gate-armed-once         ConnGate    OneDialPerBurst           ReArmsWhenIdle=FALSE
  expect FAIL mutant-no-retry-gate           ConnGate    OneDialAfterFailedFirst   RetriesGateAfterFailedFirst=FALSE
  expect FAIL mutant-relay-after-down        Relay       DownIsSticky              ChecksDown=FALSE
  expect FAIL mutant-cancel-turns-relay-off  Relay       CancelKeepsRelay          ChecksCtxErr=FALSE
  expect FAIL mutant-502-turns-relay-off     Relay       OriginErrorKeepsRelay     Origin502KeepsRelay=FALSE
  expect FAIL mutant-resend-read-body        Relay       ResendHasFreshBody        ResendsWithGetBody=FALSE
  expect FAIL mutant-resend-loops            Relay       OneDirectSendPerAttempt   ResendsOnce=FALSE
  expect FAIL mutant-one-pool-for-all-keys   RelayServer KeysSeparate              PerKeyPools=FALSE
  expect FAIL mutant-idle-ignores-active     RelayServer IdleOnlyWhenNoneActive    IdleChecksActive=FALSE
  expect FAIL mutant-idle-ignores-arriving   RelayServer NoArrivingCallDropped     CountsArrivingCalls=FALSE
  expect FAIL mutant-returns-before-drained  RelayServer ReturnsOnlyWhenDrained    CountsArrivingCalls=FALSE
  expect FAIL mutant-drained-ignores-active  RelayServer ReturnsOnlyWhenDrained    IdleChecksActive=FALSE
fi

[ $status = 0 ] && echo "Result: matches $(basename "$EXPECTED")." || echo "Result: DIFFERS from $(basename "$EXPECTED")."
exit $status
