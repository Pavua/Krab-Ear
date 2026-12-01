#!/bin/bash
# Wave 59 — Install/reinstall ai.krab.ear.agent LaunchAgent (Swift agent self-recovery).
#
# Что делает:
#   1. Читает template KrabEar/launchagents/ai.krab.ear.agent.plist.template
#   2. Подставляет __PROJECT_ROOT__, __AGENT_BINARY__ (путь к .app/Contents/MacOS/KrabEarAgent)
#   3. bootout старой версии (если есть) → записывает plist → bootstrap
#   4. Smoke test: ждёт process в pgrep до 10 секунд
#
# Зачем: Phase A supervisor пингует backend каждые 3s. Но если сам Swift agent
# умер — некому пинговать. 12h audit показал 04:07Z = «Swift agent 0 procs»,
# auto-recovery только через user activity 6h спустя. launchd для agent label
# respawn'ит за ThrottleInterval=10s независимо от причины смерти.
#
# Opt-in: user сам решает использовать ли launchd для agent (некоторые ставят
# через Login Items вместо launchd — это альтернатива).

set -e

# --force: осознанно обойти busy-гейт (backend заведомо мёртв/завис). По умолчанию гейт включён.
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) printf '[install-agent] ❌ неизвестный аргумент: %s (допустимо: --force, --help)\n' "$arg" >&2; exit 2 ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE="$ROOT_DIR/KrabEar/launchagents/ai.krab.ear.agent.plist.template"
TARGET="$HOME/Library/LaunchAgents/ai.krab.ear.agent.plist"
LABEL="ai.krab.ear.agent"
AGENT_BINARY="$ROOT_DIR/Krab Ear.app/Contents/MacOS/KrabEarAgent"
UID_NUM="$(id -u)"

log() { printf '[install-agent] %s\n' "$*"; }
fail() { printf '[install-agent] ❌ %s\n' "$*" >&2; exit 1; }

# Общий с update_agent/verify_binaries --fix/remove_agent/repair_permissions lifecycle юнита агента:
# эксклюзивная блокировка обслуживания (K8a LC-07). Параллельные install/remove иначе перемешивают
# bootout/mv/bootstrap и rollback одного воскрешает plist, удалённый другим.
source "$ROOT_DIR/scripts/agent_unit_maintenance.sh"

# Состояние установки для единой EXIT-ловушки (ниже): временные файлы, откат, блокировка.
STAGED=""
BACKUP_PLIST=""
WAS_LOADED=0
NEED_ROLLBACK=0   # 1 с момента первой необратимой операции (bootout) до подтверждённого успеха

# Возвращает прежнюю установку. Код 0 — plist и (если юнит был загружен) сам юнит возвращены;
# 1 — не вернулось что-то из этого (вызывающий НЕ имеет права писать «восстановлена»).
rollback_install() {
  local rc=0
  # Откат не прерывается сигналом: иначе выход между bootout и возвратом plist оставил бы юнит
  # выгруженным с новым (возможно сломанным) plist в TARGET.
  trap '' INT TERM HUP
  log "откат: возвращаю прежнюю установку"
  launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
  if [ -n "$BACKUP_PLIST" ] && [ -f "$BACKUP_PLIST" ]; then
    if mv -f "$BACKUP_PLIST" "$TARGET"; then
      BACKUP_PLIST=""
      if [ "$WAS_LOADED" -eq 1 ]; then
        if ! launchctl bootstrap "gui/$UID_NUM" "$TARGET" >/dev/null 2>&1; then
          log "⚠️ прежний юнит не удалось загрузить обратно: $TARGET"
          rc=1
        fi
      fi
    else
      # Резервную копию не удаляем: это единственная копия прежнего plist.
      log "⚠️ не удалось вернуть прежний plist, резервная копия сохранена: $BACKUP_PLIST"
      BACKUP_PLIST=""
      rc=1
    fi
  else
    rm -f "$TARGET"
  fi
  return "$rc"
}

# Неудачная установка: откат + честная итоговая строка по РЕЗУЛЬТАТУ отката.
fail_with_rollback() {
  local rrc=0
  trap '' INT TERM HUP
  # NEED_ROLLBACK сбрасываем только ПОСЛЕ отката: сигнал/выход внутри него обязан дойти до
  # cleanup_install с взведённым флагом, а не удалить единственную копию прежнего plist.
  rollback_install || rrc=1
  NEED_ROLLBACK=0
  if [ "$rrc" -eq 0 ]; then
    fail "$1 — прежняя установка восстановлена"
  fi
  fail "$1 — откат НЕ завершён: проверь $TARGET и загрузи юнит вручную: launchctl bootstrap gui/$UID_NUM $TARGET"
}

# Единая ловушка: сигнал/сбой set -e между bootout и успешным запуском возвращает прежний юнит
# (раньше EXIT-ловушка только удаляла резервную копию), затем чистит временные файлы и снимает lock.
cleanup_install() {
  local rc=$?
  trap '' INT TERM HUP
  trap - EXIT
  if [ "$NEED_ROLLBACK" -eq 1 ]; then
    NEED_ROLLBACK=0
    rollback_install || true
  fi
  rm -f "$STAGED" "$BACKUP_PLIST"
  maint_lock_release
  exit "$rc"
}
trap cleanup_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

