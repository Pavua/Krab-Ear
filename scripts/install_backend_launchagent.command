#!/bin/bash
# Install/reinstall ai.krab.ear.backend LaunchAgent (Variant B supervisor).
#
# Что делает:
#   1. Читает template `KrabEar/launchagents/ai.krab.ear.backend.plist.template`
#   2. Подставляет __HOME__, __PROJECT_ROOT__, __HF_TOKEN__ из окружения/.secrets
#   3. bootout старой версии (если есть) → записывает plist → bootstrap
#   4. Smoke test: ждёт строго валидный IPC ping от процесса юнита (до 60 секунд)
#
# K8b (2026-12-01, ревью scripts/13_launchagent_install):
#   LA-01  барьер maintenance_fence_close между idle-снимком и bootout (как в
#          safe_backend_restart.command): снимок — лишь предпроверка;
#   LA-02  откат: прежний plist копируется до замены и возвращается (с
#          повторным bootstrap), если bootstrap или smoke-test не прошли;
#   LA-03  эксклюзивная блокировка установки (mkdir-lock в ~/Library/Caches);
#   LA-05  smoke-test через ipc_call ping: строгий разбор ответа, неудачная
#          попытка не роняет скрипт под `set -e`, цикл ретраев реально работает.
#
# Зачем вообще launchd (Variant B) вместо Swift BackendSupervisor:
#   Swift hand-rolled supervisor респавнит backend ТОЛЬКО при IPC call failure,
#   много call-сайтов обходят `callWithRecovery()`. GUI «висел» пока backend
#   мёртв, хоть и plist живёт. launchd KeepAlive=true респавнит за
#   ThrottleInterval (5 сек) независимо от IPC traffic.

set -e

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE="$ROOT_DIR/KrabEar/launchagents/ai.krab.ear.backend.plist.template"
TARGET="$HOME/Library/LaunchAgents/ai.krab.ear.backend.plist"
LABEL="ai.krab.ear.backend"
SOCKET="$HOME/Library/Application Support/KrabEar/krabear.sock"
UID_NUM="$(id -u)"
# K8b LA-03: одна блокировка на label и пользователя — launchd-юнит общий для
# всех чекаутов/worktree, а TARGET и label у параллельных установщиков одни.
LOCK_DIR="$HOME/Library/Caches/KrabEar/install-$LABEL.lock"

# S3/Р3 (busy-гейт, находка I-D): --wait N ждёт освобождения вместо отказа,
# --force — осознанный обход (источник правды по флагам/exit-кодам —
# scripts/safe_backend_restart.command).
WAIT_SEC=0
FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --wait) WAIT_SEC="${2:-60}"; shift 2 ;;
    --force) FORCE=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

log() { printf '[install] %s\n' "$*"; }
fail() { printf '[install] ❌ %s\n' "$*" >&2; exit 1; }

# K8b P3(b): общая с update_agent/remove_agent/repair_permissions/install_agent
# блокировка обслуживания (agent_maintenance.lock). remove_agent удаляет в том
# числе plist backend и гасит его юнит — без общего лока он гонялся бы с bootout/mv/
# bootstrap установщика. Порядок захвата всегда: install-<label>.lock → agent_maintenance.lock;
# остальные скрипты берут только второй и установщик backend не вызывают — тупика нет.
# shellcheck source=scripts/agent_unit_maintenance.sh
source "$(cd "$(dirname "$0")" && pwd)/agent_unit_maintenance.sh"

# S3-хвост (2026-08-04/05): фиксированный `sleep 1` после bootout не
# гарантирует, что launchd реально освободил label — на загруженной машине
# (живой пример того же дня: load average 294 после перезагрузки) bootout
# может занять больше секунды, и следующий bootstrap того же label рискует
# race'ом со старым, ещё не до конца выгруженным сервисом на том же
# socket path. Опрос вместо слепого ожидания — тот же принцип, что уже
# использует smoke-test ping ниже по скрипту (цикл до 15с, а не один sleep).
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

