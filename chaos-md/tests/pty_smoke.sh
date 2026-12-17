#!/usr/bin/env bash
# Проверяем настоящий терминал только с локальными заглушками вместо сценариев.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
bin="${1:-${CARGO_TARGET_DIR:-$root/out/target}/release/chaos-md}"
[[ "$bin" == /* ]] || bin="$PWD/$bin"
[[ -x "$bin" ]] || { echo "Не найден $bin" >&2; exit 1; }
mkdir -p "$root/out"
tmp=$(mktemp -d "$root/out/terminal.XXXXXX")
cd "$tmp"
cp "$root/catalog.tsv" .
mkdir plans
cp "$root"/plans/methodology-v*.yaml plans/
ln -s "$root/docs" docs
printf 'STAND_NAME="Учебный стенд"\nCLUSTER_HOSTS=(alpha beta gamma)\n' > env.sh
while IFS=$'\t' read -r slug group rest; do
    [[ "$slug" != id ]] || continue
    mkdir -p "scenarios/$group"
    cat > "scenarios/$group/$slug.sh" <<'STUB'
printf '%s %s\n' "$0" "$*" >> calls
echo "Локальная проверка: $*"
case " $* " in
    *" -D "*) exit 0 ;;
    *) exec sleep 45 ;;
esac
STUB
done < catalog.tsv
# Новый сервер не читает пользовательские настройки и не затрагивает сессии оператора.
mux() { tmux -2 -S "$tmp/tty.sock" -f /dev/null "$@"; }
trap 'mux kill-server 2>/dev/null || true' EXIT
mux new-session -d -x 135 -y 39 -s test -c "$tmp" "unset NO_COLOR; export TERM=tmux-256color; exec '$bin' --root '$tmp'"
echo "$tmp"
send() { mux send-keys -t test "$@"; sleep 0.18; }
snap() {
    local i
    for i in {1..25}; do
        mux capture-pane -pt test > "$1.txt"
        if grep -Fq -- "$2" "$1.txt"; then
            mux capture-pane -pet test > "$1.ansi"
            return
        fi
        sleep 0.12
    done
    cat "$1.txt"; echo "Не найдено: $2" >&2; exit 1
}
snap idle 'Каталог'
# Пережидаем смену секунды и проверяем, что курсор не уходит на часы.
for i in {1..12}; do
    [[ $(mux display-message -pt test '#{cursor_x}:#{cursor_y}:#{cursor_flag}') == '0:38:0' ]]
    sleep 0.1
done
send Space
snap catalog '[*] Нагрузка на процессор'
send h
snap keys 'Горячие клавиши'
send i
snap config 'Настройки · только просмотр'
send t
snap description 'Предварительные условия'
send Escape
send p
snap plans 'Выбор плана'
send Down Enter
snap plan 'Методика хаос-тестирования v2'
send Down Down Space Down Space Down Down Down Down Down Space
snap phases 'фаз: 3'
send End Space
snap last 'Перезапуск узлов'
mux resize-window -t test -x 120 -y 28
snap listbar '^'
[[ $(mux display-message -pt test '#{cursor_x}:#{cursor_y}:#{cursor_flag}') == '0:27:0' ]]
send t
snap textbar 'Назначение'
grep -Fq '^' textbar.txt
send End
snap textend 'Наблюдение на узел'
send Escape
mux resize-window -t test -x 135 -y 39
snap fits 'Методика хаос-тестирования v2'
send Home Space Down Space s
snap testqueue 'Запустить пробный прогон?'
send Right Enter
snap overflow 'Прогон завершён'
[[ $(grep -Fc '^' overflow.txt) -eq 2 ]]
send Tab Tab Tab Home
snap logtop '01 Нагрузка на процессор'
send Tab End
snap queueend '15 Перезапуск узлов хранения'
[[ ! -e calls ]]
send K v
mux resize-window -t test -x 120 -y 28
snap catalogbar '^'
mux resize-window -t test -x 135 -y 39
send e
snap editor 'Параметры теста'
send Escape
send End Down Right
snap scopes '❯[*] ЦОД'
send Down 4 5 Enter
snap timing '45 с'
send s
snap dry 'Запустить пробный прогон?'
send Right Enter
snap preview 'Прогон завершён'
[[ ! -e calls ]]
send 5 Down 5 Enter
send End Space Down
snap button '› ▶ Запустить [S] ‹'
send Enter
snap confirm 'Запустить испытания?'
send Right Enter
snap running 'Всего  █'
grep -q 'Фаза   █' running.txt
grep -q '^║cpu-load ' running.txt
mux resize-window -t test -x 80 -y 23
snap compact 'Фаза   █'
mux resize-window -t test -x 135 -y 39
snap wide 'Очередь запуска'
send q
snap quit 'Остановить испытания и выйти?'
send Escape
send s
snap stop 'Остановить испытания?'
send Right Enter
snap stopped 'Прогон остановлен'
grep -q -- '-1 -D' calls
[[ $(wc -l < calls) -eq 2 ]]
send q
[[ -s .chaos-md-views.json ]]
echo 'PTY smoke: PASS'
