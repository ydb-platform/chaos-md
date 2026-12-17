#!/usr/bin/env bash
set -euo pipefail
TEST_NAME=storage-rolling-restart
TEST_SCOPE=single
TEST_DESC='Перезапуск только службы хранения по одному узлу из CHAOS_STORAGE_ROLLING_HOSTS. -t задаёт наблюдение после каждого восстановления.'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/lib/init.sh"
source "$SCRIPT_DIR/nemesis/guarded.sh"

guard_parse single "$@"
SCOPE_LABEL=rolling
if [[ "$CHAOS_DRY_RUN" == true ]]; then
    log "По одному узлу: ${CHAOS_STORAGE_ROLLING_HOSTS[*]:-не заданы}, служба ${YDBD_STORAGE_SERVICE:-?}, наблюдение ${TIMEOUT} с на узел"
    exit 0
fi
HOOK="${CHAOS_STORAGE_HEALTH_HOOK:-}"
[[ "$HOOK" == builtin ]] || guard_hook "$HOOK" CHAOS_STORAGE_HEALTH_HOOK
[[ -n "${CHAOS_STORAGE_ROLLING_HOSTS[*]:-}" && ${#CHAOS_STORAGE_ROLLING_HOSTS[@]} -ge 2 ]] ||
    guard_error 'Нужно минимум два узла в CHAOS_STORAGE_ROLLING_HOSTS'
TARGET_HOSTS=("${CHAOS_STORAGE_ROLLING_HOSTS[@]}")
guard_hosts "${TARGET_HOSTS[@]}"
[[ "${YDBD_STORAGE_SERVICE:-}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9@_.-]*$ ]] || guard_error 'Не задана служба хранения'

if [[ $HOOK == builtin ]]; then
    source "$SCRIPT_DIR/nemesis/storage-monitor.sh"
    storage_config
    first=${TARGET_HOSTS[0]} second=${TARGET_HOSTS[1]}
    guard_hosts "${DC_HOSTS[@]}" "${DC_ALT_HOSTS[@]}"
    in_group() { [[ " $1 " == *" $2 "* ]]; }
    if ! { in_group "${DC_HOSTS[*]}" "$first" && in_group "${DC_ALT_HOSTS[*]}" "$second"; } &&
       ! { in_group "${DC_HOSTS[*]}" "$second" && in_group "${DC_ALT_HOSTS[*]}" "$first"; }; then
        guard_error 'Первые два узла должны относиться к разным группам DC_HOSTS и DC_ALT_HOSTS'
    fi
    baseline=()
    seen_nodes=" "
    for host in "${TARGET_HOSTS[@]}"; do
        ids=$(storage_remote "$host" health-check "$YDBD_STORAGE_SERVICE" "")
        [[ $ids =~ ^[1-9][0-9]*:\[[0-9]+(,[0-9]+)*\]$ ]] || guard_error "Нет списка групп на $host"
        node=${ids%%:*}
        [[ $seen_nodes != *" $node "* ]] || guard_error "Повтор узла YDB $node"
        seen_nodes+="$node "
        baseline+=("$ids")
        log "$host: узел $node, группы ${ids#*:} полностью реплицированы"
    done
    shared=""
    a=${baseline[0]#*:}
    b=${baseline[1]#*:}
    IFS=, read -r -a candidates <<< "${a:1:${#a}-2}"
    for group in "${candidates[@]}"; do
        if [[ ",${b:1:${#b}-2}," == *",$group,"* ]]; then shared=$group; break; fi
    done
    [[ -n $shared ]] || guard_error 'У первых двух узлов нет общей группы хранения'
    log "Общая группа хранения: $shared"
else
    external_check() {
        ssh_run "$1" "systemctl is-active --quiet '$YDBD_STORAGE_SERVICE' && '$HOOK' $2 $CHAOS_OPERATION_ID"
    }
    parallel_for_hosts external_check "${TARGET_HOSTS[@]}" -- check
fi

check_health() {
    if [[ $HOOK == builtin ]]; then
        storage_remote "$1" "health-$2" "$YDBD_STORAGE_SERVICE" "${baseline[index]}"
    else
        external_check "$@"
    fi
}
if [[ "$MODE_CHECK" == true || "$MODE_TEARDOWN" == true ]]; then
    # Уже выполненный restart необратим. При остановке не инициируем новый.
    chaos_json_emit "$CHAOS_JSON_ACTION" command_succeeded null
    exit 0
fi
chaos_announce "service=$YDBD_STORAGE_SERVICE observation=${TIMEOUT}s"
for index in "${!TARGET_HOSTS[@]}"; do
    host=${TARGET_HOSTS[index]}
    check_health "$host" check
    log_tl CHAOS_START "$TEST_NAME host=$host timeout=${TIMEOUT}s"
    ssh_run "$host" "sudo -n systemctl restart '$YDBD_STORAGE_SERVICE'"
    check_health "$host" wait
    chaos_wait_with_timer "$TIMEOUT" "$TEST_NAME $host"
    check_health "$host" check
    log_tl CHAOS_END "$TEST_NAME host=$host"
done
