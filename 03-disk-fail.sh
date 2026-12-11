#!/usr/bin/env bash
# 03 — «Отказ» диска для YDB: смена GPT partition name (sgdisk) на CHAOS_DISK_LABEL_CHAOS.
# Восстановление — возврат CHAOS_DISK_LABEL_NORMAL + partx -u (таймер или -D).

set -euo pipefail
TEST_NAME="03-disk-fail"
TEST_SCOPE="single"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/init.sh"
source "${SCRIPT_DIR}/nemesis/disk.sh"
source "${SCRIPT_DIR}/nemesis/proc.sh"   # nemesis_proc_ydbd_restart

TEST_DESC="Тест 03 — диск: смена partlabel (sgdisk), устройство по умолчанию vdb."

DEVICE="${DEFAULT_DISK_DEVICE:-vdb}"
RESTART_MODE="${CHAOS_DISK_RESTART_MODE:-}"
if [[ -z $RESTART_MODE ]]; then
    RESTART_MODE=storage
    [[ ${CHAOS_DISK_RESTART_STORAGE:-true} == true ]] || RESTART_MODE=none
fi

chaos_usage_extra() {
    cat <<EOF
  -d, --device DEV      Блочное устройство без или с префиксом /dev/ (по умолчанию: ${DEVICE})
  --restart-mode MODE   pdisk (API YDB), storage (служба) или none (только метка)
  --no-restart          Синоним --restart-mode none
EOF
}
chaos_usage_examples() {
    cat <<EOF
  $(basename "$0") -1 -t 600 -d vdb
  $(basename "$0") -1 -t 600 --no-restart
  $(basename "$0") -D
  $(basename "$0") -C
EOF
}

chaos_parse_common "$@"
i=0
while (( i < ${#CHAOS_REMAINING_ARGS[@]} )); do
    case "${CHAOS_REMAINING_ARGS[i]}" in
        -d|--device)   DEVICE="${CHAOS_REMAINING_ARGS[i+1]}"; ((i+=2)) ;;
        --restart-mode) RESTART_MODE="${CHAOS_REMAINING_ARGS[i+1]:-}"; ((i+=2)) ;;
        --no-restart)   RESTART_MODE=none; ((i+=1)) ;;
        *) echo "Неизвестный параметр: ${CHAOS_REMAINING_ARGS[i]}" >&2; chaos_usage >&2; exit 1 ;;
    esac
done

case $RESTART_MODE in
    storage|pdisk|none) ;;
    *) echo "Неизвестный режим перезапуска: $RESTART_MODE" >&2; exit 1 ;;
esac

if [[ "${MODE_CHECK}" == true ]]; then
    chaos_run_checks nemesis_disk_check "${DEVICE}"
    exit 0
fi

if [[ "${MODE_TEARDOWN}" == true ]]; then
    chaos_log_script_start
    trap 'chaos_log_script_end' EXIT
    TARGET_HOSTS=("${NODE_HOST}")
    if [[ -n "${EXPLICIT_HOSTS[*]:-}" || "${SCOPE_SINGLE}" == true || "${SCOPE_DC}" == true || "${SCOPE_DC_ALT}" == true ]]; then
        chaos_resolve_teardown_targets || exit 1
    fi
    for host in "${TARGET_HOSTS[@]}"; do
        saved=$(state_file "$host" pdisk)
        if [[ -f $saved ]]; then
            read -r op < "$saved"
            nemesis_pdisk "$host" restore "$op"
            if [[ ${CHAOS_DRY_RUN:-false} != true ]]; then rm -f "$saved"; fi
            continue
        fi
        if [[ $RESTART_MODE == pdisk ]]; then
            nemesis_pdisk "$host" restore active
            continue
        fi
        nemesis_disk_teardown "${host}" "${DEVICE}"
        if [[ $RESTART_MODE == storage ]]; then
            nemesis_proc_ydbd_restart "${host}"
        fi
    done
    log_tl "CHAOS_CANCEL" "disk fail  hosts=${TARGET_HOSTS[*]}"
    exit 0
fi

chaos_require_scope || { chaos_usage >&2; exit 1; }
chaos_resolve_targets
[[ ${#TARGET_HOSTS[@]} -eq 1 ]] || { echo "disk apply requires one host" >&2; exit 1; }
NODE_HOST="${TARGET_HOSTS[0]}"

chaos_log_script_start
trap 'chaos_log_script_end' EXIT

chaos_announce "device=${DEVICE}  timeout=${TIMEOUT}s  host=${NODE_HOST}  restart_mode=${RESTART_MODE}"

saved=$(state_file "$NODE_HOST" pdisk)
if [[ -e $saved ]]; then
    echo "Предыдущая операция PDisk не закрыта. Для восстановления используется -D." >&2
    exit 1
fi

if [[ $RESTART_MODE == pdisk ]]; then
    if [[ ${CHAOS_DRY_RUN:-false} != true ]]; then
        (set -C; printf '%s\n' "$CHAOS_OPERATION_ID" > "$saved") || exit 1
    fi
    if ! nemesis_pdisk "$NODE_HOST" apply "$CHAOS_OPERATION_ID" "/dev/${DEVICE#/dev/}" \
        "${CHAOS_DISK_PARTNUM:-1}" "${CHAOS_DISK_LABEL_NORMAL:-ydb_disk_ssd_01}" \
        "${CHAOS_DISK_LABEL_CHAOS:-test}" "$TIMEOUT" "${CHAOS_YDB_BIN:-ydb}" \
        "${CHAOS_YDB_PROFILE:-}" "${CHAOS_YDB_ENDPOINT:-}" "${CHAOS_YDB_DATABASE:-}" \
        "${CHAOS_YDB_CA_FILE:-}" "${YDB_MON_PD_PORT:-8765}"; then
        # При недоступном узле запись нужна следующему вызову -D.
        if nemesis_pdisk "$NODE_HOST" restore "$CHAOS_OPERATION_ID" && [[ ${CHAOS_DRY_RUN:-false} != true ]]; then
            rm -f "$saved"
        fi
        exit 1
    fi
else
    nemesis_disk_apply "${NODE_HOST}" "${DEVICE}" "${TIMEOUT}"
    if [[ $RESTART_MODE == storage ]]; then
        nemesis_proc_ydbd_restart "${NODE_HOST}"
    fi
fi
log_tl "CHAOS_START" "disk fail  scope=node  host=${NODE_HOST}  device=${DEVICE}  timeout=${TIMEOUT}s"

log_wait_sec "${TIMEOUT}"
chaos_wait_with_timer "${TIMEOUT}" "disk fail  ${NODE_HOST}"

if [[ $RESTART_MODE == pdisk ]]; then
    nemesis_pdisk "$NODE_HOST" restore "$CHAOS_OPERATION_ID"
    if [[ -f $saved && $(cat "$saved") == "$CHAOS_OPERATION_ID" && ${CHAOS_DRY_RUN:-false} != true ]]; then
        rm -f "$saved"
    fi
elif [[ $RESTART_MODE == storage ]]; then
    log "Перезапуск storage после автовосстановления метки"
    nemesis_proc_ydbd_restart "${NODE_HOST}"
fi
log_tl "CHAOS_END  " "disk fail  scope=node  host=${NODE_HOST}  device=${DEVICE}"
