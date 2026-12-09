#!/usr/bin/env bash
#
# xen-loadbal - threshold-based load balancer for XCP / XenServer hosts.
#
# For every running guest on this host it measures CPU utilisation (relative
# to the guest's credit-scheduler cap) and RAM utilisation (as reported by the
# guest agent). When a guest breaches a threshold the balancer first tries to
# scale the guest's resources in place; if that does not resolve the breach it
# live-migrates the guest to the next server up (overload) or down
# (consolidation of idle guests) in the pool.
#
# Run with --help for usage. Configuration is read from
# /etc/xen-loadbal/loadbal.conf (see etc/loadbal.conf.example).

set -Eeuo pipefail

readonly VERSION="1.0.0"
readonly PROG="${0##*/}"

# Exit codes
readonly EX_OK=0 EX_ERR=1 EX_USAGE=2

# Return code used internally when a guest has left this host.
readonly RC_MIGRATED=10

usage() {
    cat <<EOF
Usage: $PROG [options]

Balance CPU/RAM of running guests on this XCP/XenServer host by scaling
resources and live-migrating guests between servers.

Options:
  -s, --server N      Number of this server in the pool (host name-label is
                      HOST_PREFIX + N, e.g. server1). Overrides SERVER_ID.
  -c, --config FILE   Config file (default: /etc/xen-loadbal/loadbal.conf).
  -1, --once          Run a single balancing pass and exit.
  -i, --interval SEC  Seconds between passes in daemon mode (default: 30).
  -n, --dry-run       Log the actions that would be taken without making any
                      changes.
  -d, --debug         Verbose logging.
  -h, --help          Show this help and exit.
  -V, --version       Show version and exit.

Every config variable can also be set in the environment.
EOF
}

# --------------------------------------------------------------------------
# Logging
# --------------------------------------------------------------------------

declare -A LOG_LEVELS=([debug]=0 [info]=1 [warn]=2 [error]=3)

log() {
    local level=$1
    shift
    if (( LOG_LEVELS[$level] >= LOG_LEVELS[${LOG_LEVEL:-info}] )); then
        printf '%s %-5s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${level^^}" "$*" >&2
    fi
}

die() {
    log error "$*"
    exit "$EX_ERR"
}

usage_error() {
    printf '%s: %s\n' "$PROG" "$*" >&2
    printf "Try '%s --help' for more information.\n" "$PROG" >&2
    exit "$EX_USAGE"
}

# Run a command that changes state; in dry-run mode only log it.
run() {
    if [[ $DRY_RUN == 1 ]]; then
        log info "DRY-RUN: $*"
        return 0
    fi
    log debug "exec: $*"
    "$@"
}

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

parse_args() {
    CLI_SERVER="" CLI_INTERVAL="" CLI_ONCE="" CLI_DRY_RUN="" CLI_DEBUG=""
    CONFIG_FILE=${CONFIG_FILE:-/etc/xen-loadbal/loadbal.conf}
    CONFIG_EXPLICIT=0

    while (( $# )); do
        case $1 in
            -s|--server)   (( $# >= 2 )) || usage_error "$1 requires an argument"
                           CLI_SERVER=$2; shift ;;
            --server=*)    CLI_SERVER=${1#*=} ;;
            -c|--config)   (( $# >= 2 )) || usage_error "$1 requires an argument"
                           CONFIG_FILE=$2; CONFIG_EXPLICIT=1; shift ;;
            --config=*)    CONFIG_FILE=${1#*=}; CONFIG_EXPLICIT=1 ;;
            -i|--interval) (( $# >= 2 )) || usage_error "$1 requires an argument"
                           CLI_INTERVAL=$2; shift ;;
            --interval=*)  CLI_INTERVAL=${1#*=} ;;
            -1|--once)     CLI_ONCE=1 ;;
            -n|--dry-run)  CLI_DRY_RUN=1 ;;
            -d|--debug)    CLI_DEBUG=1 ;;
            -h|--help)     usage; exit "$EX_OK" ;;
            -V|--version)  echo "$PROG $VERSION"; exit "$EX_OK" ;;
            *)             usage_error "unknown argument: $1" ;;
        esac
        shift
    done
}

