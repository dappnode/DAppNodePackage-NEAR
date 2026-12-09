#!/bin/sh

# Node status report of the NEAR package, run as the Docker healthcheck of the near service.
# Prints one JSON line (see node_status_tools.sh in dappnode/staker-package-scripts): whether
# neard is synced, how far its sync has come and what it is doing, from its JSON-RPC and
# Prometheus metrics on port 3030 and from the marker start_near.sh leaves while it initializes
# the node or downloads a snapshot. The state is the verdict: synced only when neard says it is
# not syncing AND its latest block is recent.
#
# Environment:
#   NODE_STATUS_TOOLS: Helper library to source (default /etc/profile.d/node_status_tools.sh)
#   NODE_STATUS_DIR: Directory of the pre-start marker (default /tmp/node-status)

# Every call gets 2 s, so even a node that stops answering midway stays well inside the 10 s timeout
NS_TIMEOUT=${NS_TIMEOUT:-2}
# shellcheck disable=SC2034 # read by ns_rpc in the helper library
NS_RPC_PORT=3030

# shellcheck source=/dev/null
. "${NODE_STATUS_TOOLS:-/etc/profile.d/node_status_tools.sh}" || exit 1

PRE_START_MARKER="${NODE_STATUS_DIR:-/tmp/node-status}/pre-start"
METRICS_URL=http://127.0.0.1:3030/metrics

# Oldest latest block a synced node may have, in seconds. Same value as maxHeadAgeSeconds in
# dappnode_package.json. NEAR makes a block about every 0.6 s; neard's own /health fails after
# 20 s without one (10 x max_block_production_delay).
MAX_HEAD_AGE_SECONDS=120

# The JSON-RPC does not answer: neard is opening its database, or start_near.sh is still
# initializing the node or downloading a snapshot. The marker counts only while the
# start_near.sh process it names runs (it becomes neard when it execs it), so a marker left by a
# stopped container never makes a starting node look busy.
report_starting() {
    pid=""
    phase=""
    progress=""
    if [ -f "$PRE_START_MARKER" ]; then
        while IFS='=' read -r key value; do
            case $key in
            pid) pid=$value ;;
            phase) phase=$value ;;
            progress) progress=$value ;;
            esac
        done <"$PRE_START_MARKER"
        case $pid in
        '' | *[!0-9]*) phase="" ;;
        *) grep -qa start_near "/proc/$pid/cmdline" 2>/dev/null || phase="" ;;
        esac
    fi
    if [ -n "$phase" ]; then
        ns_emit starting phase="$phase" progress="$progress"
    else
        ns_emit starting
    fi
}

# Reads the status result on stdin and prints key=value lines: syncing, height, headTime (unix
# seconds of latest_block_time, RFC 3339 with nanoseconds), fresh (latest block at most
# MAX_HEAD_AGE_SECONDS old), account (validator account, when a validator key is loaded) and
# version.
read_status() {
    jq -r --argjson max "$MAX_HEAD_AGE_SECONDS" '
        def line: tostring | gsub("[\r\n]"; " ");
        (.sync_info // {}) as $sync
        | ($sync.latest_block_time
            | if type == "string" then (sub("[.][0-9]+"; "") | try fromdateiso8601 catch null) else null end
            | if type == "number" then floor else null end) as $time
        | "syncing=\($sync.syncing | line)",
          "height=\($sync.latest_block_height // "" | line)",
          "headTime=\($time // "")",
          "fresh=\($time != null and now - $time <= $max)",
          "account=\(.validator_account_id // "" | line)",
          "version=\(.version.version // "" | line)"
    ' 2>/dev/null
}

# Reads Prometheus text on stdin and prints the state sync stage of the shards as
# "<phase>:<shards done>:<shards>". near_state_sync_stage is ShardSyncStatus::repr() per shard:
# 0 header, 1 parts, 2 apply scheduling, 3 apply in progress, 4 apply finalizing, 5 done.
state_sync_stages() {
    jq -nRr '
        [inputs | capture("^near_state_sync_stage[{][^}]*[}][ \t]+(?<v>[0-9]+)") | .v | tonumber] as $stages
        | (if any($stages[]; . < 2) or $stages == [] then "Downloading state" else "Applying state" end)
            + ":\([$stages[] | select(. == 5)] | length):\($stages | length)"
    ' 2>/dev/null
}

if ! status=$(ns_rpc status); then
    report_starting
    exit $?
fi

syncing=""
height=""
headTime=""
fresh=false
account=""
version=""
while IFS='=' read -r key value; do
    case $key in
    syncing) syncing=$value ;;
    height) height=$value ;;
    headTime) headTime=$value ;;
    fresh) fresh=$value ;;
    account) account=$value ;;
    version) version=$value ;;
    esac
done <<EOF
$(printf '%s\n' "$status" | read_status)
EOF

set -- height="$height" headTime="$headTime"
[ -n "$account" ] && set -- "$@" detail="Validator account:$account"
[ -n "$version" ] && set -- "$@" detail="Version:$version"

# Stop at the first call that fails: each one can take the full timeout
peers=""
rpc_ok=false
if network=$(ns_rpc network_info); then
    peers=$(ns_json_get "$network" .num_active_peers) && rpc_ok=true
fi

if [ "$syncing" = false ]; then
    if [ "$fresh" = true ]; then
        ns_emit synced peers="$peers" "$@"
        exit $?
    fi
    # neard follows the head by its own account, but its latest block is old: the node lost its
    # peers or the network stalls, and it has to catch up
    ns_emit syncing phase="Catching up" peers="$peers" "$@"
    exit $?
fi

metrics=""
[ "$rpc_ok" = true ] && metrics=$(ns_http_get "$METRICS_URL")
if [ -z "$metrics" ]; then
    ns_emit syncing peers="$peers" "$@"
    exit $?
fi

# near_sync_status is SyncStatus::repr() of the pinned nearcore (chain/client-primitives/src/types.rs),
# refreshed with every status log line (10 s): 0 no sync, 1 awaiting peers, 2 epoch sync,
# 4 header sync, 5 state sync, 7 block sync. Header sync keeps running during block sync, so the
# header head is the block that block sync heads for.
code=$(printf '%s\n' "$metrics" | ns_metric near_sync_status)
header_head=$(printf '%s\n' "$metrics" | ns_metric near_header_head_height)
target=""
case $height in
'' | *[!0-9]*) ;;
*) [ -n "$header_head" ] && [ "$header_head" -gt "$height" ] 2>/dev/null && target=$header_head ;;
esac

case $code in
1)
    set -- phase="Waiting for peers" "$@"
    ;;
2)
    set -- phase="Downloading epoch sync proof" "$@"
    ;;
4)
    set -- phase="Downloading block headers" position="$header_head" "$@"
    ;;
5)
    stages=$(printf '%s\n' "$metrics" | state_sync_stages)
    set -- phase="${stages%%:*}" "$@"
    shards=${stages#*:}
    case $shards in
    *:0 | '') ;;
    *) set -- "$@" detail="Shards synced:${shards%%:*} of ${shards#*:}" ;;
    esac
    ;;
7)
    set -- phase="Downloading blocks" position="$height" target="$target" "$@"
    ;;
*)
    # Not reported yet (the gauge is refreshed every 10 s) or a code this script does not know
    set -- phase="Catching up" "$@"
    [ -n "$target" ] && set -- "$@" position="$height" target="$target"
    ;;
esac

ns_emit syncing peers="$peers" "$@"
exit $?
