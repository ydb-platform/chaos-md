#!/usr/bin/env bash
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
BASH_BIN="${2:-bash}"
SANDBOX="$(mktemp -d)"
trap 'rm -rf "${SANDBOX}"' EXIT
mkdir -p "${SANDBOX}/lib" "${SANDBOX}/nemesis"
cp -R "${ROOT}/scenarios" "${SANDBOX}/"

SCRIPTS=(
    01-cpu-load.sh 02-mem-load.sh 03-disk-fail.sh
    04-net-delay.sh 05-net-loss.sh 06-net-drop.sh
    08-proc-freeze.sh 09-proc-kill.sh 11-dc-drop.sh
)
for script in "${SCRIPTS[@]}"; do cp "${ROOT}/${script}" "${SANDBOX}/${script}"; done
for library in operation.sh json.sh cli.sh hosts.sh util.sh test_runner.sh; do cp "${ROOT}/lib/${library}" "${SANDBOX}/lib/${library}"; done

cat > "${SANDBOX}/lib/init.sh" <<'INIT'
LOG_DIR="${SCRIPT_DIR}"
SINGLE_HOST=default-node
DC_HOSTS=(default-dc-a default-dc-b)
DC_ALT_HOSTS=(default-alt)
CLUSTER_HOSTS=(default-node default-dc-a default-dc-b default-alt)
DEFAULT_CPU_PERCENT=50
DEFAULT_BLADE_TIMEOUT=60
DEFAULT_NET_DELAY=50
DEFAULT_NET_LOSS=10
YDB_PORTS=2135
source "${SCRIPT_DIR}/lib/operation.sh"
source "${SCRIPT_DIR}/lib/json.sh"
source "${SCRIPT_DIR}/lib/cli.sh"
source "${SCRIPT_DIR}/lib/hosts.sh"
source "${SCRIPT_DIR}/lib/util.sh"
source "${SCRIPT_DIR}/lib/test_runner.sh"
log() { :; }
log_tl() { :; }
log_wait_sec() { :; }
chaos_announce() { :; }
chaos_wait_with_timer() { :; }
chaos_log_script_start() { :; }
chaos_log_script_end() { local rc=$?; chaos_json_exit_trap "${rc}" || true; return "${rc}"; }
record_hosts() { printf '%s\n' "$@" >> "${TEST_CALLS}"; }
INIT
cat > "${SANDBOX}/nemesis/blade.sh" <<'NEMESIS'
nemesis_blade_destroy_all() { shift; record_hosts "$@"; }
NEMESIS
cat > "${SANDBOX}/nemesis/tc.sh" <<'NEMESIS'
nemesis_tc_teardown_all() { record_hosts "$@"; }
NEMESIS
cat > "${SANDBOX}/nemesis/iptables.sh" <<'NEMESIS'
nemesis_iptables_teardown_all() { record_hosts "$@"; }
nemesis_iptables_apply_all() { record_hosts "$@"; }
nemesis_iptables_check() { record_hosts "$1"; }
NEMESIS
cat > "${SANDBOX}/nemesis/disk.sh" <<'NEMESIS'
nemesis_disk_teardown() { record_hosts "$1"; }
nemesis_disk_apply() { record_hosts "$1"; }
nemesis_pdisk() { printf '%s %s %s\n' "$1" "$2" "$3" >> "$TEST_CALLS"; }
NEMESIS
cat > "${SANDBOX}/nemesis/proc.sh" <<'NEMESIS'
nemesis_proc_freeze_teardown() { record_hosts "$1"; }
nemesis_proc_ydbd_restart() { record_hosts "$1"; }
NEMESIS

CALLS="${SANDBOX}/calls"
export TEST_CALLS="${CALLS}"
export CHAOS_DISK_RESTART_STORAGE=false

for script in "${SCRIPTS[@]}"; do
    : > "${CALLS}"
    "${BASH_BIN}" "${SANDBOX}/${script}" --teardown --hosts selected-a,selected-b
    if [[ "${script}" == "02-mem-load.sh" ]]; then
        EXPECTED=$'selected-a\nselected-a\nselected-b\nselected-b'
    else
        EXPECTED=$'selected-a\nselected-b'
    fi
    ACTUAL="$(sort "${CALLS}")"
    [[ "${ACTUAL}" == "${EXPECTED}" ]] || {
        echo "${script}: unexpected targets" >&2
        cat "${CALLS}" >&2
        exit 1
    }
    printf '%s: explicit cleanup targets passed\n' "${script}"
done

