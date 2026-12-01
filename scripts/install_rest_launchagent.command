#!/bin/bash
# Install/reinstall ai.krab.ear.rest LaunchAgent (REST server, port 5005).
#
# Что делает:
#   1. Читает template `KrabEar/launchagents/ai.krab.ear.rest.plist.template`
#   2. Подставляет __HOME__, __PROJECT_ROOT__, __HF_TOKEN__ из окружения/.secrets
#   3. bootout старой версии (если есть) → записывает plist → bootstrap
#   4. Проверка запуска: pid юнита, затем GET /health от ИМЕННО этого процесса
#
# Wave 70: шаблон содержит explicit PATH=/opt/homebrew/bin:... чтобы
# ffmpeg был доступен в launchd-окружении для gigaam subprocess.
#
# K8b (2026-12-01, ревью scripts/13_launchagent_install):
#   LA-01  busy-гейт перенесён ПОСЛЕ интерактивного ввода токена и рендера plist,
#          непосредственно перед остановкой юнита (раньше между снимком и bootout
#          лежал неограниченный по времени `read -rs`). Fence maintenance_fence_close
#          здесь НЕ берётся намеренно: bootout отдельного REST-юнита не владеет
#          аудио записи (оно живёт в процессе backend), fence не защищает идущие
#          /v1/stt, а удержание допуска диктовки на время рестарта REST только
#          ухудшило бы UX (safe_backend_restart --with-rest тоже не fence'ит REST);
#   LA-02  откат: прежний plist копируется до замены и возвращается (с повторным
#          bootstrap), если bootstrap, pid или /health не подтвердились;
#   LA-03  эксклюзивная блокировка установки (mkdir-lock в ~/Library/Caches);
#   LA-04  bootout подтверждается опросом launchctl print (fail-closed до замены
#          plist) вместо слепого `|| true` + `sleep 1`;
#   LA-06  успех = pid юнита + /health отвечает «krab-ear» + порт слушает именно
#          этот pid, а не только наличие pid.

set -e

FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE="$ROOT_DIR/KrabEar/launchagents/ai.krab.ear.rest.plist.template"
TARGET="$HOME/Library/LaunchAgents/ai.krab.ear.rest.plist"
LABEL="ai.krab.ear.rest"
UID_NUM="$(id -u)"
# Порт REST (core/config.py: REST_SERVER_PORT, env KRAB_EAR_REST_SERVER_PORT).
REST_PORT="${KRAB_EAR_REST_SERVER_PORT:-5005}"
# K8b LA-03: одна блокировка на label и пользователя.
LOCK_DIR="$HOME/Library/Caches/KrabEar/install-$LABEL.lock"

log() { printf '[install-rest] %s\n' "$*"; }
fail() { printf '[install-rest] ❌ %s\n' "$*" >&2; exit 1; }

# Дословная копия wait_for_bootout() из install_backend_launchagent.command
# (дублирование осознанное: скрипты самодостаточны, тест сверяет копии).
wait_for_bootout() {
  local label="$1"
  local timeout_sec="${2:-5}"
  local waited=0
  local rc
  while :; do
    rc=0
    launchctl print "gui/$UID_NUM/$label" >/dev/null 2>&1 || rc=$?
    # 113 — сервиса нет: единственное подтверждение выгрузки. 0 — ещё загружен;
    # любой иной код — состояние неизвестно и выгрузкой НЕ считается.
    [ "$rc" -eq 113 ] && return 0
    if [ "$waited" -ge "$timeout_sec" ]; then
      log "⚠️ bootout не подтверждён за ${timeout_sec}с (launchctl print: код $rc)"
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
}

# ── K8b: состояние установки для единой EXIT-ловушки ────────────────────────
STAGED_PLIST=""
BACKUP_PLIST=""     # приватная копия прежнего plist (LA-02); "" = копии нет/уже возвращена
KEPT_BACKUP=""      # копия, сохранённая, потому что откат пропущен (backend занят)
HAD_PLIST=0         # 1 — до установки TARGET существовал
WAS_LOADED=0        # 1 — до установки юнит был загружен в launchd
NEED_ROLLBACK=0     # 1 с первой необратимой операции (bootout) до подтверждённого успеха
LOCK_OWNED=0

# Состояние юнита: loaded | absent. `launchctl print` даёт 113, когда сервиса
# нет; любой другой ненулевой код (ошибка домена, сбой launchctl) — состояние
# НЕИЗВЕСТНО: иначе bootout пропускался бы, bootstrap падал «already loaded», а
# откат не вернул бы реально загруженный юнит и сообщил ложное «восстановлено».
unit_state() {
  local rc=0
  launchctl print "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) echo loaded ;;
    113) echo absent ;;
    *) printf '[install-rest] launchctl print gui/%s/%s вернул код %s\n' "$UID_NUM" "$LABEL" "$rc" >&2; return 1 ;;
  esac
}

