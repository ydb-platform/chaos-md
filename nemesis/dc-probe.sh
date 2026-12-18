#!/usr/bin/env bash
# Контроль одного заранее указанного порта YDB с представителя каждого ЦОД.
set -euo pipefail
stage=$1 port=$2 source_host=$3 workload=$4 third=$7
shift 4
rc=0
for peer in "$@"; do
    [[ $peer != "$source_host" ]] || continue
    expected=0
    if [[ $stage == isolated && $peer != "$third" && $source_host != "$third" ]]; then expected=124; fi
    result=0
    timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$peer" "$port" || result=$?
    printf '%s: %s -> %s:%s, код %s, ожидался %s\n' "$stage" "$source_host" "$peer" "$port" "$result" "$expected"
    # Ошибка разрешения имени, отказ приложения и отсутствие timeout не доказывают DROP.
    if [[ $result != "$expected" ]]; then rc=1; fi
done
if [[ -n $workload ]]; then
    timeout -k 2 15 "$workload" "$stage" "$source_host" || rc=1
else
    echo "$source_host: проверена только связность TCP, чтение и запись не проверялись"
fi
exit "$rc"
