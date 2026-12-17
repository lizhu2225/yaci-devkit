#!/usr/bin/env bash
# Regression test for bloxbean/yaci-devkit#221: faucet top-up intermittently fails
# (HTTP 500) or hangs while the local state query agent is Idle under CPU pressure.
#
# The test starts (or reuses) a devnet, issues repeated POST /addresses/topup calls
# with a hard per-request timeout, and verifies every successful top-up lands as an
# indexed UTxO in Yaci Store. Any HTTP error, non-true status, timeout, or indexing
# lag beyond the limit fails the run and prints devnet diagnostics.
#
# Usage: e2e-tests/topup-load-test.sh [options]
#   --restart               Stop any running DevKit and start a fresh devnet
#   --count <n>             Number of top-ups (default 30)
#   --ada <n>               ADA per top-up (default 10)
#   --timeout <sec>         Per-request timeout (default 60)
#   --index-timeout <sec>   Max wait for the UTxO to appear in Yaci Store (default 120)
#   --address <addr>        Receiver address (default: the address from issue #221)
#   --cores <list>          taskset CPU list for --restart (default 0,1)
#   --no-taskset            Do not pin the devnet to --cores
#   --log-dir <dir>         Log directory (default: e2e-tests/.logs/topup-load)
#   -h, --help              Show this help
#
# Environment: YACI_STORE_URL (default http://localhost:8080/api/v1),
#              YACI_ADMIN_URL (default http://localhost:10000/local-cluster/api)
set -uo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLI_DIR="$E2E_DIR/../applications/cli"
STORE_URL="${YACI_STORE_URL:-http://localhost:8080/api/v1}"
ADMIN_URL="${YACI_ADMIN_URL:-http://localhost:10000/local-cluster/api}"
ADDRESS="${TOPUP_ADDRESS:-addr_test1qrqfxwuz8rm0xvewfrp5eudgup24jsan8n22h3f6a7mavyjt0njqm4ykhhqzkdrq9ua8w0lhen8wsuuerexgsehn5u9syjlrxr}"
COUNT="${TOPUP_COUNT:-30}"
ADA="${TOPUP_ADA:-10}"
REQUEST_TIMEOUT="${TOPUP_TIMEOUT:-60}"
INDEX_TIMEOUT="${TOPUP_INDEX_TIMEOUT:-120}"
CORES="${TOPUP_CORES:-0,1}"
USE_TASKSET=true
RESTART=false

while [ $# -gt 0 ]; do
  case "$1" in
    --restart) RESTART=true ;;
    --count) COUNT="$2"; shift ;;
    --ada) ADA="$2"; shift ;;
    --timeout) REQUEST_TIMEOUT="$2"; shift ;;
    --index-timeout) INDEX_TIMEOUT="$2"; shift ;;
    --address) ADDRESS="$2"; shift ;;
    --cores) CORES="$2"; shift ;;
    --no-taskset) USE_TASKSET=false ;;
    --log-dir) LOG_DIR="$2"; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

LOG_DIR="${LOG_DIR:-$E2E_DIR/.logs/topup-load}"
DEVKIT_LOG="${DEVKIT_LOG:-$E2E_DIR/.logs/devkit.log}"
mkdir -p "$LOG_DIR" "$(dirname "$DEVKIT_LOG")"

log() { printf '\n==> %s\n' "$*"; }

case "$COUNT" in ''|*[!0-9]*) echo "--count must be a positive integer" >&2; exit 2 ;; esac
case "$ADA" in ''|*[!0-9]*) echo "--ada must be a positive integer" >&2; exit 2 ;; esac
case "$REQUEST_TIMEOUT" in ''|*[!0-9]*) echo "--timeout must be a positive integer" >&2; exit 2 ;; esac
case "$INDEX_TIMEOUT" in ''|*[!0-9]*) echo "--index-timeout must be a positive integer" >&2; exit 2 ;; esac
[ "$COUNT" -gt 0 ] && [ "$ADA" -gt 0 ] && [ "$REQUEST_TIMEOUT" -gt 0 ] && [ "$INDEX_TIMEOUT" -gt 0 ] || {
  echo "--count, --ada, --timeout and --index-timeout must be positive" >&2; exit 2;
}

devkit_ready() { curl -sf --max-time 10 "$STORE_URL/epochs/latest/parameters" 2>/dev/null | grep -q min_fee; }
admin_ready() { curl -sf --max-time 10 "$ADMIN_URL/admin/devnet" >/dev/null 2>&1; }

