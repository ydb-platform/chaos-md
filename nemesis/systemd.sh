#!/usr/bin/env bash
# Немезис: управление systemd-юнитами ydbd (storage + tenant).
# Используется в:
#   - тесте 12: остановка с авто-стартом по таймеру + явный teardown;
#   - тесте 10: rolling upgrade бинарника ydbd с автооткатом;
#   - rolling-restart.sh: последовательный перезапуск всех нод кластера.
#
# Список tenant-юнитов берётся из YDBD_TENANT_SERVICES (env.sh).
# Stop: tenant → storage. Start: storage → sleep 3 → tenant.
#
# ============================================================================
# 1) Остановка ydbd-юнитов с авто-стартом по таймеру (тест 12)
# ============================================================================
#   nemesis_systemd_stop_apply        <host> <timeout>
#   nemesis_systemd_stop_teardown     <host>
#   nemesis_systemd_stop_apply_all    <hosts...>
#   nemesis_systemd_stop_teardown_all <hosts...>
#
# ============================================================================
# 2) Rolling restart кластера (rolling-restart.sh)
# ============================================================================
#   nemesis_systemd_rolling_restart   <host> <idx> <total>
#
# ============================================================================
# 3) Rolling upgrade бинарника (тест 10)
# ============================================================================
#   nemesis_systemd_upgrade <host> apply <ydbd_path_in_archive> | restore
#   nemesis_systemd_upgrade_check         <host>
#
# Общая проверка состояния юнитов:
#   nemesis_systemd_check                 <host>

# Общий хелпер: статус ydbd/kikimr-юнитов на хосте.
nemesis_systemd_check() {
    local host="$1"
    chaos_term_remote_cmd "ssh ${host}  systemctl list-units --type=service kikimr|ydbd"
    ssh "${SSH_OPTS[@]}" "${host}" \
        "systemctl list-units --type=service --all --no-legend 2>/dev/null | grep -E 'kikimr|ydbd' || true"
}

# ----------------------------------------------------------------------------
# 1) Тест 12: stop с авто-стартом по таймеру.
# ----------------------------------------------------------------------------