load_config() {
    if [[ -f $CONFIG_FILE ]]; then
        # The config is sourced as shell, so refuse files others can modify.
        if [[ -n $(find "$CONFIG_FILE" -maxdepth 0 -perm /022 2>/dev/null) ]]; then
            die "refusing to load group/world-writable config: $CONFIG_FILE"
        fi
        # shellcheck source=/dev/null
        source "$CONFIG_FILE"
    elif [[ $CONFIG_EXPLICIT == 1 ]]; then
        usage_error "config file not found: $CONFIG_FILE"
    fi

    # Defaults (environment and config file take precedence).
    : "${SERVER_ID:=}"
    : "${SERVER_COUNT:=2}"          # servers are numbered 1..SERVER_COUNT
    : "${HOST_PREFIX:=server}"      # host name-label = HOST_PREFIX + number
    : "${INTERVAL:=30}"             # seconds between passes
    : "${SAMPLE_SECONDS:=2}"        # CPU sampling window
    : "${SETTLE_SECONDS:=3}"        # wait after scaling before re-measuring
    : "${SCALE_ATTEMPTS:=2}"        # scale steps before migrating (high/low)
    : "${MIGRATION_ENABLED:=1}"

    : "${CPU_HIGH:=70}"             # % of cap
    : "${CPU_CRITICAL:=95}"
    : "${CPU_LOW:=10}"
    : "${CPU_STEP_HIGH:=10}"        # % to grow the cap by
    : "${CPU_STEP_CRITICAL:=20}"
    : "${CPU_STEP_LOW:=20}"         # % to shrink the cap by
    : "${CPU_CAP_MIN:=10}"          # xl cap units: 100 = one physical CPU
    : "${CPU_CAP_MAX:=100}"
    : "${CPU_CAP_INITIAL:=0}"       # cap applied to uncapped guests; 0 = leave them alone

    : "${RAM_HIGH:=70}"             # % of memory-actual used inside the guest
    : "${RAM_CRITICAL:=95}"
    : "${RAM_LOW:=10}"
    : "${RAM_STEP_HIGH:=20}"
    : "${RAM_STEP_CRITICAL:=40}"
    : "${RAM_STEP_LOW:=20}"

    : "${METRICS_FILE:=}"           # optional CSV of per-pass measurements
    : "${LOCK_FILE:=/run/xen-loadbal.lock}"
    : "${LOG_LEVEL:=info}"
    : "${DRY_RUN:=0}"
    : "${ONCE:=0}"
    : "${XE:=xe}"
    : "${XL:=xl}"

    [[ -n $CLI_SERVER ]]   && SERVER_ID=$CLI_SERVER
    [[ -n $CLI_INTERVAL ]] && INTERVAL=$CLI_INTERVAL
    [[ -n $CLI_ONCE ]]     && ONCE=1
    [[ -n $CLI_DRY_RUN ]]  && DRY_RUN=1
    [[ -n $CLI_DEBUG ]]    && LOG_LEVEL=debug

    validate_config
}

