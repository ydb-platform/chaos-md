#!/usr/bin/env bash
# Совместимый с прежними версиями последовательный прогон. Не читает YAML.
#
# Тайминги (env override):
#   TIME_TEST       длительность одной фазы -t (default 1200)
#   TIME_WAIT       пауза перед -D (default 600)
#   TIME_WAIT_NEXT  пауза между тестами (default = TIME_TEST)
#
# RUN_DC_PLUS_NODE=1 включает дополнительный комбинированный отказ (по умолчанию выключен).
# Тест 03 (отказ диска):
#   DISK_DEVICE     блочное устройство (default из env.sh: DEFAULT_DISK_DEVICE → vdb)
#   SKIP_DISK=1     пропустить тест 03 (если диск недоступен или не нужен)

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

TIME_TEST="${TIME_TEST:-1200}"
TIME_WAIT="${TIME_WAIT:-600}"
TIME_WAIT_NEXT="${TIME_WAIT_NEXT:-$TIME_TEST}"
TIME=( -t "${TIME_TEST}" )
BLADE_TO=( -T "${TIME_TEST}" )
SKIP_DISK="${SKIP_DISK:-0}"

# Таймер ожидания, переиспользуем lib/term.sh.
# shellcheck source=lib/term.sh
source "${SCRIPT_DIR}/lib/term.sh"

_wait_destroy() {
    chaos_wait_with_timer "${TIME_WAIT}" "пауза перед -D"
}

_wait_next() {
    chaos_wait_with_timer "${TIME_WAIT_NEXT}" "пауза перед следующим тестом"
    printf '%s\n' "************************************************************************"
}

echo "run-all: TIME_TEST=${TIME_TEST} TIME_WAIT=${TIME_WAIT} TIME_WAIT_NEXT=${TIME_WAIT_NEXT}"

# 01 CPU
./scenarios/resource/cpu-load.sh -1 "${TIME[@]}" "${BLADE_TO[@]}"
./scenarios/resource/cpu-load.sh -4 "${TIME[@]}" "${BLADE_TO[@]}"
_wait_destroy
./scenarios/resource/cpu-load.sh -D
_wait_next

# 02 mem
./scenarios/resource/mem-load.sh -1 "${TIME[@]}" "${BLADE_TO[@]}"
./scenarios/resource/mem-load.sh -4 "${TIME[@]}" "${BLADE_TO[@]}"
_wait_destroy
./scenarios/resource/mem-load.sh -D
_wait_next

# 03 disk — включён в прогон, при необходимости SKIP_DISK=1
if [[ "${SKIP_DISK}" == "0" ]]; then
    _disk_args=()
    [[ -n "${DISK_DEVICE:-}" ]] && _disk_args+=(-d "${DISK_DEVICE}")
    ./scenarios/disk/disk-fail.sh -1 "${TIME[@]}" "${_disk_args[@]}"
    _wait_next
else
    echo "run-all: пропуск 03 (SKIP_DISK=1)" >&2
fi

# 04 delay
./scenarios/network/net-delay.sh -1 "${TIME[@]}"
./scenarios/network/net-delay.sh -4 "${TIME[@]}"
_wait_destroy
./scenarios/network/net-delay.sh -D
_wait_next

# 05 loss
./scenarios/network/net-loss.sh -1 "${TIME[@]}"
./scenarios/network/net-loss.sh -4 "${TIME[@]}"
_wait_destroy
./scenarios/network/net-loss.sh -D
_wait_next

# 06 drop (только нода)
./scenarios/network/net-drop.sh -1 "${TIME[@]}"
_wait_destroy
./scenarios/network/net-drop.sh -1 -D
_wait_next

# 07 bw
./scenarios/network/net-bw.sh -1 "${TIME[@]}"
./scenarios/network/net-bw.sh -4 "${TIME[@]}"
_wait_destroy
./scenarios/network/net-bw.sh -D
_wait_next

# 08 freeze
./scenarios/process/proc-freeze.sh -1 "${TIME[@]}"
_wait_next

# 09 kill (с явным рестартом storage после паузы)
./scenarios/process/proc-kill.sh -1 "${TIME[@]}" -r
_wait_next

# 10 rolling upgrade — нужен архив в dist/ или ROLLING_UPGRADE_DIST
_roll_dist=""
if [[ -n "${ROLLING_UPGRADE_DIST:-}" && -f "${ROLLING_UPGRADE_DIST}" ]]; then
    _roll_dist="${ROLLING_UPGRADE_DIST}"
elif compgen -G "${SCRIPT_DIR}/dist/"*.tar.xz >/dev/null 2>&1; then
    _roll_dist="$(compgen -G "${SCRIPT_DIR}/dist/"*.tar.xz | head -1)"
fi
if [[ -n "${_roll_dist}" ]]; then
    ./scenarios/maintenance/rolling-upgrade.sh -1 "${TIME[@]}" -f "${_roll_dist}"
else
    echo "run-all: пропуск 10 (нет архива в dist/*.tar.xz и не задан ROLLING_UPGRADE_DIST)" >&2
fi
_wait_next

# 11 dc drop
./scenarios/network/net-drop.sh -4 "${TIME[@]}"
_wait_destroy
./scenarios/network/net-drop.sh -4 -D
_wait_next

# 12 server stop
./scenarios/infrastructure/server-stop.sh -1 "${TIME[@]}"
_wait_destroy
./scenarios/infrastructure/server-stop.sh -D
if [[ "${RUN_DC_PLUS_NODE:-0}" == 1 ]]; then
    _wait_next
    ./scenarios/infrastructure/dc-plus-node-kill.sh "${TIME[@]}" -r
    _wait_destroy
    ./scenarios/infrastructure/dc-plus-node-kill.sh -D
fi

echo "run-all: завершено"
