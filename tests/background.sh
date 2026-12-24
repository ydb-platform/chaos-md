#!/usr/bin/env bash
# Локальная имитация удалённого Bash, logind и системного менеджера.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$root/out"
tmp=$(mktemp -d "$root/out/background.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
export HOME=$tmp PATH="$tmp/bin:$PATH" TRACE=$tmp/events SUDO_USER=operator
mkdir bin
cat >bin/fake <<'FAKE'
#!/usr/bin/env bash
set -eu
name=${0##*/}
echo "$name $*" >>"$TRACE"
case $name in
    ssh)
        while [[ $1 == -o ]]; do shift 2; done
        [[ $1 == fake && $2 == 'bash -s' ]] || exit 92
        exec bash -s ;;
    busctl)
        case ${!#} in
            KillUserProcesses) echo "b ${KILL:-true}" ;;
            KillOnlyUsers) echo "${ONLY:-as 0}" ;;
            KillExcludeUsers) echo "${EXCLUDE:-as 0}" ;;
        esac ;;
    sudo)
        if [[ $1 == -n ]]; then shift; fi
        case $1 in
            -l)
                [[ $2 == -- && $3 == systemd-run && $4 == --scope && $5 == --quiet ]]
                [[ ${FAIL:-} != denied && ${FAIL:-} != permission ]] ;;
            kill|chown|chmod) exit 0 ;;
            cp) shift; [[ $2 == "$HOME/"* && $3 == "$HOME/"* ]]; exec cp "$@" ;;
            systemctl|systemd-run|./blade) exec "$@" ;;
            *) exit 99 ;;
        esac ;;
    systemd-run)
        [[ $1 == --scope && $2 == --quiet && $* != *--on-active* ]]
        [[ ${FAIL:-} != denied && ${FAIL:-} != launch ]] || exit 1
        shift 2
        if [[ $1 == -- ]]; then shift; fi
        case $1 in
            setpriv)
                [[ $2 == --reuid="$EUID" && $3 == --regid="$(id -g)" && $4 == --init-groups && $5 == -- ]]
                shift 5
                exec "$@" ;;
            ./blade|bash) exec "$@" ;;
            *) exit 98 ;;
        esac ;;
    systemctl)
        case $1 in
            show) [[ ${FAIL:-} != denied ]] ;;
            list-units) echo 'tenant-a loaded'; echo 'tenant-b loaded' ;;
        esac ;;
    blade)
        [[ ${FAIL:-} != create ]] || exit 1
        echo '{"code":200,"success":true,"result":"abcdef0123456789"}' ;;
    pgrep) echo "${TEST_PID:-4422}" ;;
    sleep)
        case $1 in
            3) : ;;
            31|60|120) /bin/sleep 2 ;;
            *) /bin/sleep "$1" ;;
        esac ;;
    *) exit 99 ;;
