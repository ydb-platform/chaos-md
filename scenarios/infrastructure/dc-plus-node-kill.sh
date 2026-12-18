#!/usr/bin/env bash
# Одновременный SIGKILL процессов СУБД на всём основном ДЦ и одном узле второго ДЦ.

set -euo pipefail
TEST_NAME="13-dc-plus-node-kill"
TEST_SCOPE="none"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/lib/init.sh"
source "${SCRIPT_DIR}/nemesis/proc.sh"

TEST_DESC="SIGKILL процессов СУБД одновременно на всём основном ДЦ (DC_HOSTS) и одном узле второго ДЦ; затем наблюдение и опц. явный рестарт."

YDBD_BIN="${DEFAULT_YDBD_BIN:-/opt/ydb/bin/ydbd}"
RESTART_YDBD=false
EXTRA_NODE=""

chaos_usage_extra() {
    cat <<EOF
  --node HOST           Узел второго ДЦ (по умолчанию первый из DC_ALT_HOSTS)
  --hosts h1,h2         Явная группа хостов вместо DC_HOSTS + --node
  -t, --time SEC        Наблюдение после завершения процессов
  -r, --restart         После -t — явный рестарт на хостах, где процесс был убит
  -D, --teardown        Восстановить отмеченные узлы предыдущего запуска
  -N, --dry-run         Показать действия без подключения к узлам
EOF
}
chaos_usage_examples() {
    cat <<EOF
  $(basename "$0") -t 60 -r
  $(basename "$0") -t 60 -r --node HOST_DC2
  $(basename "$0") -N -t 60
  $(basename "$0") -D
EOF
}

chaos_parse_common "$@"
i=0; while (( i < ${#CHAOS_REMAINING_ARGS[@]} )); do
    case "${CHAOS_REMAINING_ARGS[i]}" in
        -r|--restart) RESTART_YDBD=true; ((i+=1)) ;;
        --node)
            EXTRA_NODE="${CHAOS_REMAINING_ARGS[i+1]:-}"
            [[ -n "${EXTRA_NODE}" ]] || { echo '--node требует имя хоста' >&2; exit 1; }
            ((i+=2)) ;;
        *) echo "Неизвестный параметр: ${CHAOS_REMAINING_ARGS[i]}" >&2; chaos_usage >&2; exit 1 ;;
    esac
done

if [[ "${MODE_CHECK}" == true ]]; then
    if [[ "${SCOPE_SINGLE}" == true || "${SCOPE_DC}" == true || "${SCOPE_DC_ALT}" == true || "${CHECK_HOST_EXPLICIT}" == true ]]; then
        chaos_run_checks nemesis_proc_check
        exit 0
    fi
    chaos_resolve_dc_plus_node "${EXTRA_NODE}" || exit 1
    parallel_for_hosts nemesis_proc_check "${TARGET_HOSTS[@]}" --
    chaos_json_emit check command_succeeded null
    exit 0
fi

if [[ "${MODE_TEARDOWN}" == true ]]; then
    chaos_log_script_start
    trap 'chaos_log_script_end' EXIT
    nemesis_proc_restart_killed
    log_tl "CHAOS_CANCEL" "dc+node kill  restart killed hosts"
    exit 0
fi

if [[ "${SCOPE_SINGLE}" == true || "${SCOPE_DC}" == true || "${SCOPE_DC_ALT}" == true || "${NODE_HOST}" != "${SINGLE_HOST:-}" ]]; then
    echo "Сценарий сам задаёт составную группу. Используйте --node или --hosts вместо -1/-4/-A." >&2
    exit 1
fi
# Незакрытый прогон нельзя смешивать с новой группой узлов.
killed=("${LOG_DIR}/${TEST_NAME}".*.killed)
if [[ -f "${killed[0]:-}" && "${CHAOS_DRY_RUN}" != true ]]; then
    echo "Не завершено восстановление предыдущего прогона. Проверьте узлы и выполните -D." >&2
    exit 1
fi
chaos_resolve_dc_plus_node "${EXTRA_NODE}" || { chaos_usage >&2; exit 1; }

chaos_log_script_start
trap 'chaos_log_script_end' EXIT

chaos_announce "SIGKILL ${YDBD_BIN} timeout=${TIMEOUT}s scope=${SCOPE_LABEL} hosts=${#TARGET_HOSTS[@]} restart_after=${RESTART_YDBD}"

if ! parallel_for_hosts nemesis_proc_kill_present "${TARGET_HOSTS[@]}" --; then
    echo "ОШИБКА: kill выполнен не на всех хостах; поднимаю убитые и прерываю тест" >&2
    nemesis_proc_restart_killed
    log_tl "CHAOS_CANCEL" "dc+node kill  kill failed on some hosts"
    exit 1
fi
killed=("${LOG_DIR}/${TEST_NAME}".*.killed)
if [[ ! -f "${killed[0]:-}" && "${CHAOS_DRY_RUN}" != true ]]; then
    echo "ОШИБКА: ни на одном хосте не найден процесс ${YDBD_BIN}" >&2
    exit 1
fi
log_tl "CHAOS_START" "dc+node kill  scope=${SCOPE_LABEL}  hosts=${TARGET_HOSTS[*]}  timeout=${TIMEOUT}s"

log_wait_sec "${TIMEOUT}"
chaos_wait_with_timer "${TIMEOUT}" "dc+node kill (${#TARGET_HOSTS[@]} хостов)"

log_tl "CHAOS_END  " "dc+node kill  scope=${SCOPE_LABEL}  hosts=${TARGET_HOSTS[*]}"

if [[ "${RESTART_YDBD}" == true ]]; then
    log "Явный перезапуск после наблюдения"
    nemesis_proc_restart_killed
fi