validate_config() {
    [[ -n $SERVER_ID ]] || usage_error "server number is required (--server N or SERVER_ID)"

    local var
    for var in SERVER_ID SERVER_COUNT INTERVAL SAMPLE_SECONDS SETTLE_SECONDS \
               SCALE_ATTEMPTS CPU_HIGH CPU_CRITICAL CPU_LOW CPU_STEP_HIGH \
               CPU_STEP_CRITICAL CPU_STEP_LOW CPU_CAP_MIN CPU_CAP_MAX \
               CPU_CAP_INITIAL RAM_HIGH RAM_CRITICAL RAM_LOW RAM_STEP_HIGH \
               RAM_STEP_CRITICAL RAM_STEP_LOW; do
        [[ ${!var} =~ ^[0-9]+$ ]] || usage_error "$var must be a non-negative integer (got '${!var}')"
    done

    (( SERVER_ID >= 1 && SERVER_ID <= SERVER_COUNT )) \
        || usage_error "SERVER_ID must be between 1 and SERVER_COUNT ($SERVER_COUNT)"
    (( SAMPLE_SECONDS >= 1 )) || usage_error "SAMPLE_SECONDS must be >= 1"
    (( INTERVAL >= 1 ))       || usage_error "INTERVAL must be >= 1"
    (( CPU_CAP_MIN >= 1 && CPU_CAP_MIN <= CPU_CAP_MAX )) \
        || usage_error "need 1 <= CPU_CAP_MIN <= CPU_CAP_MAX"
    (( CPU_LOW < CPU_HIGH && CPU_HIGH < CPU_CRITICAL )) \
        || usage_error "need CPU_LOW < CPU_HIGH < CPU_CRITICAL"
    (( RAM_LOW < RAM_HIGH && RAM_HIGH < RAM_CRITICAL )) \
        || usage_error "need RAM_LOW < RAM_HIGH < RAM_CRITICAL"
    [[ -n ${LOG_LEVELS[$LOG_LEVEL]+x} ]] || usage_error "LOG_LEVEL must be debug|info|warn|error"
    [[ $DRY_RUN == [01] && $ONCE == [01] && $MIGRATION_ENABLED == [01] ]] \
        || usage_error "DRY_RUN, ONCE and MIGRATION_ENABLED must be 0 or 1"
}

# --------------------------------------------------------------------------
# Xen helpers
# --------------------------------------------------------------------------

host_name()  { printf '%s%s' "$HOST_PREFIX" "$1"; }

host_uuid() {
    "$XE" host-list name-label="$1" --minimal
}

running_guests() {
    local list
    list=$("$XE" vm-list resident-on="$1" power-state=running \
                 is-control-domain=false --minimal) || return 1
    [[ -n $list ]] && tr ',' '\n' <<<"$list"
    return 0
}

vm_param() {
    "$XE" vm-param-get uuid="$1" param-name="$2"
}

# Current credit-scheduler cap of a domain (0 = uncapped).
cpu_cap() {
    "$XL" sched-credit -d "$1" | awk 'NR == 2 { print $NF }'
}

# Cumulative CPU seconds consumed by a domain.
cpu_time() {
    "$XL" list "$1" | awk 'NR == 2 { print $NF }'
}

# CPU usage of a domain as a percentage of its cap.
measure_cpu() {
    local domid=$1 cap t1 t2
    cap=$(cpu_cap "$domid") || return 1
    [[ $cap =~ ^[0-9]+$ ]] && (( cap > 0 )) || return 1
    t1=$(cpu_time "$domid") || return 1
    sleep "$SAMPLE_SECONDS"
    t2=$(cpu_time "$domid") || return 1
    awk -v a="$t1" -v b="$t2" -v s="$SAMPLE_SECONDS" -v cap="$cap" \
        'BEGIN { printf "%d\n", ((b - a) * 100 / s) * 100 / cap }'
}

# RAM usage inside the guest as a percentage of its current allocation.
# Requires the guest agent (PV tools); fails if the data is unavailable.
measure_ram() {
    local uuid=$1 free_kib actual
    free_kib=$("$XE" vm-data-source-query uuid="$uuid" \
                     data-source=memory_internal_free 2>/dev/null) || return 1
    actual=$(vm_param "$uuid" memory-actual) || return 1
    [[ $actual =~ ^[0-9]+$ ]] && (( actual > 0 )) || return 1
    awk -v f="$free_kib" -v a="$actual" \
        'BEGIN { u = 100 - (f * 1024 * 100 / a); if (u < 0) u = 0; printf "%d\n", u }'
}

measure() {   # resource uuid domid
    case $1 in
        cpu) measure_cpu "$3" ;;
        ram) measure_ram "$2" ;;
    esac
}

