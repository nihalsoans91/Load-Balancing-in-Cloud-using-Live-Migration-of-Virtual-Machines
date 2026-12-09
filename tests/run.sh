#!/usr/bin/env bash
# Test suite for src/loadbal.sh. Runs against mock `xe`/`xl` binaries, so it
# needs no Xen host. Usage: tests/run.sh
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/src/loadbal.sh"
MOCKS="$ROOT/tests/mocks"

PASS=0 FAIL=0 CURRENT=""
OUT="" RC=0

# ---- fixtures ------------------------------------------------------------

setup() {
    MOCK_STATE=$(mktemp -d)
    export MOCK_STATE
    mkdir -p "$MOCK_STATE/hosts" "$MOCK_STATE/vms"
    : >"$MOCK_STATE/calls.log"
    echo "host-uuid-1" >"$MOCK_STATE/hosts/server1"
    echo "host-uuid-2" >"$MOCK_STATE/hosts/server2"
    echo "host-uuid-3" >"$MOCK_STATE/hosts/server3"
}

teardown() { rm -rf "$MOCK_STATE"; }

MiB=$(( 1024 * 1024 ))

# add_vm uuid name domid host-uuid cap cpu-pct [mem-used-MiB dyn-max-MiB static-max-MiB]
add_vm() {
    local d="$MOCK_STATE/vms/$1"
    mkdir -p "$d"
    echo "$2" >"$d/name-label"
    echo "$3" >"$d/dom-id"
    echo "$4" >"$d/resident-on"
    echo "$5" >"$d/cap"
    echo "$6" >"$d/cpu-pct"
    local used=${7:-512} dmax=${8:-1024} smax=${9:-4096}
    echo $(( 256 * MiB ))  >"$d/memory-static-min"
    echo $(( smax * MiB )) >"$d/memory-static-max"
    echo $(( 256 * MiB ))  >"$d/memory-dynamic-min"
    echo $(( dmax * MiB )) >"$d/memory-dynamic-max"
    echo $(( dmax * MiB )) >"$d/memory-actual"
    echo $(( used * 1024 )) >"$d/mem-used-kib"
}

run_lb() {
    OUT=$(PATH="$MOCKS:$PATH" CONFIG_FILE=/nonexistent LOCK_FILE="$MOCK_STATE/lock" \
          SAMPLE_SECONDS=1 SETTLE_SECONDS=0 "$SCRIPT" "$@" 2>&1)
    RC=$?
}

vm_file() { cat "$MOCK_STATE/vms/$1/$2"; }

# ---- assertions ----------------------------------------------------------

fail() {
    echo "  FAIL [$CURRENT]: $*"
    echo "  --- output ---"; while IFS= read -r l; do echo "  | $l"; done <<<"$OUT"
    echo "  --- calls ---";  sed 's/^/  | /' "$MOCK_STATE/calls.log"
    FAIL=$(( FAIL + 1 ))
    return 1
}

assert_eq()       { [[ $1 == "$2" ]] || fail "expected '$2', got '$1' ${3:-}"; }
assert_rc()       { assert_eq "$RC" "$1" "(exit code)"; }
assert_called()   { grep -qF -- "$1" "$MOCK_STATE/calls.log" || fail "expected call: $1"; }
assert_not_called() { ! grep -qF -- "$1" "$MOCK_STATE/calls.log" || fail "unexpected call: $1"; }
assert_output()   { grep -qF -- "$1" <<<"$OUT" || fail "expected output containing: $1"; }

run_test() {
    CURRENT=$1
    setup
    local before=$FAIL
    "$1"
    (( FAIL == before )) && { PASS=$(( PASS + 1 )); echo "  ok   $1"; }
    teardown
}

# ---- tests ---------------------------------------------------------------

test_help_exits_zero() {
    run_lb --help
    assert_rc 0
    assert_output "Usage:"
}

test_version() {
    run_lb --version
    assert_rc 0
    assert_output "1.0.0"
}

test_missing_server_is_usage_error() {
    run_lb --once
    assert_rc 2
    assert_output "server number is required"
}

test_invalid_number_is_usage_error() {
    run_lb --once --server abc
    assert_rc 2
}

test_server_out_of_range() {
    SERVER_COUNT=2 run_lb --once --server 3
    assert_rc 2
}

test_unknown_flag() {
    run_lb --bogus
    assert_rc 2
}

