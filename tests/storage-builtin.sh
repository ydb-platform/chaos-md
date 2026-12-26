#!/usr/bin/env bash
# Только локальные имитации SSH, блочных устройств, systemd и ответов YDB.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$root/out"
tmp=$(mktemp -d "$root/out/storage-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
cp -R "$root/lib" "$root/nemesis" "$root/scenarios" .
mkdir bin
export FIXTURE=$tmp XDG_STATE_HOME="$tmp/state" PATH="$tmp/bin:$PATH"
export TMPDIR="$tmp"
disk=scenarios/disk/disk-replace-smaller.sh
rolling=scenarios/maintenance/storage-rolling-restart.sh
cat > env.sh <<'ENV'
LOG_DIR="$PWD/logs"
SSH_OPTS=(-q)
GRAFANA_URL=""
SINGLE_HOST=a
DC_HOSTS=(a)
DC_ALT_HOSTS=(b)
CHAOS_YDB_PROFILE=local
CHAOS_STORAGE_HEALTH_HOOK=builtin
CHAOS_STORAGE_ROLLING_HOSTS=(a b)
YDBD_STORAGE_SERVICE=ydbd-storage.service
CHAOS_STORAGE_RECOVERY_TIMEOUT=1
CHAOS_SMALL_DISK_HOOK=builtin
CHAOS_SMALL_DISK_RESTART_MODE=${CHAOS_SMALL_DISK_RESTART_MODE:-pdisk}
DEFAULT_DISK_DEVICE=main
CHAOS_ORIGINAL_DISK_PARTUUID=cccc1111-dddd-2222-eeee-333333333333
case ${FAIL:-} in
    unconfigured) unset CHAOS_ORIGINAL_DISK_PARTUUID ;;
    wrong_uuid) CHAOS_ORIGINAL_DISK_PARTUUID=ffff1111-dddd-2222-eeee-333333333333 ;;
esac
CHAOS_SMALL_DISK_DEVICE=extra
CHAOS_SMALL_DISK_PARTUUID=aaaa1111-bbbb-2222-cccc-333333333333
CHAOS_DISK_LABEL_NORMAL=storage
CHAOS_DISK_VERIFY_HOOK="$PWD/bin/verify"
ENV
echo storage > main
echo ydb_disk_new > extra
echo main > current
cat > bin/fake <<'FAKE'
#!/usr/bin/env bash
set -eu
cd "$FIXTURE"
name=${0##*/}
case $name in
ssh)
    while [[ $1 == -o ]]; do shift 2; done
    [[ $1 == -q ]]
    export SERVER=$2
    exec bash -c "$3" ;;
cat)
    if [[ ${1:-} == /sys/class/block/*/partition ]]; then echo 1; else exec /bin/cat "$@"; fi ;;
ls)
    if [[ $* == *'/holders' ]]; then
        if [[ ${FAIL:-} == busy ]]; then echo holder; fi
    else exec /bin/ls "$@"; fi ;;
readlink)
    case $2 in
        */by-partlabel/*)
            for device in main extra; do
                if [[ $(<"$device") == "${2##*/}" ]]; then echo "/dev/${device}1"; exit 0; fi
            done
            exit 1 ;;
        */by-partuuid/cccc1111-dddd-2222-eeee-333333333333) echo /dev/main1 ;;
        */by-partuuid/aaaa1111-bbbb-2222-cccc-333333333333) echo /dev/extra1 ;;
        *) exit 1 ;;
    esac ;;
lsblk)
    device=${3#/dev/}
    device=${device%1}
    case $2 in
        TYPE) echo part ;;
        PKNAME) echo "$device" ;;
        PARTLABEL) cat "$device" ;;
        PARTUUID)
            if [[ $device == extra ]]; then echo aaaa1111-bbbb-2222-cccc-333333333333
            elif [[ ${FAIL:-} == changed_uuid && $(<current) == extra ]]; then echo ffff1111-dddd-2222-eeee-333333333333
            else echo cccc1111-dddd-2222-eeee-333333333333; fi ;;
        SIZE) if [[ $device == main || ${FAIL:-} == size ]]; then echo 450; else echo 100; fi ;;
        FSTYPE,MOUNTPOINT) : ;;
        *) exit 1 ;;
    esac ;;