# scale_cpu domid name up|down pct  -> 0 if the cap changed
scale_cpu() {
    local domid=$1 name=$2 dir=$3 pct=$4 cap new
    cap=$(cpu_cap "$domid") || return 1
    if [[ $dir == up ]]; then
        if (( cap >= CPU_CAP_MAX )); then
            log info "$name: CPU cap already at maximum ($cap)"
            return 1
        fi
        new=$(( cap + cap * pct / 100 ))
        (( new > cap ))         || new=$(( cap + 1 ))
        (( new <= CPU_CAP_MAX )) || new=$CPU_CAP_MAX
    else
        if (( cap <= CPU_CAP_MIN )); then
            log debug "$name: CPU cap already at minimum ($cap)"
            return 1
        fi
        new=$(( cap - cap * pct / 100 ))
        (( new >= CPU_CAP_MIN )) || new=$CPU_CAP_MIN
    fi
    log info "$name: scaling CPU $dir by $pct%: cap $cap -> $new"
    run "$XL" sched-credit -d "$domid" -c "$new"
}

# scale_ram uuid name up|down pct  -> 0 if dynamic-max changed
scale_ram() {
    local uuid=$1 name=$2 dir=$3 pct=$4 smin smax dmin dmax new
    smin=$(vm_param "$uuid" memory-static-min)  || return 1
    smax=$(vm_param "$uuid" memory-static-max)  || return 1
    dmin=$(vm_param "$uuid" memory-dynamic-min) || return 1
    dmax=$(vm_param "$uuid" memory-dynamic-max) || return 1
    (( dmin >= smin )) || dmin=$smin

    if [[ $dir == up ]]; then
        if (( dmax >= smax )); then
            log info "$name: memory-dynamic-max already at memory-static-max ($smax)"
            return 1
        fi
        new=$(( dmax + dmax * pct / 100 ))
        (( new <= smax )) || new=$smax
    else
        if (( dmax <= dmin )); then
            log debug "$name: memory-dynamic-max already at memory-dynamic-min ($dmin)"
            return 1
        fi
        new=$(( dmax - dmax * pct / 100 ))
        (( new >= dmin )) || new=$dmin
    fi
    log info "$name: scaling RAM $dir by $pct%: dynamic-max $dmax -> $new bytes"
    run "$XE" vm-memory-dynamic-range-set uuid="$uuid" min="$dmin" max="$new"
}

# migrate uuid name up|down  -> 0 if the guest was migrated
migrate() {
    local uuid=$1 name=$2 dir=$3 target target_name target_uuid
    if [[ $MIGRATION_ENABLED != 1 ]]; then
        log info "$name: migration disabled, leaving on $(host_name "$SERVER_ID")"
        return 1
    fi
    if [[ $dir == up ]]; then
        target=$(( SERVER_ID + 1 ))
    else
        target=$(( SERVER_ID - 1 ))
    fi
    if (( target < 1 || target > SERVER_COUNT )); then
        log warn "$name: needs migration $dir but no server exists beyond $(host_name "$SERVER_ID")"
        return 1
    fi
    target_name=$(host_name "$target")
    target_uuid=$(host_uuid "$target_name") || return 1
    if [[ -z $target_uuid ]]; then
        log error "$name: target host $target_name not found in pool"
        return 1
    fi
    log info "$name: live-migrating $dir to $target_name"
    if ! run "$XE" vm-migrate uuid="$uuid" host-uuid="$target_uuid" live=true; then
        log error "$name: migration to $target_name failed"
        return 1
    fi
    return 0
}

# --------------------------------------------------------------------------
# Balancing policy
# --------------------------------------------------------------------------

# balance_resource cpu|ram uuid domid name
# Returns RC_MIGRATED if the guest left this host.
balance_resource() {
    local res=$1 uuid=$2 domid=$3 name=$4 util high crit low dir pct attempts i
    local RES=${res^^}
    high=${RES}_HIGH crit=${RES}_CRITICAL low=${RES}_LOW
    high=${!high} crit=${!crit} low=${!low}

    if ! util=$(measure "$res" "$uuid" "$domid"); then
        log debug "$name: $res utilisation unavailable, skipping"
        return 0
    fi
    log debug "$name: $res utilisation $util%"
    record_metric "$name" "$res" "$util"

    if (( util >= crit )); then
        dir=up attempts=1 pct=${RES}_STEP_CRITICAL
    elif (( util > high )); then
        dir=up attempts=$SCALE_ATTEMPTS pct=${RES}_STEP_HIGH
    elif (( util <= low )); then
        dir=down attempts=$SCALE_ATTEMPTS pct=${RES}_STEP_LOW
    else
        return 0
    fi
    pct=${!pct}
    log info "$name: $res utilisation $util% outside [$low%, $high%]"

    for (( i = 0; i < attempts; i++ )); do
        "scale_$res" "$( [[ $res == cpu ]] && echo "$domid" || echo "$uuid" )" \
            "$name" "$dir" "$pct" || break
        sleep "$SETTLE_SECONDS"
        util=$(measure "$res" "$uuid" "$domid") || return 0
        log info "$name: $res utilisation now $util%"
        if [[ $dir == up ]]; then
            (( util > high )) || return 0
        else
            (( util <= low )) || return 0
        fi
    done

    if migrate "$uuid" "$name" "$dir"; then
        return "$RC_MIGRATED"
    fi
    return 0
}

