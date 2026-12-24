#!/usr/bin/env bash
# Немезис: ChaosBlade. Один инструмент — много экспериментов.
# Конкретные blade-команды (cpu/mem/...) формируются в самих тестах.
#
# UID эксперимента сохраняется в logs/<TEST_NAME>.<host>.<suffix> (см. util.sh::state_file).
# suffix позволяет хранить несколько UID на одном хосте (например, ram + cache).
#
# Базовый API:
#   nemesis_blade_run         <host> <suffix> <blade_args...>
#   nemesis_blade_destroy     <host> <suffix>
#   nemesis_blade_destroy_all <suffix>

_blade_extract_uid() {
    sed -n 's/.*"result":"\([^"]*\)".*/\1/p'
}

# Шаблоны CLI ChaosBlade сильно зависят от сборки; при «unknown flag» задайте в env свои строки.
# Плейсхолдеры: @CPU_PERCENT@ @MEM_PERCENT@ @MEM_RATE@ @TIMEOUT@
nemesis_blade_template_expand() {
    local tpl="$1"
    tpl="${tpl//@CPU_PERCENT@/${CPU_PERCENT:-}}"
    tpl="${tpl//@MEM_PERCENT@/${MEM_PERCENT:-}}"
    tpl="${tpl//@MEM_RATE@/${MEM_RATE:-}}"
    tpl="${tpl//@TIMEOUT@/${BLADE_TIMEOUT:-}}"
    printf '%s' "${tpl}"
}

nemesis_blade_cmd_cpu_load() {
    if [[ -n "${CHAOS_BLADE_CPU_LOAD_TEMPLATE:-}" ]]; then
        nemesis_blade_template_expand "${CHAOS_BLADE_CPU_LOAD_TEMPLATE}"
        return
    fi
    printf 'create cpu load --cpu-percent %s --timeout %s' "${CPU_PERCENT}" "${BLADE_TIMEOUT}"
}

nemesis_blade_cmd_mem_ram() {
    if [[ -n "${CHAOS_BLADE_MEM_RAM_TEMPLATE:-}" ]]; then
        nemesis_blade_template_expand "${CHAOS_BLADE_MEM_RAM_TEMPLATE}"
        return
    fi
    printf 'create mem load --mode ram --mem-percent %s --rate %s --avoid-being-killed --include-buffer-cache --timeout %s' \
        "${MEM_PERCENT}" "${MEM_RATE}" "${BLADE_TIMEOUT}"
}

nemesis_blade_cmd_mem_cache() {
    if [[ -n "${CHAOS_BLADE_MEM_CACHE_TEMPLATE:-}" ]]; then
        nemesis_blade_template_expand "${CHAOS_BLADE_MEM_CACHE_TEMPLATE}"
        return
    fi
    printf 'create mem load --mode cache --mem-percent %s --avoid-being-killed --timeout %s' \
        "${MEM_PERCENT}" "${BLADE_TIMEOUT}"
}

_blade_create() {
    local host=$1 args=$2 prelude
    # Явная команда оператора (в том числе уже с --scope) остаётся без обёрток.
    if [[ $BLADE_REMOTE != 'cd && sudo ./blade' && $BLADE_REMOTE != 'cd && sudo -n ./blade' ]]; then
        echo "$host: используется своя команда BLADE_REMOTE, CHAOS_BACKGROUND_MODE не применяется" >&2
        ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$host" "$BLADE_REMOTE $args"
        return
    fi
    # Список аргументов разбирается один раз. После ошибки create не повторяем.
    prelude=$(chaos_background_script) || return 1
    ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$host" "bash -s" <<<"$prelude
set -e
cd
set -- ./blade $args
bg_select systemd-run --scope --quiet \"\$@\"
if [[ \$bg_backend == systemd ]]; then
    sudo -n systemd-run --scope --quiet \"\$@\"
else
    sudo -n \"\$@\"
fi"
}

# Запустить blade-эксперимент на хосте, сохранить UID.
nemesis_blade_run() {
    local host="$1" suffix="$2"; shift 2
    local args="$*"

    log_chaos_apply "blade ${host} [${suffix}]: ${args}"
    chaos_term_remote_cmd "ssh ${host}  blade ${args}"

    local out
    out=$(_blade_create "$host" "$args") || return 1
    log "blade ${host} [${suffix}]: ${out}"

    local uid; uid=$(echo "${out}" | _blade_extract_uid)
    if [[ -n "${uid}" ]]; then
        echo "${uid}" > "$(state_file "${host}" "${suffix}")"
        log "  UID: ${uid}"
    else
        log "  ПРЕДУПРЕЖДЕНИЕ: UID не извлечён"
    fi
}

# Status:Destroyed или неизвестный UID — воздействия нет, хвост UID можно снять.
_blade_experiment_gone() {
    local json="$1"
    [[ -z "${json}" ]] && return 1
    [[ "${json}" == *'"Status":"Destroyed"'* || "${json}" == *'"Status": "Destroyed"'* ]]
}

