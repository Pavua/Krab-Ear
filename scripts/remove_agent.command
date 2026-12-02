#!/bin/zsh
# ------------------------------------------------------------------
# Удаление launchd автозапуска и остановка Krab Ear Agent.
#
# Остановка backend теряет аудио активной записи (оно живёт в памяти
# процесса), поэтому перед ЛЮБЫМ изменением скрипт спрашивает
# safe_backend_restart.command --check-only (запись/встреча/неизвестно →
# отказ, код 1). `--force` — осознанный обход гейта.
# ------------------------------------------------------------------

set -euo pipefail

FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLIST_PATH="$HOME/Library/LaunchAgents/com.krabear.agent.plist"
APP_AGENT_BIN="$ROOT_DIR/Krab Ear.app/Contents/MacOS/KrabEarAgent"
AGENT_BIN="$ROOT_DIR/native/runtime/KrabEarAgent"

UID_NUM="$(id -u)"
AGENT_PLIST_PATH="$HOME/Library/LaunchAgents/ai.krab.ear.agent.plist"

# Общая блокировка обслуживания агента (K8a LC-07): remove не должен идти параллельно с
# install_agent_launchagent/update_agent/repair_permissions — иначе чужой rollback воскресит
# удалённый plist. Снимается на любом выходе, включая сигналы (в zsh EXIT-ловушка на сигнал
# не срабатывает сама, поэтому INT/TERM/HUP явно превращаем в exit).
source "$ROOT_DIR/scripts/agent_unit_maintenance.sh"
trap 'maint_lock_release' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
maint_lock_acquire || exit 1

# 0. Busy-гейт: до любого bootout/pkill/rm.
if [ "$FORCE" -ne 1 ]; then
  if ! "$ROOT_DIR/scripts/safe_backend_restart.command" --check-only >/dev/null 2>&1; then
    echo "❌ Backend занят записью/встречей либо его состояние неизвестно — ничего не остановлено." >&2
    echo "   Дождитесь конца записи и повторите, либо запустите с --force (аудио активной записи будет потеряно)." >&2
    exit 1
  fi
fi

# Выгружает launchd-job и ПОДТВЕРЖДАЕТ, что он выгружен (K8a LC-03): раньше `bootout || true` +
# `rm plist` + безусловное «✅ остановлен» маскировали реальный отказ launchd. Код 0 — job выгружен
# либо его не было (bootout несуществующего job тоже возвращает ненулевой код — это норма);
# 1 — job остаётся загруженным или состояние неизвестно (launchctl print вернул не 0/113).
# Аргументы после label — как у `launchctl bootout`.
unload_job() {
  local label="$1" brc=0 prc=0
  shift
  launchctl bootout "$@" >/dev/null 2>&1 || brc=$?
  if [ "$brc" -eq 0 ]; then
    return 0
  fi
  launchctl print "gui/$UID_NUM/$label" >/dev/null 2>&1 || prc=$?
  case "$prc" in
    113) return 0 ;;
    0) echo "❌ launchd не выгрузил $label (bootout код $brc, юнит всё ещё загружен)." >&2 ;;
    *) echo "❌ состояние launchd-юнита $label неизвестно (bootout код $brc, print код $prc)." >&2 ;;
  esac
  return 1
}

FAILED_JOBS=""

# 1. Старый автозапуск Swift агента (legacy plist)
if unload_job com.krabear.agent "gui/$UID_NUM" "$PLIST_PATH"; then
  rm -f "$PLIST_PATH"
else
  FAILED_JOBS="$FAILED_JOBS com.krabear.agent"
fi

# 1b. Актуальный LaunchAgent агента (install_agent_launchagent.command, KeepAlive):
#     без bootout launchd вернул бы агента сразу после pkill.
if unload_job ai.krab.ear.agent "gui/$UID_NUM/ai.krab.ear.agent"; then
  rm -f "$AGENT_PLIST_PATH"
else
  FAILED_JOBS="$FAILED_JOBS ai.krab.ear.agent"
fi

# 2. Backend launchd job — bootout ОБЯЗАТЕЛЬНО до pkill, иначе launchd
#    мгновенно (за ~1 сек) респавнит процесс и pkill становится бесполезен.
#    Без условия на plist (K8a LC-04): job мог остаться загруженным при вручную удалённом
#    файле — тогда pkill ниже получил бы немедленный респавн. bootout идёт по label.
#    Сам plist backend не удаляется (это не часть «автозапуска агента»).
if ! unload_job ai.krab.ear.backend "gui/$UID_NUM/ai.krab.ear.backend"; then
  FAILED_JOBS="$FAILED_JOBS ai.krab.ear.backend"
fi

