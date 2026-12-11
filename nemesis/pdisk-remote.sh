#!/usr/bin/env bash
# Выполняется от имени SSH-пользователя на узле хранения.
set -euo pipefail
umask 077
action=$1
operation=$2
shift 2
[[ $operation =~ ^[0-9a-f]{32}$ || ( $action == restore && $operation == active ) ]]
state=${XDG_STATE_HOME:-$HOME/.local/state}/chaos-md/pdisk
mkdir -p "$state"
exec 9>"$state/lock"
flock -x 9

fail() { echo "PDisk: $*" >&2; exit 1; }

get_token() {
    local args=()
    if [[ -n $profile ]]; then
        args=(-p "$profile")
    else
        [[ -n $endpoint && -n $database ]] || fail 'Требуется профиль или endpoint и база YDB'
        args=(-e "$endpoint" -d "$database")
        [[ -z $ca ]] || args+=(--ca-file "$ca")
    fi
    token=$("$bin" "${args[@]}" auth get-token -f </dev/null)
    [[ -n $token && $token != *[$'\r\n']* ]] || fail 'Не получен токен YDB'
}

api() {
    local path=$1
    shift
    local args=(--fail --silent --show-error --max-time 10)
    [[ -z $ca ]] || args+=(--cacert "$ca")
    printf 'Cookie: ydb_session_id=%s\n' "$token" |
        curl "${args[@]}" -H @- "$url$path" "$@"
}

restart() {
    api "/pdisk/restart?pdisk_id=$id" -H 'Content-Type: application/json' -d '{}' |
        jq -e 'if .result == true then true else error(.error // "Restart PDisk failed") end' >/dev/null
}

wait_state() {
    local expected=$1 observed deadline=$((SECONDS + 60))
    while :; do
        observed=$(api "/pdisk/info?pdisk_id=$id" | jq -r '
            .Whiteboard | if .PDisk.State == "Normal" and
                any(.VDisks[]?; .VDiskState != "OK" or .Replicated != true)
            then "VDisk recovery" else .PDisk.State // "Unknown" end')
        if [[ $observed == "$expected" ]]; then
            echo "PDisk $id: $observed"
            return
        fi
        (( SECONDS < deadline )) || fail "PDisk $id: ожидалось $expected, получено $observed"
        sleep 1
    done
}

set_label() {
    local label=$1
    [[ $(lsblk -dnro PARTUUID "$partition") == "$uuid" ]] || fail 'Изменилось устройство раздела'
    sudo -n sgdisk -c "$part:$label" "$disk" >/dev/null
    sudo -n partx -u "$disk"
    udevadm settle --timeout=10
    [[ $(readlink -e "/dev/disk/by-partlabel/$label") == "$partition" ]] || fail "Не появилась метка $label"
}

restore() {
    set_label "$normal"
    get_token
    restart
    wait_state Normal
    rm -f "$state/active"
}

if [[ $action == restore ]]; then
    [[ -f $state/active ]] || exit 0
    source "$state/active"
    # Таймер старого прогона может проснуться после досрочного восстановления.
    [[ $operation == active || $saved_operation == "$operation" ]] || exit 0
    restore
    exit
fi

[[ $action == apply ]]
[[ ! -e $state/active ]] || fail 'Предыдущий PDisk ещё не восстановлен'
disk=$1 part=$2 normal=$3 off=$4 duration=$5
bin=$6 profile=$7 endpoint=$8 database=$9 ca=${10} port=${11}
[[ $port =~ ^[0-9]+$ ]] || fail 'Некорректный порт мониторинга'
url="https://$(hostname -f):$port"
[[ $duration =~ ^[1-9][0-9]*$ && $part =~ ^[1-9][0-9]*$ ]]
partition=$(readlink -e "/dev/disk/by-partlabel/$normal")
[[ -b $partition && "/dev/$(lsblk -dnro PKNAME "$partition")" == "$disk" ]] || fail 'Рабочая метка указывает на другой диск'
[[ $(cat "/sys/class/block/${partition##*/}/partition") == "$part" ]] || fail 'Не совпадает номер раздела'
uuid=$(lsblk -dnro PARTUUID "$partition")
[[ -n $uuid && ! -e /dev/disk/by-partlabel/$off ]] || fail 'Не определён PARTUUID или временная метка уже занята'
get_token
id=$(api '/viewer/pdiskinfo?node_id=0' | jq -er --arg path "/dev/disk/by-partlabel/$normal" '
    [.PDiskStateInfo[] | select(.Path == $path)] | if length == 1 then
    (first | "\(.NodeId)-\(.PDiskId)") else error("Нет однозначного соответствия PDisk") end')
[[ $id =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]]
wait_state Normal

saved_operation=$operation
declare -p saved_operation disk part partition uuid normal id url bin profile endpoint database ca > "$state/pending"
cp "$0" "$state/restore.sh"
mv "$state/pending" "$state/active"
# На узле остаются параметры восстановления. Токен запрашивается заново.
trap 'rc=$?; if (( rc )); then (set -e; restore); fi' EXIT
nohup bash -c 'sleep "$1"; exec bash "$2" restore "$3"' _ "$duration" "$state/restore.sh" "$operation" \
    </dev/null >"$state/timer.log" 2>&1 9>&- &
set_label "$off"
[[ ! -e /dev/disk/by-partlabel/$normal ]] || fail 'Рабочая метка осталась доступна'
restart
wait_state OpenFileError