_blade_status_json() {
    local host="$1" uid="$2"
    ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "${host}" "${BLADE_REMOTE} status ${uid}" 2>&1
}

# Отменить эксперимент по сохранённому UID.
nemesis_blade_destroy() {
    local host="$1" suffix="${2:-uid}"
    local sf; sf="$(state_file "${host}" "${suffix}")"
    if [[ ! -f "${sf}" ]]; then
        log "blade ${host}/${suffix}: нет сохранённого UID"
        return 0
    fi
    local uid; uid=$(cat "${sf}")
    chaos_term_remote_cmd "ssh ${host}  ${BLADE_REMOTE} destroy ${uid}"

    local _bk _kl
    _bk="${BLADE_REMOTE} destroy ${uid}"
    _kl=$(chaos_remote_line_kind "${_bk}")
    case "${_kl}" in on | off) chaos_log_remote_line "${_kl}" "${_bk}" ;; *) log "  ${_bk}" ;; esac

    local out status
    out=$(ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "${host}" "${BLADE_REMOTE} destroy ${uid}" 2>&1) || true
    log "blade destroy ${host}: ${out}"
    if [[ "${out}" == *'"success":true'* || "${out}" == *'"success": true'* ]]; then
        rm -f "${sf}"
        return 0
    fi
    if ! status=$(_blade_status_json "${host}" "${uid}"); then
        log "blade destroy ${host}: status недоступен; UID сохранён"
        return 1
    fi
    if _blade_experiment_gone "${status}"; then
        log "blade ${host}: Status=Destroyed, UID снят"
        rm -f "${sf}"
        return 0
    fi
    log "blade destroy ${host}: воздействие ещё активно; UID сохранён"
    return 1
}

# Проверить и явно показать доступность узла по SSH.
_blade_check_ssh() {
    local host="$1" out
    chaos_term_remote_cmd "ssh ${host}  true  # проверка доступности SSH"
    if ! out=$(ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "${host}" true 2>&1); then
        echo "  SSH: НЕ РАБОТАЕТ. Состояние blade не проверено" >&2
        [[ -z "${out}" ]] || printf '  %s\n' "${out}" >&2
        return 1
    fi
    echo "  SSH: работает"
}

# Показать статус blade-экспериментов по сохранённым UID.
# 0 — SSH доступен и нет UID или все Destroyed; 1 — есть живой эксперимент
# или SSH/status недоступны.
nemesis_blade_check() {
    local host="${1:-${SINGLE_HOST}}"
    local rc=0
    echo "=== blade на ${host} (${TEST_NAME}) ==="
    _blade_check_ssh "${host}" || return 1
    local files=("${LOG_DIR}/${TEST_NAME}.${host}".*)
    if [[ ! -f "${files[0]:-}" ]]; then
        echo "  UID: нет сохранённых"
        echo "  ChaosBlade: состояние без локальных UID не подтверждено"
        return 0
    fi
    for f in "${files[@]}"; do
        [[ -f "${f}" ]] || continue
        local suffix="${f##*.}" uid status
        uid=$(cat "${f}")
        echo "  [${suffix}] uid=${uid}"
        chaos_term_remote_cmd "ssh ${host}  blade status ${uid}"
        if ! status=$(_blade_status_json "${host}" "${uid}"); then
            echo "  status недоступен"
            rc=1
            continue
        fi
        printf '%s\n' "${status}" | head -3
        if _blade_experiment_gone "${status}"; then
            echo "  Status=Destroyed — воздействия нет"
            continue
        fi
        echo "  воздействие ещё активно"
        rc=1
    done
    return "${rc}"
}

# Параллельно отменить все сохранённые UID текущего теста с заданным суффиксом.
nemesis_blade_destroy_all() {
    local suffix="${1:-uid}"
    [[ $# -gt 0 ]] && shift
    local allowed=() candidate include
    allowed=("$@")
    local files=("${LOG_DIR}/${TEST_NAME}".*."${suffix}")
    if [[ ! -f "${files[0]:-}" ]]; then
        log "Нет сохранённых UID (${TEST_NAME}, ${suffix})"
        return 0
    fi
    log "Отмена ${#files[@]} blade-экспериментов (${suffix})"
    local pids=() base host f
    for f in "${files[@]}"; do
        [[ -f "${f}" ]] || continue
        base="${f##*/}"; base="${base#"${TEST_NAME}."}"
        host="${base%."${suffix}"}"
        if [[ -n "${allowed[*]:-}" ]]; then
            include=false
            for candidate in "${allowed[@]}"; do
                [[ "${host}" == "${candidate}" ]] && include=true
            done
            [[ "${include}" == true ]] || continue
        fi
        nemesis_blade_destroy "${host}" "${suffix}" &
        pids+=($!)
    done
    local pid rc=0
    for pid in "${pids[@]+"${pids[@]}"}"; do wait "${pid}" || rc=1; done
    return "${rc}"
}
