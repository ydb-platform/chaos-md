#!/usr/bin/env bash
# Выполняется после storage-remote.sh. Таймер запускает сохранённую копию.
state=${XDG_STATE_HOME:-$HOME/.local/state}/chaos-md/pdisk
mkdir -p "$state"
exec 9>"$state/lock"
flock -x 9
active=$state/small.active
unit=chaos-md-small-$operation
script=$state/$unit.sh
phase_file=$state/$unit.phase

set_phase() {
    printf '%s\n' "$1" > "$phase_file.tmp"
    mv "$phase_file.tmp" "$phase_file"
}

partition_for() {
    local path
    path=$(readlink -e "/dev/disk/by-partlabel/$1") || return 1
    [[ $(lsblk -dnro TYPE "$path") == part &&
       /dev/$(lsblk -dnro PKNAME "$path") == "$2" &&
       $(cat "/sys/class/block/${path##*/}/partition") == "$part" &&
       $(lsblk -dnro PARTLABEL "$path") == "$1" ]] || return 1
    echo "$path"
}

check_uuid() {
    [[ $(lsblk -dnro PARTUUID "$1") == "$2" &&
       $(readlink -e "/dev/disk/by-partuuid/$2") == "$1" ]] || fail "Раздел $1 изменился"
}

check_idle() {
    local path=$1 usage holders users rc=0
    usage=$(lsblk -nro FSTYPE,MOUNTPOINT "$path")
    holders=$(ls -A "/sys/class/block/${path##*/}/holders")
    [[ -z ${usage//[[:space:]]/} && -z $holders ]] || fail "Раздел $path занят"
    users=$(sudo -n fuser "$path" 2>&1) || rc=$?
    [[ $rc == 1 && -z $users ]] || fail "Не подтверждено, что раздел $path свободен"
}

clear_partition() {
    local path=$1 device=$2 label=$3 uuid=$4 size=$5
    [[ $(partition_for "$label" "$device") == "$path" && $(lsblk -bdnro SIZE "$path") == "$size" ]] ||
        fail "Изменился раздел $path"
    check_uuid "$path" "$uuid"
    check_idle "$path"
    echo "PDisk $id: очистка формата YDB на $path (PARTUUID=$uuid)"
    sudo -n "$ydbd" admin bs disk obliterate "$path" </dev/null || fail "Не удалось очистить $path"
}

rename_partition() {
    local device=$1 path=$2 uuid=$3 old=$4 new=$5 current
    check_uuid "$path" "$uuid"
    current=$(lsblk -dnro PARTLABEL "$path")
    if [[ $current != "$new" ]]; then
        [[ $current == "$old" && ! -L /dev/disk/by-partlabel/$new ]] || fail "Неожиданная метка $current или занято имя $new"
        disk_set_partlabel "$device" "$part:$new" -n >/dev/null
        udevadm settle --timeout=10
    fi
    [[ $(partition_for "$new" "$device") == "$path" ]] || fail "Не подтверждена метка $new"
}

storage_restart_after_failure() {
    local rc=$?
    trap - EXIT
    if ! sudo -n systemctl start "$service"; then
        echo "YDB: Не удалось аварийно запустить $service" >&2
    fi
    return "$rc"
}

storage_stop() {
    [[ $restart_mode == service ]] || return 0
    trap storage_restart_after_failure EXIT
    sudo -n systemctl stop "$service" || fail "Не удалось остановить $service"
    if systemctl is-active --quiet "$service"; then
        fail "Служба $service продолжает работать"
    fi
}

storage_restart() {
    if [[ $restart_mode == pdisk ]]; then
        ydb_restart_pdisk
        return
    fi
    sudo -n systemctl start "$service" || fail "Не удалось запустить $service"
    systemctl is-active --quiet "$service" || fail "Служба $service не активна после запуска"
    trap - EXIT
    systemctl show "$service" -p ActiveState -p MainPID -p NRestarts
}

disk_status() {
    ydb_api "/pdisk/info?pdisk_id=$id" | jq -ce '
        .Whiteboard as $w | $w.PDisk as $p
        | {state:$p.State, total:($p.TotalSize|tonumber), free:($p.AvailableSize|tonumber),
           alert:($p.PDiskCapacityAlert // "unknown"),
           vdisk_alerts:([$w.VDisks[]? | .CapacityAlert // .DiskSpace // "unknown"]|unique),
           groups:([$w.VDisks[]? | select(.DonorMode!=true) | .VDiskId.GroupID]|unique),
           replicated:([$w.VDisks[]? | select(.DonorMode!=true)] |
             length>0 and all(.[]; .VDiskState=="OK" and .Replicated==true))}
        | select(.state=="Normal" and .total>0 and .free>=0 and .free<=.total)
        | .used_percent=((1000*(.total-.free)/.total|floor)/10)'
}

confirm_size() {
    local expected=$1 deadline=$((SECONDS + $2)) status
    while :; do
        if status=$(disk_status) && jq -e --argjson size "$expected" \
            '.total <= $size and .total >= $size*0.9' <<< "$status" >/dev/null; then
            echo "PDisk $id: $status"
            return
        fi
        (( SECONDS < deadline )) || fail "PDisk $id: не подтверждён размер $expected"
        sleep 2
    done
}

wait_replicated() {
    local size=$1 deadline=$((SECONDS + recovery)) status
    while :; do
        if status=$(disk_status) && jq -e --argjson size "$size" --argjson small "$small_size" --argjson ids "$required" \
            '.total <= $size and .total >= $size*0.9 and ($size==$small or .total>$small)
             and .replicated and .groups==$ids' \
            <<< "$status" >/dev/null && groups_ready "$required"; then
            echo "PDisk $id: подтверждена репликация групп $required"
            return
        fi
        (( SECONDS < deadline )) || fail "PDisk $id: репликация не подтверждена, операция сохранена для -D"
        sleep 5
    done
}

restore_disk() {
    local phase=$1
    [[ $phase != initial ]] || return 0
    check_uuid "$original" "$original_uuid"
    check_uuid "$spare" "$spare_uuid"
    if [[ $phase == switching ]]; then
        # Таймер и -D не должны обходить проверку данных или репликации.
        [[ $(partition_for "$normal" "$small_disk") == "$spare" ]] || fail 'Не подтверждён резервный раздел'
        ydb_get_token
        if [[ -n $verify ]]; then
            wait_replicated "$small_size"
            timeout -k 5 120 "$verify" "$id" "$operation" || fail 'Проверка данных не прошла, штатный раздел сохранён'
        else
            echo 'Проверка целостности данных не выполнялась: CHAOS_DISK_VERIFY_HOOK не задан' >&2
        fi
        wait_replicated "$small_size"
        [[ $(partition_for "$normal" "$small_disk") == "$spare" ]] || fail 'Изменилась рабочая метка'
        check_uuid "$spare" "$spare_uuid"
        storage_stop
        clear_partition "$original" "$disk" "$off" "$original_uuid" "$original_size"
        set_phase cleaned
        phase=cleaned
    fi
    if [[ $phase == labels || $phase == cleaned ]]; then
        rename_partition "$small_disk" "$spare" "$spare_uuid" "$normal" "$reserve"
        rename_partition "$disk" "$original" "$original_uuid" "$off" "$normal"
        # До первого запроса перезапуска менялись только метки.
        [[ $phase != labels ]] || return 0
        if [[ $restart_mode == pdisk ]]; then ydb_get_token; fi
        storage_restart
        if [[ $restart_mode == service ]]; then ydb_get_token; fi
        set_phase returning
    elif [[ $phase == returning ]]; then
        ydb_get_token
    else
        fail 'Неизвестный этап замены диска'
    fi
    [[ $(partition_for "$normal" "$disk") == "$original" ]] || fail 'Не подтверждён штатный раздел'
    confirm_size "$original_size" 60
    wait_replicated "$original_size"
}

if [[ $action == restore || $action == observe || $action == verify ]]; then
    if [[ ! -f $active ]]; then
        [[ $action == restore ]] && exit 0
        fail 'Нет активной операции'
    fi
    source "$active"
    if [[ $owner != "$operation" ]]; then
        [[ $action == restore ]] && exit 0
        fail 'Идентификатор операции изменился'
    fi
    [[ -s $phase_file ]] || fail 'Не найден этап замены диска'
    if [[ $action == restore ]]; then
        restore_disk "$(<"$phase_file")"
        rm -f -- "$active" "$script" "$phase_file"
        systemctl --user stop "$unit.timer" >/dev/null 2>&1 || :
        echo "PDisk $id: исходный диск возвращён"
        exit 0
    fi
    if [[ $action == verify ]]; then
        confirm_target=$(partition_for "$normal" "$small_disk")
        [[ $confirm_target == "$spare" ]]
        check_uuid "$spare" "$spare_uuid"
        exit 0
    fi
    # Наблюдение не удерживает блокировку, необходимую ручному и аварийному возврату.
    flock -u 9
    ydb_get_token
    start=$SECONDS
    synced=false
    while :; do
        [[ -f $phase_file && $(<"$phase_file") == switching ]] || fail 'Замена уже завершена'
        status=$(disk_status)
        jq -e --argjson size "$small_size" '.total<=$size and .total>=$size*0.9' <<< "$status" >/dev/null
        echo "PDisk $id +$((SECONDS-start))с: $status"
        if [[ $synced == false ]] && jq -e '.replicated' <<< "$status" >/dev/null && groups_ready "$required"; then
            synced=true
            echo "Полная репликация через $((SECONDS-start)) с наблюдения"
        fi
        left=$((start + duration - SECONDS))
        (( left > 0 )) || break
        sleep "$((left < 10 ? left : 10))"
    done
    echo "PDisk $id: полная репликация за время наблюдения: $synced"
    exit 0
fi

[[ $action == check || $action == apply ]]
duration=$1 disk=/dev/${2#/dev/} part=$3 normal=$4 small_disk=/dev/${5#/dev/}
spare_uuid=$6 reserve=$7 off=$8 verify=$9 original_uuid=${10} ydbd=${11}
restart_mode=${12} service=${13}
[[ $restart_mode == pdisk || $restart_mode == service ]] || fail 'Неизвестный режим перезапуска'
if [[ $restart_mode == service ]]; then
    [[ $service =~ ^[a-zA-Z0-9_][a-zA-Z0-9@_.-]*$ ]] || fail 'Некорректная служба хранения'
fi
[[ ! -e $state/active && ! -e $active ]] || fail 'Другая операция с диском не завершена'
[[ $disk != "$small_disk" && $normal != "$reserve" && $off != "$normal" && $off != "$reserve" &&
   $reserve =~ ^[[:alnum:]_.-]+$ && $off =~ ^[[:alnum:]_.-]+$ && ! -L /dev/disk/by-partlabel/$off ]] ||
    fail 'Проверьте диски и метки'
[[ -z $verify || ( -x $verify && -f $verify ) ]] || fail 'Нет программы проверки данных'
[[ $(loginctl show-user "$(id -u)" -p Linger --value) == yes ]] || fail 'Для таймера требуется Linger'
systemctl --user show-environment >/dev/null
for tool in systemd-run flock udevadm partx sgdisk timeout jq curl; do command -v "$tool" >/dev/null; done
original=$(partition_for "$normal" "$disk")
spare=$(partition_for "$reserve" "$small_disk")
[[ -n $original_uuid && $original_uuid != "$spare_uuid" ]]
check_uuid "$original" "$original_uuid"
check_uuid "$spare" "$spare_uuid"
sudo -n fuser -V >/dev/null 2>&1 || fail 'Нужен sudo -n fuser'
if [[ $restart_mode == service ]]; then
    for verb in stop start; do
        sudo -n -l systemctl "$verb" "$service" >/dev/null ||
            fail "Нет прав на systemctl $verb $service"
    done
fi
for path in "$spare" "$original"; do
    sudo -n -l "$ydbd" admin bs disk obliterate "$path" >/dev/null || fail "Нет прав на очистку $path"
done
check_idle "$spare"
original_size=$(lsblk -bdnro SIZE "$original")
small_size=$(lsblk -bdnro SIZE "$spare")
[[ $small_size =~ ^[1-9][0-9]*$ && $original_size =~ ^[1-9][0-9]*$ ]] &&
    (( small_size < original_size )) || fail 'Резервный раздел должен быть меньше штатного'
url="https://$(hostname -f):$port"
ydb_get_token
info=$(ydb_api '/viewer/pdiskinfo?node_id=0&enums=true')
id=$(jq -er --arg path "/dev/disk/by-partlabel/$normal" --arg spare "$spare" --arg reserve "/dev/disk/by-partlabel/$reserve" '
    .PDiskStateInfo | select(all(.[]; .Path!=$spare and .Path!=$reserve)) |
    map(select(.Path==$path)) | select(length==1) | first | "\(.NodeId)-\(.PDiskId)"' <<< "$info")
[[ $id =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]]
before=$(disk_status)
required=$(jq -ce --argjson size "$small_size" --argjson original "$original_size" '
    select(.total>$size and .total<=$original and .total>=$original*0.9 and .replicated) | .groups' <<< "$before")
groups_ready "$required" || fail 'Исходная репликация не подтверждена'
echo "PDisk $id: до замены $before"
[[ $action == apply ]] || exit 0
owner=$operation
cp "$0" "$script"
declare -p owner disk part normal small_disk original original_uuid spare spare_uuid reserve off verify ydbd \
    restart_mode service id original_size small_size required duration url bin profile endpoint database ca recovery > "$active.tmp"
set_phase initial
mv "$active.tmp" "$active"
# Срок учитывает запуск PDisk и ограниченное время внешней проверки.
systemd-run --user --quiet --collect --unit="$unit" --on-active="$((duration+300))s" \
    --timer-property=AccuracySec=1s -- /bin/bash "$script" restore "$operation" \
    "$bin" "$profile" "$endpoint" "$database" "$ca" "$port" "$recovery"
systemctl --user is-active --quiet "$unit.timer"
wait_replicated "$original_size"
[[ $(partition_for "$normal" "$disk") == "$original" ]] || fail 'Изменилась рабочая метка'
check_uuid "$original" "$original_uuid"
storage_stop
clear_partition "$spare" "$small_disk" "$reserve" "$spare_uuid" "$small_size"
set_phase labels
rename_partition "$disk" "$original" "$original_uuid" "$normal" "$off"
rename_partition "$small_disk" "$spare" "$spare_uuid" "$reserve" "$normal"
set_phase switching
storage_restart
confirm_size "$small_size" 60