# K8b LA-03: эксклюзивная блокировка установки (mkdir атомарен; flock(1) на macOS нет).
install_lock_acquire() {
  local holder stale
  mkdir -p "$(dirname "$LOCK_DIR")" 2>/dev/null || true
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    if ! echo "$$" > "$LOCK_DIR/pid"; then
      rmdir "$LOCK_DIR" 2>/dev/null || true
      return 1
    fi
    LOCK_OWNED=1
    return 0
  fi
  holder="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  case "$holder" in ''|*[!0-9]*) holder="" ;; esac
  if [ -z "$holder" ] || kill -0 "$holder" 2>/dev/null; then
    printf '[install-rest] ❌ установка %s уже идёт (блокировка %s, PID %s). Дождись её конца; если процесса точно нет — удали каталог блокировки вручную.\n' \
      "$LABEL" "$LOCK_DIR" "${holder:-неизвестен}" >&2
    return 1
  fi
  # Владелец мёртв: переименование атомарно, затем сверяем, что увели именно его
  # блокировку, а не свежую чужую (два одновременных «стейл»-захвата).
  stale="$LOCK_DIR.stale.$$"
  mv "$LOCK_DIR" "$stale" 2>/dev/null || return 1
  if [ "$(cat "$stale/pid" 2>/dev/null || true)" != "$holder" ]; then
    if [ ! -e "$LOCK_DIR" ]; then mv "$stale" "$LOCK_DIR" 2>/dev/null || true; fi
    printf '[install-rest] ❌ блокировка %s перехвачена другим процессом — отказ.\n' "$LOCK_DIR" >&2
    return 1
  fi
  rm -rf "$stale"
  if mkdir "$LOCK_DIR" 2>/dev/null && echo "$$" > "$LOCK_DIR/pid"; then
    LOCK_OWNED=1
    log "снята брошенная блокировка (PID $holder завершён)"
    return 0
  fi
  printf '[install-rest] ❌ установка %s уже идёт (блокировка %s).\n' "$LABEL" "$LOCK_DIR" >&2
  return 1
}

