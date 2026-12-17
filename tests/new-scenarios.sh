#!/usr/bin/env bash
# Локальная проверка управляющих сценариев и удалённого таймера с подменой SSH.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$root/out"
tmp=$(mktemp -d "$root/out/scenarios.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir -p bin scenarios/{disk,network,maintenance}
cp -R "$root/lib" "$root/nemesis" .
disk=scenarios/disk/disk-replace-smaller.sh
partition=scenarios/network/dc-partition.sh
rolling=scenarios/maintenance/storage-rolling-restart.sh
for script in "$disk" "$partition" "$rolling"; do cp "$root/$script" "$script"; done
export TRACE="$tmp/events" PATH="$tmp/bin:$PATH"

cat > env.sh <<'ENV'
LOG_DIR="$PWD/logs"
GRAFANA_URL=""
SSH_OPTS=(-q)
DC_HOSTS=(a b)
DC_ALT_HOSTS=(c d)
SINGLE_HOST=a
DEFAULT_DISK_DEVICE=vdb
CHAOS_DISK_LABEL_NORMAL=storage
CHAOS_SMALL_DISK_HOOK="$PWD/bin/hook"
CHAOS_DC_PARTITION_HOOK=builtin
CHAOS_DC_THIRD_HOST=e
CHAOS_DC_PROBE_PORT=2135
CHAOS_DC_WORKLOAD_HOOK="$PWD/bin/hook"
CHAOS_STORAGE_HEALTH_HOOK="$PWD/bin/hook"
CHAOS_STORAGE_ROLLING_HOSTS=(b c)
YDBD_STORAGE_SERVICE=ydbd-storage.service
YDB_PORTS=2135,31000:32000
ENV
cat > bin/ssh <<'FAKE'
#!/usr/bin/env bash
set -eu
while [[ "$1" == -o ]]; do shift 2; done
[[ "$1" == -q ]]
export SERVER=$2
printf '%s ssh %s\n' "$SERVER" "$3" >> "$TRACE"
exec bash -c "$3"
FAKE
cat > bin/fake <<'FAKE'
#!/usr/bin/env bash
set -eu
name=${0##*/}
echo "$SERVER $name $*" >> "$TRACE"
case "$name" in
    hook) [[ "${FAIL:-}" != "$SERVER-$1" ]] ;;
    loginctl) echo yes ;;
    systemd-run) [[ "${FAIL:-}" != timer ]] ;;
    timeout)
        if [[ "$2" == bash && "$3" == -c ]]; then
            [[ "${FAIL:-}" != third || "$6" != e ]] || exit 1
            if [[ -e "$FAKE_STATE/blocked" && "$SERVER" != e && "$6" != e && "${FAIL:-}" != bypass ]]; then exit 124; fi
        else
            shift 3
            exec "$@"
        fi ;;
    getent) case "$2" in c) echo '192.0.2.3 STREAM c';; d) echo '192.0.2.4 STREAM d';; *) exit 1;; esac ;;
    sudo)
        case "$*" in
            '-n nft -c -f -') cat >/dev/null ;;
            '-n nft -f -') cat >> "$TRACE"; touch "$FAKE_STATE/blocked"; [[ "${FAIL:-}" != "$SERVER-apply" ]] ;;
            '-n nft delete table '*) rm -f "$FAKE_STATE/blocked" ;;
            '-n nft list tables') echo "table inet chaos_$op" ;;
        esac ;;
esac
FAKE
export FAKE_STATE="$tmp"
for bin in ssh hook getent systemd-run systemctl loginctl sudo sleep timeout; do
    [[ "$bin" == ssh ]] || cp bin/fake bin/"$bin"
    chmod +x bin/"$bin"
done
printf '#!/bin/sh\nexit 0\n' > bin/sleep
export op=0123456789abcdef0123456789abcdef
ok() { bash "$@" > output 2>&1 || { cat output; exit 1; }; }
reject() { if bash "$@" > output 2>&1; then echo "Принята команда: $*"; exit 1; fi; }
ok "$disk" -1 -N
ok "$partition" -4 -N
ok "$rolling" -1 -N
reject "$disk" -1 --hosts first,second
reject "$partition" -4 --hosts first
reject "$rolling" -1 -H another
reject "$disk" -1 -t 0
[[ ! -e "$TRACE" ]]

ok "$disk" -1 --operation "$op" -t 2
grep -q "systemd-run .*--on-active=62s .*restore $op" "$TRACE"
[[ "$(awk '$2=="hook"{print $3}' "$TRACE")" == $'check\napply\nverify\nrestore' ]]
: > "$TRACE"
FAIL=timer reject "$disk" -1
! grep -q ' hook apply' "$TRACE" || exit 1
FAIL=a-restore reject "$disk" -1 --operation "$op"
[[ -s logs/disk-replace-smaller.active ]]
reject "$disk" -D --operation 1123456789abcdef0123456789abcdef
ok "$disk" -D --operation "$op"
[[ ! -e logs/disk-replace-smaller.active ]]

: > "$TRACE"
ok "$partition" -4 --operation "$op"
[[ "$(grep -c ' rule inet .*incoming ip saddr { 192.0.2.3,192.0.2.4 }' "$TRACE")" == 4 ]]
[[ "$(grep -c ' rule inet .*outgoing ip daddr { 192.0.2.3,192.0.2.4 }' "$TRACE")" == 4 ]]
[[ "$(grep -c "sudo -n nft delete table inet chaos_$op$" "$TRACE")" == 4 ]]
[[ $(grep -c ' timeout 3 bash' "$TRACE") == 18 ]]
[[ $(grep -Ec ' hook (baseline|isolated|restored) ' "$TRACE") == 9 ]]
: > "$TRACE"
FAIL=third reject "$partition" -4
! grep -q 'sudo -n nft -f' "$TRACE" || exit 1
FAIL=bypass reject "$partition" -4
[[ ! -e "$tmp/blocked" ]]
FAIL=a-isolated reject "$partition" -4
[[ ! -e "$tmp/blocked" ]]
: > "$TRACE"
FAIL=b-apply reject "$partition" -4 --operation "$op"
grep -q "a sudo -n nft delete table inet chaos_$op" "$TRACE"
grep -q "b sudo -n nft delete table inet chaos_$op" "$TRACE"

: > "$TRACE"
ok "$rolling" -1
[[ "$(awk '$2=="sudo"{print $1,$3,$4,$5,$6}' "$TRACE")" == $'b -n systemctl restart ydbd-storage.service\nc -n systemctl restart ydbd-storage.service' ]]
: > "$TRACE"
FAIL=b-wait reject "$rolling" -1
! grep -q 'c sudo' "$TRACE" || exit 1
: > "$TRACE"
ok "$rolling" -D
ok "$rolling" -C
ok "$partition" -C
ok "$disk" -C
! grep -Eq 'sudo -n (systemctl restart|nft -f)| systemd-run ' "$TRACE" || exit 1
: > "$TRACE"
cat >> env.sh <<'ENV'
CHAOS_SMALL_DISK_HOOK=""
DC_ALT_HOSTS=(b d)
CHAOS_STORAGE_ROLLING_HOSTS=(a a)
ENV
reject "$disk" -1
reject "$partition" -4
reject "$rolling" -1
[[ ! -s "$TRACE" ]]
echo 'Новые сценарии: проверки пройдены'
