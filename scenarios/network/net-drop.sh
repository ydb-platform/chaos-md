#!/usr/bin/env bash
# Блокировка портов YDB на узле или в ЦОД.

set -euo pipefail
TEST_NAME="06-net-drop"
TEST_SCOPE="either"
if [[ "${0##*/}" == 11-dc-drop.sh ]]; then
    TEST_NAME="11-dc-drop"
    TEST_SCOPE="dc"
fi
CHAOS_RESOURCE_EVIDENCE_FAMILY="iptables"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${SCRIPT_DIR}/lib/init.sh"
source "${SCRIPT_DIR}/nemesis/iptables.sh"

TEST_DESC="Блокировка портов YDB. По умолчанию REJECT (TCP RST), --drop переключает на DROP."

IPT_TARGET="REJECT"

chaos_usage_extra() {
    cat <<EOF
      --drop            DROP вместо REJECT (тихие потери, соединение висит до таймаута)
EOF
}
chaos_usage_examples() {
    if [[ "$TEST_SCOPE" == either ]]; then
        echo "  $(basename "$0") -1 -t 600"
    fi
    cat <<EOF
  $(basename "$0") -4 --drop -t 600
  $(basename "$0") -4 -C
  $(basename "$0") -4 -D
EOF
}

chaos_parse_common "$@"
i=0; while (( i < ${#CHAOS_REMAINING_ARGS[@]} )); do
    case "${CHAOS_REMAINING_ARGS[i]}" in
        --drop) IPT_TARGET="DROP"; ((i+=1)) ;;
        *) echo "Неизвестный параметр: ${CHAOS_REMAINING_ARGS[i]}" >&2; chaos_usage >&2; exit 1 ;;
    esac
done

if [[ "$SCOPE_DC_ALT" == true ]]; then
    echo "Для сетевой изоляции доступны -1 и -4." >&2
    exit 1
fi
if [[ "$SCOPE_SINGLE" == false && "$SCOPE_DC" == false ]]; then
    # Без ключа сохраняем область снятия прежней команды, а не весь кластер.
    if [[ "$MODE_TEARDOWN" == true ]]; then
        if [[ "$TEST_SCOPE" == dc ]]; then SCOPE_DC=true; else SCOPE_SINGLE=true; fi
    elif [[ "$MODE_CHECK" == true && "$TEST_SCOPE" == dc && "$CHECK_HOST_EXPLICIT" != true ]]; then
        SCOPE_DC=true
    fi
fi
if [[ "${MODE_CHECK}" == true ]]; then
    if [[ "$SCOPE_SINGLE" == true || "$SCOPE_DC" == true ]]; then chaos_require_scope; fi
    chaos_run_checks nemesis_iptables_check
    exit 0
fi

chaos_require_scope || { chaos_usage >&2; exit 1; }
chaos_resolve_targets
[[ -n "${TARGET_HOSTS[*]:-}" ]] || { echo "Не выбраны узлы для изоляции" >&2; exit 1; }
chaos_log_script_start
trap 'chaos_log_script_end' EXIT
if [[ "${MODE_TEARDOWN}" == true ]]; then
    nemesis_iptables_teardown_all "${TARGET_HOSTS[@]}"
    log_tl "CHAOS_CANCEL" "net ${IPT_TARGET}  scope=${SCOPE_LABEL}  hosts=${#TARGET_HOSTS[@]}"
    exit 0
fi

chaos_announce "target=${IPT_TARGET}  ports=${YDB_PORTS}  timeout=${TIMEOUT}s  scope=${SCOPE_LABEL}"

chaos_run_window "net ${IPT_TARGET}" \
    nemesis_iptables_apply_all \
    nemesis_iptables_teardown_all
