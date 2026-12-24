#!/usr/bin/env bash
# Выполняется на узле. В stdout попадает только результат команды или PID.

bg_login_property() {
    busctl --system get-property org.freedesktop.login1 /org/freedesktop/login1 \
        org.freedesktop.login1.Manager "$1" 2>/dev/null
}

bg_session_killed() {
    local login only exclude
    [[ $(bg_login_property KillUserProcesses) == 'b true' ]] || return 1
    login=${SUDO_USER:-$(id -un)}
    exclude=$(bg_login_property KillExcludeUsers) || exclude=''
    only=$(bg_login_property KillOnlyUsers) || only=''
    [[ $exclude != *"\"$login\""* ]] || return 1
    [[ -z $only || $only == 'as 0' || $only == *"\"$login\""* ]]
}

# Проверяем права на саму команду, не запускаем пробный эксперимент.
bg_select() {
    case ${CHAOS_BACKGROUND_MODE:-auto} in
        auto)
            if command -v systemd-run >/dev/null && systemctl show -p Version >/dev/null 2>&1 &&
                { (( EUID == 0 )) || sudo -n -l -- "$@" >/dev/null 2>&1; }; then
                bg_backend=systemd
            else
                bg_backend=nohup
            fi ;;
        systemd|nohup) bg_backend=$CHAOS_BACKGROUND_MODE ;;
        *) echo "Неизвестный CHAOS_BACKGROUND_MODE: $CHAOS_BACKGROUND_MODE" >&2; return 1 ;;
    esac
    if [[ $bg_backend == nohup ]] && bg_session_killed; then
        echo 'KillUserProcesses=yes: запуск в SSH-сессии небезопасен. Требуется systemd-run.' >&2
        return 1
    fi
    if [[ $bg_backend == systemd ]]; then
        echo "$HOSTNAME: запуск через systemd-run --scope" >&2
    else
        echo "$HOSTNAME: запуск в группе SSH-сессии (режим nohup)" >&2
    fi
}

# Короткая оболочка возвращает PID самого обработчика, а не sudo или systemd-run.
bg_start() {
    local log=$1 pid CHAOS_BACKGROUND_MODE=${CHAOS_BACKGROUND_MODE:-auto}
    shift
    local scope=(systemd-run --scope --quiet --)
    if (( EUID != 0 )); then
        if [[ $CHAOS_BACKGROUND_MODE == auto ]] && ! command -v setpriv >/dev/null; then
            CHAOS_BACKGROUND_MODE=nohup
        fi
        # sudo меняет окружение и группы. Обработчик должен сохранить права SSH-пользователя.
        scope+=(setpriv --reuid="$EUID" --regid="$(id -g)" --init-groups -- env "HOME=$HOME" "PATH=$PATH")
    fi
    scope+=(bash -s)
    bg_select "${scope[@]}" || return 1
    if [[ $bg_backend == systemd ]]; then
        if (( EUID != 0 )); then scope=(sudo -n "${scope[@]}"); fi
    else
        scope=(bash -s)
    fi
    # Тело команды передаём по stdin, чтобы не записывать параметры в журнал sudo.
    pid=$("${scope[@]}" <<REMOTE
set -e
command -v nohup >/dev/null
nohup $(printf '%q ' "$@") </dev/null >$(printf '%q' "$log") 2>&1 &
echo \$!
REMOTE
    ) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s\n' "$pid"
}