balance_guest() {
    local uuid=$1 name domid cap rc
    name=$(vm_param "$uuid" name-label) || return 1
    domid=$(vm_param "$uuid" dom-id)    || return 1
    log debug "checking $name (uuid=$uuid domid=$domid)"

    cap=$(cpu_cap "$domid") || return 1
    if [[ $cap == 0 ]]; then
        if (( CPU_CAP_INITIAL > 0 )); then
            log info "$name: uncapped, applying initial CPU cap $CPU_CAP_INITIAL"
            run "$XL" sched-credit -d "$domid" -c "$CPU_CAP_INITIAL" || return 1
        else
            log debug "$name: uncapped, CPU balancing skipped"
        fi
    fi

    local res
    for res in cpu ram; do
        rc=0
        balance_resource "$res" "$uuid" "$domid" "$name" || rc=$?
        (( rc == RC_MIGRATED )) && return 0
        (( rc == 0 )) || return "$rc"
    done
}

record_metric() {
    [[ -n $METRICS_FILE ]] || return 0
    printf '%s,%s,%s,%s,%s\n' "$(date +%s)" "$(host_name "$SERVER_ID")" "$1" "$2" "$3" \
        >>"$METRICS_FILE" || log warn "cannot write metrics to $METRICS_FILE"
}

balance_pass() {
    local guests uuid count=0
    if ! guests=$(running_guests "$SELF_UUID"); then
        log error "failed to list guests on $SELF_NAME"
        return 1
    fi
    while IFS= read -r uuid; do
        [[ -n $uuid ]] || continue
        count=$(( count + 1 ))
        balance_guest "$uuid" || log error "error while balancing guest $uuid"
    done <<<"$guests"
    if (( count == 0 )); then
        log info "no guests running on $SELF_NAME (standby)"
    else
        log debug "pass complete: $count guest(s) checked"
    fi
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

STOP=0
on_signal() {
    log info "received signal, shutting down"
    STOP=1
    [[ -n ${SLEEP_PID:-} ]] && kill "$SLEEP_PID" 2>/dev/null
    return 0
}

acquire_lock() {
    if ! command -v flock >/dev/null; then
        log warn "flock not found; running without single-instance lock"
        return 0
    fi
    exec 9>"$LOCK_FILE" || die "cannot open lock file $LOCK_FILE"
    flock -n 9 || die "another instance is already running (lock: $LOCK_FILE)"
}

main() {
    parse_args "$@"
    load_config

    local cmd
    for cmd in "$XE" "$XL" awk; do
        command -v "$cmd" >/dev/null || die "required command not found: $cmd"
    done

    trap on_signal TERM INT HUP
    acquire_lock

    SELF_NAME=$(host_name "$SERVER_ID")
    SELF_UUID=$(host_uuid "$SELF_NAME") || die "failed to query host $SELF_NAME"
    [[ -n $SELF_UUID ]] || die "host $SELF_NAME not found in pool"

    log info "$PROG $VERSION starting on $SELF_NAME ($SELF_UUID)" \
             "$( [[ $DRY_RUN == 1 ]] && echo '[dry-run]')"

    while (( STOP == 0 )); do
        balance_pass || true
        (( ONCE == 0 && STOP == 0 )) || break
        sleep "$INTERVAL" &
        SLEEP_PID=$!
        wait "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=
        (( STOP == 0 )) || break
    done
    log info "stopped"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
