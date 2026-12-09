#!/bin/sh

# Tests for neard_image/node-status.sh (the healthcheck status report) and for the pre-start
# marker written by neard_image/start_near.sh.
# Run from anywhere with any POSIX sh: sh test/node_status_test.sh
# Needs jq, bash (start_near.sh is a bash script) and the helper library of
# dappnode/staker-package-scripts, by default checked out next to this repository (override with
# NODE_STATUS_TOOLS=<path to node_status_tools.sh>). neard is stubbed by a curl function.

cd "$(dirname "$0")/.." || exit 1
NODE_STATUS_TOOLS=${NODE_STATUS_TOOLS:-../staker-package-scripts/scripts/node_status_tools.sh}
if [ ! -f "$NODE_STATUS_TOOLS" ]; then
    echo "Helper library not found: $NODE_STATUS_TOOLS (set NODE_STATUS_TOOLS)" >&2
    exit 1
fi
NODE_STATUS_TOOLS=$(cd "$(dirname "$NODE_STATUS_TOOLS")" && pwd)/$(basename "$NODE_STATUS_TOOLS")
export NODE_STATUS_TOOLS
SCRIPT=$PWD/neard_image/node-status.sh
ENTRYPOINT=$PWD/neard_image/start_near.sh

PASS=0
FAIL=0
TMP=$(mktemp -d) || exit 1
NODE_STATUS_DIR="$TMP/status"
export NODE_STATUS_DIR
mkdir -p "$NODE_STATUS_DIR"
HELPER_PIDS=""
# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    for pid in $HELPER_PIDS; do kill "$pid" 2>/dev/null; done
    rm -rf "$TMP"
}
trap cleanup EXIT

# check <name> <expected> <actual>
check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    fi
}

# Stubbed neard. STUB_STATUS and STUB_NETWORK: JSON results of status and network_info; empty
# refuses the connection, "error" answers with a JSON-RPC error. STUB_METRICS: body of /metrics,
# which refuses connections when unset. Each call is logged to $TMP/calls as
# "<url> <method> max-time=<seconds>".
# shellcheck disable=SC2329 # called by the library under test
curl() {
    _url=""
    _data=""
    _max_time=""
    while [ $# -gt 0 ]; do
        case $1 in
        --data) _data=$2 && shift ;;
        --max-time) _max_time=$2 && shift ;;
        http://*) _url=$1 ;;
        esac
        shift
    done
    _method=""
    [ -n "$_data" ] && _method=$(printf '%s' "$_data" | jq -r .method)
    echo "$_url $_method max-time=$_max_time" >>"$TMP/calls"
    case $_url in
    */metrics)
        [ -n "${STUB_METRICS+set}" ] || return 7
        printf '%s' "$STUB_METRICS"
        return 0
        ;;
    esac
    case $_method in
    status) _result=$STUB_STATUS ;;
    network_info) _result=$STUB_NETWORK ;;
    *) _result="" ;;
    esac
    case $_result in
    "") return 7 ;;
    error) printf '{"jsonrpc":"2.0","id":1,"error":{"name":"INTERNAL_ERROR","code":-32000,"message":"Server error"}}' ;;
    *) printf '{"jsonrpc":"2.0","id":1,"result":%s}' "$_result" ;;
    esac
}

# Runs the healthcheck script with the stubbed curl: sets OUT (stdout), RC, LINES and CALLS
run_status() {
    : >"$TMP/calls"
    # shellcheck disable=SC1090
    OUT=$(. "$SCRIPT" 2>"$TMP/stderr")
    RC=$?
    LINES=$(printf '%s\n' "$OUT" | grep -c .)
    CALLS=$(sed 's/ max-time=2$//' "$TMP/calls" | paste -s -d, -)
}