sudo)
    [[ $1 == -n ]]
    case $2 in
        -l)
            if [[ $3 == systemctl ]]; then
                [[ $4 == stop || $4 == start ]]
                [[ $5 == ydbd-storage.service ]]
                [[ ${FAIL:-} != service_denied ]]
                exit
            fi
            [[ $* == "-n -l /opt/ydb/bin/ydbd admin bs disk obliterate $8" ]]
            [[ $8 == /dev/main1 || $8 == /dev/extra1 ]]
            [[ ${FAIL:-} != denied || $8 != /dev/main1 ]]
            exit ;;
        fuser)
            [[ $3 != -V ]] || exit 0
            [[ $3 == /dev/main1 || $3 == /dev/extra1 ]] || exit 2
            if [[ /dev/$(<current)1 == "$3" || ${FAIL:-} == open && $3 == /dev/main1 ||
                  ${FAIL:-} == spare_open && $3 == /dev/extra1 ]]; then echo 123; exit 0; fi
            if [[ ${FAIL:-} == fuser_error && $3 == /dev/main1 ]]; then echo 'Permission denied' >&2; fi
            exit 1 ;;
    esac
    echo "$SERVER $*" >> events
    case $2 in
        /opt/ydb/bin/ydbd)
            [[ $* == "-n /opt/ydb/bin/ydbd admin bs disk obliterate $7" && -s timer ]]
            case $7 in
                /dev/main1)
                    [[ $(<current) == extra && $(<main) == test && $(<extra) == storage ]]
                    [[ ${FAIL:-} != wipe ]] ;;
                /dev/extra1)
                    [[ $(<current) == main && $(<main) == storage && $(<extra) == ydb_disk_new ]]
                    [[ ${FAIL:-} != spare_wipe ]] ;;
                *) exit 1 ;;
            esac ;;
        systemctl)
            touch restarted
            case $3 in
                stop)
                    touch service_stopped
                    [[ ${FAIL:-} != stop_failed_after_stop ]] ;;
                start)
                    rm -f service_stopped
                    if [[ $(<extra) == storage ]]; then echo extra >current
                    elif [[ $(<main) == storage ]]; then echo main >current; touch returned
                    fi ;;
                restart) : ;;
                *) exit 1 ;;
            esac ;;
        sgdisk)
            if [[ ${FAIL:-} == partial && $5 == /dev/extra && $4 == 1:storage ]]; then exit 1; fi
            if [[ ${FAIL:-} == restore && $5 == /dev/main && $4 == 1:storage ]]; then exit 1; fi
            echo "${4#*:}" > "${5#/dev/}" ;;
        partx) : ;;
        *) exit 1 ;;
    esac ;;
verify) echo "verify $1" >> events; [[ ${FAIL:-} != verify ]] ;;
timeout) shift 3; exec "$@" ;;
loginctl) echo yes ;;
systemd-run)
    while [[ $1 != -- ]]; do shift; done
    shift
    printf '%q ' "$@" >timer
    [[ ${FAIL:-} != timer ]] ;;
ydb)
    [[ ! -e service_stopped ]] || { echo "$name вызван при остановленной службе" >&2; exit 1; }
    echo fake-token ;;
