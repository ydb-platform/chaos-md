#!/usr/bin/env bash
# Немезис: смена GPT partition name (partlabel) через sgdisk + partx -u.
# Эмуляция «не того» диска для YDB без выдёргивания устройства из ядра.
#
# Ожидаются пакеты gdisk на хосте (prepare-hosts ставит gdisk).
#
# Переменные окружения (после source env):
#   CHAOS_DISK_PARTNUM        номер партиции (по умолчанию 1)
#   CHAOS_DISK_LABEL_CHAOS    метка во время хаоса (по умолчанию test)
#   CHAOS_DISK_LABEL_NORMAL   рабочая метка (по умолчанию ydb_disk_ssd_01)
#
# API:
#   nemesis_disk_apply    <host> <device> <timeout_s>   # device: vdb или /dev/vdb
#   nemesis_disk_teardown <host> <device>
#   nemesis_disk_check    <host> <device>

# Выполняется на узле хранения, в том числе из фонового таймера.
disk_set_partlabel() {
    local disk=$1 change=$2
    shift 2
    sudo "$@" sgdisk -c "$change" "$disk" && sudo "$@" partx -u "$disk"
}

nemesis_disk_part_suffix() {
    local device="$1" part="$2"
    if [[ "${device}" =~ [0-9]$ ]]; then
        printf '%sp%s' "${device}" "${part}"
    else
        printf '%s%s' "${device}" "${part}"
    fi
}

nemesis_disk_apply() {
    local host="$1" device="$2" timeout_s="$3"
    device="${device#/dev/}"
    local part="${CHAOS_DISK_PARTNUM:-1}"
    local lab_off="${CHAOS_DISK_LABEL_CHAOS:-test}"
    local lab_on="${CHAOS_DISK_LABEL_NORMAL:-ydb_disk_ssd_01}"
    local chg_off chg_on disk_q part_q lab_on_q timeout_q

    timeout_q=$(printf '%q' "$timeout_s")
    chg_off=$(printf '%q' "${part}:${lab_off}")
    chg_on=$(printf '%q' "${part}:${lab_on}")
    disk_q=$(printf '%q' "/dev/${device}")
    part_q=$(printf '%q' "/dev/$(nemesis_disk_part_suffix "$device" "$part")")
    lab_on_q=$(printf '%q' "$lab_on")

    log_chaos_apply "sgdisk partlabel ${lab_off} на ${host} ${disk_q}, авто ${lab_on} через ${timeout_s}s"
    chaos_term_remote_cmd "ssh ${host}  sgdisk -c … + partx -u + timer restore"

    local remote_script
    remote_script=$(cat <<REMOTE
set -euo pipefail
$(declare -f disk_set_partlabel)
if [[ ! -b ${disk_q} ]]; then
    echo "ОШИБКА: блочное устройство ${disk_q} не найдено" >&2
    exit 1
fi
command -v sgdisk >/dev/null 2>&1 || { echo "ОШИБКА: нет sgdisk (apt install gdisk / prepare-hosts)" >&2; exit 1; }
current_label=\$(lsblk -no PARTLABEL ${part_q} | head -1)
if [[ "\${current_label}" != ${lab_on_q} ]]; then
    echo "ОШИБКА: неожиданная исходная метка на ${part_q}: \${current_label}" >&2
    exit 1
fi
recovery_reserve disk
printf '%s\n' ${part_q} > "\$recovery_dir/partition"
recovery_arm ${timeout_q} disk_set_partlabel ${disk_q} ${chg_on}
if ! disk_set_partlabel ${disk_q} ${chg_off}; then
    sudo sgdisk -c ${chg_on} ${disk_q} || true
    sudo partx -u ${disk_q} || true
    exit 1
fi
REMOTE
)
    chaos_log_remote_script "Удалённый скрипт disk sgdisk, хост ${host}" "${remote_script}"
    chaos_ssh_recovery "$host" "$remote_script" || return 1
}