esac
FAKE
for i in ssh sudo busctl systemd-run systemctl setpriv pgrep sleep; do cp bin/fake "bin/$i"; done
cp bin/fake blade
chmod +x bin/* blade
CHAOS_LIB_DIR=$root/lib
CHAOS_OPERATION_ID=0123456789abcdef0123456789abcdef
SSH_OPTS=(-q)
source "$root/lib/ssh.sh"
source "$root/nemesis/blade.sh"
source "$root/nemesis/proc.sh"
source "$root/nemesis/disk.sh"
source "$root/nemesis/systemd.sh"
ssh() { [[ $1 == -q && $2 == fake ]] || exit 91; bash -c "$3"; }
chaos_term_remote_cmd() { :; }
chaos_log_remote_script() { :; }
log_chaos_apply() { :; }
reject() { if "$@"; then echo "Неожиданный успех: $*" >&2; exit 1; fi; }
create() { _blade_create fake 'create cpu load --timeout 12'; }
BLADE_REMOTE='cd && sudo ./blade'
CHAOS_BACKGROUND_MODE=auto
[[ $(create) == *'"success":true'* ]]
grep -q '^systemd-run --scope --quiet ./blade create cpu load --timeout 12' events
if (( EUID != 0 )); then
    grep -q '^sudo -n -l -- systemd-run --scope --quiet ./blade create cpu load --timeout 12$' events
    FAIL=permission reject create
fi
: >events
FAIL=create reject create
[[ $(grep -c '^blade ' events) == 1 ]]
: >events
FAIL=denied reject create
CHAOS_BACKGROUND_MODE=systemd FAIL=denied KILL=false reject create
CHAOS_BACKGROUND_MODE=nohup reject create
CHAOS_BACKGROUND_MODE=unknown reject create
! grep -q '^blade ' events || exit 1
FAIL=denied KILL=false create >/dev/null
ONLY='as 1 "other"' CHAOS_BACKGROUND_MODE=nohup create >/dev/null
EXCLUDE='as 1 "operator"' FAIL=denied create >/dev/null
[[ $(grep -c '^blade ' events) == 3 ]]
BLADE_REMOTE='cd && sudo -n systemd-run --scope --quiet ./blade'
create >/dev/null
! grep -q 'systemd-run .*systemd-run' events || exit 1

wait_for() {
    for _ in {1..100}; do
        if [[ $(grep -Fc "$1" events) -ge ${2:-1} ]]; then return; fi
        /bin/sleep 0.05
    done
    cat events >&2
    exit 1
}

state=$HOME/.local/state/chaos-md
: >events
FAIL=launch reject nemesis_proc_freeze_apply fake 31
! grep -q 'kill -STOP' events || exit 1
nemesis_proc_freeze_apply fake 31
grep -q '^systemd-run --scope --quiet -- .*bash -s' events
if (( EUID != 0 )); then
    grep -Fqx "sudo -n -l -- $(grep '^systemd-run ' events | tail -1)" events
fi
grep -q 'sudo kill -STOP 4422' events
first=$(<"$state/freeze/current")
other=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
CHAOS_OPERATION_ID=$other reject nemesis_proc_freeze_apply fake 31
CHAOS_OPERATION_ID=$other nemesis_proc_freeze_teardown fake
CHAOS_RUN_ID=$other reject nemesis_proc_freeze_apply fake 31
CHAOS_RUN_ID=$other nemesis_proc_freeze_teardown fake
[[ $(<"$state/freeze/current") == "$first" ]]
! grep -q 'kill -CONT' events || exit 1
TEST_PID=5555 MODE_TEARDOWN=true CHAOS_OPERATION_EXPLICIT=true CHAOS_RUN_ID=$other nemesis_proc_freeze_teardown fake
[[ ! -e $state/freeze/current ]]
grep -q 'kill -CONT 4422' events

# Отменённый процесс ещё спит. Повторный запуск с тем же --operation
# не должен исполнить новый обработчик в старый срок.
: >events
CHAOS_BACKGROUND_MODE=nohup KILL=false nemesis_proc_freeze_apply fake 1
nemesis_proc_freeze_teardown fake
CHAOS_BACKGROUND_MODE=nohup KILL=false nemesis_proc_freeze_apply fake 4
/bin/sleep 1.4
[[ -s $state/freeze/current ]]
[[ $(grep -c 'kill -CONT' events) == 1 ]]
wait_for 'sudo -n kill -CONT 4422' 2
[[ $(grep -c 'kill -CONT' events) == 2 ]]

YDBD_TENANT_SERVICES=(tenant-a tenant-b)
YDBD_STORAGE_SERVICE=storage
: >events
FAIL=denied reject nemesis_systemd_stop_apply fake 60
! grep -q '^systemctl stop' events || exit 1
nemesis_systemd_stop_apply fake 1
wait_for 'systemctl start tenant-a tenant-b'
[[ ! -e $state/services/current ]] || nemesis_systemd_stop_teardown fake
: >events
nemesis_systemd_stop_apply fake 60
YDBD_TENANT_SERVICES=(other-tenant)
YDBD_STORAGE_SERVICE=other-storage nemesis_systemd_stop_teardown fake
grep -q '^systemctl start storage$' events
grep -q '^systemctl start tenant-a tenant-b$' events

TIMEOUT=120 BACKUP_FILE='backup dir/file' YDBD_BIN=$HOME/db
DIST_NAME=upgrade.tar YDBD_TENANT_UNIT_GLOB='tenant-*'
mkdir -p pkg/bin
echo new > pkg/bin/ydbd
tar -cf upgrade.tar pkg/bin/ydbd
echo original > db
nemesis_systemd_upgrade fake apply pkg/bin/ydbd
[[ $(<db) == new && $(<"$BACKUP_FILE") == original ]]
CHAOS_OPERATION_ID=$other reject nemesis_systemd_upgrade fake apply pkg/bin/ydbd
[[ $(<"$BACKUP_FILE") == original ]]
nemesis_systemd_upgrade fake restore
[[ $(<db) == original && ! -e $state/upgrade/current ]]

cp -R "$root/lib" "$root/nemesis" "$root/scenarios" .
cat >env.sh <<'ENV'
SINGLE_HOST=fake
SSH_OPTS=()
DEFAULT_CPU_PERCENT=40
DEFAULT_BLADE_TIMEOUT=15
LOG_DIR=$PWD/logs
GRAFANA_URL=''
BLADE_REMOTE='cd && sudo ./blade'
ENV
cat >nemesis/disk.sh <<'STUB'
nemesis_disk_apply() { echo apply >> "$HOME/order"; }
nemesis_disk_teardown() { echo restore >> "$HOME/order"; [[ ${FAIL:-} != label ]]; }
STUB
echo 'nemesis_proc_ydbd_restart() { echo restart >> "$HOME/order"; }' >> nemesis/proc.sh
FAIL=label reject bash scenarios/disk/disk-fail.sh -1 -t 1 --restart-mode storage
[[ $(<order) == $'apply\nrestart\nrestore' ]]
: >order
bash scenarios/disk/disk-fail.sh -1 -t 1 --restart-mode storage
[[ $(<order) == $'apply\nrestart\nrestore\nrestart' ]]

: >events
FAIL=denied reject bash scenarios/resource/mem-load.sh -1 -t 1
[[ ! -e logs/02-mem-load.fake.ram && ! -e logs/02-mem-load.fake.cache ]]
! grep -q '^blade ' events || exit 1
bash scenarios/resource/cpu-load.sh -1 -t 1
bash scenarios/resource/mem-load.sh -1 -t 1
for state in 01-cpu-load.fake.uid 02-mem-load.fake.ram 02-mem-load.fake.cache; do
    [[ $(<"logs/$state") == abcdef0123456789 ]]
done
[[ $(grep -c '^systemd-run --scope --quiet ./blade create' events) == 3 ]]
echo 'background modes: ok'