curl)
    [[ ! -e service_stopped ]] || { echo "$name вызван при остановленной службе" >&2; exit 1; }
    read -r cookie
    [[ $cookie == 'Cookie: ydb_session_id=fake-token' ]]
    vd='{"GroupID":42,"GroupGeneration":2,"Ring":0,"Domain":0,"VDisk":0}'
    other='{"GroupID":42,"GroupGeneration":2,"Ring":1,"Domain":0,"VDisk":0}'
    v="{\"NodeId\":1,\"VDiskId\":$vd,\"VDiskState\":\"OK\",\"Replicated\":true}"
    w="{\"NodeId\":2,\"VDiskId\":$other,\"VDiskState\":\"OK\",\"Replicated\":true}"
    if [[ ${FAIL:-} == replication && -e restarted ]]; then w=${w/true/false}; fi
    if [[ $(<current) == extra ]]; then
        if [[ ${FAIL:-} == group ]]; then w=${w/true/false}; fi
        if [[ ${FAIL:-} == local ]]; then v=${v/true/false}; fi
    elif [[ ${FAIL:-} == returned && -e returned ]]; then
        v=${v/true/false}
    fi
    case "$*" in
        */viewer/pdiskinfo*) echo '{"PDiskStateInfo":[{"NodeId":1,"PDiskId":3,"Path":"/dev/disk/by-partlabel/storage"}]}' ;;
        */viewer/bsgroupinfo*) echo "{\"BSGroupStateInfo\":[{\"GroupID\":42,\"GroupGeneration\":2,\"VDiskIds\":[$vd,$other],\"VDiskNodeIds\":[1,2]}]}" ;;
        */viewer/vdiskinfo*node_id=0*)
            if [[ $SERVER == b && ${FAIL:-} != alias ]]; then v=$w; fi
            echo "{\"VDiskStateInfo\":[$v]}" ;;
        */viewer/vdiskinfo*)
            if [[ ${FAIL:-} == missing ]]; then echo "{\"VDiskStateInfo\":[$v]}"
            else echo "{\"VDiskStateInfo\":[$v,$w]}"; fi ;;
        */pdisk/info*)
            total=450
            if [[ $(<current) == extra ]]; then total=100; fi
            echo "{\"Whiteboard\":{\"PDisk\":{\"State\":\"Normal\",\"TotalSize\":\"$total\",\"AvailableSize\":\"5\",\"PDiskCapacityAlert\":\"ORANGE\"},\"VDisks\":[$v]}}" ;;
        */pdisk/restart*)
            if [[ $(<extra) == storage ]]; then echo extra >current
            elif [[ $(<main) == storage ]]; then echo main >current; touch returned
            else exit 1; fi
            echo restart >> events
            echo '{"result":true}' ;;
        *) echo "Unexpected: $*" >&2; exit 1 ;;
    esac ;;
systemctl)
    if [[ ${1:-} == is-active ]]; then
        [[ ${FAIL:-} == stop_active ]] || [[ ! -e service_stopped ]]
    elif [[ ${1:-} == show ]]; then
        if [[ -e service_stopped ]]; then echo 'ActiveState=inactive'; else echo 'ActiveState=active'; fi
        echo 'MainPID=123'
        echo 'NRestarts=0'
    fi ;;
flock|sgdisk|partx|udevadm|sleep) : ;;
*) exit 1 ;;
esac
FAKE
for f in ssh sudo systemctl systemd-run sgdisk partx udevadm flock curl ydb readlink lsblk loginctl verify timeout sleep ls cat fuser; do
    cp bin/fake "bin/$f"; chmod +x "bin/$f"
done
ok() { bash "$@" >output 2>&1 || { cat output; exit 1; }; }
reject() { if bash "$@" >output 2>&1; then cat output; exit 1; fi; }
restored() {
    [[ $(<main) == storage && $(<extra) == ydb_disk_new && ! -e logs/disk-replace-smaller.active ]]
    [[ $(<current) == main && ! -e state/chaos-md/pdisk/small.active ]]
}
active() {
    [[ -s logs/disk-replace-smaller.active && -s state/chaos-md/pdisk/small.active ]]
    [[ $(<current) == extra && $(<main) == test && $(<extra) == storage ]]
}
ok "$rolling" -C
FAIL=alias reject "$rolling" -1 -t 1
FAIL=missing reject "$rolling" -1 -t 1
[[ ! -e events ]]
FAIL=replication reject "$rolling" -1 -t 1
grep -q '^a -n systemctl restart' events
if grep -q '^b -n systemctl restart' events; then exit 1; fi
rm -f restarted events
ok "$rolling" -1 -t 1
[[ $(grep -c 'systemctl restart' events) == 2 ]]
rm -f restarted events
ok "$disk" -C
CHAOS_SMALL_DISK_RESTART_MODE=invalid reject "$disk" -1 -t 1
restored
[[ ! -e events && ! -e timer ]]
ok "$disk" -1 --dry-run
[[ ! -e events && ! -e timer ]]
for failure in size busy missing timer unconfigured wrong_uuid denied spare_open; do
    FAIL=$failure reject "$disk" -1 -t 1
    restored
    [[ ! -e events ]]
done
FAIL=spare_wipe reject "$disk" -1 -t 1
restored
[[ $(<events) == 'a -n /opt/ydb/bin/ydbd admin bs disk obliterate /dev/extra1' ]]
: > events
FAIL=partial reject "$disk" -1 -t 1
restored
if grep -q 'obliterate /dev/main1' events; then exit 1; fi
for failure in verify local group open fuser_error changed_uuid; do
    : > events
    FAIL=$failure reject "$disk" -1 -t 1
    active
    if [[ $failure == verify ]]; then
        SERVER=a FAIL=verify reject timer
        active
    fi
    [[ $(grep 'obliterate' events) == 'a -n /opt/ydb/bin/ydbd admin bs disk obliterate /dev/extra1' ]]
    ok "$disk" -D
    restored
    [[ $(grep -c 'obliterate /dev/main1' events) == 1 ]]
