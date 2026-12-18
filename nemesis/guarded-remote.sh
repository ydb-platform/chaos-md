#!/usr/bin/env bash
# Передаётся по SSH через bash -s. На узле используется пользовательский systemd.
set -euo pipefail
scenario=$1 action=$2 hook=$3 op=$4 seconds=$5
shift 5
[[ "$op" =~ ^[0-9a-f]{32}$ && "$seconds" =~ ^[1-9][0-9]{0,5}$ ]]
unit="chaos-md-$scenario-$op"
table="chaos_$op"

# Таймер должен переживать закрытие последней SSH-сессии.
if [[ "$action" != restore ]]; then
    [[ "$(loginctl show-user "$(id -u)" -p Linger --value)" == yes ]] ||
        { echo 'Таймер недоступен: пользовательский systemd не переживёт выход из сеанса' >&2; exit 1; }
    systemctl --user show-environment >/dev/null
fi

if [[ "$hook" == builtin ]]; then
    restore=(sudo -n nft delete table inet "$table")
else
    [[ -x "$hook" && -f "$hook" ]] || { echo "Не найден обработчик $hook" >&2; exit 1; }
    restore=("$hook" restore "$op" "$seconds" "$@")
fi

arm() {
    # Даём диспетчеру минуту на проверку перед аварийным возвратом.
    systemd-run --user --quiet --collect --unit="$unit" --on-active="$((seconds + 60))s" \
        --timer-property=AccuracySec=1s -- "${restore[@]}"
    systemctl --user is-active --quiet "$unit.timer"
}

if [[ "$action" == restore ]]; then
    if [[ "$hook" == builtin ]]; then
        tables=$(sudo -n nft list tables)
        if grep -Fqx "table inet $table" <<< "$tables"; then "${restore[@]}"; fi
    else
        "${restore[@]}"
    fi
    # Просроченный таймер может обращаться только к собственной операции.
    systemctl --user stop "$unit.timer" >/dev/null 2>&1 || :
    exit 0
fi

if [[ "$hook" != builtin ]]; then
    if [[ "$action" == apply ]]; then arm; fi
    exec "$hook" "$action" "$op" "$seconds" "$@"
fi

if [[ "$action" == verify ]]; then
    sudo -n nft list table inet "$table"
    exit 0
fi
ports=${1//:/-} v4=$2 v6=$3
shift 3
# Один пакет правил на хост. Создание таблицы строгое: чужую таблицу не изменяем.
rules="create table inet $table
add chain inet $table incoming { type filter hook input priority -10; policy accept; }
add chain inet $table outgoing { type filter hook output priority -10; policy accept; }"
for family in 4 6; do
    if [[ "$family" == 4 ]]; then
        [[ "$v4" == true ]] || continue
        proto=ip
    else
        [[ "$v6" == true ]] || continue
        proto=ip6
    fi
    addresses=""
    for host in "$@"; do
        resolved=$(getent "ahostsv$family" "$host" | awk '{print $1}' | sort -u)
        [[ -n "$resolved" ]] || { echo "Нет IPv$family для $host" >&2; exit 1; }
        while read -r address; do
            [[ "$address" =~ ^[0-9a-fA-F.:]+$ ]] || exit 1
            addresses+="${addresses:+,}$address"
        done <<< "$resolved"
    done
    for port in sport dport; do
        rules+="
add rule inet $table incoming $proto saddr { $addresses } tcp $port { $ports } counter drop
add rule inet $table outgoing $proto daddr { $addresses } tcp $port { $ports } counter drop"
    done
done
sudo -n nft -c -f - <<< "$rules"
if [[ "$action" == apply ]]; then
    arm
    sudo -n nft -f - <<< "$rules"
fi
