#!/usr/bin/env bash
set -euo pipefail
TEST_NAME=disk-replace-smaller
TEST_SCOPE=single
TEST_DESC='Замена диска на меньший. В режиме builtin очищаются оба раздела YDB по очереди.'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/lib/init.sh"
source "$SCRIPT_DIR/nemesis/guarded.sh"

guard_parse single "$@"
if [[ "$MODE_CHECK" == true && "$CHECK_HOST" != "${SINGLE_HOST:-}" ]]; then NODE_HOST="$CHECK_HOST"; fi
TARGET_HOSTS=("$NODE_HOST")
SCOPE_LABEL=node
HOOK="${CHAOS_SMALL_DISK_HOOK:-}"
GUARD_ARGS=("${DEFAULT_DISK_DEVICE:-}" "${CHAOS_DISK_PARTNUM:-1}" "${CHAOS_DISK_LABEL_NORMAL:-}")
if [[ "$CHAOS_DRY_RUN" == true ]]; then
    if [[ $HOOK == builtin && $MODE_CHECK != true ]]; then
        chaos_announce "Очистка формата YDB: резервный раздел перед заменой, штатный перед возвратом после проверки репликации; режим ${CHAOS_SMALL_DISK_RESTART_MODE:-pdisk}"
    else
        chaos_announce "Замена через CHAOS_SMALL_DISK_HOOK, возврат через ${TIMEOUT} с"
    fi
    exit 0
fi
guard_hosts "$NODE_HOST"
if [[ $HOOK == builtin ]]; then
    source "$SCRIPT_DIR/nemesis/storage-monitor.sh"
    storage_config
    uuid_re='^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$'
    [[ ${CHAOS_SMALL_DISK_DEVICE:-} =~ ^(/dev/)?[[:alnum:]_-]+$ &&
       ${CHAOS_SMALL_DISK_PARTUUID:-} =~ $uuid_re && ${CHAOS_ORIGINAL_DISK_PARTUUID:-} =~ $uuid_re &&
       $CHAOS_SMALL_DISK_PARTUUID != "$CHAOS_ORIGINAL_DISK_PARTUUID" ]] ||
        guard_error 'Нужны CHAOS_SMALL_DISK_DEVICE и разные CHAOS_SMALL_DISK_PARTUUID и CHAOS_ORIGINAL_DISK_PARTUUID для очистки разделов'
    guard_hook "${DEFAULT_YDBD_BIN:-/opt/ydb/bin/ydbd}" DEFAULT_YDBD_BIN
    log "Разделы для очистки формата YDB: резервный PARTUUID=$CHAOS_SMALL_DISK_PARTUUID, штатный PARTUUID=$CHAOS_ORIGINAL_DISK_PARTUUID"
    if [[ -n ${CHAOS_DISK_VERIFY_HOOK:-} ]]; then guard_hook "$CHAOS_DISK_VERIFY_HOOK" CHAOS_DISK_VERIFY_HOOK; fi
    restart_mode=${CHAOS_SMALL_DISK_RESTART_MODE:-pdisk}
    [[ $restart_mode == pdisk || $restart_mode == service ]] ||
        guard_error 'CHAOS_SMALL_DISK_RESTART_MODE должен быть pdisk или service'
    if [[ $restart_mode == service ]]; then
        [[ ${YDBD_STORAGE_SERVICE:-} =~ ^[a-zA-Z0-9_][a-zA-Z0-9@_.-]*$ ]] ||
            guard_error 'Для режима service нужно корректное YDBD_STORAGE_SERVICE'
    fi
    GUARD_ARGS+=("$CHAOS_SMALL_DISK_DEVICE" "$CHAOS_SMALL_DISK_PARTUUID" "${CHAOS_SMALL_DISK_LABEL:-ydb_disk_new}"
        "${CHAOS_DISK_LABEL_CHAOS:-test}" "${CHAOS_DISK_VERIFY_HOOK:-}"
        "$CHAOS_ORIGINAL_DISK_PARTUUID" "${DEFAULT_YDBD_BIN:-/opt/ydb/bin/ydbd}"
        "$restart_mode" "${YDBD_STORAGE_SERVICE:-}")
    guard_wait() { guard_remote "$NODE_HOST" observe; }
else
    guard_hook "$HOOK" CHAOS_SMALL_DISK_HOOK
fi
[[ "${GUARD_ARGS[0]}" =~ ^(/dev/)?[[:alnum:]_-]+$ && "${GUARD_ARGS[1]}" =~ ^[1-9][0-9]*$ &&
   "${GUARD_ARGS[2]}" =~ ^[[:alnum:]_.-]+$ ]] || guard_error 'Нужно указать устройство, номер раздела и рабочую метку'
guard_window