# Дословная копия ipc_call()/busy_reason() из safe_backend_restart.command —
# единый источник правды по семантике занятости backend (S3/Р3). Дублирование
# осознанное: оба скрипта самодостаточны (без общего source'а), а
# test_install_backend_busy_gate_contract_S3.py извлекает их из ТЕКСТА этого
# файла и гоняет изолированно, без запуска установщика целиком.
ipc_call() {
  # Состояние выдаётся только после полного валидного ответа IPC. Тексты
  # диктовки/встречи не попадают ни в shell output, ни в аргументы процессов.
  python3 - "$@" <<'PY' 2>/dev/null
import json, os, re, socket, sys, time
method = sys.argv[1]
arg = sys.argv[2] if len(sys.argv) > 2 else ""
p = os.path.expanduser("~/Library/Application Support/KrabEar/krabear.sock")
FENCE = method in ("maintenance_fence_close", "maintenance_fence_open")
if method == "maintenance_fence_close":
    params = {"lease_sec": 60}
elif method == "maintenance_fence_open":
    params = {"token": arg}
else:
    params = {}

def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        result[key] = value
    return result

try:
    deadline = time.monotonic() + 4.0
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(4.0)
        connection.connect(p)
        connection.sendall((json.dumps({"id": "1", "method": method, "params": params}) + "\n").encode())
        data = bytearray()
        while b"\n" not in data:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or len(data) >= 1048576:
                raise TimeoutError("IPC reply limit")
            connection.settimeout(remaining)
            chunk = connection.recv(min(8192, 1048576 - len(data)))
            if not chunk:
                raise ValueError("incomplete IPC reply")
            data.extend(chunk)
    response = json.loads(data.split(b"\n", 1)[0], object_pairs_hook=unique_object)
    if not isinstance(response, dict) or response.get("id") != "1":
        raise ValueError("invalid RPC envelope")
    error = response.get("error")
    if (FENCE and response.get("ok") is False and isinstance(error, dict)
            and error.get("code") == "unknown_method"):
        # Backend старше KEG2-09: барьера нет (переходный путь деплоя).
        print("legacy")
        sys.exit(0)
    if response.get("ok") is not True:
        raise ValueError("invalid RPC envelope")
    if error is not None:
        raise ValueError("RPC error")
    result = response.get("result")
    if FENCE:
        if not isinstance(result, dict) or type(result.get("ok")) is not bool:
            raise ValueError("invalid fence result")
        if method == "maintenance_fence_open":
            print("opened" if result["ok"] else "unknown")
        elif result["ok"]:
            token = result.get("token")
            if not isinstance(token, str) or not re.fullmatch(r"[0-9a-f]{32}", token):
                raise ValueError("invalid fence token")
            print("closed " + token)
        else:
            reasons = result.get("busy_reasons") or [result.get("reason")]
            safe = [r for r in reasons if isinstance(r, str) and re.fullmatch(r"[a-z_]{1,48}", r)]
            print("busy " + (",".join(safe[:6]) or "unknown"))
        sys.exit(0)
    if not isinstance(result, dict) or ("ok" in result and result["ok"] is not True):
        raise ValueError("invalid RPC result")
    if method == "ping":
        if result.get("status") != "ok":
            raise ValueError("backend not ready")
        print('{"ok": true}')
    else:
        field = {"get_recording_state": "is_recording", "get_meeting_live_state": "active"}[method]
        value = result.get(field)
        if type(value) is not bool or result.get("privacy_mode_active") is True:
            raise ValueError("activity unknown")
        if method == "get_recording_state" and value is False:
            # Capture уже остановлен, но STT/history tail может ещё владеть G1.
            count = result.get("finalizing_count")
            finalizing = result.get("is_finalizing")
            if (type(count) is not int or count < 0
                    or type(finalizing) is not bool
                    or finalizing != (count > 0)):
                raise ValueError("finalization unknown")
            active_fields = ("owner", "generation_token", "start_request_id")
            if any(key not in result for key in active_fields):
                raise ValueError("generation unknown")
            value = finalizing or any(result[key] is not None for key in active_fields)
        print("busy" if value else "idle")
except Exception:
    if method != "ping":
        print("unknown")
PY
}

busy_reason() {
  # 0 + причина = занято/неизвестно (блокировать); 1 = оба IPC подтвердили idle.
  local rec meet
  rec=$(ipc_call get_recording_state)
  case "$rec" in
    busy) echo "recording"; return 0 ;;
    idle) ;;
    *) echo "unknown-recording"; return 0 ;;
  esac
  meet=$(ipc_call get_meeting_live_state)
  case "$meet" in
    busy) echo "meeting"; return 0 ;;
    idle) return 1 ;;
    *) echo "unknown-meeting"; return 0 ;;
  esac
}