done
: > events
FAIL=wipe reject "$disk" -1 -t 1
active
grep -q 'obliterate /dev/main1' events
SERVER=a ok timer
ok "$disk" -D
restored
[[ $(grep -c 'obliterate /dev/main1' events) == 2 ]]
: > events
FAIL=restore reject "$disk" -1 -t 1
[[ -s logs/disk-replace-smaller.active && -s state/chaos-md/pdisk/small.active ]]
ok "$disk" -D
restored
[[ $(grep -c 'obliterate /dev/main1' events) == 1 ]]
: > events
rm -f returned
FAIL=returned reject "$disk" -1 -t 1
[[ $(<current) == main && -s logs/disk-replace-smaller.active ]]
ok "$disk" -D
restored
[[ $(grep -c '^restart$' events) == 2 && $(grep -c 'obliterate /dev/main1' events) == 1 ]]
: > events
rm -f returned restarted service_stopped
CHAOS_SMALL_DISK_RESTART_MODE=service ok "$disk" -1 -t 1
restored
[[ ! -e service_stopped ]]
[[ $(grep -E 'systemctl (stop|start)|restart|verify|obliterate|sgdisk' events) == 'a -n systemctl stop ydbd-storage.service
a -n /opt/ydb/bin/ydbd admin bs disk obliterate /dev/extra1
a -n sgdisk -c 1:test /dev/main
a -n sgdisk -c 1:storage /dev/extra
a -n systemctl start ydbd-storage.service
verify 1-3
a -n systemctl stop ydbd-storage.service
a -n /opt/ydb/bin/ydbd admin bs disk obliterate /dev/main1
a -n sgdisk -c 1:ydb_disk_new /dev/extra
a -n sgdisk -c 1:storage /dev/main
a -n systemctl start ydbd-storage.service' ]]
rm -f events timer
CHAOS_SMALL_DISK_RESTART_MODE=service FAIL=service_denied reject "$disk" -1 -t 1
restored
[[ ! -e events && ! -e timer ]]
: > events
rm -f returned restarted service_stopped
CHAOS_SMALL_DISK_RESTART_MODE=service FAIL=stop_active reject "$disk" -1 -t 1
restored
[[ $(grep -E 'systemctl (stop|start)' events) == 'a -n systemctl stop ydbd-storage.service
a -n systemctl start ydbd-storage.service' ]] || { cat events; exit 1; }
[[ ! -e service_stopped ]]
: > events
rm -f returned restarted service_stopped
CHAOS_SMALL_DISK_RESTART_MODE=service FAIL=stop_failed_after_stop reject "$disk" -1 -t 1
restored
grep -q 'YDB: Не удалось остановить ydbd-storage.service' output
if grep -q 'obliterate' events; then cat events; exit 1; fi
[[ $(grep -E 'systemctl (stop|start)' events) == 'a -n systemctl stop ydbd-storage.service
a -n systemctl start ydbd-storage.service' ]] || { cat events; exit 1; }
[[ ! -e service_stopped ]]
: > events
rm -f returned restarted service_stopped
CHAOS_SMALL_DISK_RESTART_MODE=service FAIL=partial reject "$disk" -1 -t 1
restored
[[ ! -e service_stopped ]]
[[ $(grep -c '^a -n systemctl stop ydbd-storage.service$' events) -ge 1 ]]
[[ $(grep -c '^a -n systemctl start ydbd-storage.service$' events) -ge 1 ]]
: > events
ok "$disk" -1 -t 1
restored
grep -q 'used_percent":95' output
grep -q 'ORANGE' output
[[ $(grep -E 'restart|verify|obliterate|sgdisk' events) == 'a -n /opt/ydb/bin/ydbd admin bs disk obliterate /dev/extra1
a -n sgdisk -c 1:test /dev/main
a -n sgdisk -c 1:storage /dev/extra
restart
verify 1-3
a -n /opt/ydb/bin/ydbd admin bs disk obliterate /dev/main1
a -n sgdisk -c 1:ydb_disk_new /dev/extra
a -n sgdisk -c 1:storage /dev/main
restart' ]]
if grep -q fake-token output timer; then exit 1; fi
echo 'Встроенное обслуживание: проверки пройдены'
