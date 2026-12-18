#!/usr/bin/env bash
set -euo pipefail
TEST_NAME=dc-partition
TEST_SCOPE=dc
TEST_DESC='Разрыв связи между DC_HOSTS и DC_ALT_HOSTS. Требуется CHAOS_DC_PARTITION_HOOK.'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/lib/init.sh"
source "$SCRIPT_DIR/nemesis/guarded.sh"

guard_parse dc "$@"
SCOPE_LABEL=dc
HOOK="${CHAOS_DC_PARTITION_HOOK:-}"
if [[ "$CHAOS_DRY_RUN" == true ]]; then
    log "Разрыв связи: ${DC_HOSTS[*]:-?} / ${DC_ALT_HOSTS[*]:-?}, порты ${YDB_PORTS:-?}, ${TIMEOUT} с"
    exit 0
fi
[[ "$HOOK" == builtin ]] || guard_hook "$HOOK" CHAOS_DC_PARTITION_HOOK
[[ -n "${DC_HOSTS[*]:-}" && -n "${DC_ALT_HOSTS[*]:-}" ]] || guard_error 'Нужны два непустых списка ЦОД'
guard_hosts "${DC_HOSTS[@]}" "${DC_ALT_HOSTS[@]}"
TARGET_HOSTS=("${DC_HOSTS[@]}")
chaos_net_require_any_stack
[[ "${YDB_PORTS:-}" =~ ^[0-9]+([:-][0-9]+)?(,[0-9]+([:-][0-9]+)?)*$ ]] || guard_error 'Проверьте YDB_PORTS'
chaos_ydb_ports_to_array
for port in "${CHAOS_YDB_PORTS_ARR[@]}"; do
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 && port != 22 )) || guard_error "Недопустимый порт: $port"
done
v4=false v6=false
chaos_net_ipv4_enabled && v4=true
chaos_net_ipv6_enabled && v6=true
GUARD_ARGS=("$YDB_PORTS" "$v4" "$v6" "${DC_ALT_HOSTS[@]}")
if [[ $HOOK == builtin && ( $MODE_TEARDOWN != true || -n ${CHAOS_DC_THIRD_HOST:-} ) ]]; then
    guard_hosts "${DC_HOSTS[@]}" "${DC_ALT_HOSTS[@]}" "${CHAOS_DC_THIRD_HOST:-}"
    probe_port=${CHAOS_DC_PROBE_PORT:-19001}
    [[ $probe_port =~ ^[1-9][0-9]{0,4}$ && " ${CHAOS_YDB_PORTS_ARR[*]} " == *" $probe_port "* ]] ||
        guard_error 'CHAOS_DC_PROBE_PORT должен входить в YDB_PORTS'
    workload=${CHAOS_DC_WORKLOAD_HOOK:-}
    [[ -z $workload ]] || guard_hook "$workload" CHAOS_DC_WORKLOAD_HOOK
    if [[ $MODE_CHECK == true || $MODE_TEARDOWN == true ]]; then workload=""; fi
    probe_hosts=("${DC_HOSTS[0]}" "${DC_ALT_HOSTS[0]}" "$CHAOS_DC_THIRD_HOST")
    probe_from() {
        local host=$1 stage=$2 args
        printf -v args ' %q' "$stage" "$probe_port" "$host" "$workload" "${probe_hosts[@]}"
        ssh "${SSH_OPTS[@]}" "$host" "bash -s --$args" < "$SCRIPT_DIR/nemesis/dc-probe.sh"
    }
    guard_probe() {
        parallel_for_hosts probe_from "${probe_hosts[@]}" -- "$1"
    }
fi
guard_window