# report_errors <report>: prints what in the report breaks the status report contract, comma
# separated, or nothing when it follows it
report_errors() {
    printf '%s\n' "$1" | jq -r '
        def int: type == "number" and . == floor and . >= 0;
        def short($n): type == "string" and length > 0 and length <= $n;
        [
            (if .version != 1 then "version" else empty end),
            (if (.state | IN("starting", "syncing", "synced", "error")) | not then "state" else empty end),
            (keys - ["version", "state", "phase", "progress", "height", "headTime", "position", "target",
                "unit", "peers", "awaitingTarget", "background", "issues", "details"] | .[] | "unknown key \(.)"),
            (if has("phase") and ((.phase | short(60) | not) or (.phase | endswith("."))) then "phase" else empty end),
            (if has("progress") and ((.progress | type) != "number" or .progress < 0 or .progress > 100
                or (.state != "synced" and .progress > 99.9)) then "progress" else empty end),
            (["height", "headTime", "position", "target", "peers"][] as $k
                | if has($k) and (.[$k] | int | not) then $k else empty end),
            (if has("awaitingTarget") and .awaitingTarget != true then "awaitingTarget" else empty end),
            (if has("background") and (.background | short(60) | not) then "background" else empty end),
            (if has("issues") and ((.issues | type) != "array" or (.issues | length) > 5
                or any(.issues[]; short(120) | not)) then "issues" else empty end),
            (if has("details") and ((.details | type) != "array" or (.details | length) > 8
                or any(.details[]; (.label | short(40) | not) or (.value | short(120) | not))) then "details" else empty end),
            (if has("progress") and (has("position") or has("target")) then "progress with position" else empty end),
            (if (tojson | utf8bytelength) > 2048 then "size" else empty end)
        ] | join(", ")' 2>/dev/null || echo "not JSON"
}

# Fails unless OUT is one JSON object that follows the status report contract, the script printed
# nothing on stderr, called only local addresses with 2 s timeouts and exited 0
validate() {
    _errors=$(report_errors "$OUT")
    check "$1: one line" 1 "$LINES"
    check "$1: follows the contract" "" "$_errors"
    check "$1: exit code" 0 "$RC"
    check "$1: nothing on stderr" "" "$(cat "$TMP/stderr")"
    check "$1: only local calls with 2 s timeouts" "" "$(grep -v '^http://127\.0\.0\.1:3030[/ ].* max-time=2$' "$TMP/calls")"
}

# expect <name> <report> <calls>
expect() {
    run_status
    validate "$1"
    check "$1: report" "$2" "$OUT"
    check "$1: calls" "$3" "$CALLS"
}

NOW=$(jq -n 'now | floor')

# status_result <syncing> <latest_block_height> <age of the latest block in seconds> [validator account]:
# status result as neard 2.14.1 builds it (core/primitives/src/views.rs StatusResponse)
status_result() {
    jq -cn --argjson syncing "$1" --argjson height "$2" --argjson time "$((NOW - $3))" --arg account "${4:-}" '{
        version: {version: "2.14.1", build: "2.14.1", commit: "0ad2bdb2630e85bbacecab2a3b77072c78b46bc6", rustc_version: "1.95.0"},
        chain_id: "mainnet", protocol_version: 88, latest_protocol_version: 88, rpc_addr: "0.0.0.0:3030",
        validators: [{account_id: "astro-stakers.poolv1.near"}],
        sync_info: {
            latest_block_hash: "3jFq579MZgogbbFYec43RWwJKtRVF3jCVzRj1UYBNqsv", latest_block_height: $height,
            latest_state_root: "3Z1vanj7TxZnBnz4Lihp1p5KW9LaKVVtfkfKEu2p8nPR",
            latest_block_time: ($time | todate | sub("Z$"; ".772410996Z")), syncing: $syncing,
            earliest_block_hash: "Cz3kHoz26VvAwXUa4vS26ShUAY8z6oKBiiwVev6kWPDY", earliest_block_height: 226813937,
            earliest_block_time: "2026-11-29T21:07:30.025444275Z", epoch_id: "8qbvVhW9xJCa7oSsWuuoj47TdiWCVuVtUqUuX3Cq3oyE",
            epoch_start_height: 226900337
        },
        validator_account_id: (if $account == "" then null else $account end),
        validator_public_key: (if $account == "" then null else "ed25519:7PGseFbWxvYVgZ89K1uTJKYoKetWs7BJtbyXDzfbAcqX" end),
        node_public_key: "ed25519:3Ze5ZbRTyBvD8ar1CrmJ8w5uZFiKXFSmSG4sqfhiWHcy", node_key: null,
        uptime_sec: 1536988, genesis_hash: "EPnLgE7iEq9s7yTkos96M3cWymH5avBAPm3qx3NXqR8H"
    }'
}

# network <peers>: network_info result (chain/jsonrpc-primitives/src/types/network_info.rs)
network() {
    printf '{"active_peers":[],"num_active_peers":%s,"peer_max_count":40,"sent_bytes_per_sec":1,"received_bytes_per_sec":2,"known_producers":[]}' "$1"
}

