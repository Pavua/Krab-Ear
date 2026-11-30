#!/bin/bash
# Только чтение существующего лога. Без аргумента используется обычный agent.log.
# Отметка hotkey_ready подтверждает установку мониторов, panel_ready — построение окна.
set -eu
export LC_ALL=C

if [ "$#" -gt 1 ]; then
    echo 'Использование: measure_agent_cold_start.command [существующий agent.log]' >&2
    exit 2
fi
log_path="${1-$HOME/Library/Application Support/KrabEar/agent.log}"
if [ ! -f "$log_path" ] || [ ! -r "$log_path" ] || [ ! -s "$log_path" ]; then
    echo 'Ошибка: нужен существующий непустой читаемый лог.' >&2
    exit 1
fi

# POSIX awk: BSD/macOS и Bash 3.2. Один явный вход, никаких временных файлов.
/usr/bin/awk '
function fail(message) { print "Ошибка: " message > "/dev/stderr"; bad = 1; exit 1 }
function uuid(value, parts, n, i) {
    n = split(value, parts, "-")
    if (n != 5) return 0
    for (i = 1; i <= n; i++) if (parts[i] !~ /^[[:xdigit:]]+$/) return 0
    return length(parts[1]) == 8 && length(parts[2]) == 4 && length(parts[3]) == 4 && length(parts[4]) == 4 && length(parts[5]) == 12
}
BEGIN {
    phase[1] = "process_start"; phase[2] = "backend_connected"
    phase[3] = "settings_loaded"; phase[4] = "panel_ready"; phase[5] = "hotkey_ready"
    for (i = 1; i <= 5; i++) known[phase[i]] = 1
}
index($0, "agent_startup_v1") {
    line = substr($0, index($0, "agent_startup_v1"))
    count = split(line, field, /[[:space:]]+/)
    if (count != 5 || field[1] != "agent_startup_v1" || field[2] !~ /^run=/ || field[3] !~ /^phase=/ || field[4] !~ /^elapsed_ns=[0-9]+$/ || field[5] !~ /^outcome=(ready|unconfirmed)$/) fail("повреждён формат startup")
    run = substr(field[2], 5); name = substr(field[3], 7); value = substr(field[4], 12)
    if (!uuid(run) || !(name in known)) fail("неизвестная фаза или ID запуска")
    key = run SUBSEP name
    if (key in time) fail("повторная фаза запуска")
    if (name == "process_start") { latest = run; started[run] = 1 }
    else if (!(run in started)) fail("нет начала запуска; лог мог быть ротирован")
    time[key] = value + 0; ready[key] = field[5] == "outcome=ready"
}
END {
    if (bad) exit 1
    if (latest == "") fail("нет startup-отметок")
    for (i = 1; i <= 5; i++) {
        key = latest SUBSEP phase[i]
        if (!(key in time) || !ready[key]) fail("последний запуск не завершён или готовность не подтверждена")
        if (i > 1 && time[key] < time[latest SUBSEP phase[i-1]]) fail("нарушен монотонный порядок фаз")
    }
    printf "run=%s (Swift main; panel constructed; hotkey monitors installed)\n", latest
    origin = time[latest SUBSEP phase[1]]
    for (i = 2; i <= 5; i++) {
        value = time[latest SUBSEP phase[i]]
        previous = time[latest SUBSEP phase[i-1]]
        printf "%s -> %s: %.3f ms (total %.3f ms)\n", phase[i-1], phase[i], (value-previous)/1000000, (value-origin)/1000000
    }
}
' < "$log_path"
