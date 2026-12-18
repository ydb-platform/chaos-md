#!/usr/bin/env bash
# Общие проверки и компенсация сценариев, для которых важны границы одной операции.

guard_error() { printf '%s: %s\n' "$TEST_NAME" "$*" >&2; return 1; }

guard_parse() {
    local expected="$1"
    shift
    chaos_parse_common "$@"
    [[ -z "${CHAOS_REMAINING_ARGS[*]:-}" ]] || guard_error "Неизвестный параметр: ${CHAOS_REMAINING_ARGS[*]}"
    [[ "$MODE_CHECK" != true || "$MODE_TEARDOWN" != true ]] || guard_error 'Нельзя совмещать -C и -D'
    [[ "$TIMEOUT" =~ ^[1-9][0-9]{0,5}$ ]] || guard_error 'Длительность должна быть положительным числом секунд'
    [[ -z "${EXPLICIT_HOSTS[*]:-}" ]] || guard_error 'Состав узлов берётся из конфигурации, --hosts недопустим'
    if [[ "$TEST_NAME" != disk-replace-smaller ]]; then
        local arg
        for arg in "$@"; do
            [[ "$arg" != -H && "$arg" != --host ]] || guard_error 'Нельзя переопределять узлы через -H'
        done
        [[ "$CHECK_HOST" == "${SINGLE_HOST:-}" || -z "$CHECK_HOST" ]] || guard_error 'Проверяется вся группа'
    fi
    if [[ "$MODE_CHECK" != true && "$MODE_TEARDOWN" != true ]] ||
       [[ "$SCOPE_SINGLE" == true || "$SCOPE_DC" == true || "$SCOPE_DC_ALT" == true ]]; then
        chaos_require_scope "$expected"
    fi
    chaos_log_script_start
    trap 'chaos_log_script_end' EXIT
}

guard_hosts() {
    local host seen=' '
    [[ $# -gt 0 ]] || guard_error 'Нет целевых узлов'
    for host in "$@"; do
        [[ "$host" =~ ^[[:alnum:]][[:alnum:]._-]*$ ]] || guard_error "Некорректный узел: $host"
        [[ "$seen" != *" $host "* ]] || guard_error "Узел $host указан повторно"
        seen+="$host "
    done
}

guard_hook() {
    [[ "$1" =~ ^/[a-zA-Z0-9._/-]+$ && "$1" != */../* ]] || guard_error "Требуется абсолютный путь в $2"
}

guard_remote() {
    local host="$1" action="$2" args
    if [[ $HOOK == builtin && $TEST_NAME == disk-replace-smaller ]]; then
        storage_remote "$host" "$action" "$TIMEOUT" "${GUARD_ARGS[@]}"
        return
    fi
    printf -v args ' %q' "$TEST_NAME" "$action" "$HOOK" "$CHAOS_OPERATION_ID" "$TIMEOUT" "${GUARD_ARGS[@]}"
    chaos_term_remote_cmd "ssh $host $TEST_NAME $action"
    ssh "${SSH_OPTS[@]}" "$host" "bash -s --$args" < "$SCRIPT_DIR/nemesis/guarded-remote.sh"
}

guard_apply() {
    parallel_for_hosts guard_remote "$@" -- apply || return 1
    if declare -F guard_probe >/dev/null; then guard_probe isolated || return 1; fi
    GUARD_APPLIED=true
}

guard_rollback() {
    # Не теряем ID и состав узлов при частичном или неподтверждённом возврате.
    parallel_for_hosts guard_remote "$@" -- restore || return 1
    if [[ -f "$GUARD_STATE" ]] && [[ "$(head -1 "$GUARD_STATE")" == "$CHAOS_OPERATION_ID" ]]; then
        rm -f -- "$GUARD_STATE" || return 1
    fi
}

guard_restore() {
    local rc=0
    if [[ "$GUARD_APPLIED" == true ]]; then
        parallel_for_hosts guard_remote "$@" -- verify || rc=1
    fi
    guard_rollback "$@" || return 1
    if declare -F guard_probe >/dev/null; then guard_probe restored || return 1; fi
    return "$rc"
}

guard_window() {
    local definition saved timeout signature wait_fn=chaos_wait_with_timer
    GUARD_APPLIED=false
    GUARD_STATE="$LOG_DIR/$TEST_NAME.active"
    definition="$HOOK ${TARGET_HOSTS[*]} -- ${GUARD_ARGS[*]}"
    if [[ $HOOK == builtin && $TEST_NAME == disk-replace-smaller ]]; then
        definition+=" -- ${STORAGE_ARGS[*]}"
    fi
    if [[ "$MODE_TEARDOWN" == true ]]; then
        if [[ ! -f "$GUARD_STATE" ]]; then
            log 'Нет сохранённой операции'
            return
        fi
        { read -r saved; read -r timeout; read -r signature; } < "$GUARD_STATE"
        chaos_operation_validate "$saved" && [[ "$timeout" =~ ^[1-9][0-9]{0,5}$ && "$signature" == "$definition" ]] ||
            guard_error 'Для возврата необходима исходная конфигурация'
        [[ "$CHAOS_OPERATION_EXPLICIT" != true || "$saved" == "$CHAOS_OPERATION_ID" ]] || guard_error 'Чужая операция'
        CHAOS_OPERATION_ID="$saved"
        TIMEOUT="$timeout"
        guard_rollback "${TARGET_HOSTS[@]}"
        if declare -F guard_probe >/dev/null; then guard_probe restored; fi
        log_tl CHAOS_CANCEL "$TEST_NAME operation=$saved"
        return
    fi
    chaos_announce "operation=$CHAOS_OPERATION_ID timeout=${TIMEOUT}s"
    parallel_for_hosts guard_remote "${TARGET_HOSTS[@]}" -- check
    if declare -F guard_probe >/dev/null; then guard_probe baseline; fi
    if [[ "$MODE_CHECK" == true ]]; then
        chaos_json_emit check command_succeeded null
        return
    fi
    (umask 077; set -C; printf '%s\n' "$CHAOS_OPERATION_ID" "$TIMEOUT" "$definition" > "$GUARD_STATE") ||
        guard_error 'Уже есть незакрытая операция. Проверьте состояние и выполните -D'
    if declare -F guard_wait >/dev/null; then wait_fn=guard_wait; fi
    chaos_run_window "$TEST_NAME" guard_apply guard_restore "$wait_fn"
}