# metrics <near_sync_status> <near_header_head_height> [state sync stage per shard...]
metrics() {
    printf '# HELP near_block_height_head Height of the current head of the blockchain\n# TYPE near_block_height_head gauge\nnear_block_height_head 100\n'
    printf '# HELP near_header_head_height Height of the header head\n# TYPE near_header_head_height gauge\nnear_header_head_height %s\n' "$2"
    _sync=$1
    shift 2
    _shard=0
    for _stage in "$@"; do
        printf 'near_state_sync_stage{shard_id="%s"} %s\n' "$_shard" "$_stage"
        _shard=$((_shard + 1))
    done
    printf '# HELP near_sync_status Node sync status\n# TYPE near_sync_status gauge\nnear_sync_status %s\n' "$_sync"
    printf 'near_peer_connections_total 7\n'
}

# write_marker <pid> <phase> <progress>: marker as start_near.sh writes it
write_marker() {
    printf 'pid=%s\nphase=%s\nprogress=%s\n' "$1" "$2" "$3" >"$NODE_STATUS_DIR/pre-start"
}

# Starts a process whose command line names start_near.sh and sets ENTRYPOINT_PID
start_fake_entrypoint() {
    sh -c 'sleep 60; :' start_near.sh >/dev/null 2>&1 &
    ENTRYPOINT_PID=$!
    HELPER_PIDS="$HELPER_PIDS $ENTRYPOINT_PID"
}

RPC="http://127.0.0.1:3030 status,http://127.0.0.1:3030 network_info"
ALL="$RPC,http://127.0.0.1:3030/metrics "
VERSION='{"label":"Version","value":"2.14.1"}'

echo "Contract check"
check "rejects an unknown state" "state" "$(report_errors '{"version":1,"state":"waiting"}')"
check "rejects 100% while syncing" "progress" "$(report_errors '{"version":1,"state":"syncing","progress":100}')"
check "rejects an unknown field" "unknown key percent" "$(report_errors '{"version":1,"state":"synced","percent":3}')"
check "rejects a trailing period" "phase" "$(report_errors '{"version":1,"state":"syncing","phase":"Downloading blocks."}')"
check "rejects a string height" "height" "$(report_errors '{"version":1,"state":"synced","height":"1"}')"
check "rejects progress with position" "progress with position" "$(report_errors '{"version":1,"state":"syncing","progress":1,"position":2}')"
check "rejects text" "not JSON" "$(report_errors 'synced')"
check "accepts a full report" "" "$(report_errors '{"version":1,"state":"syncing","phase":"Downloading blocks","height":1,"position":1,"target":2,"peers":2,"details":[{"label":"A","value":"b"}]}')"

echo "starting"
STUB_STATUS=""
STUB_NETWORK=$(network 12)
expect "node down" '{"version":1,"state":"starting"}' "http://127.0.0.1:3030 status"
STUB_STATUS=error
expect "status answers an error" '{"version":1,"state":"starting"}' "http://127.0.0.1:3030 status"
STUB_STATUS=""

start_fake_entrypoint
write_marker "$ENTRYPOINT_PID" "Initializing node" ""
expect "initializing" '{"version":1,"state":"starting","phase":"Initializing node"}' "http://127.0.0.1:3030 status"
write_marker "$ENTRYPOINT_PID" "Downloading snapshot" ""
expect "snapshot download" '{"version":1,"state":"starting","phase":"Downloading snapshot"}' "http://127.0.0.1:3030 status"
write_marker "$ENTRYPOINT_PID" "Downloading snapshot" "100"
run_status
check "snapshot download: progress never 100 while running" "99.9" "$(printf '%s\n' "$OUT" | jq .progress)"

sleep 60 >/dev/null 2>&1 &
OTHER_PID=$!
HELPER_PIDS="$HELPER_PIDS $OTHER_PID"
write_marker "$OTHER_PID" "Downloading snapshot" ""
expect "marker naming a process that is not start_near.sh (neard after exec)" '{"version":1,"state":"starting"}' "http://127.0.0.1:3030 status"
sh -c 'exit 0' &
DEAD_PID=$!
wait "$DEAD_PID"
write_marker "$DEAD_PID" "Downloading snapshot" ""
expect "marker of a stopped run" '{"version":1,"state":"starting"}' "http://127.0.0.1:3030 status"
write_marker "" "Downloading snapshot" ""
expect "marker without pid" '{"version":1,"state":"starting"}' "http://127.0.0.1:3030 status"
printf 'garbage\n' >"$NODE_STATUS_DIR/pre-start"
expect "garbage marker" '{"version":1,"state":"starting"}' "http://127.0.0.1:3030 status"