restart_devkit() {
  log "Restarting DevKit (fresh devnet)"
  local pattern="yaci-cli.jar|components/store/yaci-store|store/yaci-store-(n2c|all)|components/yano/|cardano-node run|cardano-submit-api"
  local pids
  pids=$(ps -eo pid,command | grep -E "$pattern" | grep -v grep | awk '{print $1}')
  [ -n "$pids" ] && kill -TERM $pids 2>/dev/null
  for _ in $(seq 1 30); do
    ps -eo command | grep -E "$pattern" | grep -vq grep || break
    sleep 1
  done
  [ -f "$CLI_DIR/build/libs/yaci-cli.jar" ] || {
    echo "Build the CLI first: cd applications/cli && ./gradlew clean build -x test" >&2; exit 1;
  }
  local prefix=()
  if [ "$USE_TASKSET" = true ] && command -v taskset >/dev/null 2>&1; then
    prefix=(taskset -c "$CORES")
    echo "Pinning DevKit to CPUs $CORES (taskset)"
  else
    echo "taskset not available or disabled; DevKit is not CPU-pinned"
  fi
  (
    cd "$CLI_DIR" || exit 1
    LOGGING_LEVEL_ROOT=DEBUG nohup "${prefix[@]}" java -Dyaci.store.enabled=true -Dyaci.store.mode=java \
        -jar build/libs/yaci-cli.jar create-node -o --start > "$DEVKIT_LOG" 2>&1 &
  )
  for _ in $(seq 1 180); do
    devkit_ready && admin_ready && { echo "DevKit ready"; sleep 5; return 0; }
    sleep 2
  done
  echo "DevKit did not become ready; see $DEVKIT_LOG" >&2
  tail -30 "$DEVKIT_LOG" >&2 || true
  exit 1
}