: > "${CALLS}"
"${BASH_BIN}" "${SANDBOX}/03-disk-fail.sh" --hosts selected-a
[[ "$(cat "${CALLS}")" == "selected-a" ]] || { cat "${CALLS}" >&2; exit 1; }
printf '03-disk-fail.sh: explicit apply target passed\n'

: > "${CALLS}"
JSON_OUTPUT="$("${BASH_BIN}" "${SANDBOX}/06-net-drop.sh" --teardown --hosts selected-a --json 2>/dev/null)"
[[ "${JSON_OUTPUT}" == *'"test":"06-net-drop"'* ]]
[[ "${JSON_OUTPUT}" == *'"action":"teardown"'* ]]
[[ "${JSON_OUTPUT}" == *'"event":"complete"'* ]]
[[ "${JSON_OUTPUT}" == *'"result":"command_succeeded"'* ]]
printf '06-net-drop.sh: JSON Lines completion passed\n'

for mode in -C -D; do
    for spec in '06-net-drop.sh' 'scenarios/network/net-drop.sh -1' 'scenarios/network/net-drop.sh -4' '11-dc-drop.sh'; do
        read -r -a args <<< "$spec"
        : > "$CALLS"
        "$BASH_BIN" "${SANDBOX}/${args[0]}" "${args[@]:1}" "$mode"
        case "$spec" in
            *-4|11-*) expected=$'default-dc-a\ndefault-dc-b' ;;
            *) expected=default-node ;;
        esac
        [[ $(sort "$CALLS") == "$expected" ]] || { cat "$CALLS"; exit 1; }
    done
done
for flag in -1 -4; do
    : > "$CALLS"
    "$BASH_BIN" "$SANDBOX/scenarios/network/net-drop.sh" "$flag" --drop -t 1
    expected=$'default-node\ndefault-node'
    if [[ "$flag" == -4 ]]; then expected=$'default-dc-a\ndefault-dc-a\ndefault-dc-b\ndefault-dc-b'; fi
    [[ $(sort "$CALLS") == "$expected" ]]
done
: > "$CALLS"
if "$BASH_BIN" "$SANDBOX/scenarios/network/net-drop.sh" -1 -4 2>/dev/null; then exit 1; fi
[[ ! -s "$CALLS" ]]

op=1234567890abcdef1234567890abcdef
: > "$CALLS"
CHAOS_DISK_RESTART_MODE=none "${BASH_BIN}" "${SANDBOX}/03-disk-fail.sh" --hosts selected-a --operation "$op" --restart-mode pdisk
[[ "$(cat "$CALLS")" == "$(printf 'selected-a apply %s\nselected-a restore %s' "$op" "$op")" ]]
: > "$CALLS"
printf '%s\n' "$op" > "$SANDBOX/03-disk-fail.selected-a.pdisk"
"${BASH_BIN}" "${SANDBOX}/03-disk-fail.sh" --hosts selected-a -D
[[ "$(cat "$CALLS")" == "selected-a restore $op" ]]
[[ ! -e "$SANDBOX/03-disk-fail.selected-a.pdisk" ]]
: > "$CALLS"
CHAOS_DISK_RESTART_MODE=pdisk "${BASH_BIN}" "${SANDBOX}/03-disk-fail.sh" --hosts selected-a --no-restart
[[ "$(cat "$CALLS")" == selected-a ]]
: > "$CALLS"
if "${BASH_BIN}" "${SANDBOX}/03-disk-fail.sh" --hosts selected-a --restart-mode unknown; then exit 1; fi
[[ ! -s "$CALLS" ]]
printf '03-disk-fail.sh: restart mode, precedence and saved recovery passed\n'

# Для обновления и отката должен использоваться один и тот же явный хост.
cat > "$SANDBOX/nemesis/systemd.sh" <<'STUB'
SSH_OPTS=()
chaos_term_remote_cmd() { :; }
ssh() {
    [[ $1 == selected-a ]] || return 1
    case $2 in
        *wc*) echo 0 ;;
        *tar*) echo pkg/bin/ydbd ;;
        *) return 1 ;;
    esac
}
nemesis_systemd_upgrade() { record_hosts "$1 $2"; }
STUB
: > "$SANDBOX/upgrade.tar"
: > "$CALLS"
upgrade="$SANDBOX/scenarios/maintenance/rolling-upgrade.sh"
"$BASH_BIN" "$upgrade" --hosts selected-a -f "$SANDBOX/upgrade.tar"
"$BASH_BIN" "$upgrade" --hosts selected-a -D
[[ $(<"$CALLS") == $'selected-a apply\nselected-a restore\nselected-a restore' ]]
if "$BASH_BIN" "$upgrade" --hosts selected-a,selected-b -D; then exit 1; fi
printf 'rolling-upgrade: explicit target passed\n'