echo "synced"
write_marker "$ENTRYPOINT_PID" "Downloading snapshot" ""
STUB_STATUS=$(status_result false 226927639 5)
HEAD="\"height\":226927639,\"headTime\":$((NOW - 5))"
expect "at the head" "{\"version\":1,\"state\":\"synced\",$HEAD,\"peers\":12,\"details\":[$VERSION]}" "$RPC"
rm -f "$NODE_STATUS_DIR/pre-start"
STUB_STATUS=$(status_result false 226927639 100)
run_status
check "latest block 100 s old is fresh" "synced" "$(printf '%s\n' "$OUT" | jq -r .state)"
STUB_STATUS=$(status_result false 226927639 5 alice.poolv1.near)
expect "validator key loaded" \
    "{\"version\":1,\"state\":\"synced\",$HEAD,\"peers\":12,\"details\":[{\"label\":\"Validator account\",\"value\":\"alice.poolv1.near\"},$VERSION]}" "$RPC"
STUB_STATUS=$(status_result false 226927639 5)
STUB_NETWORK=$(network 0)
expect "no peers is not an issue" "{\"version\":1,\"state\":\"synced\",$HEAD,\"peers\":0,\"details\":[$VERSION]}" "$RPC"
STUB_NETWORK=""
expect "network_info failing" "{\"version\":1,\"state\":\"synced\",$HEAD,\"details\":[$VERSION]}" "$RPC"
STUB_NETWORK=$(network 12)
STUB_STATUS=$(printf '%s\n' "$STUB_STATUS" | jq -c '.sync_info.latest_block_time |= sub("[.][0-9]+"; "")')
expect "block time without fraction" "{\"version\":1,\"state\":\"synced\",$HEAD,\"peers\":12,\"details\":[$VERSION]}" "$RPC"

echo "freshness"
STUB_STATUS=$(status_result false 226927639 200)
expect "not syncing but the latest block is 200 s old" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Catching up\",\"height\":226927639,\"headTime\":$((NOW - 200)),\"peers\":12,\"details\":[$VERSION]}" "$RPC"
STUB_STATUS=$(status_result false 226927639 5 | jq -c '.sync_info.latest_block_time = "yesterday"')
expect "unreadable block time is never synced" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Catching up\",\"height\":226927639,\"peers\":12,\"details\":[$VERSION]}" "$RPC"
STUB_STATUS=$(status_result false 226927639 5 | jq -c 'del(.sync_info.latest_block_time)')
run_status
check "missing block time is never synced" "syncing" "$(printf '%s\n' "$OUT" | jq -r .state)"

echo "syncing"
# A node restored from an old snapshot: its head is 2 days old
OLD=$((2 * 86400))
STUB_STATUS=$(status_result true 226700000 "$OLD")
OLD_HEAD="\"height\":226700000,\"headTime\":$((NOW - OLD))"
STUB_METRICS=$(metrics 7 226927600)
expect "block sync" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Downloading blocks\",$OLD_HEAD,\"position\":226700000,\"target\":226927600,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
STUB_METRICS=$(metrics 7 226700000)
expect "block sync with the header head not ahead" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Downloading blocks\",$OLD_HEAD,\"position\":226700000,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
STUB_METRICS=$(metrics 1 226700000)
STUB_NETWORK=$(network 0)
expect "awaiting peers" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Waiting for peers\",$OLD_HEAD,\"peers\":0,\"details\":[$VERSION]}" "$ALL"
STUB_NETWORK=$(network 12)

# A fresh node: its head is genesis (mainnet genesis block 9820210, 2020-07-21)
GENESIS_AGE=$((NOW - 1595350551))
STUB_STATUS=$(status_result true 9820210 "$GENESIS_AGE")
GENESIS="\"height\":9820210,\"headTime\":1595350551"
STUB_METRICS=$(metrics 2 9820210)
expect "epoch sync" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Downloading epoch sync proof\",$GENESIS,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
STUB_METRICS=$(metrics 4 226800000)
expect "header sync" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Downloading block headers\",$GENESIS,\"position\":226800000,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
STUB_METRICS=$(metrics 5 226927000 1 0 5 1 1 1 1 1 5)
expect "state sync downloading parts" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Downloading state\",$GENESIS,\"peers\":12,\"details\":[$VERSION,{\"label\":\"Shards synced\",\"value\":\"2 of 9\"}]}" "$ALL"
STUB_METRICS=$(metrics 5 226927000 3 5 4 2 5 5 5 5 5)
expect "state sync applying" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Applying state\",$GENESIS,\"peers\":12,\"details\":[$VERSION,{\"label\":\"Shards synced\",\"value\":\"6 of 9\"}]}" "$ALL"
STUB_METRICS=$(metrics 5 226927000)
expect "state sync before any shard started" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Downloading state\",$GENESIS,\"peers\":12,\"details\":[$VERSION]}" "$ALL"