nemesis_disk_teardown() {
    local host="$1" device="$2"
    device="${device#/dev/}"
    local part="${CHAOS_DISK_PARTNUM:-1}"
    local lab_on="${CHAOS_DISK_LABEL_NORMAL:-ydb_disk_ssd_01}"
    local disk_q part_q lab_on_q
    part_q=$(printf '%q' "/dev/$(nemesis_disk_part_suffix "$device" "$part")")
    lab_on_q=$(printf '%q' "$lab_on")
    disk_q=$(printf '%q' "/dev/${device}")

    chaos_term_remote_cmd "ssh ${host}  sgdisk restore + lsblk PARTLABEL ${lab_on}"
    local remote_script
    remote_script=$(cat <<REMOTE
set -euo pipefail
[[ -b ${disk_q} ]] && command -v sgdisk >/dev/null 2>&1 || exit 1
recovery_lock disk
if [[ -s \$recovery_dir/current ]]; then
    recovery_owned || exit 1
    [[ \$(<"\$recovery_dir/partition") == ${part_q} ]] || { echo 'Другой раздел в активной операции' >&2; exit 1; }
    bash "\$recovery_dir/restore.sh"
fi
if command -v udevadm >/dev/null; then udevadm settle --timeout=10; fi
[[ \$(lsblk -no PARTLABEL ${part_q} | head -1) == ${lab_on_q} ]] || {
    echo 'ОШИБКА: рабочая метка раздела не восстановлена' >&2
    exit 1
}
rm -f -- "\$recovery_dir/current"
REMOTE
)
    chaos_log_remote_script "Удалённый скрипт disk teardown, хост ${host}" "${remote_script}"
    chaos_ssh_recovery "$host" "$remote_script" || return 1
    log "Метка партиции восстановлена на ${host} (${lab_on})"
}

nemesis_disk_check() {
    local host="$1" device="$2"
    device="${device#/dev/}"
    local part="${CHAOS_DISK_PARTNUM:-1}"
    local lab_off="${CHAOS_DISK_LABEL_CHAOS:-test}"
    local lab_on="${CHAOS_DISK_LABEL_NORMAL:-ydb_disk_ssd_01}"
    local psuffix
    psuffix="$(nemesis_disk_part_suffix "${device}" "${part}")"

    chaos_term_remote_cmd "ssh ${host}  lsblk + by-partlabel"
    ssh "${SSH_OPTS[@]}" "${host}" "bash -s" <<REMOTE
echo "=== /dev/${device} ==="
if [[ -b /dev/${device} ]]; then
    lsblk "/dev/${device}" 2>/dev/null || true
    if [[ -b /dev/${psuffix} ]]; then
        echo "=== partition /dev/${psuffix} ==="
        lsblk "/dev/${psuffix}" 2>/dev/null || true
    fi
else
    echo "  устройство отсутствует"
fi
echo "=== /dev/disk/by-partlabel/ (${lab_off} / ${lab_on}) ==="
ls -l "/dev/disk/by-partlabel/${lab_off}" 2>/dev/null || echo "  нет ${lab_off}"
ls -l "/dev/disk/by-partlabel/${lab_on}" 2>/dev/null || echo "  нет ${lab_on}"
REMOTE
}

nemesis_pdisk() {
    local host=$1 action=$2 operation=$3 args script
    shift 3
    printf -v args ' %q' "$action" "$operation" "$@"
    chaos_term_remote_cmd "ssh $host  PDisk $action"
    # Файл нужен удалённому таймеру даже после разрыва SSH.
    script=$(chaos_background_script "${BASH_SOURCE[0]}") || return 1
    ssh "${SSH_OPTS[@]}" "$host" \
        "set -e; tmp=\$(mktemp); trap 'rm -f -- \"\$tmp\"' EXIT; cat >\"\$tmp\"; bash \"\$tmp\"$args" \
        <<<"$script"
}

