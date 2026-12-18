#!/usr/bin/env bash
# Контракт каталога, описаний и совместимых точек входа. Без env.sh пользователя и без SSH.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp -R "$ROOT/lib" "$ROOT/nemesis" "$ROOT/scenarios" "$TMP/"
cp "$ROOT"/[0-9][0-9]-*.sh "$TMP/"
cp "$ROOT/env.example.sh" "$TMP/env.sh"
mkdir "$TMP/bin"
for cmd in curl ssh scp; do
    printf '#!/usr/bin/env bash\ntouch "%s/network"\nexit 1\n' "$TMP" > "$TMP/bin/$cmd"
    chmod +x "$TMP/bin/$cmd"
done
export PATH="$TMP/bin:$PATH"

sections="$(sed -n '/^```markdown$/,/^```$/p' "$ROOT/docs/README.md" | grep '^## ')"
[[ -n "$sections" ]]
while IFS=$'\t' read -r id group legacy rest; do
    [[ -z "$id" || "$id" == '#'* ]] && continue
    [[ "$id" == id && "$group" == group ]] && continue
    script="scenarios/$group/$id.sh"
    [[ -x "$TMP/$script" && -f "$ROOT/docs/$id.md" ]]
    grep -Fq "(../$script)" "$ROOT/docs/README.md"
    [[ "$(grep '^## ' "$ROOT/docs/$id.md")" == "$sections" ]] || {
        printf 'Нарушена структура docs/%s.md\n' "$id" >&2
        exit 1
    }
    "$TMP/$script" --help > "$TMP/help"
    if [[ "$legacy" != "-" ]]; then
        "$TMP/$legacy-$id.sh" --help > "$TMP/legacy"
        cmp "$TMP/legacy" "$TMP/help"
        grep -Fq "TEST_NAME=\"$legacy-$id\"" "$TMP/$script"
    fi
    echo "$id: ok"
done < "$ROOT/catalog.tsv"

mkdir -p "$TMP/logs"
touch "$TMP/logs/13-dc-plus-node-kill.selected-node.killed"
"$TMP/13-dc-plus-node-kill.sh" --dry-run -D >/dev/null 2>&1
[[ -f "$TMP/logs/13-dc-plus-node-kill.selected-node.killed" ]]
if "$TMP/13-dc-plus-node-kill.sh" -t 1 >/dev/null 2>&1; then
    echo "Новая операция принята при незакрытом отказе" >&2
    exit 1
fi
source "$TMP/lib/grafana.sh"
_grafana_id_file() { echo "$TMP/region"; }
echo 42 > "$TMP/region"
CHAOS_DRY_RUN=true
GRAFANA_URL=https://grafana.example.invalid
grafana_region_open test start
grafana_region_close test
[[ "$(cat "$TMP/region")" == 42 ]]
[[ ! -e "$TMP/network" ]]