STUB_STATUS=$(status_result true 226700000 "$OLD")
STUB_METRICS=$(metrics 0 226927600)
expect "sync gauge not refreshed yet" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Catching up\",$OLD_HEAD,\"position\":226700000,\"target\":226927600,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
STUB_METRICS=$(metrics 9 226700000)
expect "unknown sync code" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Catching up\",$OLD_HEAD,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
STUB_METRICS='near_block_height_head 226700000'
expect "metrics without the sync gauges" \
    "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Catching up\",$OLD_HEAD,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
unset STUB_METRICS
expect "metrics failing" "{\"version\":1,\"state\":\"syncing\",$OLD_HEAD,\"peers\":12,\"details\":[$VERSION]}" "$ALL"
STUB_METRICS=$(metrics 7 226927600)
STUB_NETWORK=error
expect "stops after network_info fails" "{\"version\":1,\"state\":\"syncing\",$OLD_HEAD,\"details\":[$VERSION]}" "$RPC"
STUB_NETWORK=$(network 12)

echo "Run as a command"
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 7\n' >"$TMP/bin/curl"
chmod +x "$TMP/bin/curl"
OUT=$(PATH="$TMP/bin:$PATH" sh "$SCRIPT" 2>"$TMP/stderr")
RC=$?
check "command: report" '{"version":1,"state":"starting"}' "$OUT"
check "command: exit code" "0" "$RC"
check "command: nothing on stderr" "" "$(cat "$TMP/stderr")"
OUT=$(NODE_STATUS_TOOLS=/nonexistent sh "$SCRIPT" 2>/dev/null)
RC=$?
check "command: missing helpers print nothing" "" "$OUT"
check "command: missing helpers fail" "true" "$([ "$RC" -ne 0 ] && echo true)"

echo "start_near.sh pre-start marker"
# start_near.sh with its paths moved under $TMP and neard and curl stubbed: neard init, the
# snapshot download (the script curl fetches) and neard run each record the report of the
# healthcheck at that moment
mkdir -p "$TMP/near" "$TMP/reports"
sed -e "s|/tmp/node-status|$NODE_STATUS_DIR|g" -e "s|/srv/near|$TMP/near|g" "$ENTRYPOINT" >"$TMP/start_near.sh"
cat >"$TMP/bin/neard" <<EOF
#!/bin/sh
case " \$* " in
*" init "*) sh "$SCRIPT" >"$TMP/reports/init"; touch "$TMP/near/node_key.json" ;;
*" ping "*) ;;
*" run "*) sh "$SCRIPT" >"$TMP/reports/run"; ls "$NODE_STATUS_DIR" >"$TMP/reports/files_at_run" ;;
esac
EOF
cat >"$TMP/bin/curl" <<EOF
#!/bin/sh
case "\$*" in
*raw.githubusercontent.com*) printf 'sh "%s" >"%s"\nexit 1\n' "$SCRIPT" "$TMP/reports/snapshot" ;;
*) exit 7 ;;
esac
EOF
chmod +x "$TMP/bin/neard" "$TMP/bin/curl"

# run_entrypoint <DOWNLOAD_SNAPSHOT>: runs the copy of start_near.sh, sets RC
run_entrypoint() {
    rm -f "$TMP/reports/"*
    PATH="$TMP/bin:$PATH" CHAIN_ID=mainnet DOWNLOAD_SNAPSHOT=$1 bash "$TMP/start_near.sh" >"$TMP/entrypoint.log" 2>&1
    RC=$?
}

run_entrypoint true
check "first start: init reported" '{"version":1,"state":"starting","phase":"Initializing node"}' "$(cat "$TMP/reports/init")"
check "first start: snapshot download reported" '{"version":1,"state":"starting","phase":"Downloading snapshot"}' "$(cat "$TMP/reports/snapshot")"
check "first start: plain starting once neard runs" '{"version":1,"state":"starting"}' "$(cat "$TMP/reports/run")"
check "first start: no marker left when neard runs" "" "$(cat "$TMP/reports/files_at_run")"
check "first start: failed download still starts neard" "0" "$RC"

# A marker of a run that was stopped mid-download, naming a live start_near.sh process
start_fake_entrypoint
write_marker "$ENTRYPOINT_PID" "Downloading snapshot" ""
run_entrypoint false
check "restart: stale marker removed" "" "$(cat "$TMP/reports/files_at_run")"
check "restart: plain starting once neard runs" '{"version":1,"state":"starting"}' "$(cat "$TMP/reports/run")"
check "restart: no init or download" "false false" \
    "$([ -e "$TMP/reports/init" ] && echo true || echo false) $([ -e "$TMP/reports/snapshot" ] && echo true || echo false)"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