ydb_get_token() {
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

ydb_api() {
    local path=$1
    shift
    local args=(--fail --silent --show-error --max-time 10)
    [[ -z $ca ]] || args+=(--cacert "$ca")
    printf 'Cookie: ydb_session_id=%s\n' "$token" |
        curl "${args[@]}" -H @- "$url$path" "$@"
}

ydb_restart_pdisk() {
    ydb_api "/pdisk/restart?pdisk_id=$id" -H 'Content-Type: application/json' -d '{}' |
        jq -e 'if .result == true then true else error(.error // "Restart PDisk failed") end' >/dev/null
}

pdisk_check_labels() {
    local partition=$1 normal=$2 temp_link=$3
    [[ ${temp_link##*/} != "$normal" ]] || fail 'Рабочая и временная метки должны различаться'
    [[ $(lsblk -dno PARTLABEL "$partition") == "$normal" ]] ||
        fail "На разделе $partition нет рабочей метки $normal"

    # После отката udev иногда оставляет вторую ссылку на тот же раздел.
    if [[ -e $temp_link || -L $temp_link ]]; then
        [[ $temp_link -ef $partition ]] ||
            fail "Временная метка ${temp_link##*/} занята. Для CHAOS_DISK_LABEL_CHAOS нужно свободное имя"
    fi
}

# При подключении через source доступны только функции немезиса.
# SSH и таймер запускают тот же файл как скрипт обслуживания PDisk.
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
    return 0
fi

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

wait_state() {
    local expected=$1 observed deadline=$((SECONDS + 60))
    while :; do
        observed=$(ydb_api "/pdisk/info?pdisk_id=$id" | jq -r '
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
    disk_set_partlabel "$disk" "$part:$label" -n >/dev/null
    udevadm settle --timeout=10
    [[ $(readlink -e "/dev/disk/by-partlabel/$label") == "$partition" ]] || fail "Не появилась метка $label"
}

restore() {
    set_label "$normal"
    ydb_get_token
    ydb_restart_pdisk
    wait_state Normal
    rm -f "$state/active"
}

if [[ $action == restore ]]; then
    [[ -f $state/active ]] || exit 0
    source "$state/active"
    # Таймер старого прогона может проснуться после досрочного восстановления.
    [[ $operation == active || $saved_operation == "$operation" ]] || exit 0
    [[ -z ${1:-} || $1 == "${timer_pid:-}" ]] || exit 0
    restore
    exit
fi

[[ $action == apply ]]
[[ ! -e $state/active && ! -e $state/small.active ]] || fail 'Предыдущий PDisk ещё не восстановлен'
disk=$1 part=$2 normal=$3 off=$4 duration=$5
bin=$6 profile=$7 endpoint=$8 database=$9 ca=${10} port=${11}
[[ $port =~ ^[0-9]+$ ]] || fail 'Некорректный порт мониторинга'
url="https://$(hostname -f):$port"
[[ $duration =~ ^[1-9][0-9]*$ && $part =~ ^[1-9][0-9]*$ ]]
partition=$(readlink -e "/dev/disk/by-partlabel/$normal")
[[ -b $partition && "/dev/$(lsblk -dnro PKNAME "$partition")" == "$disk" ]] || fail 'Рабочая метка указывает на другой диск'
[[ $(cat "/sys/class/block/${partition##*/}/partition") == "$part" ]] || fail 'Не совпадает номер раздела'
uuid=$(lsblk -dnro PARTUUID "$partition")
[[ -n $uuid ]] || fail "Не определён PARTUUID раздела $partition"
pdisk_check_labels "$partition" "$normal" "/dev/disk/by-partlabel/$off"
ydb_get_token
id=$(ydb_api '/viewer/pdiskinfo?node_id=0' | jq -er --arg path "/dev/disk/by-partlabel/$normal" '
    [.PDiskStateInfo[] | select(.Path == $path)] | if length == 1 then
    (first | "\(.NodeId)-\(.PDiskId)") else error("Нет однозначного соответствия PDisk") end')
[[ $id =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]]
wait_state Normal

saved_operation=$operation
declare -p saved_operation disk part partition uuid normal id url bin profile endpoint database ca > "$state/pending"
cp "$0" "$state/restore.sh"
# На узле остаются параметры восстановления. Токен запрашивается заново.
timer_pid=$(bg_start "$state/timer.log" env "XDG_STATE_HOME=${XDG_STATE_HOME:-$HOME/.local/state}" \
    bash -c 'sleep "$1"; exec bash "$2" restore "$3" "$$"' _ "$duration" "$state/restore.sh" "$operation" 9>&-)
kill -0 "$timer_pid"
declare -p timer_pid >> "$state/pending"
mv "$state/pending" "$state/active"
trap 'rc=$?; if (( rc )); then (set -e; restore); fi' EXIT
set_label "$off"
[[ ! -e /dev/disk/by-partlabel/$normal ]] || fail 'Рабочая метка осталась доступна'
ydb_restart_pdisk
wait_state OpenFileError
