#!/usr/bin/env bash
# На узел передаются функции мониторинга из disk.sh, а не данные авторизации.
source "$SCRIPT_DIR/nemesis/disk.sh"

storage_config() {
    STORAGE_ARGS=("${CHAOS_YDB_BIN:-ydb}" "${CHAOS_YDB_PROFILE:-}" "${CHAOS_YDB_ENDPOINT:-}"
        "${CHAOS_YDB_DATABASE:-}" "${CHAOS_YDB_CA_FILE:-}" "${YDB_MON_PD_PORT:-8765}"
        "${CHAOS_STORAGE_RECOVERY_TIMEOUT:-600}")
    [[ ${STORAGE_ARGS[5]} =~ ^[1-9][0-9]{0,4}$ && ${STORAGE_ARGS[5]} -le 65535 &&
       ${STORAGE_ARGS[6]} =~ ^[1-9][0-9]{0,4}$ ]] || guard_error 'Проверьте порт мониторинга и срок восстановления'
    [[ -n ${STORAGE_ARGS[1]} || ( -n ${STORAGE_ARGS[2]} && -n ${STORAGE_ARGS[3]} ) ]] ||
        guard_error 'Нужны CHAOS_YDB_PROFILE или CHAOS_YDB_ENDPOINT и CHAOS_YDB_DATABASE'
}

storage_remote() {
    local host=$1 action=$2 args
    shift 2
    printf -v args ' %q' "$action" "$CHAOS_OPERATION_ID" "${STORAGE_ARGS[@]}" "$@"
    chaos_term_remote_cmd "ssh $host $TEST_NAME $action"
    {
        declare -f disk_set_partlabel ydb_get_token ydb_api ydb_restart_pdisk
        cat "$SCRIPT_DIR/nemesis/storage-remote.sh"
        if [[ $TEST_NAME == disk-replace-smaller ]]; then cat "$SCRIPT_DIR/nemesis/small-disk-remote.sh"; fi
    } | ssh "${SSH_OPTS[@]}" "$host" \
        "set -e; tmp=\$(mktemp); trap 'rm -f -- \"\$tmp\"' EXIT; cat >\"\$tmp\"; bash \"\$tmp\"$args"
}