[ -f "$TEMPLATE" ] || fail "template not found: $TEMPLATE"
[ -x "$AGENT_BINARY" ] || fail "agent binary не найден или не исполняемый: $AGENT_BINARY (запусти make sign сначала)"
mkdir -p "$ROOT_DIR/logs"
mkdir -p "$HOME/Library/LaunchAgents"

maint_lock_acquire || exit 1

# 1. Render template во ВРЕМЕННЫЙ файл в каталоге установки (тот же ФС → атомарный mv).
# Python — для безопасного replace (пути могут содержать пробелы, например "Krab Ear.app").
STAGED="$(mktemp "$(dirname "$TARGET")/.ai.krab.ear.agent.XXXXXX")"
log "render template → $STAGED"
python3 -c "
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
src = src.replace('__PROJECT_ROOT__', sys.argv[2])
src = src.replace('__AGENT_BINARY__', sys.argv[3])
pathlib.Path(sys.argv[4]).write_text(src)
" "$TEMPLATE" "$ROOT_DIR" "$AGENT_BINARY" "$STAGED"
chmod 644 "$STAGED"

# 2. Валидация ДО любых изменений: невалидный plist не должен ни выгрузить рабочий юнит,
# ни затереть установленный файл.
if ! plutil -lint "$STAGED" >/dev/null; then
  fail "plutil lint failed для нового plist — установленный юнит не тронут"
fi

# 🔴 Busy-гейт ДО любых изменений: bootout агента посреди диктовки рвёт управление записью
# (хоткей-стоп, вставка), а аудио живёт в памяти backend. Занято/состояние неизвестно → отказ.
if [ "$FORCE" -ne 1 ]; then
  "$ROOT_DIR/scripts/safe_backend_restart.command" --check-only >/dev/null 2>&1 \
    || fail "backend занят записью/встречей или состояние неизвестно — юнит агента не тронут (--force обходит гейт)"
fi

# 3. Bootout старой версии (если загружена), затем атомарная подмена файла.
# Прежний plist и состояние «был загружен» запоминаем: если установка не удалась, возвращаем
# рабочую конфигурацию (юнит без plist после неудачного bootstrap — потерянный автозапуск агента).
if [ -f "$TARGET" ]; then
  BACKUP_PLIST="$(mktemp "$(dirname "$TARGET")/.ai.krab.ear.agent.backup.XXXXXX")"
  cp -p "$TARGET" "$BACKUP_PLIST"
fi

# Состояние юнита: loaded/absent. Код launchctl print ≠0/113 — состояние НЕИЗВЕСТНО (не «не загружен»):
# иначе bootout пропускался бы, bootstrap падал «already loaded», а откат выгружал живой юнит и
# печатал ложное «восстановлена». Неизвестно = отказ ДО любых изменений.
AGENT_LABEL="$LABEL"
UNIT_STATE="$(agent_unit_state)" || fail "состояние launchd-юнита $LABEL неизвестно — ничего не изменено"
if [ "$UNIT_STATE" = loaded ]; then
  WAS_LOADED=1
fi

# С этой точки (ПОСЛЕ определения WAS_LOADED) любой выход до подтверждённого запуска
# (сбой mv, set -e, сигнал) откатывает установку.
NEED_ROLLBACK=1
if [ "$WAS_LOADED" -eq 1 ]; then
  log "bootout gui/$UID_NUM/$LABEL (была загружена старая версия)"
  launchctl bootout "gui/$UID_NUM/$LABEL" 2>&1 || true
  sleep 1
fi
if ! mv -f "$STAGED" "$TARGET"; then
  fail_with_rollback "не удалось заменить plist"
fi
STAGED=""

# 4. Bootstrap
log "bootstrap gui/$UID_NUM $TARGET"
if ! launchctl bootstrap "gui/$UID_NUM" "$TARGET"; then
  fail_with_rollback "bootstrap failed"
fi

# 5. Smoke test: ждём, что ИМЕННО этот launchd-юнит получил pid (до 10 секунд).
# pgrep по пути бинаря принимал за запуск любой подходящий процесс (например, открытый
# вручную через Dock), хотя юнит мог не стартовать.
log "ждём запуск launchd-юнита $LABEL..."
for i in 1 2 3 4 5 6 7 8 9 10; do
  if launchctl print "gui/$UID_NUM/$LABEL" 2>/dev/null | grep -qE 'pid = [1-9][0-9]*'; then
    NEED_ROLLBACK=0
    log "✅ agent запущен через launchd"
    log "   status:  launchctl print gui/$UID_NUM/$LABEL"
    log "   stop:    launchctl bootout gui/$UID_NUM/$LABEL"
    log "   logs:    tail -f $ROOT_DIR/logs/krab-ear-agent.out.log"
    log ""
    log "ℹ️  Когда agent крашится — launchd respawn'ит за 10s. SingleInstanceGuard"
    log "   разрулит конфликт если ты дополнительно откроешь .app через Dock."
    exit 0
  fi
  sleep 1
done

fail_with_rollback "юнит $LABEL не получил pid за 10 сек (смотри $ROOT_DIR/logs/krab-ear-agent.err.log)"