# Хоть один job не подтверждён выгруженным — pkill бесполезен (launchd вернёт процесс) и
# вреден (оборвёт запись), «успеха» не будет; plist невыгруженных job сохранены.
if [ -n "$FAILED_JOBS" ]; then
  echo "❌ Не выгружены launchd-юниты:$FAILED_JOBS — их plist сохранены." >&2
  echo "   Остальные юниты уже выгружены, их plist удалены; процессы (pkill) не трогались." >&2
  echo "   Проверьте: launchctl print gui/$UID_NUM/<label>; затем повторите." >&2
  exit 1
fi

# Остановка процессов fail-closed: сбой pgrep/ps/kill/pkill ≠ «процессов нет». Раньше он
# глотался (`|| true`) и скрипт всё равно печатал «✅ остановлен и удалён».
PROC_UNKNOWN=0

# Останавливает агент(ы), чья командная строка подходит под ERE $1. Кандидаты из pgrep (только свой
# UID) проходят сверку настоящего имени исполняемого файла (ps ucomm, не argv) с KrabEarAgent:
# lldb/codesign/tail с этим путём в аргументах не получают SIGTERM (K8a, ревью #2397 P3-6).
# Намеренно НЕ `pgrep -x`: имя KrabEarAgent у всех чекаутов, а скрипт чистит только этот $ROOT_DIR.
# Неподтверждённая остановка взводит PROC_UNKNOWN.
stop_agent_by_path() {
  local pids pid name rc=0
  pids="$(pgrep -u "$UID_NUM" -f "$1" 2>/dev/null)" || rc=$?
  if [ "$rc" -gt 1 ]; then  # 1 = совпадений нет; >=2 = сбой перечисления
    echo "❌ pgrep не смог перечислить процессы агента (код $rc) — их состояние неизвестно." >&2
    PROC_UNKNOWN=1
    return 0
  fi
  for pid in $(printf '%s' "$pids"); do  # разбиение по пробелам/переводам строк: одинаково в zsh и bash
    rc=0
    name="$(ps -p "$pid" -o ucomm= 2>/dev/null)" || rc=$?
    name="${name//[[:space:]]/}"
    if [ "$rc" -ne 0 ] || [ -z "$name" ]; then
      # Процесс мог завершиться между pgrep и ps — это норма; живой без имени — неизвестно.
      if kill -0 "$pid" 2>/dev/null; then
        echo "❌ ps не определил процесс PID $pid (код $rc): он жив и не остановлен." >&2
        PROC_UNKNOWN=1
      fi
      continue
    fi
    if [ "$name" = "KrabEarAgent" ]; then
      if ! kill -TERM "$pid" 2>/dev/null && kill -0 "$pid" 2>/dev/null; then
        echo "❌ не удалось отправить SIGTERM агенту PID $pid: он всё ещё работает." >&2
        PROC_UNKNOWN=1
      fi
    fi
  done
  return 0
}

# 3. Swift агент (не launchd, обычный SIGTERM ок). Живой агент работает из
#    Krab Ear.app/Contents/MacOS/KrabEarAgent и запускается БЕЗ --project-root
#    (K8a LC-04: прежний паттерн с --project-root его не находил); legacy-копия —
#    native/runtime/KrabEarAgent.
stop_agent_by_path "$APP_AGENT_BIN"
if [ -x "$AGENT_BIN" ]; then
  stop_agent_by_path "$AGENT_BIN --project-root $ROOT_DIR"
fi

# 4. Подстраховка: если backend всё ещё жив (например запущен вне launchd),
#    добиваем pkill. После bootout launchd уже не станет респавнить.
#    S3/Р9: плист теперь запускает main.py, а не backend/service.py напрямую
#    (test_backend_plist_data_dir_parity_S3.py) — но до переустановки юнита
#    или в standalone active-режиме процесс мог стартовать под ЛЮБЫМ именем.
#    ERE-альтернация (pkill/pgrep на macOS = ERE, не BRE — см.
#    test_ensure_agent_running_contract.py) матчит оба.
PKILL_RC=0
pkill -f "$ROOT_DIR/KrabEar/(backend/service|main)\.py" >/dev/null 2>&1 || PKILL_RC=$?
if [ "$PKILL_RC" -gt 1 ]; then  # 1 = совпадений нет; >=2 = сбой pkill
  echo "❌ pkill не смог проверить процессы backend (код $PKILL_RC) — их состояние неизвестно." >&2
  PROC_UNKNOWN=1
fi

if [ "$PROC_UNKNOWN" -ne 0 ]; then
  echo "❌ launchd-юниты выгружены, plist автозапуска агента удалены, но остановка процессов НЕ подтверждена." >&2
  echo "   Проверьте вручную (Мониторинг системы: KrabEarAgent и python из $ROOT_DIR) и повторите запуск." >&2
  exit 1
fi

echo "✅ Krab Ear Agent остановлен и удалён из автозапуска"