test_unknown_host_fails() {
    rm "$MOCK_STATE/hosts/server1"
    run_lb --once --server 1
    assert_rc 1
    assert_output "not found in pool"
}

test_no_guests_standby() {
    run_lb --once --server 1
    assert_rc 0
    assert_output "standby"
}

test_normal_load_no_changes() {
    add_vm vm-a web 1 host-uuid-1 50 20 512 1024   # cpu 40% of cap, ram 50%
    run_lb --once --server 1
    assert_rc 0
    assert_not_called "-c "
    assert_not_called "vm-migrate"
    assert_not_called "vm-memory-dynamic-range-set"
}

test_high_cpu_scales_then_migrates_up() {
    add_vm vm-a web 1 host-uuid-1 50 45    # 90% of cap
    run_lb --once --server 1
    assert_rc 0
    assert_called "xl sched-credit -d 1 -c 55"
    assert_called "xl sched-credit -d 1 -c 60"
    assert_called "xe vm-migrate uuid=vm-a host-uuid=host-uuid-2 live=true"
    assert_eq "$(vm_file vm-a resident-on)" host-uuid-2
}

test_high_cpu_resolved_by_scaling() {
    add_vm vm-a web 1 host-uuid-1 50 38    # 76% -> 69% after one step
    run_lb --once --server 1
    assert_called "xl sched-credit -d 1 -c 55"
    assert_not_called "-c 60"
    assert_not_called "vm-migrate"
}

test_critical_cpu_single_step_then_migrate() {
    add_vm vm-a web 1 host-uuid-2 50 60    # 120% of cap (bursting)
    SERVER_COUNT=3 run_lb --once --server 2
    assert_called "xl sched-credit -d 1 -c 60"
    assert_called "host-uuid=host-uuid-3"
}

test_cpu_at_max_cap_migrates_immediately() {
    add_vm vm-a web 1 host-uuid-1 100 90
    run_lb --once --server 1
    assert_not_called "-c "
    assert_output "already at maximum"
    assert_called "host-uuid=host-uuid-2"
}

test_top_server_cannot_migrate_up() {
    add_vm vm-a web 1 host-uuid-2 50 45
    run_lb --once --server 2
    assert_rc 0
    assert_not_called "vm-migrate"
    assert_output "no server exists beyond server2"
}

test_low_cpu_scales_down_then_migrates_down() {
    add_vm vm-a idle 4 host-uuid-2 50 2    # 4% of cap
    run_lb --once --server 2
    assert_called "xl sched-credit -d 4 -c 40"
    assert_called "xl sched-credit -d 4 -c 32"
    assert_called "xe vm-migrate uuid=vm-a host-uuid=host-uuid-1 live=true"
    # RAM is not touched once the guest has left the host.
    assert_not_called "vm-memory-dynamic-range-set"
}

test_bottom_server_cannot_migrate_down() {
    add_vm vm-a idle 4 host-uuid-1 50 2
    run_lb --once --server 1
    assert_not_called "vm-migrate"
}

test_migration_disabled() {
    add_vm vm-a web 1 host-uuid-1 50 45
    MIGRATION_ENABLED=0 run_lb --once --server 1
    assert_rc 0
    assert_not_called "vm-migrate"
    assert_output "migration disabled"
}

test_dry_run_makes_no_changes() {
    add_vm vm-a web 1 host-uuid-1 50 45 900 1024
    run_lb --once --server 1 --dry-run
    assert_rc 0
    assert_not_called "-c "
    assert_not_called "vm-migrate"
    assert_not_called "vm-memory-dynamic-range-set"
    assert_output "DRY-RUN: xe vm-migrate uuid=vm-a"
    assert_eq "$(vm_file vm-a resident-on)" host-uuid-1
}

test_high_ram_scales_dynamic_max() {
    add_vm vm-a db 1 host-uuid-1 50 20 900 1024 4096   # ~88% used
    run_lb --once --server 1
    # 88% -> +20% -> 73% (still high) -> +20% -> 61% (resolved)
    local step1=$(( 1024 * MiB + 1024 * MiB * 20 / 100 ))
    local step2=$(( step1 + step1 * 20 / 100 ))
    assert_called "max=$step1"
    assert_called "max=$step2"
    assert_not_called "vm-migrate"
    assert_eq "$(vm_file vm-a memory-dynamic-max)" "$step2"
}

