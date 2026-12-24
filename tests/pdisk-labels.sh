#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
source "$root/nemesis/disk.sh"
mkdir -p "$root/out"
tmp=$(mktemp -d "$root/out/pdisk-labels.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"

# Вместо устройств используем файлы, а ссылки проверяем настоящие.
lsblk() { cat "$3"; }
fail() { echo "$*" >&2; exit 1; }
reject() {
    if (pdisk_check_labels disk normal "$1") 2>error; then
        echo "Неожиданный допуск: $1" >&2
        exit 1
    fi
    grep -Fq "$2" error
}

echo normal >disk
echo other >second
pdisk_check_labels disk normal unused
ln -s disk leftover
pdisk_check_labels disk normal leftover
ln -s second occupied
ln -s missing broken
reject occupied CHAOS_DISK_LABEL_CHAOS
reject broken CHAOS_DISK_LABEL_CHAOS
reject normal 'должны различаться'
echo leftover >disk
reject leftover 'нет рабочей метки'
echo 'PDisk labels: ok'