# Освобождает блокировку только если она наша.
install_lock_release() {
  if [ "$LOCK_OWNED" = 1 ] && [ "$(cat "$LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -rf "$LOCK_DIR"
  fi
  LOCK_OWNED=0
  return 0
}

# K8b P2-1: у REST откат не владеет аудио записи (см. заголовок про fence), поэтому гарда
# «занят ли backend» нет; функция — общая с backend-установщиком точка расширения.
rollback_guard() {
  return 0
}

# K8b LA-02: возврат прежней установки. Код 0 — plist и (если юнит был загружен)
# сам юнит возвращены; 1 — что-то не вернулось (вызывающий НЕ вправе писать «восстановлена»).
rollback_install() {
  local rc=0
  # Откат не прерывается сигналом: выход между bootout и возвратом plist оставил
  # бы юнит выгруженным с новым (возможно нерабочим) plist в TARGET.
  trap '' INT TERM HUP
  # K8b P2-1: откат выгружает юнит. Если на нём уже идёт запись/встреча (новый backend
  # мог подняться сокетом после последней попытки smoke), bootout потерял бы аудио —
  # откат пропускается (код 2), юнит остаётся, прежний plist сохраняется как копия.
  if ! rollback_guard; then
    if [ -n "$BACKUP_PLIST" ] && [ -f "$BACKUP_PLIST" ]; then
      KEPT_BACKUP="$BACKUP_PLIST"
      BACKUP_PLIST=""
    fi
    log "⚠️ backend занят записью/встречей (или состояние не подтверждено): откат пропущен, юнит оставлен"
    return 2
  fi
  log "откат: возвращаю прежнюю установку"
  launchctl bootout "gui/$UID_NUM/$LABEL" >/dev/null 2>&1 || true
  wait_for_bootout "$LABEL" 5 >/dev/null 2>&1 || true
  if [ -n "$BACKUP_PLIST" ] && [ -f "$BACKUP_PLIST" ]; then
    if mv -f "$BACKUP_PLIST" "$TARGET"; then
      BACKUP_PLIST=""
    else
      # Копию не удаляем: это единственная копия прежнего plist.
      log "⚠️ не удалось вернуть прежний plist, резервная копия сохранена: $BACKUP_PLIST"
      BACKUP_PLIST=""
      rc=1
    fi
  elif [ "$HAD_PLIST" -eq 0 ]; then
    rm -f -- "$TARGET"
  fi
  if [ "$rc" -eq 0 ] && [ "$WAS_LOADED" -eq 1 ]; then
    if [ "$(unit_state 2>/dev/null || true)" != loaded ]; then
      launchctl bootstrap "gui/$UID_NUM" "$TARGET" >/dev/null 2>&1 || true
    fi
    if [ "$(unit_state 2>/dev/null || true)" != loaded ]; then
      log "⚠️ прежний юнит не удалось загрузить обратно: $TARGET"
      rc=1
    fi
  fi
  return "$rc"
}

# Неудачная установка: откат + честная итоговая строка по РЕЗУЛЬТАТУ отката.
fail_with_rollback() {
  local rrc=0
  trap '' INT TERM HUP
  # NEED_ROLLBACK сбрасываем только ПОСЛЕ отката: выход внутри него обязан дойти
  # до cleanup_install с взведённым флагом, а не потерять единственную копию plist.
  rollback_install || rrc=$?
  NEED_ROLLBACK=0
  if [ "$rrc" -eq 2 ]; then
    fail "$1 — backend занят записью/встречей, откат пропущен, юнит оставлен (новый plist в $TARGET${KEPT_BACKUP:+, прежний сохранён: $KEPT_BACKUP}) — проверьте вручную"
  fi
  if [ "$rrc" -ne 0 ]; then
    fail "$1 — откат НЕ завершён: проверь $TARGET и загрузи юнит вручную: launchctl bootstrap gui/$UID_NUM $TARGET"
  fi
  if [ "$HAD_PLIST" -eq 1 ]; then
    fail "$1 — прежняя установка восстановлена"
  fi
  fail "$1 — установка отменена (прежнего plist не было, новый удалён)"
}

# Единая ловушка: сигнал/сбой set -e между bootout и подтверждённым запуском
# возвращает прежний юнит, затем чистит временные файлы и снимает блокировку.
# Код выхода сохраняется.
cleanup_install() {
  local rc=$?
  trap '' INT TERM HUP
  trap - EXIT
  if [ "$NEED_ROLLBACK" -eq 1 ]; then
    NEED_ROLLBACK=0
    rollback_install || true
    [ "$rc" -ne 0 ] || rc=1
  fi
  [ -z "$STAGED_PLIST" ] || rm -f -- "$STAGED_PLIST"
  [ -z "$BACKUP_PLIST" ] || rm -f -- "$BACKUP_PLIST"
  install_lock_release
  exit "$rc"
}

# K8b LA-06: REST поднялся ИМЕННО этим юнитом. pid юнита (launchctl print) +
# GET /health отвечает «krab-ear» + порт слушает этот pid (в наборе слушателей).
# Пустая или сбойная проба = провал; один pid ничего не доказывает: launchd
# показывает pid сразу после bootstrap (RunAtLoad), до импорта и bind, а чужой
# слушатель порта (EADDRINUSE → sys.exit(1) в rest_server) /health не отдаёт.
rest_serving_ok() {
  local pid listeners
  pid="$(launchctl print "gui/$UID_NUM/$LABEL" 2>/dev/null | grep -m1 -E '^[[:space:]]*pid = [0-9]+' | tr -dc '0-9')"
  [ -n "$pid" ] || return 1
  curl -fsS --max-time 2 "http://127.0.0.1:$REST_PORT/health" 2>/dev/null |
    grep -q '"service"[[:space:]]*:[[:space:]]*"krab-ear"' || return 1
  listeners="$(lsof -nP -iTCP:"$REST_PORT" -sTCP:LISTEN -t 2>/dev/null)" || return 1
  printf '%s\n' "$listeners" | grep -qx "$pid"
}

[ -f "$TEMPLATE" ] || fail "template not found: $TEMPLATE"
[ -d "$ROOT_DIR/.venv_krab_ear" ] || fail "venv missing: $ROOT_DIR/.venv_krab_ear (run Start Krab Ear.command once)"

trap cleanup_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

install_lock_acquire || exit 1

mkdir -p "$ROOT_DIR/logs"
mkdir -p "$HOME/Library/LaunchAgents"

# HF_TOKEN resolution (same as install_backend_launchagent.command)
SECRETS_FILE="$HOME/Library/Application Support/KrabEar/.secrets"
if [ -z "${HF_TOKEN:-}" ] && [ -f "$SECRETS_FILE" ]; then
  HF_TOKEN_FROM_SECRETS="$(grep -E '^KRAB_EAR_HF_TOKEN=' "$SECRETS_FILE" | head -1 | cut -d= -f2- || true)"
  [ -n "$HF_TOKEN_FROM_SECRETS" ] && HF_TOKEN="$HF_TOKEN_FROM_SECRETS"
fi
if [ -z "${HF_TOKEN:-}" ]; then
  printf '[install-rest] HF_TOKEN не найден. Введи token (Hugging Face): '
  read -rs HF_TOKEN
  printf '\n'
  [ -n "$HF_TOKEN" ] || fail "HF_TOKEN пустой, abort"
fi

# Подготавливаем и проверяем приватный plist до остановки сервиса.
log "render template → $TARGET"
STAGED_PLIST="$(printf '%s' "$HF_TOKEN" |
  python3 "$ROOT_DIR/scripts/render_launchagent_plist.py" "$TEMPLATE" "$TARGET" "$HOME" "$ROOT_DIR")" ||
  fail "не удалось подготовить plist"