# ── K8b: состояние установки для единой EXIT-ловушки ────────────────────────
STAGED_PLIST=""
BACKUP_PLIST=""     # приватная копия прежнего plist (LA-02); "" = копии нет/уже возвращена
KEPT_BACKUP=""      # копия, сохранённая, потому что откат пропущен (backend занят)
HAD_PLIST=0         # 1 — до установки TARGET существовал
WAS_LOADED=0        # 1 — до установки юнит был загружен в launchd
NEED_ROLLBACK=0     # 1 с первой необратимой операции (bootout) до подтверждённого успеха
FENCE_TOKEN=""      # токен maintenance_fence_close, пока старый backend мог быть жив (LA-01)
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
    *) printf '[install] launchctl print gui/%s/%s вернул код %s\n' "$UID_NUM" "$LABEL" "$rc" >&2; return 1 ;;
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
    printf '[install] ❌ установка %s уже идёт (блокировка %s, PID %s). Дождись её конца; если процесса точно нет — удали каталог блокировки вручную.\n' \
      "$LABEL" "$LOCK_DIR" "${holder:-неизвестен}" >&2
    return 1
  fi
  # Владелец мёртв: переименование атомарно, затем сверяем, что увели именно его
  # блокировку, а не свежую чужую (два одновременных «стейл»-захвата).
  stale="$LOCK_DIR.stale.$$"
  mv "$LOCK_DIR" "$stale" 2>/dev/null || return 1
  if [ "$(cat "$stale/pid" 2>/dev/null || true)" != "$holder" ]; then
    if [ ! -e "$LOCK_DIR" ]; then mv "$stale" "$LOCK_DIR" 2>/dev/null || true; fi
    printf '[install] ❌ блокировка %s перехвачена другим процессом — отказ.\n' "$LOCK_DIR" >&2
    return 1
  fi
  rm -rf "$stale"
  if mkdir "$LOCK_DIR" 2>/dev/null && echo "$$" > "$LOCK_DIR/pid"; then
    LOCK_OWNED=1
    log "снята брошенная блокировка (PID $holder завершён)"
    return 0
  fi
  printf '[install] ❌ установка %s уже идёт (блокировка %s).\n' "$LABEL" "$LOCK_DIR" >&2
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

# K8b LA-01: вернуть допуск записи, если старый backend мог остаться жив. Токен
# сбрасывается после подтверждённого bootout: процесс, закрывший fence, мёртв, а
# новый стартует с открытым fence. Ответ игнорируем — устаревший токен безвреден.
fence_release() {
  local token="$FENCE_TOKEN"
  [ -n "$token" ] || return 0
  FENCE_TOKEN=""
  ipc_call maintenance_fence_open "$token" >/dev/null || true
  return 0
}

# K8b P2-1: можно ли выгружать юнит при откате. Нет валидного ответа ping — IPC недоступен,
# сессию начать негде: откат безопасен. Ответ есть — применяем тот же busy-гейт, что и в
# основном пути, и закрываем fence (если он ещё не наш): между «idle» и bootout новая
# запись/встреча стартовать не должна. Занято/неизвестно/fence отказал → откат пропускается.
rollback_guard() {
  local fence
  [ "$(ipc_call ping)" = '{"ok": true}' ] || return 0
  if busy_reason >/dev/null; then
    return 1
  fi
  if [ -z "$FENCE_TOKEN" ]; then
    fence=$(ipc_call maintenance_fence_close) || fence=""
    case "$fence" in
      closed\ *) FENCE_TOKEN="${fence#closed }" ;;
      legacy) ;;
      *) return 1 ;;
    esac
  fi
  return 0
}