store_utxo_count() {
  local page=0 total=0 n
  while :; do
    local body code
    code=$(curl -sS --max-time 20 -o "$LOG_DIR/.utxo_page.json" -w '%{http_code}' \
        "$STORE_URL/addresses/$ADDRESS/utxos?count=100&page=$page&order=asc") || {
      echo "utxo query failed (page $page)" >&2; return 1;
    }
    # An address that has never been funded is not indexed yet: the Store
    # answers 404, which means zero UTxOs, not a query failure.
    if [ "$code" = "404" ]; then echo "$total"; return 0; fi
    [ "$code" = "200" ] || { echo "utxo query returned HTTP $code (page $page)" >&2; return 1; }
    body=$(cat "$LOG_DIR/.utxo_page.json" 2>/dev/null)
    n=$(printf '%s' "$body" | python3 -c 'import json,sys
d = json.load(sys.stdin)
if not isinstance(d, list):
    raise SystemExit(1)
print(len(d))' 2>/dev/null) || { echo "utxo query returned non-array JSON" >&2; return 1; }
    total=$((total + n))
    [ "$n" -lt 100 ] && break
    page=$((page + 1))
    [ "$page" -gt 50 ] && break
  done
  echo "$total"
}

store_balance_lovelace() {
  local body code
  code=$(curl -sS --max-time 20 -o "$LOG_DIR/.balance.json" -w '%{http_code}' \
      "$STORE_URL/addresses/$ADDRESS/balance?address=$ADDRESS") || {
    echo "balance query failed" >&2; return 1;
  }
  # An address that has never been funded returns 404 from the Store; its
  # balance is zero, and the test should still be able to start from it.
  if [ "$code" = "404" ]; then echo 0; return 0; fi
  [ "$code" = "200" ] || { echo "balance query returned HTTP $code" >&2; return 1; }
  body=$(cat "$LOG_DIR/.balance.json" 2>/dev/null)
  printf '%s' "$body" | python3 -c 'import json,sys
d = json.load(sys.stdin)
amounts = d.get("amounts") if isinstance(d, dict) else None
if amounts is None:
    raise SystemExit(1)
total = 0
for a in amounts:
    unit = a.get("unit")
    if unit in ("lovelace", "0", "", None):
        total += int(a.get("quantity", 0))
print(total)' 2>/dev/null
}

fail_with_diagnostics() {
  local reason="$1"
  echo
  echo "FAIL: $reason" >&2
  if [ -f "$DEVKIT_LOG" ]; then
    echo "DevKit log: $DEVKIT_LOG" >&2
    echo "  'Current state [Idle]' occurrences: $(grep -c 'Current state \[Idle\]' "$DEVKIT_LOG" 2>/dev/null || true)" >&2
    echo "  'onErrorDropped' occurrences:          $(grep -c 'Operator called default onErrorDropped' "$DEVKIT_LOG" 2>/dev/null || true)" >&2
    echo "--- matching lines (last 20) ---" >&2
    grep -nE 'Current state \[Idle\]|onErrorDropped|MsgQuery|AccountService' "$DEVKIT_LOG" 2>/dev/null | tail -20 >&2 || true
    echo "--- last 30 lines of devkit log ---" >&2
    tail -30 "$DEVKIT_LOG" >&2 || true
  fi
  echo "Request logs: $LOG_DIR" >&2
  exit 1
}

if [ "$RESTART" = true ]; then
  restart_devkit
fi
devkit_ready || { echo "Yaci Store is not reachable at $STORE_URL. Start DevKit or pass --restart." >&2; exit 1; }
admin_ready || { echo "DevKit admin API is not reachable at $ADMIN_URL." >&2; exit 1; }

log "Faucet top-up load test (count=$COUNT, ada=$ADA, timeout=${REQUEST_TIMEOUT}s, index-timeout=${INDEX_TIMEOUT}s)"
echo "Address: $ADDRESS"

BASE_COUNT=$(store_utxo_count) || fail_with_diagnostics "could not query baseline UTxO count from Yaci Store ($STORE_URL)"
BASE_BALANCE=$(store_balance_lovelace) || fail_with_diagnostics "could not query baseline balance from Yaci Store ($STORE_URL)"
BASE_BALANCE="${BASE_BALANCE:-0}"
echo "Baseline: utxos=$BASE_COUNT lovelace=$BASE_BALANCE"

PAYLOAD="$(python3 -c 'import json,sys; print(json.dumps({"address": sys.argv[1], "adaAmount": int(sys.argv[2])}))' "$ADDRESS" "$ADA")"

LOVELACE_PER_ADA=1000000
OK=0
for i in $(seq 1 "$COUNT"); do
  RESP_FILE="$LOG_DIR/topup-$i.json"
  START=$SECONDS
  HTTP_CODE=$(curl -sS -o "$RESP_FILE" -w '%{http_code}' --max-time "$REQUEST_TIMEOUT" \
      -X POST -H 'Content-Type: application/json' -d "$PAYLOAD" \
      "$ADMIN_URL/addresses/topup" 2>"$LOG_DIR/topup-$i.curl.err")
  CURL_RC=$?
  ELAPSED=$((SECONDS - START))
  RESP_BODY=$(head -c 400 "$RESP_FILE" 2>/dev/null | tr '\n' ' ')

  if [ "$CURL_RC" -ne 0 ]; then
    fail_with_diagnostics "top-up #$i/$COUNT timed out or failed at transport level: curl exit=$CURL_RC, elapsed=${ELAPSED}s, http=${HTTP_CODE}, body: $RESP_BODY"
  fi
  if [ "$HTTP_CODE" != "200" ]; then
    fail_with_diagnostics "top-up #$i/$COUNT returned HTTP $HTTP_CODE (expected 200), elapsed=${ELAPSED}s, body: $RESP_BODY"
  fi
  if ! python3 -c 'import json,sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if d.get("status") is not True:
    print("status is not true: %r" % (d,), file=sys.stderr)
    raise SystemExit(1)' "$RESP_FILE" 2>"$LOG_DIR/topup-$i.json.err"; then
    fail_with_diagnostics "top-up #$i/$COUNT returned status != true, elapsed=${ELAPSED}s, body: $RESP_BODY"
  fi

  EXPECTED_COUNT=$((BASE_COUNT + i))
  EXPECTED_BALANCE=$((BASE_BALANCE + i * ADA * LOVELACE_PER_ADA))
  INDEXED=false
  INDEX_START=$SECONDS
  LAST_COUNT=""
  LAST_BALANCE=""
  while [ $((SECONDS - INDEX_START)) -le "$INDEX_TIMEOUT" ]; do
    if C=$(store_utxo_count 2>/dev/null) && B=$(store_balance_lovelace 2>/dev/null); then
      LAST_COUNT="$C"; LAST_BALANCE="$B"
      if [ "$C" -ge "$EXPECTED_COUNT" ] && [ "$B" -ge "$EXPECTED_BALANCE" ]; then
        INDEXED=true
        break
      fi
    fi
    sleep 2
  done

  if [ "$INDEXED" != true ]; then
    fail_with_diagnostics "top-up #$i/$COUNT succeeded but the UTxO was not indexed within ${INDEX_TIMEOUT}s (expected utxos>=$EXPECTED_COUNT, balance>=$EXPECTED_BALANCE; last observed utxos=${LAST_COUNT:-?}, balance=${LAST_BALANCE:-?})"
  fi

  OK=$((OK + 1))
  printf 'PASS [%2d/%2d] http=%s elapsed=%ss utxos=%s balance=%s\n' "$i" "$COUNT" "$HTTP_CODE" "$ELAPSED" "$LAST_COUNT" "$LAST_BALANCE"
done

log "All $OK/$COUNT top-ups succeeded and were indexed by Yaci Store"
echo "Final: utxos=$(store_utxo_count) lovelace=$(store_balance_lovelace)"
exit 0