nemesis_systemd_stop_apply() {
    local host=$1 timeout_s=$2 args remote_script
    printf -v args ' %q' "$timeout_s" "$YDBD_STORAGE_SERVICE" "${YDBD_TENANT_SERVICES[@]}"
    log_chaos_apply "Остановка служб на $host, автоматический запуск через ${timeout_s}с"
    chaos_term_remote_cmd "ssh $host  systemctl stop tenants + storage"
    remote_script=$(cat <<'REMOTE'
set -euo pipefail
seconds=$1 storage=$2
shift 2

recover_services() {
    local storage=$1
    shift
    sudo -n systemctl reset-failed "$storage" "$@" 2>/dev/null || true
    sudo -n systemctl start "$storage"
    sleep 3
    if (( $# )); then sudo -n systemctl start "$@"; fi
}
recovery_reserve services
recovery_arm "$seconds" recover_services "$storage" "$@"
if (( $# )); then sudo -n systemctl stop "$@"; fi
sudo -n systemctl stop "$storage"
REMOTE
)
    chaos_log_remote_script "Остановка служб на $host" "$remote_script"
    chaos_ssh_recovery "$host" "$remote_script" "bash -s --$args"
}

nemesis_systemd_stop_teardown() {
    local host=$1
    chaos_term_remote_cmd "ssh $host  systemctl start storage + tenants"
    chaos_ssh_recovery "$host" 'set -euo pipefail; recovery_restore services'
}

nemesis_systemd_stop_apply_all() {
    parallel_for_hosts nemesis_systemd_stop_apply "$@" -- "${TIMEOUT}"
}

nemesis_systemd_stop_teardown_all() {
    log "Подъём ydbd-юнитов на ${#@} хостах"
    parallel_for_hosts nemesis_systemd_stop_teardown "$@" || return $?
}

# ----------------------------------------------------------------------------
# 2) Rolling restart одной ноды (rolling-restart.sh).
# ----------------------------------------------------------------------------

nemesis_systemd_rolling_restart() {
    local host="$1" idx="$2" total="$3"
    log "Нода ${idx}/${total}: ${host}"
    chaos_term_remote_cmd "ssh ${host}  rolling-restart ydbd units"

    local remote_script
    remote_script=$(cat <<REMOTE
set -euo pipefail
multi_units=\$(systemctl list-units '${YDBD_TENANT_UNIT_GLOB}' --state=running --no-legend 2>/dev/null \
    | awk '{print \$1}' | tr '\n' ' ')
if [ -z "\${multi_units}" ]; then
    multi_units=\$(systemctl list-units '${YDBD_TENANT_UNIT_GLOB}' --all --no-legend 2>/dev/null \
        | awk '{print \$1}' | tr '\n' ' ')
fi
echo "  Остановка tenant: \${multi_units:-'(нет)'}"
[ -n "\${multi_units}" ] && sudo systemctl stop \${multi_units} 2>/dev/null || true
echo "  Остановка storage (${YDBD_STORAGE_SERVICE})..."
sudo systemctl stop ${YDBD_STORAGE_SERVICE}
echo "  Запуск storage..."
sudo systemctl start ${YDBD_STORAGE_SERVICE}
sleep 3
if [ -n "\${multi_units}" ]; then
    echo "  Запуск tenant: \${multi_units}"
    sudo systemctl start \${multi_units}
fi
echo "  Готово"
REMOTE
)
    chaos_log_remote_script "Удалённый скрипт rolling-restart, хост ${host}" "${remote_script}"
    ssh "${SSH_OPTS[@]}" "${host}" "bash -s" <<<"${remote_script}"
}

# ----------------------------------------------------------------------------
# 3) Rolling upgrade бинарника ydbd на одной ноде (тест 10).
#    Используются глобалы: YDBD_BIN, BACKUP_FILE, DIST_NAME, TIMEOUT,
#                          YDBD_STORAGE_SERVICE, YDBD_TENANT_UNIT_GLOB.
# ----------------------------------------------------------------------------

# Одну и ту же копию восстанавливают таймер, штатное завершение и -D.
nemesis_systemd_upgrade() {
    local host=$1 action=$2 path=${3:-} args remote_script
    if [[ $action == restore ]]; then
        chaos_term_remote_cmd "ssh $host  rolling-upgrade restore"
        chaos_ssh_recovery "$host" 'set -euo pipefail; recovery_restore upgrade'
        return
    fi
    [[ $action == apply && -n $path ]] || return 1
    printf -v args ' %q' "$BACKUP_FILE" "$YDBD_BIN" "$YDBD_STORAGE_SERVICE" \
        "$YDBD_TENANT_UNIT_GLOB" "$TIMEOUT" "$DIST_NAME" "$path"
    chaos_term_remote_cmd "ssh $host  rolling-upgrade $action: $YDBD_BIN, копия ~/$BACKUP_FILE"
    remote_script=$(cat <<'REMOTE'
set -euo pipefail
backup=$HOME/$1 bin=$2 storage=$3 glob=$4 seconds=$5 archive=$HOME/$6 path=$7

install_version() {
    local src=$1 dst=$2 service=$3
    shift 3
    [[ -s $src ]] || { echo "Не найден бинарник $src" >&2; return 1; }
    if (( $# )); then sudo -n systemctl stop "$@" || true; fi
    sudo -n systemctl stop "$service"
    sudo -n cp -- "$src" "$dst"
    sudo -n chmod +x "$dst"
    sudo -n systemctl start "$service"
    sleep 3
    if (( $# )); then sudo -n systemctl start "$@"; fi
}

# Проверка и запись резервной копии выполняются под одной блокировкой.
recovery_reserve upgrade
new=$recovery_dir/ydbd.new
trap 'rm -f -- "$new"' EXIT
tar -xOf "$archive" -- "$path" > "$new"
[[ -s $new ]]
mkdir -p "$(dirname "$backup")"
sudo -n cp -- "$bin" "$backup"
sudo -n chown "$(id -u):$(id -g)" "$backup"
systemctl list-units "$glob" --state=running --no-legend | awk '{print $1}' > "$recovery_dir/units"
if [[ ! -s $recovery_dir/units ]]; then
    systemctl list-units "$glob" --all --no-legend | awk '{print $1}' > "$recovery_dir/units"
fi
readarray -t tenants < "$recovery_dir/units"
recovery_arm "$seconds" install_version "$backup" "$bin" "$storage" "${tenants[@]}"
finish_upgrade() {
    local rc=$?
    rm -f -- "$new"
    if (( rc )); then
        bash "$recovery_dir/restore.sh" || return 1
        rm -f -- "$recovery_dir/current"
    fi
}
trap finish_upgrade EXIT
install_version "$new" "$bin" "$storage" "${tenants[@]}"
REMOTE
)
    chaos_ssh_recovery "$host" "$remote_script" "bash -s --$args"
}

nemesis_systemd_upgrade_check() {
    local host="$1"
    chaos_term_remote_cmd "ssh ${host}  ls binary, backup, services, timer"
    ssh "${SSH_OPTS[@]}" "${host}" "bash -s" <<REMOTE
_ver() { sudo "\$1" -V 2>&1 | grep 'Branch:' | awk '{print \$2}' 2>/dev/null || sudo "\$1" --version 2>&1 | head -1 || echo '?'; }
echo '=== Бинарник ydbd ==='
if ls -lh ${YDBD_BIN} 2>/dev/null; then
    echo "  версия: \$(_ver ${YDBD_BIN})"
else
    echo '  (не найден по пути ${YDBD_BIN})'
fi
echo '=== Бэкап ==='
if [ -f ~/${BACKUP_FILE} ]; then
    ls -lh ~/${BACKUP_FILE}
    echo "  версия: \$(_ver ~/${BACKUP_FILE})"
else
    echo '  (нет)'
fi
echo '=== Сервисы ==='
systemctl list-units --type=service --all --no-legend 2>/dev/null | grep -E 'kikimr|ydbd' || true
echo '=== Таймер ==='
current="\$HOME/.local/state/chaos-md/upgrade/current"
if [[ -s \$current ]] && read -r op pid < "\$current" && [[ \$pid =~ ^[1-9][0-9]*$ ]] && kill -0 "\$pid" 2>/dev/null; then
    echo "  активен таймер операции \${op%%:*} (pid=\$pid)"
else
    echo '  не активен'
fi
REMOTE
}