if ! plutil -lint "$STAGED_PLIST" >/dev/null; then
  fail "plutil lint failed для нового plist"
fi

# 🔴 Busy-гейт: перезагрузка REST-юнита рвёт идущие STT-запросы и (в in-process
# режиме) соседствует с записью. Занято/неизвестно → отказ. K8b LA-01: гейт стоит
# ПОСЛЕ интерактивного ввода токена и рендера и непосредственно перед остановкой
# юнита — окно между снимком и bootout сжато до миллисекунд (раньше было
# неограничено ожиданием `read -rs`).
if [ "$FORCE" -ne 1 ]; then
  "$ROOT_DIR/scripts/safe_backend_restart.command" --check-only >/dev/null 2>&1 \
    || fail "backend занят записью/встречей или состояние неизвестно — REST не тронут (--force обходит гейт)"
fi

UNIT_STATE="$(unit_state)" || fail "состояние launchd-юнита $LABEL неизвестно — ничего не изменено"
if [ "$UNIT_STATE" = loaded ]; then
  WAS_LOADED=1
fi

# K8b LA-02: приватная копия рабочего plist ДО замены (cp -p сохраняет права).
# Имя без суффикса .plist, поэтому launchd её не подхватит.
if [ -f "$TARGET" ]; then
  HAD_PLIST=1
  BACKUP_PLIST="$(mktemp "$(dirname "$TARGET")/.$LABEL.backup.XXXXXX")" || fail "не удалось создать резервную копию plist"
  cp -p -- "$TARGET" "$BACKUP_PLIST" || fail "не удалось скопировать прежний plist в резервную копию"
fi

# С этой точки любой выход до подтверждённого запуска (сбой mv/bootstrap/проверки,
# set -e, сигнал) откатывает установку.
NEED_ROLLBACK=1
if [ "$WAS_LOADED" -eq 1 ]; then
  log "bootout gui/$UID_NUM/$LABEL"
  launchctl bootout "gui/$UID_NUM/$LABEL" 2>&1 || true
  # K8b LA-04: выгрузка подтверждается опросом (fail-closed ДО замены plist):
  # иначе при медленном bootout plist на диске был бы новым, а работал старый.
  wait_for_bootout "$LABEL" 5 || fail_with_rollback "bootout не подтверждён, plist не тронут"
fi

# Подмена в том же каталоге сохраняет права временного файла.
mv -f -- "$STAGED_PLIST" "$TARGET" || fail_with_rollback "не удалось заменить plist"
STAGED_PLIST=""

# 4. Bootstrap
log "bootstrap gui/$UID_NUM/$LABEL"
launchctl bootstrap "gui/$UID_NUM" "$TARGET" || fail_with_rollback "bootstrap failed"

# Успех bootstrap не доказывает, что сервер поднялся: сначала ждём загруженный юнит с pid (до 15с).
STARTED=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  if launchctl print "gui/$UID_NUM/$LABEL" 2>/dev/null | grep -q 'pid = [0-9]'; then
    STARTED=1
    break
  fi
  sleep 1
done
[ "$STARTED" -eq 1 ] || fail_with_rollback "$LABEL загружен, но процесс не запустился за 15с (launchctl print gui/$UID_NUM/$LABEL, logs/krab-ear-rest.err.log)"

# K8b LA-06: затем ждём (до 45с: импорт моделей/движка идёт дольше, чем появление pid),
# что этот pid реально обслуживает /health на порту REST.
SERVING=0
for _ in $(seq 1 45); do
  if rest_serving_ok; then
    SERVING=1
    break
  fi
  sleep 1
done
[ "$SERVING" -eq 1 ] || fail_with_rollback "REST не отвечает на /health порта $REST_PORT от процесса юнита за 45с (logs/krab-ear-rest.err.log)"

# Сначала игнорируем сигналы: сигнал между сбросом флага и выходом не должен давать 143 при успехе.
trap '' INT TERM HUP
NEED_ROLLBACK=0
log "✅ ai.krab.ear.rest установлен и запущен (/health ответил)."
log "Логи: $ROOT_DIR/logs/krab-ear-rest.{out,err}.log"
log "Статус: launchctl print gui/$UID_NUM/$LABEL"