test_ram_capped_at_static_max() {
    add_vm vm-a db 1 host-uuid-1 50 20 1000 1024 1100
    run_lb --once --server 1
    assert_called "max=$(( 1100 * MiB ))"
    assert_called "vm-migrate uuid=vm-a host-uuid=host-uuid-2"
}

test_low_ram_scales_down_not_below_dynamic_min() {
    add_vm vm-a db 1 host-uuid-1 50 20 20 300 4096      # ~7% used
    run_lb --once --server 1
    assert_called "max=$(( 256 * MiB ))"   # clamped to dynamic-min
}

test_ram_without_guest_agent_is_skipped() {
    add_vm vm-a db 1 host-uuid-1 50 20
    rm "$MOCK_STATE/vms/vm-a/mem-used-kib"
    run_lb --once --server 1 --debug
    assert_rc 0
    assert_output "ram utilisation unavailable"
}

test_uncapped_vm_left_alone_by_default() {
    add_vm vm-a web 1 host-uuid-1 0 90
    run_lb --once --server 1
    assert_rc 0
    assert_not_called "-c "
    assert_not_called "vm-migrate"
}

test_uncapped_vm_gets_initial_cap_when_configured() {
    add_vm vm-a web 1 host-uuid-1 0 5
    CPU_CAP_INITIAL=25 run_lb --once --server 1
    assert_called "xl sched-credit -d 1 -c 25"
}

test_multiple_guests_processed_independently() {
    add_vm vm-a web  1 host-uuid-1 50 45
    add_vm vm-b calm 2 host-uuid-1 50 20
    run_lb --once --server 1
    assert_called "vm-migrate uuid=vm-a"
    assert_not_called "vm-migrate uuid=vm-b"
}

test_error_in_one_guest_does_not_stop_pass() {
    add_vm vm-a broken 1 host-uuid-1 50 20
    add_vm vm-b web    2 host-uuid-1 50 45
    rm "$MOCK_STATE/vms/vm-a/dom-id"
    run_lb --once --server 1
    assert_rc 0
    assert_output "error while balancing guest vm-a"
    assert_called "vm-migrate uuid=vm-b"
}

test_metrics_file_written() {
    add_vm vm-a web 1 host-uuid-1 50 20 512 1024
    METRICS_FILE="$MOCK_STATE/metrics.csv" run_lb --once --server 1
    grep -q ",server1,web,cpu,40$" "$MOCK_STATE/metrics.csv" || fail "cpu metric missing"
    grep -q ",server1,web,ram,50$" "$MOCK_STATE/metrics.csv" || fail "ram metric missing"
}

test_config_file_loaded() {
    add_vm vm-a web 1 host-uuid-1 50 45
    local conf="$MOCK_STATE/test.conf"
    printf 'SERVER_ID=1\nMIGRATION_ENABLED=0\n' >"$conf"
    chmod 600 "$conf"
    run_lb --once --config "$conf"
    assert_rc 0
    assert_not_called "vm-migrate"
}

test_world_writable_config_rejected() {
    local conf="$MOCK_STATE/test.conf"
    echo 'SERVER_ID=1' >"$conf"
    chmod 666 "$conf"
    run_lb --once --config "$conf"
    assert_rc 1
    assert_output "refusing to load"
}

test_second_instance_refused() {
    command -v flock >/dev/null || return 0
    exec 8>"$MOCK_STATE/lock"
    flock -n 8
    run_lb --once --server 1
    exec 8>&-
    assert_rc 1
    assert_output "already running"
}

test_daemon_stops_on_sigterm() {
    local pid
    PATH="$MOCKS:$PATH" CONFIG_FILE=/nonexistent LOCK_FILE="$MOCK_STATE/lock" \
        SAMPLE_SECONDS=1 "$SCRIPT" --server 1 --interval 1 >"$MOCK_STATE/out" 2>&1 &
    pid=$!
    local i
    for (( i = 0; i < 50; i++ )); do
        grep -q starting "$MOCK_STATE/out" && break
        /bin/sleep 0.1
    done
    kill -TERM "$pid"
    wait "$pid"
    RC=$?
    OUT=$(cat "$MOCK_STATE/out")
    assert_rc 0
    assert_output "stopped"
}

# ---- runner --------------------------------------------------------------

echo "Running tests for $SCRIPT"
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
    run_test "$t"
done
echo
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