# K8b P2-2: сокет IPC держит ИМЕННО pid этого юнита (launchctl print), а не другой backend
# (дочерний процесс агента, dev-backend), который мог ответить на ping вместо нового юнита.
# lsof -a -p PID -U показывает unix-сокеты процесса с путём в колонке NAME; пустая/сбойная
# проба = «не наш».
socket_owned_by_unit() {
  local pid
  pid="$(launchctl print "gui/$UID_NUM/$LABEL" 2>/dev/null | grep -m1 -E '^[[:space:]]*pid = [0-9]+' | tr -dc '0-9')"
  [ -n "$pid" ] || return 1
  lsof -nP -a -p "$pid" -U 2>/dev/null | grep -qF "$SOCKET"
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
# возвращает прежний юнит, затем возвращает допуск записи, чистит временные
# файлы и снимает блокировку. Код выхода сохраняется.
cleanup_install() {
  local rc=$?
  trap '' INT TERM HUP
  trap - EXIT
  if [ "$NEED_ROLLBACK" -eq 1 ]; then
    NEED_ROLLBACK=0
    rollback_install || true
    [ "$rc" -ne 0 ] || rc=1
  fi
  fence_release
  [ -z "$STAGED_PLIST" ] || rm -f -- "$STAGED_PLIST"
  [ -z "$BACKUP_PLIST" ] || rm -f -- "$BACKUP_PLIST"
  maint_lock_release
  install_lock_release
  exit "$rc"
}

[ -f "$TEMPLATE" ] || fail "template not found: $TEMPLATE"
[ -d "$ROOT_DIR/.venv_krab_ear" ] || fail "venv missing: $ROOT_DIR/.venv_krab_ear (run Start Krab Ear.command once)"

trap cleanup_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

mkdir -p "$HOME/Library/Application Support/KrabEar"
install_lock_acquire || exit 1
maint_lock_acquire || exit 1
mkdir -p "$ROOT_DIR/logs"
mkdir -p "$HOME/Library/LaunchAgents"

# HF_TOKEN resolution order:
#   1. env var HF_TOKEN (если пользователь выставил вручную)
#   2. ~/Library/Application Support/KrabEar/.secrets (KRAB_EAR_HF_TOKEN=...)
#   3. интерактивный prompt (fallback)
# Сам .secrets файл НЕ коммитится (gitignore), живёт вне репо.
SECRETS_FILE="$HOME/Library/Application Support/KrabEar/.secrets"
if [ -z "${HF_TOKEN:-}" ] && [ -f "$SECRETS_FILE" ]; then
  # shellcheck disable=SC1090
  HF_TOKEN_FROM_SECRETS="$(grep -E '^KRAB_EAR_HF_TOKEN=' "$SECRETS_FILE" | head -1 | cut -d= -f2- || true)"
  [ -n "$HF_TOKEN_FROM_SECRETS" ] && HF_TOKEN="$HF_TOKEN_FROM_SECRETS"
fi
# Токен ОПЦИОНАЛЕН: нужен только для pyannote-диаризации говорящих. Пустой ввод
# (или KRAB_EAR_SKIP_HF_TOKEN=1 для неинтерактивных вызовов) = пропустить —
# HF-ключи тогда целиком вырезаются из plist. Пустую строку в env оставлять
# НЕЛЬЗЯ: битый/пустой HF_TOKEN ломает даже анонимные загрузки моделей (401).
if [ -z "${HF_TOKEN:-}" ] && [ "${KRAB_EAR_SKIP_HF_TOKEN:-0}" != "1" ]; then
  printf '[install] HF-токен (Hugging Face, для диаризации говорящих — опционально).\n'
  printf '[install] Enter = пропустить (диаризация отключится, остальное работает): '
  read -rs HF_TOKEN
  printf '\n'
fi
if [ -z "${HF_TOKEN:-}" ]; then
  log "HF-токен пропущен — диаризация говорящих отключена"
  HF_TOKEN=""
fi

# Подготавливаем и проверяем приватный plist до остановки сервиса.
log "render template → $TARGET"
STAGED_PLIST="$(printf '%s' "$HF_TOKEN" |
  python3 "$ROOT_DIR/scripts/render_launchagent_plist.py" "$TEMPLATE" "$TARGET" "$HOME" "$ROOT_DIR")" ||
  fail "не удалось подготовить plist"
if ! plutil -lint "$STAGED_PLIST" >/dev/null; then
  fail "plutil lint failed для нового plist"
fi

# Busy-гейт перед переустановкой юнита (инцидент 2026-07-22: bootout под
# диктовкой безвозвратно теряет аудио — оно живёт только в памяти процесса).
# Отсутствие сокета не доказывает отсутствие владельца аудио. Первичная
# установка/recovery без IPC требуют существующего явного --force.
#
# K8b LA-01: idle-снимок (два IPC-вызова) — лишь предпроверка с понятной
# причиной. Барьер — maintenance_fence_close: backend атомарно с проверкой покоя
# закрывает допуск новых записи/встречи/CallAssist на 60 с и отдаёт токен, так
# что между «idle» и bootout новая сессия стартовать не может (как в
# safe_backend_restart.command). Старый backend без метода — громкое
# предупреждение и установка по снимку (переходный путь деплоя).
if [ "$FORCE" -eq 1 ]; then
  log "--force: busy-гейт пропущен"
