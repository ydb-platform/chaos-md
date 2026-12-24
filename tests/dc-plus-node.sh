#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="$(mktemp -d)"
trap 'rm -rf "${LOG_DIR}"' EXIT
source "${ROOT}/lib/hosts.sh"
source "${ROOT}/lib/util.sh"
CHAOS_LIB_DIR="$ROOT/lib"
source "$ROOT/lib/ssh.sh"

EXPLICIT_HOSTS=()
DC_HOSTS=(dc1-a dc1-b proxy)
DC_ALT_HOSTS=(dc2-a dc2-b)
chaos_resolve_dc_plus_node
[[ "${TARGET_HOSTS[*]}" == 'dc1-a dc1-b proxy dc2-a' && "${SCOPE_LABEL}" == dc_plus_node ]]
chaos_resolve_dc_plus_node dc2-b
[[ "${TARGET_HOSTS[*]}" == 'dc1-a dc1-b proxy dc2-b' ]]
if chaos_resolve_dc_plus_node dc1-b 2>/dev/null; then echo 'node from DC_HOSTS accepted' >&2; exit 1; fi
DC_ALT_HOSTS=()
if chaos_resolve_dc_plus_node 2>/dev/null; then echo 'missing second DC node accepted' >&2; exit 1; fi
EXPLICIT_HOSTS=(x y)
chaos_resolve_dc_plus_node
[[ "${TARGET_HOSTS[*]}" == 'x y' && "${SCOPE_LABEL}" == explicit ]]
printf 'dc+node selection passed\n'

TEST_NAME=13-test
SSH_OPTS=()
RESTARTED="${LOG_DIR}/restarted"
log() { :; }
log_chaos_apply() { :; }
chaos_term_remote_cmd() { :; }
chaos_log_remote_script() { :; }
ssh() {
    local host="$1"; shift
    if [[ "${host}" == proxy ]]; then echo PROC_ABSENT; else echo PROC_KILLED; fi
}
source "${ROOT}/nemesis/proc.sh"
nemesis_proc_ydbd_restart() { echo "$1" >> "${RESTARTED}"; }
parallel_for_hosts nemesis_proc_kill_present dc1-a proxy dc2-a --
[[ -f "${LOG_DIR}/13-test.dc1-a.killed" && -f "${LOG_DIR}/13-test.dc2-a.killed" && ! -e "${LOG_DIR}/13-test.proxy.killed" ]]
nemesis_proc_restart_killed
[[ "$(sort "${RESTARTED}" | tr '\n' ' ')" == 'dc1-a dc2-a ' ]]
compgen -G "${LOG_DIR}/13-test.*.killed" >/dev/null && { echo 'state files left' >&2; exit 1; }
printf 'dc+node kill passed\n'

nemesis_proc_ydbd_restart() { [[ "$1" != dc2-a ]]; }
touch "${LOG_DIR}/13-test.dc1-a.killed" "${LOG_DIR}/13-test.dc2-a.killed"
if nemesis_proc_restart_killed; then echo 'failed restart reported as success' >&2; exit 1; fi
[[ ! -e "${LOG_DIR}/13-test.dc1-a.killed" && -f "${LOG_DIR}/13-test.dc2-a.killed" ]]
rm -f "${LOG_DIR}/13-test.dc2-a.killed"
printf 'failed restart keeps state passed\n'

source "${ROOT}/nemesis/proc.sh"
sleep() { :; }
CALLS="${LOG_DIR}/calls"
ssh() {
    local host="$1" n
    n=$(( $(cat "${CALLS}" 2>/dev/null || echo 0) + 1 )); echo "${n}" > "${CALLS}"
    (( n < 3 )) && return 255
    case "${host}" in
        up) echo PROC_PIDS=4242 ;;
        *) echo PROC_PIDS=none ;;
    esac
}
PROC_RESTART_CMD='start-db'
nemesis_proc_ydbd_restart up
[[ "$(cat "${CALLS}")" == 3 ]]
rm -f "${CALLS}"
if nemesis_proc_ydbd_restart down; then echo 'missing process after restart accepted' >&2; exit 1; fi
rm -f "${CALLS}"
ssh() { return 255; }
if nemesis_proc_kill_present h 2>/dev/null; then echo 'ssh failure on kill accepted' >&2; exit 1; fi
printf 'ssh retry passed\n'

unset PROC_RESTART_CMD
YDBD_STORAGE_SERVICE=storage.service
touch "${LOG_DIR}/13-test.dc1-a.killed"
if nemesis_proc_restart_killed; then echo 'failed systemd restart accepted' >&2; exit 1; fi
[[ -f "${LOG_DIR}/13-test.dc1-a.killed" ]]
printf 'systemd failure keeps state passed\n'
