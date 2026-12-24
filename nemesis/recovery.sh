#!/usr/bin/env bash
# Для сценариев с одним отложенным действием на узле. Блокировку держит
# удалённый скрипт до конца применения или досрочного восстановления.
recovery_lock() {
    recovery_dir=$HOME/.local/state/chaos-md/$1
    mkdir -p -m 700 "$recovery_dir"
    exec 8>"$recovery_dir/lock"
    flock -x 8
}

recovery_reserve() {
    recovery_lock "$1"
    if [[ -s $recovery_dir/current ]]; then
        echo "$1: предыдущая операция не завершена" >&2
        return 1
    fi
}

# Без --operation ручная команда -D восстанавливает текущую операцию.
recovery_owned() {
    local owner pid
    [[ -s $recovery_dir/current ]] || return 1
    read -r owner pid < "$recovery_dir/current"
    [[ $CHAOS_BG_OP == any || $CHAOS_BG_OP == "$owner" || $CHAOS_BG_OP == "${owner%%:*}" ]]
}

# Для -D и таймера сохраняем одну команду с исходными аргументами.
# В командной строке спящего процесса не должно быть пути к ydbd: его ищет pgrep -f.
recovery_arm() {
    local seconds=$1 handler=$2 pid
    shift 2
    [[ $seconds =~ ^[1-9][0-9]*$ && $CHAOS_BG_OP =~ ^[a-f0-9]{32}:[a-f0-9]{32}$ ]] || return 1
    {
        echo 'set -eu'
        declare -f "$handler"
        printf '%q ' "$handler" "$@"
        echo
    } > "$recovery_dir/restore.sh"

    # После досрочного восстановления старый таймер не должен вызвать новый restore.sh.
    pid=$(bg_start "$recovery_dir/timer.log" bash -c '
        set -eu
        cd -- "$1"
        sleep "$2"
        exec 8>lock
        flock -x 8
        [[ -s current && $(<current) == "$3 $$" ]] || exit 0
        bash restore.sh
        rm -f current
    ' _ "$recovery_dir" "$seconds" "$CHAOS_BG_OP" 8>&-) || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    printf '%s %s\n' "$CHAOS_BG_OP" "$pid" > "$recovery_dir/current"
}

recovery_restore() {
    recovery_lock "$1"
    recovery_owned || return 0
    bash "$recovery_dir/restore.sh" || return 1
    rm -f -- "$recovery_dir/current"
}