else
  DEADLINE=$(( $(date +%s) + WAIT_SEC ))
  while :; do
    # 🔴 Вызывать busy_reason ТОЛЬКО внутри if/while: скрипт под `set -e`,
    # а busy_reason по контракту возвращает 1, когда backend свободен. Голый
    # `REASON=$(busy_reason)` отдельным statement'ом под set -e молча завершил
    # бы установку на КАЖДОМ свободном прогоне — гейт инвертировался бы в
    # вечный отказ (см. test_busy_reason_never_called_as_bare_assignment_under_set_e).
    if REASON=$(busy_reason); then
      :
    else
      FENCE=$(ipc_call maintenance_fence_close) || FENCE=""
      case "$FENCE" in
        closed\ *) FENCE_TOKEN="${FENCE#closed }"; break ;;
        legacy)
          log "⚠️ backend без maintenance_fence (старше KEG2-09) — барьера нет, установка по снимку (переходный путь деплоя)"
          break ;;
        busy\ *) REASON="fence:${FENCE#busy }" ;;
        *) REASON="fence-unknown" ;;
      esac
    fi
    if [ "$WAIT_SEC" -eq 0 ]; then
      fail "активная сессия ($REASON) или состояние не подтверждено — переустановка запрещена. Дождись окончания, запусти с --wait N или осознанно --force."
    fi
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
      fail "сессия ($REASON) не закончилась за ${WAIT_SEC}с"
    fi
    log "идёт $REASON — жду… ($(( DEADLINE - $(date +%s) ))с осталось)"
    sleep 3
  done
fi

# С закрытым fence (lease 60 с) — только быстрые локальные операции до bootout.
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

# С этой точки любой выход до подтверждённого запуска (сбой mv/bootstrap/smoke,
# set -e, сигнал) откатывает установку.
NEED_ROLLBACK=1
# K8b P3(a): как в REST — выгрузка подтверждается (только код 113), иначе отказ ДО замены
# plist. Токен fence сбрасываем лишь после подтверждённой выгрузки: пока старый процесс
# мог остаться жив, допуск записи надо вернуть при выходе.
if [ "$WAS_LOADED" -eq 1 ]; then
  log "bootout gui/$UID_NUM/$LABEL (была загружена старая версия)"
  launchctl bootout "gui/$UID_NUM/$LABEL" 2>&1 || true
  if wait_for_bootout "$LABEL" 5; then FENCE_TOKEN=""; else fail_with_rollback "bootout не подтверждён, plist не тронут"; fi
fi

# Подмена в том же каталоге сохраняет права временного файла.
mv -f -- "$STAGED_PLIST" "$TARGET" || fail_with_rollback "не удалось заменить plist"
STAGED_PLIST=""

# 4. Bootstrap в gui domain текущего пользователя
log "bootstrap gui/$UID_NUM $TARGET"
launchctl bootstrap "gui/$UID_NUM" "$TARGET" || fail_with_rollback "bootstrap failed"

# 5. Smoke test: ждём валидный IPC ping от процесса ЭТОГО юнита (backend стартует ~5-8с
#    на загрузку Whisper + pyannote моделей при первом запуске, при холодном старте дольше).
#    Бюджет: до 45 попыток и не более 60 с по часам; ipc_call сам ограничен 4 с на попытку,
#    так что общий срок реально ограничен ~64 с (а не «15 сек», как раньше).
#    K8b LA-05: проверка через ipc_call ping — он читает ответ до '\n', парсит
#    JSON, сверяет id, error и result.status == "ok"; на сбое печатает пусто.
#    Вызов только внутри `if`: неудачная попытка (ConnectionRefused на устаревшем
#    сокете, таймаут) обязана приводить к следующей итерации, а не к молчаливому
#    выходу под `set -e`.
#    K8b P2-2: ответ принимается, только если сокет держит pid юнита (socket_owned_by_unit):
#    при WAS_LOADED=0 сокетом может владеть другой backend, и «✅» был бы ложным.
log "ждём IPC ping на $SOCKET ..."
SMOKE_DEADLINE=$(( $(date +%s) + 60 ))
for i in $(seq 1 45); do
  if [ "$(date +%s)" -ge "$SMOKE_DEADLINE" ]; then
    break
  fi
  if [ -S "$SOCKET" ] && [ "$(ipc_call ping)" = '{"ok": true}' ] && socket_owned_by_unit; then
    # Сначала игнорируем сигналы: сигнал между сбросом флага и exit 0 дал бы 143 при
    # успехе, а до сброса — откат уже подтверждённой установки.
    trap '' INT TERM HUP
    NEED_ROLLBACK=0
    log "✅ backend ответил на ping"
    log "✅ Variant B установлен. Label: $LABEL"
    log "   status:  launchctl print gui/$UID_NUM/$LABEL"
    log "   stop:    launchctl bootout gui/$UID_NUM/$LABEL"
    log "   logs:    tail -f $ROOT_DIR/logs/krab-ear-backend.out.log"
    exit 0
  fi
  sleep 1
done

fail_with_rollback "backend не ответил на ping от процесса юнита за 60 сек (смотри $ROOT_DIR/logs/krab-ear-backend.err.log)"
