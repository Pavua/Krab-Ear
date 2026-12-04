"""Локальное хранилище настроек и безлимитной истории Krab Ear.

Ключевые требования:
1) история хранится в append-only NDJSON;
2) удаление делается tombstone-записями;
3) статусы вставки обновляются отдельным журналом;
4) все операции записи защищены file-lock и атомарными replace.
"""

from __future__ import annotations

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import errno
import fcntl
import hashlib
import json
import re
import logging
import os
from pathlib import Path
import stat
import sys
import threading
import time
from typing import Any, Iterator, TYPE_CHECKING
import uuid

from core.parsing_utils import safe_json_loads

from .ipc_errors import IpcOperationalError, PrivacyPolicyUnknownRefusal
from .models import DEFAULT_SETTINGS, HistoryItem
# A5.3 карточка A (slice 1): типизация policy snapshot живёт в отдельном модуле,
# который НЕ импортирует state_store — циклического импорта нет (authorizer
# ничего не знает о store). Reader — ниже в этом файле, commit — тоже здесь.
from .plaintext_export_authorization import (
    CAPTURE_EPOCH_BINDING_KEY,
    MAX_POLICY_BYTES,
    POLICY_REVISION_KEY,
    REASON_UNKNOWN_DUPLICATE_KEYS,
    REASON_UNKNOWN_INVALID_REVISION,
    REASON_UNKNOWN_MISSING_KEY,
    REASON_UNKNOWN_MISSING_REVISION,
    REASON_UNKNOWN_MISSING_SETTINGS,
    REASON_UNKNOWN_NON_BOOL,
    REASON_UNKNOWN_NON_REGULAR,
    REASON_UNKNOWN_NOT_OBJECT,
    REASON_UNKNOWN_OVERSIZE,
    REASON_UNKNOWN_PROVIDER_ERROR,
    REASON_UNKNOWN_UNREADABLE,
    REASON_UNKNOWN_UNSTABLE,
    PolicyFingerprint,
    PolicySnapshot,
    PolicyState,
    is_valid_policy_revision,
    unknown_snapshot,
)
from core.search_index import SearchIndex

if TYPE_CHECKING:
    from .history_crypto import HistoryCrypto

logger = logging.getLogger("KrabEar.Backend.Store")

# Sentry KRAB-EAR-BACKEND-1V follow-up (2026-08-09): _lock() is one
# process-wide fcntl.flock(LOCK_EX), shared by ~50+ call sites. When a
# thread gets stuck WHILE HOLDING it (e.g. abandoned by the 180s IPC
# backstop-timeout but still blocked inside the syscall), every unrelated
# method that touches this lock — even ones with no expensive work of their
# own, like get_memory_stats via the post-handler privacy-gate read in
# cached_settings() — freezes too, piling up worker threads + IPC connection
# slots faster than the 180s backstop can reclaim them
# ("IPC: лимит 64 коннектов исчерпан"). See
# project_sentry_sweep_2026-08-05_ping_lock_contention.md for the full
# investigation.
#
# _LOCK_SLOW_WARN_SEC gates a diagnostic-only WARNING (who holds it / how
# long) that never changes behavior. _LOCK_ACQUIRE_TIMEOUT_SEC bounds actual
# ACQUISITION: a caller that can't get the flock within this deadline raises
# StateStoreLockTimeout instead of blocking forever. This affects ONLY
# callers who are WAITING — a thread that already holds the lock (e.g.
# migrate_history_encryption re-encrypting a large history under a single
# `with self._lock():`) is completely unaffected and keeps it for as long
# as it needs; the fix is bounding the QUEUE, not the WORK. 30s is chosen to
# be comfortably above any known legitimate hold (in-memory dict ops, small
# NDJSON appends/reads — observed sub-second even for large histories) while
# staying well under the 180s IPC backstop, so a genuinely stuck holder now
# frees up waiting connections in ~30s instead of ~180s-and-then-leaked.
_LOCK_SLOW_WARN_SEC = 2.0
_LOCK_ACQUIRE_TIMEOUT_SEC = 30.0
_LOCK_POLL_INTERVAL_SEC = 0.05
_UNCONDITIONAL_SETTINGS_COMMIT = object()
# Маркер «поколение lock-файла не доверено»: длиннее любого pread(64).
_UNTRUSTED_LOCK_EPOCH = b"\x00" * 65
# Устойчивый отказ identity (hardlink) не должен давать warning на каждый вход.
_LOCK_IDENTITY_WARN_INTERVAL_SEC = 60.0


#: Пометка purge: снята ссылка на месте каталога копий настроек профиля.
BACKUPS_LINK_REMOVED_NOTE = "settings_backups_symlink_removed_target_untouched"
#: Пометка следующих очисток: ссылку снимали раньше, цель за ней не очищалась.
BACKUPS_LINK_TARGET_REMAINS_NOTE = "settings_backups_link_target_may_remain"


class StateStoreLockTimeout(IpcOperationalError):
    """Raised when ``_lock()`` cannot acquire the exclusive flock within the
    configured deadline (see ``_LOCK_ACQUIRE_TIMEOUT_SEC`` above).

    Subclasses ``IpcOperationalError`` so ``handle_request`` treats it as a
    genuine operational failure (loud: ``internal_error`` + Sentry), not a
    normal validation outcome — this is a stuck/contended lock, not a bad
    parameter.
    """


class StateStoreLockUpgradeError(IpcOperationalError):
    """Raised when the SAME thread, already holding a shared (``LOCK_SH``)
    ``_lock()``, nests into an exclusive (``LOCK_EX``) request.

    Спека 2026-08-13 (shared read lock): POSIX ``flock`` не даёт атомарного
    апгрейда SH→EX на одном и том же файловом дескрипторе — блокирующая
    попытка самозаклинила бы тред (он сам держит SH, который блокирует его
    же EX-запрос), а слепое повторное использование per-thread
    reentrancy-счётчика (фикс #1872) тихо продолжило бы работу ПОД
    разделяемым локом — запись прошла бы без единой ошибки, конкурентно с
    другими читателями. Это тише и хуже дедлока, поэтому апгрейд обязан
    падать ГРОМКО, а не молча продолжать (см. §3 спеки).

    Subclasses ``IpcOperationalError`` — это ошибка вызывающего кода
    (симметричная ситуация с апгрейдом лока не должна возникать в
    production), должна быть громкой (Sentry), а не тихим ``invalid_request``.
    """


class StateStoreLockReplaced(IpcOperationalError):
    """``_lock()`` взял flock на inode, который больше не лежит по пути lock-файла.

    Такой flock не исключает purge и другие процессы, поэтому операцию нельзя
    пускать в тело: кэши сброшены, лок отпущен, следующий вход открывает путь
    заново. Подкласс ``IpcOperationalError`` — громкая операционная ошибка,
    как ``StateStoreLockTimeout``.
    """


class HistoryEncryptionUnavailable(IpcOperationalError):
    """Нельзя сохранить новую запись, когда обязательное шифрование недоступно."""


class HistoryWriteRefusedUntilRepair(HistoryEncryptionUnavailable):
    """Новая запись ждёт ремонта приватности.

    Политика неизвестна, очистка оставила признак «шифрование могло быть
    включено», а настройки не дают ни явного «выключено», ни ключа. Ожидаемый
    отказ: dispatch отвечает кодом ``code``.
    """

    code = "privacy_repair_required"

    def __init__(self) -> None:
        super().__init__(
            "Запись истории отложена: настройки приватности нужно восстановить. "
            "Откройте раздел приватности и нажмите «Восстановить (приватность ВКЛ)»."
        )


class StateStoreSettingsConflictError(IpcOperationalError):
    """Устаревший RMW не может затереть настройки другого процесса."""


class SettingsCommitDurabilityUnknown(OSError):
    """settings.json уже заменён (новые настройки видимы), но fsync каталога не прошёл.

    Это не отказ записи: исход по долговечности неизвестен. Подкласс ``OSError`` —
    прежние обработчики ``OSError`` ведут себя как раньше.
    """


class StateStoreSettingsCorruptError(IpcOperationalError):
    """Нельзя перезаписать повреждённые settings дефолтами без восстановления."""


# A5.2a: явный реестр десяти управляемых журналов истории. Единый источник имён
# для policy-guard'ов без StateStore-ссылки (DataMigrator,
# TranscriptVersionManager). Не glob — см. спеку A5 §1.
HISTORY_JOURNAL_FILENAMES: tuple[str, ...] = (
    "history.ndjson",
    "history_tombstones.ndjson",
    "history_purged_ids.ndjson",
    "history_status.ndjson",
    "history_tags.ndjson",
    "history_favorites.ndjson",
    "history_annotations.ndjson",
    "history_text_updates.ndjson",
    "history_action_items.ndjson",
    "history_calendar_links.ndjson",
)


def history_journal_paths(data_dir: Path) -> tuple[Path, ...]:
    """Явный набор путей десяти управляемых журналов истории."""
    base = Path(data_dir)
    return tuple(base / name for name in HISTORY_JOURNAL_FILENAMES)


def has_encrypted_history_in(
    journal_paths,
    *,
    unreadable_is_encrypted: bool = True,
    tolerate_invalid_utf8: bool = False,
    reject_nonregular: bool = False,
) -> bool:
    """Есть ли ENC1-строки в любом из переданных журналов.

    P2: перед open() проверяется регулярность записи (lstat + S_ISREG),
    чтобы FIFO/каталог/сокет не блокировали процесс под эксклюзивным flock.

    Fail-closed: существующий журнал, который не удалось проверить (ошибка
    чтения или UTF-8), считается «возможно зашифрован» — иначе потерянный
    settings.json плюс нечитаемый ENC1-журнал читались бы как шифрование OFF
    и новые записи шли бы открытым текстом.

    ``unreadable_is_encrypted=False`` — только для guard'ов, которым нужно ДОКАЗАННОЕ
    наличие ENC1 (блок ON→OFF в save_settings): нечитаемый файл не доказательство и не
    должен блокировать любую запись настроек.

    ``tolerate_invalid_utf8=True`` — для миграции, которая сохраняет повреждённые
    строки побайтно. Ошибка доступа по-прежнему блокирует миграцию.
    При ремонте reject_nonregular=True запрещает копии при непроверенном журнале.
    """
    from backend.history_crypto import SENTINEL

    errors = "strict" if unreadable_is_encrypted and not tolerate_invalid_utf8 else "surrogateescape"
    for raw in journal_paths:
        path = Path(raw)
        try:
            st = os.lstat(path)
            if not stat.S_ISREG(st.st_mode):
                if reject_nonregular:
                    return True
                continue
        except FileNotFoundError:
            continue
        except OSError:
            if unreadable_is_encrypted:
                return True
            continue
        try:
            # Universal newline учитывает старые CR-журналы.
            with path.open("r", encoding="utf-8", errors=errors) as fh:
                if any(line.lstrip().startswith(SENTINEL) for line in fh):
                    return True
        except FileNotFoundError:
            continue
        except (OSError, UnicodeError):
            if unreadable_is_encrypted:
                return True
            continue
    return False


# ── A5.3 карточка A, slice 1: вспомогательные функции чтения policy snapshot ──
# Живут здесь, а не в plaintext_export_authorization, чтобы тот модуль оставался
# чистой типизацией и не зависел от state_store.

#: Ключи, из которых снимается policy. Порядок фиксирован (все три обязательны).
POLICY_FLAG_KEYS: tuple[str, ...] = (
    "history_encryption_enabled",
    "privacy_mode_enabled",
)

# ── A5.3 карточка A, slice 1: исходы startup-инициализации policy (§7.2) ──
# Константы (не текст для UI): вызывающий startup-код логирует их как маркеры,
# а тесты пинят поведение по ним.

#: Достоверно новый профиль (data_dir создан этим startup, settings.json не было):
#: явная инициализация bool-дефолтов + новая internal revision.
STARTUP_POLICY_INITIALIZED = "startup_policy_initialized"
#: Legacy с обоими валидными bool, но без валидной ревизии → обычная миграция под
#: store lock: те же флаги + новая ревизия, БЕЗ grant (разрешено п.8).
STARTUP_POLICY_MIGRATED_LEGACY = "startup_policy_migrated_legacy"
#: Профиль уже известен (валидные флаги + валидная ревизия) — записи не было.
STARTUP_POLICY_ALREADY_KNOWN = "startup_policy_already_known"
#: Профиль неполен/невалиден (нет ключа, не-bool, битый JSON, не-объект) — остаётся
#: UNKNOWN до обычного validated settings repair/save. Startup НЕ пишет.
STARTUP_POLICY_LEFT_UNKNOWN = "startup_policy_left_unknown"


class _DuplicateKeyError(Exception):
    """В settings.json встретился дублирующийся ключ объекта.

    Намеренно НЕ ``ValueError``: разбор обязан отличать «дубликат ключа» от
    «битый JSON» — это разные машинные причины UNKNOWN.
    """


def _reject_duplicate_keys(pairs):
    """``object_pairs_hook``: отвергает объект с дублем ключа.

    Детектится на ЛЮБОМ уровне вложенности (строже, чем требует контракт для
    policy-ключей) — fail-closed: неоднозначный источник истины не принимается.
    """
    result: dict = {}
    for key, value in pairs:
        if key in result:
            raise _DuplicateKeyError(key)
        result[key] = value
    return result


def _same_stat_identity(left, right) -> bool:
    """Совпадение dev/ino/size/mtime_ns/ctime_ns — метрика стабильности (§7.3).

    Сравниваются только метаданные: содержимое уже зафиксировано как raw_bytes
    и пойдёт в SHA256 того же снимка.
    """
    return (
        left.st_dev == right.st_dev
        and left.st_ino == right.st_ino
        and left.st_size == right.st_size
        and left.st_mtime_ns == right.st_mtime_ns
        and left.st_ctime_ns == right.st_ctime_ns
    )


def _read_capped(fd: int, cap: int) -> bytes:
    """Прочитать не более ``cap + 1`` байт из уже открытого дескриптора.

    Один лишний байт — это детектор «файл вырос между fstat и read»: он
    позволяет отличить oversize, не читая файл целиком (потолок памяти жёсткий).
    """
    chunks: list[bytes] = []
    remaining = cap + 1
    while remaining > 0:
        chunk = os.read(fd, remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_history_encryption_flag(
    settings_path: Path,
    journal_paths,
    *,
    push_error=None,
) -> bool:
    """Fail-closed чтение флага ``history_encryption_enabled``.

    Вынесено из ``StateStore._read_encryption_flag_unlocked`` (A5 #2049) без
    изменения семантики, чтобы тот же механизм могли использовать
    policy-guard'ы без StateStore-ссылки. Семантика:
      * нет settings + нет ENC1 → False (свежий профиль);
      * нет settings + ENC1 в любом журнале → True + громко;
      * нет ключа флага + ENC1 → True + громко;
      * флаг не bool → True + громко;
      * битый/не объект/ошибка чтения → True + громко.
    """
    settings_path = Path(settings_path)
    journal_paths = tuple(Path(p) for p in journal_paths)

    def _flag(message: str) -> bool:
        if push_error is not None:
            try:
                push_error("history.encrypt_fail", message, "error")
            except Exception:  # noqa: BLE001
                logger.exception(
                    "read_history_encryption_flag: push_error failed"
                )
        return True

    try:
        if not settings_path.exists():
            # Отсутствие settings означает fresh profile только пока ни один
            # локальный журнал не содержит уже зашифрованных строк.
            if has_encrypted_history_in(journal_paths):
                return _flag(
                    "settings missing while encrypted history exists; "
                    "assuming enabled"
                )
            return False
        payload = safe_json_loads(
            settings_path.read_text(encoding="utf-8"),
            default=None,
            context="settings.json (encryption flag check)",
        )
        if isinstance(payload, dict):
            if "history_encryption_enabled" not in payload:
                if has_encrypted_history_in(journal_paths):
                    return _flag(
                        "encryption flag missing beside ENC1 history; "
                        "assuming enabled"
                    )
                return False
            flag = payload["history_encryption_enabled"]
            if isinstance(flag, bool):
                return flag
            return _flag(
                "encryption flag has invalid type; assuming enabled"
            )
    except Exception as exc:  # noqa: BLE001
        logger.exception(
            "StateStore._read_encryption_flag_unlocked: ошибка чтения"
        )
        return _flag(
            "encryption flag unreadable, assuming enabled: "
            f"{type(exc).__name__}: {exc}"
        )
    logger.error(
        "StateStore._read_encryption_flag_unlocked: settings не объект, "
        "считаем шифрование включённым"
    )
    return _flag(
        "encryption flag unreadable (settings not an object), "
        "assuming enabled"
    )


# A5.2a: тот же файл, что StateStore._lock (data_dir/history.lock). Отдельный
# module-level helper нужен sink'ам без StateStore-ссылки (DataMigrator,
# TranscriptVersionManager), чтобы политику можно было перепроверить ПОД тем же
# межпроцессным flock, что и save_settings.
_HISTORY_FLOCK_TIMEOUT_SEC = 30.0
_HISTORY_FLOCK_POLL_SEC = 0.05
_HISTORY_FLOCK_STATE_LOCK = threading.Lock()
_HISTORY_FLOCK_DEPTH: dict[tuple[int, str], int] = {}


def _history_flock_key(data_dir: Path) -> tuple[int, str]:
    lock_path = Path(data_dir) / "history.lock"
    try:
        resolved = str(lock_path.resolve())
    except OSError:
        resolved = str(lock_path)
    return threading.get_ident(), resolved


@contextmanager
def history_flock(
    data_dir: Path,
    *,
    timeout_sec: float = _HISTORY_FLOCK_TIMEOUT_SEC,
) -> Iterator[None]:
    """Эксклюзивный flock на ``<data_dir>/history.lock``.

    Это ТОТ ЖЕ файл, который берёт ``StateStore._lock``. Нужен sink'ам без
    StateStore-ссылки, чтобы перепроверка политики и запись выполнялись под
    одним межпроцессным lock'ом с ``save_settings``.

    Реентерабельность: ВНУТРИ этого helper'а — per-thread depth по resolved
    пути (nested вход того же треда — no-op). 🔴 НЕ реентерабелен относительно
    ``StateStore._lock``: если тот же тред уже держит ``store._lock()`` на этом
    файле, flock на новом fd заблокируется. Поэтому helper вызывается ТОЛЬКО из
    sink'ов, которые по инварианту не выполняются под store._lock
    (``save_version``/``revert_to_version``/``migrate``/``rollback_migration``);
    hooks компактирования сюда не входят.

    Захват ограничен ``timeout_sec`` (``StateStoreLockTimeout`` вместо вечного
    ожидания) — потенциальный дедлок превращается в громкий отказ.
    """
    key = _history_flock_key(data_dir)
    with _HISTORY_FLOCK_STATE_LOCK:
        depth = _HISTORY_FLOCK_DEPTH.get(key, 0)
        reentrant = depth > 0
        if reentrant:
            _HISTORY_FLOCK_DEPTH[key] = depth + 1
    if reentrant:
        try:
            yield
        finally:
            with _HISTORY_FLOCK_STATE_LOCK:
                current = _HISTORY_FLOCK_DEPTH.get(key, 1) - 1
                if current <= 0:
                    _HISTORY_FLOCK_DEPTH.pop(key, None)
                else:
                    _HISTORY_FLOCK_DEPTH[key] = current
        return

    lock_path = Path(data_dir) / "history.lock"
    lock_path.touch(exist_ok=True)
    lock_file = lock_path.open("a+", encoding="utf-8")
    deadline = time.monotonic() + max(0.0, timeout_sec)
    try:
        while True:
            try:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise StateStoreLockTimeout(
                        f"history_flock: не получил exclusive flock на "
                        f"{lock_path} за {timeout_sec:.2f}с"
                    )
                time.sleep(_HISTORY_FLOCK_POLL_SEC)
    except BaseException:
        lock_file.close()
        with _HISTORY_FLOCK_STATE_LOCK:
            _HISTORY_FLOCK_DEPTH.pop(key, None)
        raise
    with _HISTORY_FLOCK_STATE_LOCK:
        _HISTORY_FLOCK_DEPTH[key] = 1
    try:
        yield
    finally:
        with _HISTORY_FLOCK_STATE_LOCK:
            _HISTORY_FLOCK_DEPTH.pop(key, None)
        try:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
        finally:
            lock_file.close()


#: Обычные файлы, не являющиеся унаследованным состоянием профиля: locks/logs
#: самого backend и то, что агент и установщики кладут в каталог данных ДО его
#: первого старта (на чистой установке каталог всегда уже существует). Только
#: точные имена; новый писатель в каталог данных обязан быть добавлен сюда явно.
#: launchd пишет свои stdout/stderr вне каталога данных.
_SERVICE_FILES = frozenset({
    "history.lock", "backend.log",
    # Барьер «запись ↔ очистка»: случайное поколение, данных нет; создаётся уже
    # первой записью настроек. Что профиль очищали, помнит PROFILE_INITIALIZED_MARKER.
    ".timeline-purge-guard",
    "agent.lock",  # SingleInstanceGuard.swift, acquireFileLock
    "agent.log", "agent.log.1", "agent.log.2", "agent.log.3",  # AgentLogger.swift
    "agent-recovery.log", "agent-recovery.1.log",  # AgentRecoveryLogger.swift
    "project_root",  # scripts/bootstrap_backend.command
    ".secrets",  # HF-токен, положенный до install_*_launchagent.command
})

#: Маркер «первым на пустом каталоге стартовал отдельный REST». REST пишет его на
#: импорте, пока каталог ещё пуст (до ``temp_uploads/`` и ``rest_api_key``). Только
#: при нём следы REST (``_REST_TRACE_FILES``, пустой ``temp_uploads``) служебные:
#: у старого профиля без маркеров те же следы остаются после privacy-purge, и
#: пропажа ``settings.json`` выдала бы его за новый (privacy OFF). Без маркера
#: следы REST — унаследованное состояние (fail-closed UNKNOWN).
REST_FIRST_INSTALL_MARKER = ".rest_first_install"

#: Файлы ensure_rest_api_key. Временные .rest_api_key.<rand> сюда не входят:
#: остаток — прерванная запись, «не новый» профиль для неё допустим.
_REST_TRACE_FILES = frozenset({"rest_api_key", ".rest_api_key.lock"})

#: Маркер «backend уже стартовал на этом профиле». Пишется стартовой
#: инициализацией policy и намеренно ПЕРЕЖИВАЕТ privacy-purge (в нём нет
#: пользовательских данных, только факт): после purge журналы пусты, а
#: следы REST-first установки служебные — без маркера пропажа ``settings.json``
#: выглядела бы чистой установкой и давала бы privacy OFF.
PROFILE_INITIALIZED_MARKER = ".profile_initialized"

#: Сколько копий битого ``settings.json`` держать (старые удаляются).
MAX_CORRUPT_SETTINGS_COPIES = 5

#: Каталоги, которые standalone REST создаёт на импорте модуля ДО первого старта
#: backend. Служебные, только пока ПУСТЫ, это настоящий каталог (не симлинк) и
#: есть ``REST_FIRST_INSTALL_MARKER``.
_REST_TRACE_EMPTY_DIRS = frozenset({"temp_uploads"})

#: Причины UNKNOWN, которые лечит явный ремонт владельца: файла нет или его
#: содержимое не задаёт policy. Ввод-вывод (симлинк, нерегулярный файл,
#: нестабильное чтение, ошибка провайдера) ремонт не лечит; legacy без ревизии
#: мигрирует startup. UNREADABLE ремонтируется, только если файл — обычный и
#: читается (битый JSON), это перепроверяется под локом.
REPAIRABLE_POLICY_REASONS = frozenset({
    REASON_UNKNOWN_MISSING_SETTINGS,
    REASON_UNKNOWN_UNREADABLE,
    REASON_UNKNOWN_NOT_OBJECT,
    REASON_UNKNOWN_DUPLICATE_KEYS,
    REASON_UNKNOWN_MISSING_KEY,
    REASON_UNKNOWN_NON_BOOL,
    REASON_UNKNOWN_INVALID_REVISION,
})


_CORRUPT_ENCRYPTION_ON_RE = re.compile(rb'"history_encryption_enabled"\s*:\s*true\b')


def _is_id_only_line(json_str: str) -> bool:
    """Строка журнала из одного ``id`` (удаление, ledger): содержимого в ней нет."""
    try:
        payload = json.loads(json_str)
    except ValueError:
        return False
    return isinstance(payload, dict) and set(payload) == {"id"}


def _corrupt_settings_enable_encryption(raw: bytes) -> bool:
    """Есть ли в битом settings.json однозначное ``history_encryption_enabled: true``.

    Только положительное свидетельство (fail-closed для ремонта): разбираемый JSON —
    любое вхождение ключа верхнего уровня со значением ``true`` (дубли тоже);
    неразбираемый (обрезанный) — тот же литерал в байтах. Отсутствие флага ничего
    не доказывает и OFF не означает.
    """
    hits: list[list[tuple[str, Any]]] = []

    def _hook(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        hits.append(pairs)
        return dict(pairs)

    try:
        payload = json.loads(raw, object_pairs_hook=_hook)
    except (ValueError, TypeError, RecursionError):
        return bool(_CORRUPT_ENCRYPTION_ON_RE.search(raw))
    if not isinstance(payload, dict) or not hits:
        return False
    # Последний объект из hook — верхний уровень (hook зовётся изнутри наружу).
    return any(key == "history_encryption_enabled" and value is True for key, value in hits[-1])


class StateStore:
    """Фасад для настроек и истории backend-сервиса."""

    def __init__(
        self,
        data_dir: Path,
        compact_threshold_bytes: int = 25 * 1024 * 1024,
        lock_acquire_timeout_sec: float = _LOCK_ACQUIRE_TIMEOUT_SEC,
        *,
        startup_owned_lock_path: Path | None = None,
    ) -> None:
        self.data_dir = data_dir
        self._startup_owned_lock_path = (
            Path(startup_owned_lock_path).parent.resolve(strict=False) / Path(startup_owned_lock_path).name
            if startup_owned_lock_path is not None else None
        )
        self.compact_threshold_bytes = compact_threshold_bytes
        self._lock_acquire_timeout_sec = lock_acquire_timeout_sec

        self.settings_path = self.data_dir / "settings.json"
        self.history_path = self.data_dir / "history.ndjson"
        self.tombstones_path = self.data_dir / "history_tombstones.ndjson"
        # W1756: постоянный реестр удалённых id — пережи́вает компактирование.
        # compact() дописывает сюда tombstone-id перед очисткой tombstones_path,
        # чтобы import_history_ndjson мог блокировать resurrection даже после compact.
        self.purged_ids_path = self.data_dir / "history_purged_ids.ndjson"
        self.status_path = self.data_dir / "history_status.ndjson"
        self.tags_path = self.data_dir / "history_tags.ndjson"
        self.favorites_path = self.data_dir / "history_favorites.ndjson"
        self.annotations_path = self.data_dir / "history_annotations.ndjson"
        self.vocabulary_path = self.data_dir / "vocabulary.txt"
        self.text_updates_path = self.data_dir / "history_text_updates.ndjson"
        self.action_items_path = self.data_dir / "history_action_items.ndjson"
        self.calendar_links_path = self.data_dir / "history_calendar_links.ndjson"
        self.lock_path = self.data_dir / "history.lock"

        # Только победитель atomic mkdir имеет доказательство нового профиля.
        try:
            self.data_dir.mkdir(parents=True, exist_ok=False)
        except FileExistsError:
            self._created_data_dir = False
        else:
            self._created_data_dir = True
        self._fresh_settings_pending = self._created_data_dir
        self._startup_initialization_consumed = False
        # Только для ЧТЕНИЯ флага приватности (права записи не расширяет):
        # инстанс своими глазами видел профиль пустым и с тех пор не видел ни
        # settings.json, ни стартового решения «профиль не новый». Данные,
        # накопленные после этого, — не унаследованные. Снимается навсегда
        # через forget_profile_novelty().
        self._witnessed_unused_profile = False
        self._lost_settings_warned = False
        # lexists первым: у обычного профиля settings.json есть, и каталог
        # не обходится вовсе. Висячий симлинк — тоже «что-то было».
        self._witnessed_unused_profile = self._created_data_dir or (
            not os.path.lexists(self.settings_path)
            and self._profile_has_no_inherited_state_unlocked()
        )

        for path in (
                self.history_path,
                self.tombstones_path,
                self.purged_ids_path,
                self.status_path,
                self.tags_path,
                self.favorites_path,
                self.annotations_path,
                self.vocabulary_path,
                self.text_updates_path,
                self.action_items_path,
                self.calendar_links_path):
            try:
                st = os.lstat(path)
            except FileNotFoundError:
                path.touch(exist_ok=True)
            except OSError:
                continue
            else:
                if not stat.S_ISREG(st.st_mode):
                    logger.warning(
                        "StateStore.__init__: %s — нерегулярная запись "
                        "(тип %s), touch() пропущен",
                        path.name,
                        oct(stat.S_IFMT(st.st_mode)),
                    )
                else:
                    path.touch(exist_ok=True)

        # Кэш ускоренного поиска по последним N активным записям.
        # Важно: это только read-through оптимизация, источник истины остаётся NDJSON.
        self._recent_search_index_signature: tuple[int, ...] | None = None
        self._recent_search_index: list[tuple[HistoryItem, str]] = []
        self._recent_search_index_limit = 4000

        # Инвертированный индекс для быстрого полнотекстового поиска.
        self._search_index: SearchIndex = SearchIndex()

        # D1 (wave-35 MED): O(1) in-memory existence set для set_paste_status /
        # delete_history_item.  До этого фикса существование item-а проверялось
        # через _id_exists_unlocked, который делал два O(n) скана: _load_deleted_ids
        # + _iter_history_items — оба под глобальным flock.  Теперь для check
        # достаточно одного hash-lookup.
        #
        # Инварианты:
        #   • add_history_item     → добавляет id в _active_ids
        #   • delete_history_item  → удаляет id из _active_ids
        #   • _compact_unlocked    → перестраивает _active_ids по финальному active-списку
        #   • reset_search_caches  → не трогает _active_ids (остаются корректны после purge)
        #
        # Заполняется лениво при первом обращении (lazy init), чтобы не тормозить
        # конструктор StateStore, который вызывается при каждом старте backend-а
        # до того, как lock-файл вообще прочитан.
        self._active_ids: set[str] | None = None

        # Шифрование истории (per-line AES-256-GCM).
        # Инициализируется лениво; кэшируем успешный crypto, а недоступный
        # ключ повторно запрашиваем при следующем обращении.
        self._history_crypto_initialized: bool = False
        self._history_crypto_instance = None  # HistoryCrypto | None
        self._history_crypto_epoch: bytes | None = None
        self._lock_identity_failures = 0
        self._lock_identity_warned_at: float | None = None

        # fix/statestore-lock-reentrancy-deadlock: per-thread reentrancy guard
        # for _lock() (см. докстринг _lock ниже) — НЕ файловый lock, чисто
        # in-memory защита словарей depth/fileobj. Прецедент: core/mlx_lock.py
        # (RLock — реентерабельный по той же причине).
        self._lock_reentry_guard = threading.Lock()
        self._lock_depth: dict[int, int] = {}
        self._lock_fileobj: dict[int, Any] = {}
        # 2026-08-13 (shared read lock): remembers the MODE (True=shared/
        # LOCK_SH, False=exclusive/LOCK_EX) the outermost `with self._lock():`
        # entry on this thread actually took. A nested call on the same
        # thread is compared against this — nested shared-under-shared or
        # shared-under-exclusive is a harmless no-op (real flock untouched),
        # but nested EXCLUSIVE-under-SHARED is an illegal atomic upgrade and
        # must raise StateStoreLockUpgradeError instead of silently running
        # the write under a shared lock (see §3 of the design spec). Guarded
        # by the same _lock_reentry_guard as depth/fileobj above; entry is
        # only ever written/removed together with the matching _lock_depth
        # transition (set on acquire, popped on final release).
        self._lock_mode: dict[int, bool] = {}
        # Slow-lock diagnostics (see _LOCK_SLOW_WARN_SEC above) — guarded by
        # the same _lock_reentry_guard as depth/fileobj above.
        self._lock_holder_label: str | None = None
        self._lock_holder_since: float | None = None

        # Phase B.2 — error_bus late-injection

    def _check_lock_identity_unlocked(self, fd: int) -> None:
        """Удерживаемый fd обязан быть тем же единственным обычным файлом, что по пути."""
        held = os.fstat(fd)
        named = self.lock_path.lstat()
        if (not stat.S_ISREG(named.st_mode) or held.st_nlink != 1
                or (named.st_dev, named.st_ino) != (held.st_dev, held.st_ino)):
            raise OSError("Lock-файл заменён или связан с чужим объектом")

    def _advance_history_crypto_epoch_unlocked(self) -> None:
        """Объявляет смену ключа всем процессам через тот же inode lock-файла.

        Граница доверия: поколение защищает от процессов Ear со старым ключом в
        RAM, а не от злоумышленника с правом записи в data_dir. Тот, кто может
        заменить или переименовать `history.lock`, уже может подменить и сами
        журналы; проверки identity/nlink до записи и сразу после fsync лишь
        отсекают уже заметную подмену (симлинк, hardlink, другой inode) и
        запрещают shred, но не дают гарантии против гонки в доступном на
        запись каталоге — та же граница, что у `core.pinned_file`.
        """
        with self._lock_reentry_guard:
            tid = threading.get_ident()
            if self._lock_mode.get(tid) is not False:
                raise StateStoreLockUpgradeError("Смена ключа требует EX-lock")
            fd = self._lock_fileobj[tid].fileno()
        self._check_lock_identity_unlocked(fd)
        epoch = uuid.uuid4().hex.encode("ascii")
        if os.pwrite(fd, epoch, 0) != len(epoch):
            raise OSError("Поколение ключа записано не полностью")
        os.ftruncate(fd, len(epoch))
        os.fsync(fd)
        # Повторная проверка ПОСЛЕ fsync и до возврата (до shred): подмена,
        # случившаяся во время записи, означает, что поколение увидят не все.
        self._check_lock_identity_unlocked(fd)

    def _get_history_crypto(self, *, allow_create: bool = False):
        """Возвращает ``HistoryCrypto`` или ``None`` (ленивая инициализация).

        По умолчанию только читает существующий ключ. Создание разрешают
        явная запись и миграция. Если ключ недоступен, следующий вызов повторяет
        lookup: восстановление ключа не требует записи или рестарта Store.

        🔴 Вызывается из _maybe_encrypt/_maybe_decrypt, которые в свою очередь
        вызываются из _append_history_ndjson/_read_history_ndjson_unlocked, уже
        работающих под _lock().  Поэтому load_settings() (которая захватывает
        тот же lock) здесь вызвать нельзя — deadlock.  Вместо этого читаем
        settings.json напрямую без блокировки (atomic read, файл маленький).
        """
        if not self._history_crypto_initialized or self._history_crypto_instance is None:
            self._history_crypto_initialized = True
            try:
                enabled = self._read_encryption_flag_unlocked()
                if enabled:
                    if allow_create:
                        # Только creating path берёт EX; пассивное чтение может
                        # уже держать SH, который запрещено повышать до EX.
                        with self._lock():
                            self._history_crypto_instance = self._acquire_history_crypto_unlocked()
                    else:
                        from backend.history_crypto import build_history_crypto
                        self._history_crypto_instance = build_history_crypto(allow_create=False)
                    if self._history_crypto_instance is None:
                        # Флаг включён, но ключ недоступен (Keychain) — молчать
                        # нельзя: иначе тихий plaintext при включённом флаге.
                        logger.error(
                            "StateStore: history_encryption_enabled, но "
                            "build_history_crypto вернул None"
                        )
                        self._push_error(
                            "history.encrypt_fail",
                            "encryption flag on but build_history_crypto "
                            "returned None (keychain unavailable?)",
                            severity="error",
                        )
                # else: None — default off, no-op
            except Exception:
                logger.exception("StateStore: ошибка инициализации history crypto")
        return self._history_crypto_instance

    def _acquire_history_crypto_unlocked(
        self, *, history_paths: tuple[Path, ...] | None = None,
        allow_key_creation: bool = True,
    ):
        """Fresh provider lookup; новый ключ допустим только для доказанно plaintext.

        Caller держит общий EX-lock. При restore проверяем live ∪ prospective:
        замена журнала не разрешает забыть ещё существующий старый ENC1.
        Нечитаемый/нерегулярный журнал не доказывает отсутствие ciphertext.
        """
        from backend.history_crypto import build_history_crypto

        paths = tuple(dict.fromkeys(self._history_journal_paths() + (history_paths or ())))
        allow_create = allow_key_creation
        try:
            for path in paths:
                try:
                    if not stat.S_ISREG(path.lstat().st_mode):
                        allow_create = False
                        break
                except FileNotFoundError:
                    continue
            if allow_create:
                allow_create = not has_encrypted_history_in(paths)
        except (OSError, UnicodeError):
            allow_create = False
        return build_history_crypto(allow_create=allow_create)

    def _history_journal_paths(self) -> tuple[Path, ...]:
        """Явный набор журналов, подчинённых политике шифрования истории."""
        return history_journal_paths(self.data_dir)

    def _has_encrypted_history_unlocked(self) -> bool:
        """Есть ли ENC1-строки в любом из управляемых журналов истории."""
        return has_encrypted_history_in(self._history_journal_paths())

    def _read_encryption_flag_unlocked(self) -> bool:
        """Читает флаг history_encryption_enabled из settings.json без захвата lock.

        Используется только из _get_history_crypto() (вызывается под lock).
        Безопасно: settings.json пишется атомарно через tmp + replace,
        поэтому неполные записи не встречаются.

        Fail-closed (R1, 2026-09-14): сбой чтения НЕ означает «шифрование
        выключено» — иначе битый settings тихо уводит историю в plaintext.
        Отсутствующий файл — свежий профиль (False); ошибка чтения —
        assume-enabled (True) + громкий history.encrypt_fail.

        Реализация вынесена в module-level ``read_history_encryption_flag``
        (A5.2a): тот же механизм нужен policy-guard'ам без StateStore-ссылки.
        """
        return read_history_encryption_flag(
            self.settings_path,
            self._history_journal_paths(),
            push_error=self._push_error,
        )

    def _privacy_repair_pending_unlocked(self) -> bool:
        """Очистка оставила признак шифрования, а политика не подтверждена.

        Признаком служат файл свидетельства, не записавшийся признак в памяти и
        незавершённый intent очистки — кроме случая, когда этот же процесс перед
        его очисткой проверил, что шифрования быть не могло. Caller держит store-lock.
        """
        from backend.privacy_purge_evidence import evidence_present
        from backend.timeline_purge_guard import timeline_guard

        marked = evidence_present(self.data_dir) or bool(getattr(self, "_unpersisted_purge_evidence", False))
        if not marked and not getattr(self, "_purge_ruled_out_encryption", False):
            try:
                marked = timeline_guard(self).recovery_pending()
            except OSError:
                marked = True
        if not marked:
            return False
        state = self._read_plaintext_policy_snapshot_unlocked().state
        return state not in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON)

    def _has_explicit_encryption_flag_unlocked(self) -> bool:
        """Есть ли в читаемых settings явный bool ``history_encryption_enabled``."""
        result = self._read_settings_bytes_unlocked()
        if isinstance(result, PolicySnapshot):
            return False
        try:
            payload = json.loads(result[0].decode("utf-8"), object_pairs_hook=_reject_duplicate_keys)
        except (_DuplicateKeyError, ValueError, RecursionError):
            return False
        return isinstance(payload, dict) and isinstance(payload.get("history_encryption_enabled"), bool)

    def _history_writes_wait_for_repair_unlocked(self) -> bool:
        """Приватность ждёт ремонта, а настройки не говорят, шифровать ли историю.

        Тогда любая новая запись была бы догадкой: открыто или с новым ключом.
        Явный флаг в настройках действует по обычным правилам. Под store-lock.
        """
        return self._privacy_repair_pending_unlocked() and not self._has_explicit_encryption_flag_unlocked()

    def require_history_writes_allowed_unlocked(self) -> None:
        """Отказ целиком для операций, пишущих историю пачкой. Caller держит store-lock."""
        if self._history_writes_wait_for_repair_unlocked():
            raise HistoryWriteRefusedUntilRepair()

    def _maybe_encrypt(self, json_str: str) -> str:
        """Шифрует строку JSON если шифрование включено и доступно.

        Если шифрование выключено — возвращает json_str без изменений.
        При включённом шифровании любая недоступность crypto запрещает запись.
        Пока записи ждут ремонта приватности, пишутся только строки из одного id
        (удаления, ledger) — открыто и без обращения к ключу.
        """
        if self._history_writes_wait_for_repair_unlocked():
            if _is_id_only_line(json_str):
                return json_str
            raise HistoryWriteRefusedUntilRepair()
        enabled = self._read_encryption_flag_unlocked()
        if not enabled and self.settings_path.exists():
            # Явно выключенный флаг имеет приоритет над старым crypto-кэшем.
            self._history_crypto_initialized = False
            self._history_crypto_instance = None
            return json_str
        if enabled and self._history_crypto_initialized and self._history_crypto_instance is None:
            # Флаг мог включиться после прежней plaintext-записи; повторно
            # получить ключ до записи вместо использования старого None-кэша.
            self._history_crypto_initialized = False
        crypto = self._get_history_crypto(allow_create=True)
        if crypto is None:
            if enabled:
                raise HistoryEncryptionUnavailable("history encryption unavailable")
            return json_str
        try:
            return crypto.encrypt_line(json_str)
        except Exception as exc:
            logger.exception("StateStore._maybe_encrypt: ошибка шифрования, запись отклонена")
            self._push_error(
                "history.encrypt_fail",
                f"encrypt_line failed: {type(exc).__name__}: {exc}",
                severity="error",
            )
            raise HistoryEncryptionUnavailable("history encryption failed") from exc

    def _maybe_decrypt(self, raw_line: str) -> str:
        """Дешифрует строку если она зашифрована (определяется по SENTINEL).

        Plaintext строки проходят без изменений — это обеспечивает
        безопасное сосуществование открытых и зашифрованных записей в одном файле.
        """
        from backend.history_crypto import HistoryCrypto
        if not HistoryCrypto.is_encrypted(raw_line):
            return raw_line
        if self._history_crypto_initialized and self._history_crypto_instance is None:
            # Временный отказ Keychain не должен требовать записи или рестарта,
            # чтобы повторно попробовать прочитать уже зашифрованную историю.
            self._history_crypto_initialized = False
        crypto = self._get_history_crypto()
        if crypto is None:
            logger.error(
                "StateStore._maybe_decrypt: зашифрованная строка найдена, "
                "но crypto недоступен — чтение отклонено"
            )
            raise HistoryEncryptionUnavailable("history decryption unavailable")
        try:
            return crypto.decrypt_line(raw_line)
        except Exception as exc:
            logger.exception("StateStore._maybe_decrypt: ошибка расшифровки — чтение отклонено")
            raise HistoryEncryptionUnavailable("history decryption failed") from exc

    def _push_error(self, code: str, message_debug: str, severity: str | None = None) -> None:
        """Push KrabError to attached ErrorBus if available. Late-injected attribute."""
        error_bus = getattr(self, "_error_bus", None)
        if error_bus is None:
            return
        try:
            from backend.error_bus import KrabError
            from backend.error_codes import ERROR_REGISTRY
            from datetime import datetime, timezone
            entry = ERROR_REGISTRY.get(code, {})
            err = KrabError(
                severity=severity or entry.get("severity", "warn"),
                component="history",
                code=code,
                message_user=entry.get("user_msg_ru", "Ошибка хранилища"),
                message_debug=message_debug,
                timestamp=datetime.now(timezone.utc),
                context={"data_dir": str(self.data_dir)},
                actionable=entry.get("actionable", False),
                action_id=entry.get("action_id"),
            )
            error_bus.push(err)
        except Exception as e:  # noqa: BLE001
            # Wave 222: surface push failures to Sentry instead of silent swallow
            try:
                from backend.observability import capture_exception
                capture_exception(e, "_push_error_internal")
            except Exception:
                pass  # Sentry itself failing — stay silent
            logger.exception("error_bus.push failed for code=%s", code)

    @contextmanager
    def _lock(
        self,
        timeout_sec: float | None = None,
        nowait: bool = False,
        shared: bool = False,
    ) -> Iterator[None]:
        """Глобальный lock для журналов истории и настроек.

        ``shared``: спека 2026-08-13 (shared read lock). По умолчанию
        ``False`` — поведение побайтово прежнее, ``fcntl.LOCK_EX``
        (единственный писатель/читатель одновременно). ``True`` берёт
        ``fcntl.LOCK_SH`` — несколько ЧИСТЫХ читателей держат лок
        одновременно, писатель (``LOCK_EX``) по-прежнему ждёт всех
        читателей и наоборот (обычная POSIX flock-семантика). Включать
        ТОЛЬКО для call site, чья чистота (отсутствие записи в теле)
        доказана чтением кода — см. ``_load_active_items_with_lock`` и
        ``load_settings``; запись (``save_settings`` и ~50 прочих call
        sites) остаётся ``LOCK_EX`` безусловно.

        🔴 Реентерабельность (см. ниже) обязана помнить РЕЖИМ. Вложенный
        запрос ``shared=False`` (эксклюзив) с того же треда, который уже
        держит ``shared=True`` — это атомарный SH→EX апгрейд, которого
        POSIX flock не даёт: блокирующая попытка самозаклинила бы тред (он
        сам блокирует собственный EX-запрос своим же SH), а слепой
        reentrancy-счётчик (фикс #1872) тихо продолжил бы работу ПОД
        разделяемым локом — запись прошла бы конкурентно с другими
        читателями без единой ошибки. Поэтому такой апгрейд ГРОМКО падает
        ``StateStoreLockUpgradeError`` ДО инкремента depth-счётчика, вместо
        молчаливого продолжения. Обратное — вложенный ``shared=True``
        поверх уже held ``shared=False`` (эксклюзив) — безопасно и является
        no-op (эксклюзив уже строже разделяемого), как и shared-поверх-shared.

        ``timeout_sec``: опциональный override бюджета ожидания ИМЕННО для
        этого вызова (спека 2026-08-12 settings-read-nonblocking — короткий
        read-path бюджет для ``load_settings()`` из ``SettingsService.
        cached_settings()``). ``None`` (по умолчанию) — обычное поведение,
        используется общий ``self._lock_acquire_timeout_sec`` инстанса, как
        и для всех остальных ~50 call sites этого метода — их поведение
        этим параметром не затрагивается.

        ``nowait``: спека 2026-08-12 ping-zero-wait. РОВНО ОДНА неблокирующая
        попытка ``flock(LOCK_EX | LOCK_NB)`` — лок занят другим держателем →
        немедленный ``StateStoreLockTimeout`` БЕЗ единого цикла опроса
        (``_LOCK_POLL_INTERVAL_SEC``); лок свободен → обычный успех. Когда
        ``nowait=True``, ``timeout_sec`` игнорируется целиком (эффективный
        бюджет форсируется в ``0.0``). Технически эквивалентно явной передаче
        ``timeout_sec=0.0`` (тот же ноль-раз-и-выход путь ниже), но НЕ
        переиспользует число ``0`` как sentinel: на уровне пользовательских
        настроек (``settings_read_lock_timeout_sec``, ``ping_count_lock_
        timeout_sec``) ``0`` уже ИСТОРИЧЕСКИ означает «read-path бюджет
        отключён, ждать сколько нужно инстансу» — противоположный смысл.
        Отдельный булев параметр не даёт этим двум значениям столкнуться на
        одном вызове. Используется ``HealthCheckService.handle_ping`` —
        ping ОБЯЗАН вернуться за константное время независимо от контенции
        (живой инцидент 2026-08-12 14:07:48: бюджетный подход предыдущей
        волны давал до 2.04с суммарного ожидания при нескольких попытках
        захвата на одном пути, Swift-таймаут ping — ровно 2с).

        Реентерабелен ПО ТРЕДУ (per-thread depth-counter): повторный вход с
        того же треда — no-op поверх уже взятого лока, вместо самозаклина на
        fcntl.flock (у каждого open() — свой open file description; flock не
        привязан к треду, поэтому вложенный вызов с того же треда раньше
        блокировался навечно). Реальный OS-level flock физически берётся и
        отпускается РОВНО ОДИН РАЗ — на самом внешнем входе/выходе — так что
        кросс-тредовая и кросс-процессная эксклюзивность (см.
        test_state_store_lock_invariants.py) не меняется.

        Откат при сбое фазы захвата (адверсариальный гейт Sonnet+Fable,
        HIGH): если touch()/open()/flock() бросает исключение (ENOSPC/
        EMFILE/EACCES — реалистично, у проекта есть DiskSpaceMonitor именно
        под low-disk сценарии) — инкремент depth-счётчика, уже сделанный
        выше, откатывается под тем же guard-локом, а частично открытый файл
        (open() прошёл, flock() упал) закрывается БЕЗ вызова LOCK_UN (лок
        не был взят — unlock незанятого лока не делаем). Без этого отката
        КАЖДЫЙ последующий вызов _lock() с этого же треда молча решал бы,
        что лок уже держится (depth != 0), и навсегда пропускал бы реальный
        fcntl.flock — тихий обход взаимоисключения хуже громкого дедлока,
        который чинил сам реентерабельный фикс.

        Sentry KRAB-EAR-BACKEND-1V follow-up (2026-08-09): захват ограничен
        по времени (``_lock_acquire_timeout_sec``, дефолт
        ``_LOCK_ACQUIRE_TIMEOUT_SEC``) через опрос ``LOCK_EX | LOCK_NB`` в
        цикле вместо блокирующего ``LOCK_EX`` — иначе один навсегда
        застрявший держатель (например абандонённый 180с IPC-backstop'ом,
        но всё ещё живой поток) вечно блокирует ЛЮБОЙ другой вызов, который
        копит рабочие потоки и IPC-коннекты быстрее, чем backstop успевает
        их освобождать. Таймаут действует ТОЛЬКО на ожидание захвата — уже
        держащий лок поток (например миграция шифрования всей истории под
        одним ``with self._lock():``) им не ограничен и держит лок сколько
        нужно; при истечении дедлайна бросается ``StateStoreLockTimeout``
        (тот же путь отката, что и для ENOSPC/EMFILE выше).
        """
        tid = threading.get_ident()
        with self._lock_reentry_guard:
            depth = self._lock_depth.get(tid, 0)
            acquired_here = depth == 0
            if not acquired_here and self._lock_mode.get(tid, False) and not shared:
                # Апгрейд SH→EX на том же треде — см. докстринг выше.
                # Раскрыт ДО инкремента depth-счётчика: тред остаётся
                # legit-держателем своего внешнего shared-лока, отклонён
                # только этот конкретный вложенный запрос.
                upgrade_label = self._lock_caller_label()
                raise StateStoreLockUpgradeError(
                    f"StateStore._lock(): {upgrade_label} запросил ЭКСКЛЮЗИВНЫЙ "
                    f"вход (shared=False), пока тот же тред уже держит "
                    f"РАЗДЕЛЯЕМЫЙ (shared=True) _lock() на глубине {depth} — "
                    f"POSIX flock не даёт атомарного апгрейда SH→EX. "
                    f"Перепиши вызывающий код так, чтобы запись не выполнялась "
                    f"внутри shared-чтения (см. спеку 2026-08-13-shared-read-lock)."
                )
            self._lock_depth[tid] = depth + 1
            if acquired_here:
                self._lock_mode[tid] = shared
        if acquired_here:
            label = self._lock_caller_label()
            lock_kind_ru = "разделяемый (shared)" if shared else "эксклюзивный"
            lock_flag = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
            # timeout_sec=None → обычное поведение (общий инстанс-таймаут);
            # явный override используется только вызывающей стороной, которая
            # его передала (см. докстринг выше) — все остальные call sites
            # не видят разницы. nowait=True форсирует 0.0 безусловно, даже
            # поверх явного timeout_sec (спека ping-zero-wait — см. докстринг).
            if nowait:
                effective_timeout = 0.0
            else:
                effective_timeout = (
                    self._lock_acquire_timeout_sec if timeout_sec is None else timeout_sec
                )
            with self._lock_reentry_guard:
                holder_label = self._lock_holder_label
                holder_since = self._lock_holder_since
            if holder_label is not None and holder_since is not None:
                held_for = time.monotonic() - holder_since
                if held_for >= _LOCK_SLOW_WARN_SEC:
                    logger.warning(
                        "StateStore._lock(): %s ждёт %s flock — уже держит %s %.1fс",
                        label, lock_kind_ru, holder_label, held_for,
                        extra={"waiter": label, "holder": holder_label, "held_for_sec": held_for},
                    )
            wait_start = time.monotonic()
            deadline = wait_start + effective_timeout
            lock_file = None
            try:
                self.lock_path.touch(exist_ok=True)
                lock_file = self.lock_path.open("r+", encoding="utf-8")
                while True:
                    try:
                        fcntl.flock(lock_file.fileno(), lock_flag | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            with self._lock_reentry_guard:
                                current_holder = self._lock_holder_label
                            raise StateStoreLockTimeout(
                                f"StateStore._lock(): {label} не получил {lock_kind_ru} "
                                f"flock за {effective_timeout:.2f}с "
                                f"(последний известный держатель: {current_holder or 'неизвестно'})"
                            )
                        time.sleep(_LOCK_POLL_INTERVAL_SEC)
            except BaseException:
                with self._lock_reentry_guard:
                    depth = self._lock_depth[tid] - 1
                    if depth == 0:
                        del self._lock_depth[tid]
                    else:
                        self._lock_depth[tid] = depth
                    self._lock_fileobj.pop(tid, None)
                    self._lock_mode.pop(tid, None)
                if lock_file is not None:
                    try:
                        lock_file.close()
                    except OSError:
                        pass
                raise
            wait_elapsed = time.monotonic() - wait_start
            if wait_elapsed >= _LOCK_SLOW_WARN_SEC:
                logger.warning(
                    "StateStore._lock(): %s ждал %s flock %.1fс",
                    label, lock_kind_ru, wait_elapsed,
                    extra={"waiter": label, "wait_sec": wait_elapsed},
                )
            with self._lock_reentry_guard:
                self._lock_fileobj[tid] = lock_file
                self._lock_holder_label = label
                self._lock_holder_since = time.monotonic()
        try:
            if acquired_here:
                # Читаем поколение только ПОСЛЕ реального flock и с того же fd.
                epoch = os.pread(lock_file.fileno(), 64, 0)
                # Читательская проверка identity (1 fstat + 1 lstat на внешний
                # вход): flock на осиротевшем inode не сериализует с purge, и
                # его поколение может быть устаревшим. Кэши сбрасываем, а саму
                # операцию отклоняем ДО yield (finally ниже отпускает лок).
                identity_ok = True
                try:
                    self._check_lock_identity_unlocked(lock_file.fileno())
                except OSError:
                    identity_ok = False
                with self._lock_reentry_guard:
                    if not identity_ok or (
                        self._history_crypto_epoch is not None
                        and epoch != self._history_crypto_epoch
                    ):
                        self._history_crypto_initialized = False
                        self._history_crypto_instance = None
                        self._active_ids = None
                        self._search_index.clear()
                        self._recent_search_index = []
                        self._recent_search_index_signature = None
                    # Первый вход принимает и старый пустой lock-файл. После
                    # отказа identity храним маркер, не совпадающий ни с каким
                    # чтением (pread ≤ 64 байт): следующий вход снова сбросит кэш.
                    self._history_crypto_epoch = epoch if identity_ok else _UNTRUSTED_LOCK_EPOCH
                if not identity_ok:
                    self._note_lock_identity_failure()
                    raise StateStoreLockReplaced(
                        "StateStore._lock(): lock-файл заменён или связан с чужим "
                        "объектом — flock не исключает другие процессы, операция отклонена"
                    )
            yield
        finally:
            held_label: str | None = None
            held_since: float | None = None
            with self._lock_reentry_guard:
                depth = self._lock_depth[tid] - 1
                if depth == 0:
                    del self._lock_depth[tid]
                    lock_file = self._lock_fileobj.pop(tid)
                    self._lock_mode.pop(tid, None)
                    release_now = True
                    held_label = self._lock_holder_label
                    held_since = self._lock_holder_since
                    self._lock_holder_label = None
                    self._lock_holder_since = None
                else:
                    self._lock_depth[tid] = depth
                    release_now = False
            if release_now:
                if held_since is not None:
                    held_total = time.monotonic() - held_since
                    if held_total >= _LOCK_SLOW_WARN_SEC:
                        logger.warning(
                            "StateStore._lock(): %s держал %s flock %.1fс",
                            held_label, lock_kind_ru, held_total,
                            extra={"holder": held_label, "held_sec": held_total},
                        )
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
                lock_file.close()

    def _note_lock_identity_failure(self) -> None:
        """Warning о подменённом lock-файле: первый раз и не чаще интервала, со счётчиком."""
        now = time.monotonic()
        with self._lock_reentry_guard:
            self._lock_identity_failures += 1
            last = self._lock_identity_warned_at
            due = last is None or now - last >= _LOCK_IDENTITY_WARN_INTERVAL_SEC
            if due:
                failures = self._lock_identity_failures
                self._lock_identity_failures = 0
                self._lock_identity_warned_at = now
        if due:
            logger.warning(
                "StateStore._lock(): lock-файл заменён или связан с чужим объектом; "
                "кэши сброшены, операция отклонена (отказов с прошлого предупреждения: %d)",
                failures,
            )

    @staticmethod
    def _lock_caller_label() -> str:
        """Best-effort ``file:line:func`` label of the real ``with self._lock():`` call site.

        Diagnostic-only (see _LOCK_SLOW_WARN_SEC) — never allowed to affect
        locking itself. sys._getframe(3) from here reaches past this method's
        own frame, past the _lock() generator body that called it, and past
        contextlib's __enter__ (which resumes the generator via next()) to
        land on the actual caller.
        """
        try:
            frame = sys._getframe(3)
            filename = frame.f_code.co_filename.rsplit("/", 1)[-1]
            return f"{filename}:{frame.f_lineno}:{frame.f_code.co_name}"
        except Exception:
            return "unknown"

    def reset_search_caches(self) -> None:
        """Сбрасывает все in-memory поисковые кэши (privacy-purge / wipe-all).

        ``handle_purge_all_data`` тромбонит + компактит NDJSON на диске, но это
        НЕ затрагивает RAM-резидентные слепки cleartext-текста, которые StateStore
        держит для ускорения поиска:
          - ``_search_index`` (SearchIndex._texts) — полный текст ВСЕХ записей,
            построенный на fast-path ``search_history``;
          - ``_recent_search_index`` (+ signature) — последние ~4000 «стогов»
            (HistoryItem + конкатенированный текст) для быстрого поиска.
        Без этого сброса полный cleartext истории переживает purge в памяти и
        вновь раскрывается через ``search_history`` до следующего рестарта.

        Берёт ``_lock`` (тот же файловый замок, что и build-путь индекса) —
        сериализация против параллельной перестройки кэшей во время purge.
        """
        with self._lock():
            self._search_index.clear()
            self._recent_search_index = []
            self._recent_search_index_signature = None

    def forget_profile_novelty(self) -> None:
        """Инстанс больше не считает отсутствие settings.json признаком новизны.

        Зовётся, когда виден settings.json, когда startup решил судьбу профиля и
        теми, кто профилем не владеет (отдельный процесс REST): им «я видел
        каталог пустым» не доказывает, что настройки не появились и не пропали.
        """
        self._witnessed_unused_profile = False

    def _missing_settings_privacy_unknown_unlocked(self) -> bool:
        """True — отсутствие settings.json значит «приватность неизвестна» (=ON).

        Дефолты (OFF) остаются только у пустого профиля (то же понятие, что у
        write guard: ``_profile_has_no_inherited_state_unlocked``) и у инстанса,
        который сам застал профиль пустым. Профиль с историей или иным
        состоянием без settings.json — потерявший настройки, а не новый.
        """
        if self._witnessed_unused_profile or self._profile_has_no_inherited_state_unlocked():
            return False
        if not self._lost_settings_warned:
            self._lost_settings_warned = True
            logger.warning(
                "settings.json отсутствует у непустого профиля — приватность "
                "неизвестна, считаем privacy ON до восстановления настроек"
            )
        return True

    def call_privacy_mode(self) -> bool:
        """Strict телефонный guard: испорченные настройки не равны privacy OFF.

        Общий load_settings сохраняет прежнюю семантику soft-defaults.
        Отсутствующий файл — OFF только у пустого/нового профиля, иначе ON
        (``_missing_settings_privacy_unknown_unlocked``); ошибка чтения — отказ.
        """
        with self._lock(nowait=True, shared=True):
            try:
                raw = self.settings_path.read_text(encoding="utf-8")
            except FileNotFoundError:
                return self._missing_settings_privacy_unknown_unlocked()
            self.forget_profile_novelty()
            try:
                payload = json.loads(raw)
            except (ValueError, TypeError) as exc:
                raise ValueError("call privacy settings unreadable") from exc
            if not isinstance(payload, dict):
                raise ValueError("call privacy settings must be an object")
            value = payload.get("privacy_mode_enabled", False)
            if type(value) is not bool:
                raise ValueError("call privacy flag must be boolean")
            return value

    def load_settings(self, lock_timeout_sec: float | None = None, nowait: bool = False) -> dict[str, Any]:
        """Читает настройки и дополняет их дефолтами.

        ``lock_timeout_sec``: опциональный override read-path бюджета
        ожидания flock (спека 2026-08-12 settings-read-nonblocking) — см.
        ``_lock(timeout_sec=...)``. ``None`` (по умолчанию) — обычное
        поведение, инстанс-таймаут. При истечении заданного бюджета бросает
        ``StateStoreLockTimeout``; вызывающая сторона (``SettingsService.
        cached_settings()``) обязана сама решить fail-closed фоллбэк — здесь
        никакого тихого дефолта нет НАМЕРЕННО (иначе теряется разница между
        «настроек нет» и «настроек не удалось прочитать вовремя»).

        ``nowait``: спека 2026-08-12 ping-zero-wait — см. ``_lock(nowait=...)``.
        РОВНО одна неблокирующая попытка, ``lock_timeout_sec`` игнорируется.
        Используется ``SettingsService.cached_settings(nowait=True)``.

        2026-08-13 (shared read lock, первая волна): ``shared=True`` — тело
        доказано ЧИСТОЕ чтение (``exists()``/``read_text()``/``safe_json_loads``,
        ни одной записи, ни одного вложенного ``self._lock(``). Write-path
        (``save_settings``) остаётся ``LOCK_EX`` безусловно — сюда не входит.
        """
        with self._lock(timeout_sec=lock_timeout_sec, nowait=nowait, shared=True):
            if not self.settings_path.exists():
                defaults = dict(DEFAULT_SETTINGS)
                if self._missing_settings_privacy_unknown_unlocked():
                    # Единая точка для всех читателей load_settings: иначе
                    # пропавший файл открывает гейты, хотя policy = UNKNOWN.
                    defaults["privacy_mode_enabled"] = True
                return defaults
            # Присваивание, а не forget_profile_novelty(): тело load_settings
            # исполняется изолированно в startup_prefix_harness.
            self._witnessed_unused_profile = False

            # IO/decode errors сохраняют прежнюю exception semantics.
            # Только JSON ambiguity/parse error получают прежние UI-defaults;
            # authorizer и write guard независимо сохраняют UNKNOWN.
            raw_text = self.settings_path.read_text(encoding="utf-8")
            try:
                payload = json.loads(raw_text, object_pairs_hook=_reject_duplicate_keys)
            except (_DuplicateKeyError, ValueError, TypeError):
                payload = None
            if payload is None:
                # Неизвестность трактуется как privacy ON: иначе битый файл
                # открывает все privacy-гейты (тот же принцип, что у фоллбэка
                # SettingsService.cached_settings при контенции лока).
                logger.warning("Файл настроек поврежден, возвращены дефолты (privacy ON)")
                fallback = dict(DEFAULT_SETTINGS)
                fallback["privacy_mode_enabled"] = True
                return fallback

            settings = dict(DEFAULT_SETTINGS)
            if isinstance(payload, dict):
                settings.update(payload)
            else:
                # Валидный JSON, но не объект ([], 1, "x", null) — тоже «настройки
                # нечитаемы»: privacy ON, как и для битого JSON.
                settings["privacy_mode_enabled"] = True
            if type(settings.get("privacy_mode_enabled")) is not bool:
                # null / 0 / "false" в флаге приватности — неизвестность, не OFF.
                settings["privacy_mode_enabled"] = True
            return settings

    def save_settings(
        self,
        new_settings: dict[str, Any],
        *,
        validated_repair: bool = False,
        expected_revision: object = _UNCONDITIONAL_SETTINGS_COMMIT,
        force_history_crypto_preflight: bool = False,
    ) -> dict[str, Any]:
        """Все supported writes: общий lock, guards, новая durable revision."""
        with self._lock():
            return self._save_settings_unlocked(
                new_settings, validated_repair=validated_repair,
                expected_revision=expected_revision,
                force_history_crypto_preflight=force_history_crypto_preflight,
            )

    @staticmethod
    def has_explicit_policy_flags(payload: Any) -> bool:
        """Repair требует обоих exact-bool ДО merge/defaults/validator fixes."""
        return isinstance(payload, dict) and all(
            type(payload.get(key)) is bool for key in POLICY_FLAG_KEYS
        )

    @staticmethod
    def validate_raw_policy_flags(payload: Any, *, require_pair: bool = False) -> None:
        """Normalizer не вправе превращать ошибочный raw bool в разрешение."""
        if not isinstance(payload, dict) or any(
            key in payload and type(payload[key]) is not bool for key in POLICY_FLAG_KEYS
        ):
            raise StateStoreSettingsCorruptError("settings policy flags must be exact bool")
        if require_pair and not StateStore.has_explicit_policy_flags(payload):
            raise StateStoreSettingsCorruptError("restore requires explicit policy flags")

    def _is_startup_owned_lock_tree(self, entry: Path) -> bool:
        """Только точная пустая цепочка каталогов к уже захваченному lock."""
        if self._startup_owned_lock_path is None:
            return False
        try:
            parts = self._startup_owned_lock_path.relative_to(
                self.data_dir.resolve(strict=False)
            ).parts
            if not parts or entry.name != parts[0]:
                return False
            node = entry
            for index, part in enumerate(parts):
                if index:
                    node = node / part
                st = node.lstat()
                if index == len(parts) - 1:
                    return stat.S_ISREG(st.st_mode) and st.st_size == 0
                if not stat.S_ISDIR(st.st_mode):
                    return False
                children = list(node.iterdir())
                if len(children) != 1 or children[0].name != parts[index + 1]:
                    return False
        except (OSError, ValueError):
            return False
        return False

    def _rest_first_install_marked_unlocked(self) -> bool:
        """Есть ли маркер REST-first установки (только обычный файл: он ослабляет проверку)."""
        try:
            return stat.S_ISREG((self.data_dir / REST_FIRST_INSTALL_MARKER).lstat().st_mode)
        except OSError:
            return False

    def _profile_has_no_inherited_state_unlocked(self, *, rest_traces_are_service: bool | None = None) -> bool:
        """Пустые журналы конструктора, locks/logs и следы установки — не restore.

        Всё остальное (включая любой каталог и симлинк) — унаследованное
        состояние. Служебные имена перечислены поимённо, без шаблонов.
        Следы REST (``rest_api_key``, пустой ``temp_uploads``) служебные только
        при маркере REST-first установки; ``rest_traces_are_service`` задаёт это явно.
        """
        if rest_traces_are_service is None:
            rest_traces_are_service = self._rest_first_install_marked_unlocked()
        empty_files = {
            path.name for path in (
                self.history_path, self.tombstones_path, self.purged_ids_path,
                self.status_path, self.tags_path, self.favorites_path,
                self.annotations_path, self.vocabulary_path, self.text_updates_path,
                self.action_items_path, self.calendar_links_path,
            )
        }
        try:
            # Маркер первого старта backend (переживает purge) — профиль не новый,
            # что бы ни лежало рядом. Любая запись с этим именем (и симлинк) считается.
            if os.path.lexists(self.data_dir / PROFILE_INITIALIZED_MARKER):
                return False
            # Сначала фиксированный набор журналов: функция стоит на пути чтения
            # настроек (ping), и профиль с историей решается без обхода каталога.
            for name in empty_files:
                try:
                    st = (self.data_dir / name).lstat()
                except FileNotFoundError:
                    continue
                if not stat.S_ISREG(st.st_mode) or st.st_size:
                    return False
            # scandir ленивый (в отличие от iterdir): выходим на первой чужой записи.
            with os.scandir(self.data_dir) as entries:
                for entry in entries:
                    path = self.data_dir / entry.name
                    if self._is_startup_owned_lock_tree(path):
                        continue
                    st = path.lstat()
                    if (rest_traces_are_service and stat.S_ISDIR(st.st_mode)
                            and path.name in _REST_TRACE_EMPTY_DIRS):
                        with os.scandir(path) as inner:
                            if next(inner, None) is not None:
                                return False
                        continue
                    if not stat.S_ISREG(st.st_mode):
                        return False
                    if path.name in _SERVICE_FILES or path.name == REST_FIRST_INSTALL_MARKER:
                        continue
                    if rest_traces_are_service and path.name in _REST_TRACE_FILES:
                        continue
                    if path.name not in empty_files or st.st_size:
                        return False
        except OSError:
            return False
        return True

    def _guard_supported_write_unlocked(self, *, validated_repair: bool) -> PolicySnapshot | None:
        """UNKNOWN никогда не исправляется неявным merge с дефолтами."""
        if validated_repair:
            return
        snapshot = self._read_plaintext_policy_snapshot_unlocked()
        if snapshot.reason != REASON_UNKNOWN_MISSING_SETTINGS:
            self._fresh_settings_pending = False
        if snapshot.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON):
            return snapshot
        reason = snapshot.reason or REASON_UNKNOWN_PROVIDER_ERROR
        if reason == REASON_UNKNOWN_MISSING_REVISION:
            return
        if (
            reason == REASON_UNKNOWN_MISSING_SETTINGS
            and self._fresh_settings_pending
            and self._profile_has_no_inherited_state_unlocked()
        ):
            return
        self._fresh_settings_pending = False
        raise StateStoreSettingsCorruptError(
            f"settings policy UNKNOWN ({reason}); validated repair required"
        )

    def _prepare_settings_commit_unlocked(
        self, new_settings: dict[str, Any], *, validated_repair: bool = False,
        expected_revision: object = _UNCONDITIONAL_SETTINGS_COMMIT,
        history_paths: tuple[Path, ...] | None = None,
        force_history_crypto_preflight: bool = False,
        allow_history_key_creation: bool = True,
    ) -> tuple[dict[str, Any], str, HistoryCrypto | None]:
        """Общая проверка commit ДО mutation; caller держит store EX-lock.

        Restore подаёт будущий набор журналов: запрет ENC1→OFF обязан пройти
        до copy2, а не обнаруживаться после частичного восстановления.
        """
        if expected_revision is not _UNCONDITIONAL_SETTINGS_COMMIT:
            # UNKNOWN policy может иметь raw revision (например missing flag).
            # Сравнение версии не делает этот объект известной policy.
            try:
                current_raw = self.read_settings_import(self.settings_path)
                current_revision = current_raw.get(POLICY_REVISION_KEY)
            except StateStoreSettingsCorruptError:
                current_revision = None
            if current_revision != expected_revision:
                raise StateStoreSettingsConflictError("settings changed; reload before retry")
        self.validate_raw_policy_flags(new_settings)
        if validated_repair and not self.has_explicit_policy_flags(new_settings):
            raise StateStoreSettingsCorruptError("repair requires explicit policy flags")
        previous = self._guard_supported_write_unlocked(validated_repair=validated_repair)
        settings = dict(DEFAULT_SETTINGS)
        # Частичный direct save не сбрасывает действующую policy через defaults.
        # Чтение и merge находятся под тем же EX-lock, что и commit.
        if not self._fresh_settings_pending and any(key not in new_settings for key in POLICY_FLAG_KEYS):
            current = self.read_settings_import(self.settings_path)
            for key in POLICY_FLAG_KEYS:
                if key not in new_settings:
                    settings[key] = current[key]
        settings.update(new_settings)
        if not self.has_explicit_policy_flags(settings):
            raise StateStoreSettingsCorruptError("settings policy flags must be exact bool")
        if (
            settings["history_encryption_enabled"] is not True
            and has_encrypted_history_in(
                self._history_journal_paths() if history_paths is None else history_paths,
                unreadable_is_encrypted=False,
            )
        ):
            raise StateStoreSettingsCorruptError(
                "cannot disable encryption while ENC1 history remains"
            )
        revision = uuid.uuid4().hex
        settings[POLICY_REVISION_KEY] = revision
        # Старый writer переносит неизвестные поля через merge, но не обновляет
        # binding вместе с revision. Такой файл не продолжает старый захват.
        settings.pop(CAPTURE_EPOCH_BINDING_KEY, None)
        previous_epoch = previous.live_subs_policy_epoch if previous is not None else None
        if settings["privacy_mode_enabled"] is False and previous_epoch is not None:
            settings[CAPTURE_EPOCH_BINDING_KEY] = {"revision": revision, "epoch": previous_epoch}
        serialized = json.dumps(settings, ensure_ascii=False, indent=2)
        if len(serialized.encode("utf-8")) > MAX_POLICY_BYTES:
            raise StateStoreSettingsCorruptError("serialized settings too large")
        try:
            already_enabled = self.read_settings_import(self.settings_path).get("history_encryption_enabled") is True
        except StateStoreSettingsCorruptError:
            already_enabled = False
        crypto_candidate = None
        if settings["history_encryption_enabled"] is True and (
            force_history_crypto_preflight or not already_enabled
        ):
            # Проверяем предложенную ON-policy после pure guards/serialization.
            # Warm crypto cache не доказывает текущую доступность Keychain.
            if not allow_history_key_creation:
                # Восстановление UNKNOWN не должно подменять ключ старых копий.
                crypto_candidate = self._acquire_history_crypto_unlocked(
                    history_paths=history_paths, allow_key_creation=False,
                )
            else:
                crypto_candidate = self._acquire_history_crypto_unlocked(history_paths=history_paths)
            if crypto_candidate is None:
                raise HistoryEncryptionUnavailable("history encryption unavailable")
        # Ключ остаётся local до видимого commit policy: ошибка copy2/write
        # не должна включить шифрование в памяти при прежней OFF/UNKNOWN policy.
        return settings, serialized, crypto_candidate

    def _save_settings_unlocked(
        self, new_settings: dict[str, Any], *, validated_repair: bool = False,
        expected_revision: object = _UNCONDITIONAL_SETTINGS_COMMIT,
        force_history_crypto_preflight: bool = False,
    ) -> dict[str, Any]:
        """Central commit: guards, свежая revision, atomic file+directory fsync."""
        prepared = self._prepare_settings_commit_unlocked(
            new_settings, validated_repair=validated_repair,
            expected_revision=expected_revision,
            force_history_crypto_preflight=force_history_crypto_preflight,
        )
        return self._commit_prepared_settings_unlocked(*prepared)

    def _publish_committed_settings_unlocked(self, crypto_candidate: HistoryCrypto | None) -> None:
        """In-memory часть commit настроек — после того, как байты УЖЕ на диске.

        Отдельно от записи: M04-05 legacy-restore заменяет settings.json в одной
        транзакции с журналами (staging + маркер), а RAM-состояние публикует
        этим же кодом, чтобы не разойтись с обычным commit.
        """
        if crypto_candidate is not None:
            self._history_crypto_initialized = True
            self._history_crypto_instance = crypto_candidate
        # После replace даже ошибка directory fsync не делает профиль новым.
        self._fresh_settings_pending = False
        self._startup_initialization_consumed = True
        self.forget_profile_novelty()

    def _commit_prepared_settings_unlocked(
        self, settings: dict[str, Any], serialized: str,
        crypto_candidate: HistoryCrypto | None,
    ) -> dict[str, Any]:
        """Применяет prepared commit под тем же EX-lock, без нового preflight."""
        from core.atomic_io import atomic_write_text

        atomic_write_text(self.settings_path, serialized, fsync_dir=False)
        # atomic_write_text(fsync_dir=False) завершается сразу после os.replace;
        # каталог синхронизируем ниже сами (строго, без проглатывания ошибок).
        # Policy уже видима: до directory fsync публикуем тот же свежий ключ,
        # даже если последующий fsync завершится ошибкой. None сохраняет cache.
        self._publish_committed_settings_unlocked(crypto_candidate)
        try:
            self._fsync_data_dir_unlocked()
            from backend.privacy_purge_evidence import retire_evidence
            retire_evidence(self.data_dir)
            self._unpersisted_purge_evidence = False
        except OSError as exc:
            # Текст исходной ошибки сохраняем: по нему диагностика и прежние проверки.
            raise SettingsCommitDurabilityUnknown(
                f"settings.json заменён, fsync каталога не подтверждён: {exc}") from exc
        return settings

    def _fsync_data_dir_unlocked(self) -> None:
        """Строгий fsync каталога профиля (ошибка пробрасывается)."""
        dir_fd = os.open(self.data_dir, os.O_RDONLY | os.O_CLOEXEC)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)

    def initialize_startup_plaintext_policy(self, *, new_profile: bool) -> str:
        """Startup-инициализация policy snapshot (спека §7.2 / контракт п.7–8).

        Заменяет безусловный ``save_settings(load_settings() or DEFAULT_SETTINGS)``
        из ``build_service``. До этого изменения стартовая запись была
        policy-inert, а как только центральный commit начал минтить ревизию, она
        стала ОТМЫВАТЬ UNKNOWN в KNOWN_OFF на каждом рестарте: legacy с обоими
        bool, но без ревизии (MISSING_REVISION) и любой неполный/битый профиль
        (load_settings() возвращает DEFAULT_SETTINGS) самопроизвольно становились
        известным состоянием БЕЗ действия пользователя.

        Решения (только они, никакой другой записи):

        * новый профиль — нет ``settings.json`` и нет унаследованного состояния
          (``_profile_has_no_inherited_state_unlocked``: пустые журналы и
          ``_SERVICE_FILES``, следы REST-first установки) → явная инициализация bool-дефолтов + новая
          ревизия → ``KNOWN_OFF``. Решает содержимое каталога, а не
          ``new_profile``: на чистой установке каталог всегда создан раньше
          backend (агентом или установщиком), поэтому факт mkdir ничего не
          доказывает (решение владельца 2026-12-02). Параметр остаётся для
          вызывающих и лога;
        * legacy с обоими валидными exact-bool, но без валидной ревизии →
          обычная миграция под store lock: те же флаги + новая ревизия, БЕЗ
          grant (п.8 это разрешает);
        * уже известен (валидные флаги + валидная ревизия) → записи нет;
        * неполен/невалиден (нет ключа, не-bool, битый JSON, не-объект,
          нечитаем) → ``STARTUP_POLICY_LEFT_UNKNOWN``: остаётся UNKNOWN до
          обычного validated settings repair/save. Startup НЕ дописывает
          дефолты и НЕ минтит ревизию.

        🔴 Лок берётся ЗАНОВО и эксклюзивно: если вызывающий уже держит shared,
        ``_lock()`` громко падает ``StateStoreLockUpgradeError`` (SH→EX upgrade
        запрещён), и никакого сохранения «прежнего снимка» не происходит. Всё
        решение выводится из чтения, сделанного ПОСЛЕ захвата лока.
        """
        with self._lock():
            outcome = self._initialize_startup_plaintext_policy_unlocked()
            # Профиль после стартового решения — уже не чистая установка (в т.ч.
            # после будущего purge): маркер переживает purge. Сбой записи маркера
            # не валит старт — профиль остаётся под прежними правилами новизны.
            self._ensure_profile_marker_unlocked()
            return outcome

    def _initialize_startup_plaintext_policy_unlocked(self) -> str:
        """Тело ``initialize_startup_plaintext_policy``; caller держит EX-lock."""
        # Читаем ПОСЛЕ захвата эксклюзивного лока: никакого pre-reacquire
        # снимка (запрет контракта п.7).
        snapshot = self._read_plaintext_policy_snapshot_unlocked()
        may_initialize = not self._startup_initialization_consumed
        self._startup_initialization_consumed = True
        # Дальше профиль либо получает settings.json здесь же, либо признан
        # не новым: в обоих случаях пропажа файла — уже не новизна.
        self.forget_profile_novelty()

        if (
            may_initialize
            and snapshot.reason == REASON_UNKNOWN_MISSING_SETTINGS
            and self._profile_has_no_inherited_state_unlocked()
        ):
            # settings.json на диске отсутствует ВООБЩЕ и унаследованного
            # состояния нет → новый профиль: явная инициализация. Для
            # непустого/битого settings.json сюда не попасть: у него
            # причина не missing_settings, и дефолты не дописываются.
            self._fresh_settings_pending = True
            self._save_settings_unlocked(dict(DEFAULT_SETTINGS))
            return STARTUP_POLICY_INITIALIZED

        if snapshot.reason == REASON_UNKNOWN_MISSING_REVISION:
            # Legacy: оба флага уже exact-bool (иначе причина была бы
            # missing-key/non-bool), ревизии нет. Сохраняем весь профиль:
            # миграция ревизии не должна сбрасывать пользовательские ключи.
            settings = self._read_legacy_policy_settings_unlocked()
            if settings is None:
                return STARTUP_POLICY_LEFT_UNKNOWN
            self._save_settings_unlocked(settings)
            return STARTUP_POLICY_MIGRATED_LEGACY

        if snapshot.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON):
            self._fresh_settings_pending = False
            return STARTUP_POLICY_ALREADY_KNOWN

        # Любой другой UNKNOWN (missing/unreadable/not-object/non-bool/
        # duplicate/oversize/non-regular/unstable) — профиль неполон или
        # невалиден: НЕ пишем, оставляем UNKNOWN до validated repair.
        self._fresh_settings_pending = False
        return STARTUP_POLICY_LEFT_UNKNOWN

    def repair_privacy_policy(
        self,
        base_settings: dict[str, Any] | None,
        *,
        source: str,
        audit: Any,
        key_present: bool | None,
        backup_encryption_hint: bool = False,
    ) -> dict[str, Any]:
        """Явный ремонт UNKNOWN владельцем: итог всегда privacy ON (fail-closed).

        Решение — только из чтения ПОСЛЕ захвата эксклюзивного лока (без SH→EX).
        ``base_settings`` — прочие настройки (целая копия из бэкапа) или None
        (дефолты); флаги policy вызывающий не задаёт:
        * privacy — всегда True; дальше владелец выключает её штатным переключателем;
        * шифрование истории ремонт не угадывает. ON, если есть хоть одно
          доказательство: ENC1 в журналах, журнал нерегулярный или непроверяемый,
          encrypted snapshot в ``backups/``, флаг ON в выбранной или любой другой
          копии настроек (``backup_encryption_hint``), ключ в keystore
          (``key_present`` — read-only проба вызывающего). OFF — только если
          доказательств нет И ключа доказуемо нет. Наличие ключа неизвестно и
          других доказательств нет → отказ ``encryption_state_unknown``. При ON
          ключ обязан быть доступен (иначе ``encryption_unavailable``).
          Новый ключ создаётся только после очистки, подтвердившей уничтожение
          прежнего: есть такая запись, keystore сообщает «ключа нет», а в
          журналах, ``backups/`` и staging восстановления нет ни шифртекста, ни
          непроверяемого. Тогда намерение пишется в аудит ДО создания ключа.
        ``audit(action, details) -> bool``: строгая запись. Намерение
        (``privacy_policy_repair_intent``) пишется ДО записи и без подтверждения
        записи нет; после commit — ``privacy_policy_repaired`` (его исход в
        ``completion_audit``), при сбое commit — ``privacy_policy_repair_failed``.
        Битый ``settings.json`` сохраняется рядом (0600) после подтверждённого
        намерения и до записи нового; копий не больше ``MAX_CORRUPT_SETTINGS_COPIES``.
        """
        with self._lock():
            snapshot = self._read_plaintext_policy_snapshot_unlocked()
            if snapshot.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON):
                return {"ok": True, "already_known": True}
            reason = snapshot.reason or REASON_UNKNOWN_PROVIDER_ERROR
            not_repairable = {"ok": False, "reason": "not_repairable", "policy_reason": reason}
            if reason not in REPAIRABLE_POLICY_REASONS:
                return not_repairable
            corrupt: bytes | None = None
            if reason != REASON_UNKNOWN_MISSING_SETTINGS:
                # Тот же bounded/no-follow reader: симлинк, EACCES, FIFO и прочий
                # ввод-вывод возвращаются снимком — ремонт их не лечит.
                result = self._read_settings_bytes_unlocked()
                if isinstance(result, PolicySnapshot):
                    return not_repairable
                corrupt = result[0]
            evidence = self._encryption_evidence_unlocked(
                base_settings, backup_encryption_hint=backup_encryption_hint)
            if corrupt is not None and _corrupt_settings_enable_encryption(corrupt):
                evidence.append("corrupt_settings_flag")
            if evidence:
                encrypted = True
            elif key_present is True:
                encrypted = True
                evidence = ["keystore_key"]
            elif key_present is False:
                encrypted = False
            else:
                return {"ok": False, "reason": "encryption_state_unknown"}
            settings = dict(base_settings) if base_settings else dict(DEFAULT_SETTINGS)
            settings["privacy_mode_enabled"] = True
            settings["history_encryption_enabled"] = encrypted
            self._fresh_settings_pending = False
            new_key = encrypted and key_present is False and self._new_history_key_allowed_unlocked()

            def prepare():
                return self._prepare_settings_commit_unlocked(
                    settings, validated_repair=True, force_history_crypto_preflight=encrypted,
                    allow_history_key_creation=new_key,
                )

            prepared = None
            if not new_key:
                try:
                    prepared = prepare()
                except HistoryEncryptionUnavailable:
                    return {"ok": False, "reason": "encryption_unavailable"}
            details = {
                "previous_reason": reason,
                "history_encryption_enabled": encrypted,
                "encryption_evidence": evidence,
                "source": source,
            }
            if new_key:
                details["new_history_key"] = True
            if not audit("privacy_policy_repair_intent", details):
                return {"ok": False, "reason": "audit_unconfirmed"}
            preserved: Path | None = None
            try:
                if prepared is None:
                    # Создание ключа — внешнее действие: только после подтверждённого намерения.
                    try:
                        prepared = prepare()
                    except HistoryEncryptionUnavailable:
                        audit("privacy_policy_repair_failed", details)
                        return {"ok": False, "reason": "encryption_unavailable"}
                if corrupt is not None:
                    # Без ротации: старые копии удаляются только после подтверждённой записи.
                    preserved = self._preserve_corrupt_settings_unlocked(corrupt, prune=False)
                    # Запись о копии в каталоге — на диске ДО замены оригинала.
                    self._fsync_data_dir_unlocked()
                self._commit_prepared_settings_unlocked(*prepared)
            except SettingsCommitDurabilityUnknown:
                # Новые настройки уже видимы, долговечность не подтверждена: не «сбой».
                audit("privacy_policy_repair_commit_unknown", details)
                raise
            except Exception:
                # Аудит намерения уже записан — фиксируем, что запись не прошла.
                audit("privacy_policy_repair_failed", details)
                raise
            if preserved is not None:
                self._prune_corrupt_settings_copies_unlocked(keep=preserved)
            completion = bool(audit("privacy_policy_repaired", details))
            self._ensure_profile_marker_unlocked()
            return {"ok": True, **details, "completion_audit": completion}

    def _encryption_evidence_unlocked(
        self, base_settings: dict[str, Any] | None, *, backup_encryption_hint: bool,
    ) -> list[str]:
        """Доказательства того, что шифрование истории было включено (caller держит EX-lock)."""
        from backend.privacy_purge_evidence import evidence_present

        evidence: list[str] = []
        if evidence_present(self.data_dir):
            evidence.append("purge_encryption_evidence")
        elif getattr(self, "_unpersisted_purge_evidence", False):
            # Очистка не смогла записать признак: до перезапуска помним в памяти.
            evidence.append("purge_encryption_evidence_unpersisted")
        try:
            history = has_encrypted_history_in(self._history_journal_paths(), reject_nonregular=True)
        except Exception:  # noqa: BLE001 — непроверенный журнал = возможно ENC1
            history = True
        if history:
            evidence.append("history_enc1_or_unverifiable")
        if self._has_encrypted_snapshots_unlocked():
            evidence.append("encrypted_snapshot")
        if base_settings and base_settings.get("history_encryption_enabled") is True:
            evidence.append("backup_flag")
        elif backup_encryption_hint:
            evidence.append("older_backup_flag")
        return evidence

    def _new_history_key_allowed_unlocked(self) -> bool:
        """Можно ли ремонту создать новый ключ (caller держит EX-lock и проверил keystore).

        Нужны обе гарантии: очистка записала подтверждённое уничтожение прежнего
        ключа, и шифртекста, оставшегося без этого ключа, нигде нет. Всё
        непроверяемое считается оставшимся шифртекстом.
        """
        from backend.encrypted_snapshot import RESTORE_STAGING_PREFIX, SNAPSHOT_DIR_PREFIXES
        from backend.privacy_purge_evidence import key_destruction_recorded

        if not key_destruction_recorded(self.data_dir):
            return False
        try:
            if has_encrypted_history_in(self._history_journal_paths(), reject_nonregular=True):
                return False
            if any(name.startswith(RESTORE_STAGING_PREFIX) for name in os.listdir(self.data_dir)):
                return False
            backups = self.data_dir / "backups"
            try:
                if not stat.S_ISDIR(backups.lstat().st_mode):
                    return False
            except FileNotFoundError:
                return True
            pending = [backups]
            while pending:
                with os.scandir(pending.pop()) as entries:
                    for entry in entries:
                        if entry.name.startswith(SNAPSHOT_DIR_PREFIXES):
                            return False
                        if entry.is_dir(follow_symlinks=False):
                            pending.append(Path(entry.path))
                        elif has_encrypted_history_in((entry.path,), reject_nonregular=True):
                            return False
        except (OSError, UnicodeError):
            return False
        return True

    def _has_encrypted_snapshots_unlocked(self) -> bool:
        """Есть ли encrypted snapshot (``snapshot_*``/``auto_snapshot_*``) в ``backups/``.

        Такие каталоги создаются только при Encryption ON. Непроверяемый
        ``backups/`` (не каталог, нет доступа) — тоже «возможно было ON».
        """
        from backend.encrypted_snapshot import SNAPSHOT_DIR_PREFIXES

        backups = self.data_dir / "backups"
        try:
            st = backups.lstat()
        except FileNotFoundError:
            return False
        except OSError:
            return True
        if not stat.S_ISDIR(st.st_mode):
            return True
        try:
            with os.scandir(backups) as entries:
                return any(entry.name.startswith(SNAPSHOT_DIR_PREFIXES) for entry in entries)
        except OSError:
            return True

    def mark_rest_first_install_if_pristine(self) -> bool:
        """Standalone REST на импорте: пометить каталог REST-first установкой, если он пуст.

        Зовётся ДО создания ``temp_uploads/`` и ``rest_api_key``. Пуст — значит нет
        маркера backend и ничего, кроме служебных записей без следов REST. Иначе
        маркер не пишется, и следы REST останутся унаследованным состоянием
        (fail-closed). Лок не ждём: занят — backend уже работает с профилем.
        """
        # Дешёвая проверка без лока: у обычного профиля есть settings.json или маркер
        # backend, и чужой (в т.ч. живой) профиль не блокируется даже на миг.
        if any(os.path.lexists(self.data_dir / name) for name in (
                PROFILE_INITIALIZED_MARKER, REST_FIRST_INSTALL_MARKER, self.settings_path.name)):
            return self._rest_first_install_marked_unlocked()
        try:
            with self._lock(nowait=True):
                if os.path.lexists(self.data_dir / PROFILE_INITIALIZED_MARKER):
                    return False
                if os.path.lexists(self.data_dir / REST_FIRST_INSTALL_MARKER):
                    return self._rest_first_install_marked_unlocked()
                if os.path.lexists(self.settings_path):
                    return False
                if not self._profile_has_no_inherited_state_unlocked(rest_traces_are_service=False):
                    return False
                return self._create_marker_unlocked(REST_FIRST_INSTALL_MARKER)
        except Exception:
            logger.warning("маркер REST-first установки не записан", exc_info=True)
            return False

    def _ensure_profile_marker_unlocked(self) -> None:
        """Создать маркер первого старта backend, если его ещё нет (best-effort)."""
        self._create_marker_unlocked(PROFILE_INITIALIZED_MARKER)

    def require_profile_marker_unlocked(self) -> None:
        """Строгий вариант для privacy-purge: без маркера очистка не начинается."""
        self._ensure_profile_marker_unlocked()
        os.lstat(self.data_dir / PROFILE_INITIALIZED_MARKER)
        self._fsync_data_dir_unlocked()

    @contextmanager
    def known_policy_scope(self) -> Iterator[None]:
        """Store-lock, внутри которого политика приватности заведомо подтверждена.

        Проверка и записи тела идут под одним lock; при UNKNOWN — отказ до тела.
        """
        with self._lock():
            snapshot = self._read_plaintext_policy_snapshot_unlocked()
            if snapshot.state not in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON):
                raise PrivacyPolicyUnknownRefusal(
                    "Настройки из копии или файла нельзя подставить, пока состояние приватности "
                    "неизвестно; сначала восстановите его (repair_privacy_policy)")
            yield

    def discard_unsafe_settings_unlocked(self) -> list[str]:
        """Privacy-purge: убрать то на месте настроек, что нельзя безопасно прочитать.

        Ссылки не обходятся: снимается сама ссылка, цель не трогается (копии за
        ссылкой на каталог остаются — вызывающий считает такой прогон неполным). FIFO и
        прочие нерегулярные узлы снимаются. Файл без прав на чтение или сверх
        предела очищается целиком. Каталог на месте ``settings.json`` не
        удаляется (это расширило бы очистку), прочие сбои чтения могут быть
        временными — в обоих случаях очистка честно останется незавершённой.
        Возвращает пометки для ответа purge. Вызывающий держит EX-lock.
        """
        notes: list[str] = []
        changed = False
        try:
            from backend.timeline_purge_guard import timeline_guard

            guard = timeline_guard(self)
            backups = self.data_dir / "settings_backups"
            if backups.is_symlink():
                # Сбой подготовки оставляет ссылку на месте: прогон останется неполным
                # на шаге удаления копий, и повтор начнёт сначала.
                guard.prepare_backups_link_removal()
                os.unlink(backups)
                changed = True
                notes.append(BACKUPS_LINK_REMOVED_NOTE)
            else:
                if guard.backups_link_removal_recorded():
                    notes.append(BACKUPS_LINK_TARGET_REMAINS_NOTE)
                if backups.is_dir():
                    with os.scandir(backups) as entries:
                        if any(entry.is_symlink() for entry in entries):
                            # Сами ссылки снимет удаление каталога; цели оно не трогает.
                            notes.append("settings_backups_symlink_entries_target_untouched")
        except OSError:
            logger.warning("purge: каталог копий настроек не проверить", exc_info=True)
        try:
            info = os.lstat(self.settings_path)
            if stat.S_ISLNK(info.st_mode):
                os.unlink(self.settings_path)
                changed = True
                notes.append("settings_symlink_removed_target_untouched")
            elif stat.S_ISREG(info.st_mode):
                result = self._read_settings_bytes_unlocked()
                if isinstance(result, PolicySnapshot) and (
                    result.reason == REASON_UNKNOWN_OVERSIZE
                    or not os.access(self.settings_path, os.R_OK)
                ):
                    from core.atomic_io import atomic_write_text

                    atomic_write_text(self.settings_path, "", fsync_dir=False)
                    changed = True
                    notes.append("settings_unreadable_emptied")
            elif not stat.S_ISDIR(info.st_mode):
                os.unlink(self.settings_path)
                changed = True
                notes.append("settings_non_regular_removed")
        except FileNotFoundError:
            pass
        except OSError:
            logger.warning("purge: settings.json не удалось привести в читаемое состояние", exc_info=True)
        if changed:
            try:
                self._fsync_data_dir_unlocked()
            except OSError:
                logger.warning("purge: fsync каталога профиля не подтверждён", exc_info=True)
        return notes

    def scrub_unwritable_settings(self) -> bool:
        """Privacy-purge: ``settings.json``, который обычная запись не примет.

        Неразбираемый файл (``load_settings`` отдаёт дефолты, адресно сбросить
        нечем) очищается целиком. Из разбираемого, но не задающего политику (нет
        флага, не bool, битая ревизия) снимается только глоссарий: флаги и прочие
        поля остаются. В обоих случаях решения о политике здесь нет — файл остаётся
        UNKNOWN. Иначе глоссарий пережил бы очистку, а она не завершилась бы
        никогда. Свидетельства шифрования из старых байт сохраняет предварительный
        шаг очистки.
        """
        unparseable = (
            REASON_UNKNOWN_UNREADABLE, REASON_UNKNOWN_NOT_OBJECT, REASON_UNKNOWN_DUPLICATE_KEYS)
        unwritable = (
            REASON_UNKNOWN_MISSING_KEY, REASON_UNKNOWN_NON_BOOL, REASON_UNKNOWN_INVALID_REVISION)
        with self._lock():
            reason = self._read_plaintext_policy_snapshot_unlocked().reason
            if reason not in unparseable + unwritable:
                return False
            result = self._read_settings_bytes_unlocked()
            if isinstance(result, PolicySnapshot):
                raise OSError(errno.EIO, "settings.json нельзя безопасно прочитать")
            replacement = ""
            if reason in unwritable:
                payload = json.loads(result[0])
                if not payload.get("translation_glossary"):
                    return False
                payload["translation_glossary"] = {}
                replacement = json.dumps(payload, ensure_ascii=False, indent=2)
            elif not result[0]:
                return False
            from core.atomic_io import atomic_write_text

            atomic_write_text(self.settings_path, replacement, fsync_dir=False)
            self._fsync_data_dir_unlocked()
            return True

    def _create_marker_unlocked(self, name: str) -> bool:
        """Маркер-факт: новый файл (O_EXCL, без симлинков), 0600, fsync. Best-effort."""
        path = self.data_dir / name
        try:
            fd = os.open(
                path,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | getattr(os, "O_NOFOLLOW", 0),
                0o600,
            )
        except FileExistsError:
            return False
        except OSError:
            logger.warning("не удалось записать маркер %s", name, exc_info=True)
            return False
        try:
            os.write(fd, b"1\n")
            os.fsync(fd)
        except OSError:
            logger.warning("не удалось дописать маркер %s", name, exc_info=True)
        finally:
            os.close(fd)
        return True

    def _preserve_corrupt_settings_unlocked(self, raw: bytes, *, prune: bool = True) -> Path:
        """Копия битого settings.json рядом с ним: новый файл, 0600, fsync.

        Держим не больше ``MAX_CORRUPT_SETTINGS_COPIES`` (старые удаляются; только
        обычные файлы). ``prune=False`` — ротацию делает вызывающий после успешной
        записи. privacy-purge удаляет все такие копии (в них могут быть секреты).
        """
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S_%fZ")
        target = self.data_dir / f"settings.json.corrupt-{stamp}"
        fd = os.open(
            target,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | getattr(os, "O_NOFOLLOW", 0),
            0o600,
        )
        try:
            view = memoryview(raw)
            while view:
                view = view[os.write(fd, view):]
            os.fsync(fd)
        finally:
            os.close(fd)
        if prune:
            self._prune_corrupt_settings_copies_unlocked(keep=target)
        return target

    def _prune_corrupt_settings_copies_unlocked(self, *, keep: Path) -> None:
        try:
            copies = sorted(
                path for path in self.data_dir.glob("settings.json.corrupt-*")
                if stat.S_ISREG(path.lstat().st_mode)
            )
        except OSError:
            logger.warning("не удалось перечислить копии битого settings.json", exc_info=True)
            return
        excess = len(copies) - MAX_CORRUPT_SETTINGS_COPIES
        for old in copies[:max(excess, 0)]:
            if old == keep:
                continue
            try:
                old.unlink()
            except OSError:
                logger.warning("не удалось удалить старую копию %s", old.name, exc_info=True)

    def _read_legacy_policy_settings_unlocked(self) -> dict[str, Any] | None:
        """Перечитать полный legacy-профиль под удерживаемым локом.

        Используется только startup-миграцией, где MISSING_REVISION уже доказан
        предыдущим чтением. Флаги повторно проверяются как exact-bool, остальные
        ключи сохраняются без изменений. Любой сбой → ``None``.
        """
        try:
            result = self._read_settings_bytes_unlocked()
            if isinstance(result, PolicySnapshot):
                return None
            raw, _ = result
            payload = json.loads(raw, object_pairs_hook=_reject_duplicate_keys)
        except (_DuplicateKeyError, OSError, ValueError, TypeError):
            return None
        if not isinstance(payload, dict):
            return None
        if not self.has_explicit_policy_flags(payload) or POLICY_REVISION_KEY in payload:
            return None
        return payload

    # ── A5.3 карточка A, slice 1: чтение типизированного policy snapshot ──

    def read_plaintext_policy_snapshot(
        self,
        timeout_sec: float | None = None,
        nowait: bool = False,
    ) -> PolicySnapshot:
        """Публичное чтение policy snapshot под shared lock (чистое чтение).

        Ни одной записи в теле и ни одного вложенного ``self._lock()``.

        🔴 Метод EXCEPTION-TOTAL: и захват лока, и тело чтения лежат внутри
        try. ``StateStoreLockTimeout`` / ``StateStoreLockUpgradeError`` / любой
        неожиданный сбой дают типизированный ``UNKNOWN`` с машинной причиной,
        а НЕ вылетают наружу (спека §7.1/п.12: «ошибка/timeout захвата →
        UNKNOWN»). Кэш прежнего снимка не подставляется: состояние не кэшируется
        вообще, поэтому подменять нечем.

        В лог уходит только ``type(exc).__name__`` и константа причины — без
        путей, значений и payload (причина остаётся машинным reason-кодом).
        """
        try:
            with self._lock(timeout_sec=timeout_sec, nowait=nowait, shared=True):
                return self._read_plaintext_policy_snapshot_unlocked()
        except Exception as exc:  # noqa: BLE001 — fail-closed; наружу не идёт
            logger.warning(
                "read_plaintext_policy_snapshot: сбой публичного чтения (%s) "
                "→ UNKNOWN/%s",
                type(exc).__name__,
                REASON_UNKNOWN_PROVIDER_ERROR,
            )
            return unknown_snapshot(REASON_UNKNOWN_PROVIDER_ERROR)

    def _read_plaintext_policy_snapshot_unlocked(self) -> PolicySnapshot:
        """Снять policy snapshot. ВЫЗЫВАЕТСЯ ТОЛЬКО под удерживаемым store lock.

        Наружу НЕ поднимает исключений: любой непредвиденный сбой → UNKNOWN с
        машинной причиной (fail-closed). Ключевой запрет контракта: отсутствие
        settings.json — это НЕ «свежий профиль OFF» (authorizer не инициализирует
        настройки сам), поэтому ``FileNotFoundError`` даёт UNKNOWN.

        Внутренний ``self._lock()`` здесь НЕ вызывается принципиально: вложенный
        exclusive поверх удерживаемого shared громко упал бы
        (``StateStoreLockUpgradeError``), а документированная чистота shared-пути
        оказалась бы нарушена.
        """
        try:
            snapshot = self.read_profile_policy_locked(self.settings_path)
            if snapshot.reason != REASON_UNKNOWN_MISSING_SETTINGS:
                self.forget_profile_novelty()
            return snapshot
        except Exception as exc:  # noqa: BLE001 — fail-closed; payload наружу не идёт
            logger.warning(
                "_read_plaintext_policy_snapshot_unlocked: непредвиденный сбой "
                "чтения policy snapshot (%s) → UNKNOWN/%s",
                type(exc).__name__,
                REASON_UNKNOWN_PROVIDER_ERROR,
            )
            return unknown_snapshot(REASON_UNKNOWN_PROVIDER_ERROR)

    @classmethod
    def read_profile_policy_locked(cls, settings_path: Path) -> PolicySnapshot:
        """Читает политику без создания StateStore. Вызывающий удерживает history.lock."""
        result = cls._read_settings_file(settings_path)
        if isinstance(result, PolicySnapshot):
            return result
        raw, st_before = result
        return cls._plaintext_policy_snapshot_from_bytes(settings_path.parent, raw, st_before)

    def _read_settings_bytes_unlocked(self, path: Path | None = None):
        """Один bounded/no-follow reader для snapshot, legacy и restore source."""
        return self._read_settings_file(self.settings_path if path is None else path)

    @staticmethod
    def _read_settings_file(path: Path):
        """Дескрипторная часть, независимая от экземпляра/профиля."""
        # 🔴 O_NOFOLLOW — HARD-REQUIRE, а не ``getattr(os, "O_NOFOLLOW", 0)``:
        # деградация «флага нет» обязана давать UNKNOWN (fail-closed), а не
        # молча пройти по симлинку. То же для O_NONBLOCK: без него FIFO на пути
        # settings.json заблокировал бы open() навсегда.
        nofollow = getattr(os, "O_NOFOLLOW", 0)
        nonblock = getattr(os, "O_NONBLOCK", 0)
        if not nofollow or not nonblock:
            logger.warning(
                "policy snapshot: O_NOFOLLOW/O_NONBLOCK недоступны (%s) → "
                "UNKNOWN/%s",
                REASON_UNKNOWN_UNREADABLE,
                REASON_UNKNOWN_UNREADABLE,
            )
            return unknown_snapshot(REASON_UNKNOWN_UNREADABLE)
        try:
            fd = os.open(
                path,
                os.O_RDONLY | nofollow | nonblock | os.O_CLOEXEC,
            )
        except FileNotFoundError:
            return unknown_snapshot(REASON_UNKNOWN_MISSING_SETTINGS)
        except OSError as exc:
            # ELOOP (симлинк на месте settings.json) и EACCES приходят сюда
            # же: путь не был безопасно открыт как РЕГУЛЯРНЫЙ файл → UNREADABLE.
            logger.warning(
                "_read_plaintext_policy_snapshot_unlocked: settings.json недоступен "
                "для открытия (%s) → UNKNOWN/%s",
                type(exc).__name__,
                REASON_UNKNOWN_UNREADABLE,
            )
            return unknown_snapshot(REASON_UNKNOWN_UNREADABLE)

        try:
            try:
                st_before = os.fstat(fd)
            except OSError:
                return unknown_snapshot(REASON_UNKNOWN_UNREADABLE)
            if not stat.S_ISREG(st_before.st_mode):
                # FIFO/каталог/сокет: open с O_NONBLOCK уже не завис, но читать
                # такой дескриптор нельзя — отвергаем ДО чтения.
                return unknown_snapshot(REASON_UNKNOWN_NON_REGULAR)
            if st_before.st_size > MAX_POLICY_BYTES:
                # Не читаем файл целиком: отвергаем по fstat.
                return unknown_snapshot(REASON_UNKNOWN_OVERSIZE)

            # O_NONBLOCK снимаем ТОЛЬКО после доказанной регулярности — иначе
            # FIFO на пути дал бы блокирующее чтение (паттерн
            # ``_read_history_ndjson_unlocked``).
            if hasattr(fcntl, "F_SETFL") and hasattr(fcntl, "F_GETFL"):
                flags = fcntl.fcntl(fd, fcntl.F_GETFL)
                fcntl.fcntl(fd, fcntl.F_SETFL, flags & ~os.O_NONBLOCK)

            # Байты читаются ОДИН раз, строго в пределах капа.
            raw = _read_capped(fd, MAX_POLICY_BYTES)
            if len(raw) > MAX_POLICY_BYTES:
                # Файл вырос между fstat и read.
                return unknown_snapshot(REASON_UNKNOWN_OVERSIZE)

            try:
                st_after = os.fstat(fd)
                st_path = os.lstat(path)
            except OSError:
                return unknown_snapshot(REASON_UNKNOWN_UNREADABLE)
            if not (
                _same_stat_identity(st_before, st_after)
                and _same_stat_identity(st_before, st_path)
            ):
                # Файл подменили/изменили в окне чтения. Прежний снимок НЕ
                # переиспользуется — возвращаем UNKNOWN без retry.
                return unknown_snapshot(REASON_UNKNOWN_UNSTABLE)
        finally:
            try:
                os.close(fd)
            except OSError:
                pass

        return raw, st_before

    @staticmethod
    def read_settings_import(path: Path) -> dict[str, Any]:
        """Строгий разбор raw import: без default merge и неоднозначных ключей."""
        result = StateStore._read_settings_file(path)
        if isinstance(result, PolicySnapshot):
            raise StateStoreSettingsCorruptError("settings source unavailable")
        raw, _ = result
        try:
            payload = json.loads(raw, object_pairs_hook=_reject_duplicate_keys)
        except (_DuplicateKeyError, ValueError, TypeError) as exc:
            raise StateStoreSettingsCorruptError("settings source invalid") from exc
        if not isinstance(payload, dict):
            raise StateStoreSettingsCorruptError("settings source must be object")
        return payload

    def read_wake_privacy_revision(self) -> str | None:
        """Свежая ревизия при разрешённом захвате. При ON/UNKNOWN микрофон закрыт."""
        with self._lock(timeout_sec=0.5, shared=True):
            result = self._read_settings_bytes_unlocked()
            if isinstance(result, PolicySnapshot):
                return None
            policy = self._parse_plaintext_policy(result[0])
            if isinstance(policy, PolicySnapshot) or policy["privacy_mode_enabled"]:
                return None
            return policy[POLICY_REVISION_KEY]

    @staticmethod
    def _parse_plaintext_policy(raw: bytes) -> dict[str, Any] | PolicySnapshot:
        """Общий строгий разбор policy для экспорта и микрофона."""
        try:
            payload = json.loads(raw, object_pairs_hook=_reject_duplicate_keys)
        except _DuplicateKeyError:
            return unknown_snapshot(REASON_UNKNOWN_DUPLICATE_KEYS)
        except (ValueError, TypeError):
            # Включает битый JSON и не-UTF8 байты.
            return unknown_snapshot(REASON_UNKNOWN_UNREADABLE)
        if not isinstance(payload, dict):
            return unknown_snapshot(REASON_UNKNOWN_NOT_OBJECT)

        for key in POLICY_FLAG_KEYS:
            if key not in payload:
                return unknown_snapshot(REASON_UNKNOWN_MISSING_KEY)
            value = payload[key]
            # exact-bool: `1`/`0`/`"true"`/`None` НЕ принимаются (никакой
            # truthy-интерпретации).
            if type(value) is not bool:
                return unknown_snapshot(REASON_UNKNOWN_NON_BOOL)

        if POLICY_REVISION_KEY not in payload:
            return unknown_snapshot(REASON_UNKNOWN_MISSING_REVISION)
        policy: dict[str, Any] = payload
        revision = policy[POLICY_REVISION_KEY]
        if not is_valid_policy_revision(revision):
            return unknown_snapshot(REASON_UNKNOWN_INVALID_REVISION)

        return payload

    @staticmethod
    def _plaintext_policy_snapshot_from_bytes(data_dir: Path, raw: bytes, st) -> PolicySnapshot:
        """Разбор policy ИЗ ОДНИХ тех bytes, что ушли в SHA256 (§7.3).

        Отдельные cached-пути для hash/stat/flags запрещены: расхождение между
        ними и есть тот класс гонок, который fingerprint обязан ловить.
        """
        policy = StateStore._parse_plaintext_policy(raw)
        if isinstance(policy, PolicySnapshot):
            return policy
        revision = policy[POLICY_REVISION_KEY]
        encryption_enabled = policy["history_encryption_enabled"]
        fingerprint = PolicyFingerprint(
            # Путь профиля, НЕ хеш секрета. ``resolve()`` обязателен: на macOS
            # один и тот же профиль доступен как /var/... и /private/var/... —
            # без resolve() один профиль получил бы ДВА разных identity, и
            # валидный grant отвалился бы только из-за формы пути.
            profile_identity=str(data_dir.resolve()),
            st_dev=st.st_dev,
            st_ino=st.st_ino,
            st_size=st.st_size,
            st_mtime_ns=st.st_mtime_ns,
            st_ctime_ns=st.st_ctime_ns,
            content_sha256=hashlib.sha256(raw).hexdigest(),
            internal_revision=revision,
        )
        binding = policy.get(CAPTURE_EPOCH_BINDING_KEY)
        epoch = None
        if (
            isinstance(binding, dict)
            and binding.get("revision") == revision
            and is_valid_policy_revision(binding.get("epoch"))
        ):
            epoch = binding["epoch"]
        return PolicySnapshot(
            capture_epoch=epoch,
            state=(
                PolicyState.KNOWN_ON
                if encryption_enabled is True
                else PolicyState.KNOWN_OFF
            ),
            privacy_mode_enabled=policy["privacy_mode_enabled"],
            internal_revision=revision,
            fingerprint=fingerprint,
            reason=None,
        )

    def load_vocabulary(self) -> list[str]:
        """Загружает список пользовательских слов."""
        with self._lock():
            if not self.vocabulary_path.exists():
                return []
            content = self.vocabulary_path.read_text(encoding="utf-8")
            return [w.strip() for w in content.splitlines() if w.strip()]

    def save_vocabulary(self, words: list[str]) -> None:
        """Сохраняет список пользовательских слов."""
        from core.atomic_io import atomic_write_text
        unique_words = sorted(list(set(w.strip() for w in words if w.strip())))
        with self._lock():
            atomic_write_text(self.vocabulary_path, "\n".join(unique_words) + "\n")

    def add_history_item(
        self,
        text: str,
        paste_status: str = "failed",
        source_text: str = "",
        translated_text: str = "",
        translation_mode: str = "off",
        source_lang: str = "",
        target_lang: str = "",
        translation_status: str = "not_requested",
        translation_engine: str = "",
        chat_id: str = "",
        message_id: str = "",
        cleaned_text: str = "",
        llm_applied: bool = False,
        llm_latency_ms: int = 0,
        diarization: dict | None = None,
        audio_duration_sec: float | None = None,
        confidence: float | None = None,
        emotion: str | None = None,
        word_timestamps: list | None = None,
        speaker_turns: list | None = None,
        # W1643 F2 HIGH: fields previously silently dropped on the standard write path
        tags: list | None = None,
        favorite: bool = False,
        audio_path: str = "",
        is_protected: bool = False,
        reasoning: str | None = None,
        action_items: list | None = None,
        decisions: list | None = None,
        questions: list | None = None,
        privacy_mode: bool = False,
    ) -> HistoryItem:
        """Добавляет запись в основной журнал истории."""
        item = HistoryItem.create(
            text=text,
            paste_status=paste_status,
            source_text=source_text,
            translated_text=translated_text,
            translation_mode=translation_mode,
            source_lang=source_lang,
            target_lang=target_lang,
            translation_status=translation_status,
            translation_engine=translation_engine,
            chat_id=chat_id,
            message_id=message_id,
            cleaned_text=cleaned_text,
            llm_applied=llm_applied,
            llm_latency_ms=llm_latency_ms,
            diarization=diarization,
            audio_duration_sec=audio_duration_sec,
            confidence=confidence,
            emotion=emotion,
            word_timestamps=word_timestamps,
            speaker_turns=speaker_turns,
            tags=tags,
            favorite=favorite,
            audio_path=audio_path,
            is_protected=is_protected,
            reasoning=reasoning,
            action_items=action_items,
            decisions=decisions,
            questions=questions,
            privacy_mode=privacy_mode,
        )
        return self._write_history_item(item, dedupe=False)[0]

    # R3 (2026-11-07): пространство имён детерминированных id идемпотентных записей.
    _RECEIPT_NAMESPACE = uuid.UUID("6f1c2a52-9d0b-4c7e-8a51-3e4b7d2f9a10")
    _RECEIPT_KEY_MAX = 128

    @classmethod
    def receipt_item_id(cls, receipt_key: str) -> str:
        """Детерминированный id записи для клиентского ключа намерения."""
        return str(uuid.uuid5(cls._RECEIPT_NAMESPACE, f"ear-history-receipt:{receipt_key}"))

    def add_history_item_once(self, receipt_key: str, **fields: Any) -> tuple[HistoryItem | None, str]:
        """Идемпотентная запись: один клиентский ключ — не больше одной записи.

        Возвращает ``(item, outcome)``: ``created`` | ``existing`` | ``deleted``.
        ``deleted`` — запись с этим ключом удалена (tombstone или реестр purge):
        повтор её НЕ воскрешает и ничего не пишет. Проверка и запись идут под
        одним локом стора, поэтому два параллельных повтора не дают дубль.
        """
        key = str(receipt_key or "").strip()
        if not key or len(key) > self._RECEIPT_KEY_MAX:
            raise ValueError("receipt_key must be 1..128 non-blank chars")
        item = HistoryItem.create(item_id=self.receipt_item_id(key), **fields)
        return self._write_history_item(item, dedupe=True)

    def _write_history_item(self, item: HistoryItem, *, dedupe: bool) -> tuple[HistoryItem | None, str]:
        """Пишет запись; ``dedupe`` — сперва проверить id в удалённых/активных (под тем же локом)."""
        item_id = item.id if dedupe else None
        existing: HistoryItem | None = None
        outcome = "created"
        try:
            with self._lock():
                if item_id is not None:
                    if item_id in self._load_deleted_ids_unlocked():
                        outcome = "deleted"
                    elif item_id in self._ensure_active_ids_unlocked():
                        outcome = "existing"
                        existing = next(
                            (it for it in self._load_active_items_unlocked() if it.id == item_id),
                            None,
                        )
                if outcome == "created":
                    self._append_history_ndjson(item.to_dict())
                    # D1 (wave-35): keep in-memory id set consistent after write.
                    if self._active_ids is not None:
                        self._active_ids.add(item.id)
        except HistoryWriteRefusedUntilRepair:
            # Ожидаемый отказ: уведомление публикует вызывающий вне своих локов, а
            # history.write_fail («данные в tmpfile») здесь было бы неправдой.
            logger.warning("history: запись отложена до восстановления настроек приватности")
            raise
        except Exception as exc:
            logger.error("Ошибка записи в history.ndjson: %s", exc)
            # Phase B.2: history.write_fail — disk full, permission denied, lock timeout
            self._push_error(
                "history.write_fail",
                f"{type(exc).__name__}: {exc}",
                severity="critical",
            )
            raise
        if outcome == "existing":
            return existing, outcome
        if outcome == "deleted":
            return None, outcome
        return item, outcome

    def _id_exists_unlocked(self, item_id: str) -> bool:
        """Проверяет, существует ли активная запись с данным id (без захвата lock).

        Лёгкая проверка: итерирует основной журнал + отфильтровывает tombstone-ids.
        Не применяет delta-override'ы (status/tags/etc) — нам нужен только факт
        наличия строки в history.ndjson минус логически удалённые записи.
        """
        deleted = self._load_deleted_ids_unlocked()
        if item_id in deleted:
            return False
        for item in self._iter_history_items_unlocked():
            if item.id == item_id:
                return True
        return False

    def _ensure_active_ids_unlocked(self) -> set[str]:
        """Возвращает in-memory множество активных item id.

        При первом вызове (или после сброса через _compact_unlocked) выполняет
        единственный O(n) скан NDJSON и кэширует результат в self._active_ids.
        Все последующие вызовы — O(1).  Должен вызываться только под _lock().
        """
        if self._active_ids is None:
            self._active_ids = {item.id for item in self._load_active_items_unlocked()}
        return self._active_ids

    def set_paste_status(self, item_id: str, paste_status: str) -> bool:
        """Записывает обновление статуса вставки отдельным append-журналом.

        Перед записью проверяет, что запись с данным id существует в активном
        хранилище. Это защищает от спама junk-ids, которые раздувают
        history_status.ndjson без пользы (каждый read — O(n) по журналу).

        D1 (wave-35 MED): проверка существования переключена с O(n)
        _id_exists_unlocked (два NDJSON-скана) на O(1) hash-lookup
        в _ensure_active_ids_unlocked() (один scan при первом обращении,
        далее in-memory set).
        """
        clean_id = item_id.strip()
        if not clean_id:
            return False

        payload = {"id": clean_id, "paste_status": paste_status.strip() or "failed"}
        with self._lock():
            if clean_id not in self._ensure_active_ids_unlocked():
                return False
            self._append_ndjson(self.status_path, payload)
        return True

    def delete_history_item(self, item_id: str) -> bool:
        """Логически удаляет запись через tombstone.

        Перед записью tombstone проверяет, что запись существует в активном
        хранилище. Это блокирует спам junk-ids, раздувающих tombstones.ndjson.
        """
        clean_id = item_id.strip()
        if not clean_id:
            return False
        with self._lock():
            if not self._id_exists_unlocked(clean_id):
                return False
            self._append_tombstone_ndjson({"id": clean_id})
            # D1 (wave-35): keep in-memory id set consistent after tombstone.
            if self._active_ids is not None:
                self._active_ids.discard(clean_id)
        return True

    def get_history_page(self, cursor: str | None, limit: int) -> tuple[list[dict[str, Any]], str | None]:
        """Возвращает страницу истории от новых к старым."""
        return self.get_history_page_filtered(
            cursor=cursor,
            limit=limit,
            paste_status=None,
            translation_mode=None,
        )

    def get_history_page_filtered(
        self,
        cursor: str | None,
        limit: int,
        paste_status: str | None,
        translation_mode: str | None,
        translation_status: str | None = None,
        from_ts: str | None = None,
        to_ts: str | None = None,
    ) -> tuple[list[dict[str, Any]], str | None]:
        """Возвращает страницу истории от новых к старым с опциональными фильтрами.

        Оптимизация: при наличии from_ts итерация прекращается, как только
        записи становятся старше нижней границы диапазона (NDJSON хронологический).
        """
        safe_limit = max(1, min(limit, 500))
        safe_cursor = self._parse_cursor(cursor)
        filter_paste = self._normalize_optional_filter(paste_status)
        filter_mode = self._normalize_optional_filter(translation_mode)
        filter_translation_status = self._normalize_optional_filter(translation_status)
        filter_from_ts = self._normalize_ts_filter(from_ts, is_end=False)
        filter_to_ts = self._normalize_ts_filter(to_ts, is_end=True)

        with self._lock():
            active = self._load_active_items_unlocked()

        newest_first = []
        for item in reversed(active):
            # Early termination: items are chronological, iterating newest-first.
            # Once item.ts < from_ts, all remaining are even older — stop.
            if filter_from_ts is not None and self._ts_to_naive_utc_str(item.ts) < filter_from_ts:
                break
            if not self._matches_filters(
                item,
                filter_paste,
                filter_mode,
                filter_translation_status,
                filter_from_ts,
                filter_to_ts,
            ):
                continue
            newest_first.append(item)

        start = safe_cursor
        end = safe_cursor + safe_limit
        page = newest_first[start:end]

        next_cursor = str(end) if end < len(newest_first) else None
        return [item.to_dict() for item in page], next_cursor

    def search_history(
        self,
        query: str,
        cursor: str | None,
        limit: int,
        paste_status: str | None = None,
        translation_mode: str | None = None,
        translation_status: str | None = None,
        from_ts: str | None = None,
        to_ts: str | None = None,
    ) -> tuple[list[dict[str, Any]], str | None]:
        """Поиск по истории с пагинацией, сортировка от новых к старым."""
        needle = query.strip().lower()
        safe_limit = max(1, min(limit, 500))
        safe_cursor = self._parse_cursor(cursor)
        filter_paste = self._normalize_optional_filter(paste_status)
        filter_mode = self._normalize_optional_filter(translation_mode)
        filter_translation_status = self._normalize_optional_filter(translation_status)
        filter_from_ts = self._normalize_ts_filter(from_ts, is_end=False)
        filter_to_ts = self._normalize_ts_filter(to_ts, is_end=True)

        with self._lock():
            active = self._load_active_items_unlocked()
            recent_index = self._get_recent_search_index_unlocked(active)

        # Быстрый путь через инвертированный индекс (без фильтров по дате/статусу).
        no_extra_filters = (
            filter_paste is None
            and filter_mode is None
            and filter_translation_status is None
            and filter_from_ts is None
            and filter_to_ts is None
        )
        if needle and no_extra_filters:
            self._search_index.build_index([item.to_dict() for item in active])
            idx_results = self._search_index.search(needle, limit=safe_cursor + safe_limit)
            if idx_results is not None:
                # idx_results — неупорядоченные по времени; восстанавливаем порядок.
                matched_ids = {r.item_id for r in idx_results}
                filtered_by_index = [
                    item for item in reversed(active) if item.id in matched_ids
                ]
                start = safe_cursor
                end = safe_cursor + safe_limit
                page = filtered_by_index[start:end]
                next_cursor = str(end) if end < len(filtered_by_index) else None
                return [item.to_dict() for item in page], next_cursor

        # Быстрый путь: проверяем сначала последние N записей.
        # Если найденных результатов достаточно для текущей страницы,
        # возвращаем их без полного прохода по всей истории.
        # Early termination при наличии from_ts (индекс отсортирован newest-first).
        filtered = []
        if needle:
            for item, haystack in recent_index:
                if filter_from_ts is not None and self._ts_to_naive_utc_str(item.ts) < filter_from_ts:
                    break
                if not self._matches_filters(
                    item,
                    filter_paste,
                    filter_mode,
                    filter_translation_status,
                    filter_from_ts,
                    filter_to_ts,
                ):
                    continue
                if needle in haystack:
                    filtered.append(item)

            if len(filtered) >= (safe_cursor + safe_limit) or len(recent_index) >= len(active):
                start = safe_cursor
                end = safe_cursor + safe_limit
                page = filtered[start:end]
                next_cursor = str(end) if end < len(filtered) else None
                return [item.to_dict() for item in page], next_cursor

        # Точный fallback: полный проход по всей истории.
        # Early termination при наличии from_ts (хронологический порядок NDJSON).
        filtered = []
        for item in reversed(active):
            if filter_from_ts is not None and self._ts_to_naive_utc_str(item.ts) < filter_from_ts:
                break
            if not self._matches_filters(
                item,
                filter_paste,
                filter_mode,
                filter_translation_status,
                filter_from_ts,
                filter_to_ts,
            ):
                continue

            if not needle:
                filtered.append(item)
                continue

            haystack = "\n".join(
                [
                    item.text.lower(),
                    item.source_text.lower(),
                    item.translated_text.lower(),
                ]
            )
            if needle in haystack:
                filtered.append(item)

        start = safe_cursor
        end = safe_cursor + safe_limit
        page = filtered[start:end]
        next_cursor = str(end) if end < len(filtered) else None
        return [item.to_dict() for item in page], next_cursor

    def _history_signature_unlocked(self) -> tuple[int, ...]:
        """Возвращает сигнатуру журналов для валидации кэша поиска."""
        return (
            self._safe_file_size(self.history_path),
            self._safe_file_size(self.tombstones_path),
            self._safe_file_size(self.status_path),
            self._safe_file_size(self.tags_path),
            self._safe_mtime_ns(self.history_path),
            self._safe_mtime_ns(self.tombstones_path),
            self._safe_mtime_ns(self.status_path),
            self._safe_mtime_ns(self.tags_path),
        )

    def _get_recent_search_index_unlocked(
        self,
        active: list[HistoryItem],
    ) -> list[tuple[HistoryItem, str]]:
        """Возвращает индекс последних N записей для ускоренного текстового поиска."""
        signature = (*self._history_signature_unlocked(), len(active))
        if signature == self._recent_search_index_signature:
            return self._recent_search_index

        window = active[-self._recent_search_index_limit:]
        index: list[tuple[HistoryItem, str]] = []
        for item in reversed(window):
            haystack = "\n".join(
                [
                    item.text.lower(),
                    item.source_text.lower(),
                    item.translated_text.lower(),
                ]
            )
            index.append((item, haystack))

        self._recent_search_index = index
        self._recent_search_index_signature = signature
        return self._recent_search_index

    @staticmethod
    def _normalize_optional_filter(value: str | None) -> str | None:
        """Нормализует фильтр; пустое значение означает отсутствие фильтра."""
        if value is None:
            return None
        clean = value.strip()
        return clean or None

    @staticmethod
    def _normalize_ts_filter(value: str | None, is_end: bool) -> str | None:
        """Нормализует фильтр времени в ISO-формат.

        Поддерживает:
        - YYYY-MM-DD
        - YYYY-MM-DDTHH:MM:SS
        """
        clean = StateStore._normalize_optional_filter(value)
        if clean is None:
            return None

        if len(clean) == 10:
            # Диапазон по дате: начало/конец суток.
            return f"{clean}T23:59:59" if is_end else f"{clean}T00:00:00"

        try:
            parsed = datetime.fromisoformat(clean)
        except ValueError:
            return None
        return parsed.isoformat(timespec="seconds")

    @staticmethod
    def _ts_to_naive_utc_str(ts: str) -> str:
        """Нормализует ISO-timestamp в tz-naive UTC строку для лексикографического сравнения.

        Обеспечивает обратную совместимость:
        - tz-naive  «2026-05-29T12:00:00»        → возвращается без изменений
        - tz-aware  «2026-05-29T12:00:00+00:00»  → «2026-05-29T12:00:00»

        Все старые записи в NDJSON — tz-naive.  Новые (W1671+) — UTC +00:00.
        Приведение обоих к одному формату позволяет смешанные сравнения.
        """
        if ts.endswith("+00:00"):
            return ts[:-6]
        if ts.endswith("Z"):
            return ts[:-1]
        return ts

    @staticmethod
    def _parse_ts_to_naive_utc(ts: str) -> datetime:
        """Парсит ISO-timestamp в tz-naive UTC datetime.

        Tz-aware значения конвертируются в UTC, затем tzinfo убирается.
        Tz-naive значения считаются уже UTC (legacy-совместимость).
        """
        try:
            dt = datetime.fromisoformat(ts)
        except ValueError:
            return datetime.min
        if dt.tzinfo is not None:
            return dt.astimezone(timezone.utc).replace(tzinfo=None)
        return dt

    @staticmethod
    def _matches_filters(
        item: HistoryItem,
        paste_status: str | None,
        translation_mode: str | None,
        translation_status: str | None,
        from_ts: str | None,
        to_ts: str | None,
    ) -> bool:
        """Проверяет, подходит ли элемент истории под активные фильтры."""
        if paste_status is not None and item.paste_status != paste_status:
            return False
        if translation_mode is not None and item.translation_mode != translation_mode:
            return False
        if translation_status is not None and item.translation_status != translation_status:
            return False
        if from_ts is not None and StateStore._ts_to_naive_utc_str(item.ts) < from_ts:
            return False
        if to_ts is not None and StateStore._ts_to_naive_utc_str(item.ts) > to_ts:
            return False
        return True

    def import_history_ndjson(self, path: Path) -> dict[str, int]:
        """Импортирует записи истории из NDJSON без дублей по ``id``.

        W1471 F2 (восстановлено в W1756 — тело было silently reverted в 7536be71):
        Множество пропуска включает как активные id, так и tombstone-id
        (``_load_deleted_ids_unlocked``), чтобы удалённые записи не могли
        воскреснуть после компактирования (когда tombstones очищены, а id
        уже не числится в ``_iter_history_items_unlocked``).

        Exploit sequence без фикса:
          1. удаляем запись → tombstone записан; строка ещё есть в history.ndjson.
          2. compact() → history.ndjson перезаписан только активными, tombstones очищены.
          3. import того же NDJSON → item.id не в known_ids → resurrection.
        """
        source_path = path.expanduser().resolve()
        if not source_path.exists() or not source_path.is_file():
            raise RuntimeError("Файл импорта не найден")

        with self._lock():
            known_ids = (
                {item.id for item in self._iter_history_items_unlocked()}
                | self._load_deleted_ids_unlocked()
            )
            imported = 0
            skipped = 0
            errors = 0

            for payload in self._read_ndjson_unlocked(source_path):
                try:
                    item = HistoryItem.from_dict(payload)
                except Exception:
                    errors += 1
                    continue

                if not item.id or not item.ts or not item.text:
                    errors += 1
                    continue

                if item.id in known_ids:
                    skipped += 1
                    continue

                self._append_history_ndjson(item.to_dict())
                known_ids.add(item.id)
                # D1 (wave-36 LOW): keep in-memory id set consistent with items
                # added via import so that subsequent set_paste_status calls on
                # imported ids don't get a false-negative from the O(1) check.
                if self._active_ids is not None:
                    self._active_ids.add(item.id)
                imported += 1

        return {"imported": imported, "skipped": skipped, "errors": errors}

    # Максимальное число строк в history_status.ndjson перед принудительным
    # компактированием. При спаме junk-ids журнал растёт без ограничений и
    # делает каждый _load_status_overrides_unlocked() дорогим O(n) сканом.
    _STATUS_JOURNAL_LINE_CAP = 50_000

    def maybe_compact(self) -> bool:
        """Запускает компактирование при превышении порога размера файла.

        Дополнительно проверяет, не превысил ли журнал статусов
        history_status.ndjson лимит строк (_STATUS_JOURNAL_LINE_CAP = 50 000).
        Это защита от атаки спамом set_paste_status с уникальными ids:
        при нормальном использовании журнал содержит O(active_count) строк;
        при спаме он неограниченно растёт, замедляя каждый history-read.
        """
        try:
            return self._maybe_compact_locked()
        except OSError:
            # Опортунистическое компактирование не смеет валить старт/IPC: нечитаемый
            # журнал → компактация пропускается (файлы не тронуты), следующий запуск
            # повторит. Явные compact()/compact_with_stats() по-прежнему падают громко.
            logger.error("maybe_compact: журнал нечитаем — компактация пропущена", exc_info=True)
            return False

    def _maybe_compact_locked(self) -> bool:
        with self._lock():
            try:
                current_size = self.history_path.stat().st_size
            except FileNotFoundError:
                return False

            # Принудительное компактирование при перегрузке журнала статусов.
            status_lines = self._count_ndjson_entries_unlocked(self.status_path)
            if status_lines > self._STATUS_JOURNAL_LINE_CAP:
                logger.warning(
                    "history_status.ndjson exceeds line cap, forcing compaction",
                    extra={"status_lines": status_lines, "cap": self._STATUS_JOURNAL_LINE_CAP},
                )
                self._compact_unlocked()
                return True

            if current_size <= self.compact_threshold_bytes:
                return False

            self._compact_unlocked()
            return True

    def maybe_compact_async(
        self,
        job_tracker: "Any | None" = None,
    ) -> "str | None":
        """Запускает maybe_compact() в daemon-потоке и немедленно возвращает управление.

        Используется на startup и в scheduled paths вместо прямого вызова
        maybe_compact(), чтобы не блокировать IPC-цикл на время 75 MB I/O.

        Args:
            job_tracker: опциональный JobTracker для отслеживания состояния задачи.
                Если None — задача не регистрируется в JobTracker.

        Returns:
            job_id если job_tracker передан и порог превышен, иначе None.
        """
        # Быстрая проверка размера — без захвата file-lock.
        try:
            current_size = self.history_path.stat().st_size
        except FileNotFoundError:
            return None

        if current_size <= self.compact_threshold_bytes:
            return None

        job_id: "str | None" = None
        if job_tracker is not None:
            job_id = job_tracker.create_job(total_files=1)

        def _worker() -> None:
            if job_tracker is not None and job_id is not None:
                job_tracker.update(job_id, status="running", current_stage="compact")
            try:
                self.maybe_compact()
                if job_tracker is not None and job_id is not None:
                    job_tracker.mark_done(job_id, items=[], errors=[])
            except Exception as exc:  # noqa: BLE001
                logger.warning(
                    "maybe_compact_async failed",
                    extra={"error": str(exc)},
                )
                if job_tracker is not None and job_id is not None:
                    job_tracker.mark_failed(job_id, str(exc))

        t = threading.Thread(target=_worker, daemon=True, name="StateStore-compact-async")
        t.start()
        return job_id

    def compact(self) -> bool:
        """Явная команда компактирования истории."""
        self.compact_with_stats()
        return True

    def compact_async(
        self,
        job_tracker: "Any | None" = None,
    ) -> "str | None":
        """Запускает полное компактирование (compact_with_stats) в daemon-потоке.

        В отличие от maybe_compact_async() — всегда запускает компактирование
        независимо от текущего размера файла.  Предназначен для IPC-вызовов,
        которым нужна немедленная отдача управления без ожидания I/O.

        Args:
            job_tracker: опциональный JobTracker для отслеживания состояния задачи.

        Returns:
            job_id если job_tracker передан, иначе None.
        """
        job_id: "str | None" = None
        if job_tracker is not None:
            job_id = job_tracker.create_job(total_files=1)

        def _worker() -> None:
            if job_tracker is not None and job_id is not None:
                job_tracker.update(job_id, status="running", current_stage="compact")
            try:
                self.compact_with_stats()
                if job_tracker is not None and job_id is not None:
                    job_tracker.mark_done(job_id, items=[], errors=[])
            except Exception as exc:  # noqa: BLE001
                logger.warning(
                    "compact_async failed",
                    extra={"error": str(exc)},
                )
                if job_tracker is not None and job_id is not None:
                    job_tracker.mark_failed(job_id, str(exc))

        t = threading.Thread(target=_worker, daemon=True, name="StateStore-compact-async-full")
        t.start()
        return job_id

    def compact_with_stats(self) -> dict[str, int]:
        """Компактирует историю и возвращает детальную статистику."""
        from backend.observability import add_breadcrumb as _add_bc  # lazy — avoid circular

        with self._lock():
            before = self._history_stats_unlocked()
            _add_bc(
                category="history",
                message="compact_start",
                level="info",
                data={
                    "active_count": int(before["active_count"]),
                    "history_lines": int(before["history_lines"]),
                    "tombstones_lines": int(before["tombstones_lines"]),
                    "total_bytes": int(before["total_bytes"]),
                },
            )
            self._compact_unlocked()
            after = self._history_stats_unlocked()

        stats = {
            "before_active_count": int(before["active_count"]),
            "before_history_lines": int(before["history_lines"]),
            "before_tombstones_lines": int(before["tombstones_lines"]),
            "before_status_lines": int(before["status_lines"]),
            "before_total_bytes": int(before["total_bytes"]),
            "after_active_count": int(after["active_count"]),
            "after_history_lines": int(after["history_lines"]),
            "after_tombstones_lines": int(after["tombstones_lines"]),
            "after_status_lines": int(after["status_lines"]),
            "after_total_bytes": int(after["total_bytes"]),
            "reclaimed_bytes": int(before["total_bytes"]) - int(after["total_bytes"]),
        }
        _add_bc(
            category="history",
            message="compact_finish",
            level="info",
            data={
                "items_compacted": stats["before_active_count"],
                "reclaimed_bytes": stats["reclaimed_bytes"],
                "after_active_count": stats["after_active_count"],
            },
        )
        return stats

    def get_history_stats(self) -> dict[str, int]:
        """Возвращает сводку состояния журналов истории."""
        with self._lock():
            stats = self._history_stats_unlocked()
        return {
            "active_count": int(stats["active_count"]),
            "history_lines": int(stats["history_lines"]),
            "tombstones_lines": int(stats["tombstones_lines"]),
            "status_lines": int(stats["status_lines"]),
            "history_bytes": int(stats["history_bytes"]),
            "tombstones_bytes": int(stats["tombstones_bytes"]),
            "status_bytes": int(stats["status_bytes"]),
            "total_bytes": int(stats["total_bytes"]),
        }

    # ------------------------------------------------------------------
    # Disk / storage utilities
    # ------------------------------------------------------------------

    def get_storage_breakdown(self) -> dict[str, Any]:
        """Возвращает разбивку использования диска по компонентам (в MB).

        Returns:
            ndjson_mb, transcripts_mb, audio_mb, total_mb, oldest_item_age_days
        """
        ndjson_mb = sum(
            self._safe_size_mb(p)
            for p in [
                self.history_path,
                self.tombstones_path,
                self.status_path,
                self.tags_path,
                self.favorites_path,
                self.annotations_path,
                self.text_updates_path,
                self.action_items_path,
                self.calendar_links_path,
                self.settings_path,
            ]
        )

        transcripts_dir = self.data_dir / "transcripts"
        transcripts_mb = self._dir_size_mb(transcripts_dir)

        audio_dir = self.data_dir / "audio"
        audio_mb = self._dir_size_mb(audio_dir)

        total_mb = ndjson_mb + transcripts_mb + audio_mb

        oldest_age_days = None
        try:
            with self._lock():
                active = self._load_active_items_unlocked()
            if active:
                oldest_ts_str = min(
                    (item.ts for item in active if item.ts), default=None
                )
                if oldest_ts_str:
                    oldest_dt = self._parse_ts_to_naive_utc(oldest_ts_str)
                    oldest_age_days = (datetime.now() - oldest_dt).days
        except Exception:
            pass

        return {
            "ndjson_mb": round(ndjson_mb, 3),
            "transcripts_mb": round(transcripts_mb, 3),
            "audio_mb": round(audio_mb, 3),
            "total_mb": round(total_mb, 3),
            "oldest_item_age_days": oldest_age_days,
        }

    @staticmethod
    def _safe_size_mb(path) -> float:
        """Возвращает размер файла в MB или 0.0 если файл не найден."""
        try:
            return path.stat().st_size / (1024 * 1024)
        except (FileNotFoundError, OSError):
            return 0.0

    @staticmethod
    def _dir_size_mb(directory) -> float:
        """Суммарный размер всех файлов в директории (рекурсивно), MB."""
        if not directory.exists():
            return 0.0
        total = 0
        try:
            for f in directory.rglob("*"):
                if f.is_file():
                    try:
                        total += f.stat().st_size
                    except (OSError, FileNotFoundError):
                        pass
        except (OSError, PermissionError):
            pass
        return total / (1024 * 1024)

    def get_history_overview(self) -> dict[str, Any]:
        """Возвращает обзор истории для UI: статусы, перевод, языки, диаризация."""
        with self._lock():
            active = self._load_active_items_unlocked()

        # Use UTC for today_iso so it matches item.ts (stored as UTC ISO).
        # Keep as naive (remove tzinfo) so comparison with _parse_ts_to_naive_utc results works.
        now_naive = datetime.now(timezone.utc).replace(tzinfo=None)
        today_iso = now_naive.date().isoformat()
        last_24h_threshold = now_naive - timedelta(hours=24)

        paste_ok = 0
        paste_failed = 0
        translated_ok = 0
        translated_error = 0
        no_translation = 0
        today_count = 0
        last_24h_count = 0
        diarization_count = 0
        llm_applied_count = 0
        total_text_chars = 0
        mode_counts: dict[str, int] = {}
        source_lang_counts: dict[str, int] = {}
        target_lang_counts: dict[str, int] = {}
        today_text_chars = 0

        for item in active:
            text_len = len(item.text)
            total_text_chars += text_len

            if item.paste_status == "ok":
                paste_ok += 1
            else:
                paste_failed += 1

            if item.translation_mode == "off":
                no_translation += 1
            mode_counts[item.translation_mode] = mode_counts.get(item.translation_mode, 0) + 1

            if item.translation_status == "ok":
                translated_ok += 1
            elif item.translation_status == "translate_error":
                translated_error += 1

            if item.source_lang:
                source_lang_counts[item.source_lang] = source_lang_counts.get(item.source_lang, 0) + 1
            if item.target_lang:
                target_lang_counts[item.target_lang] = target_lang_counts.get(item.target_lang, 0) + 1

            if item.diarization is not None:
                diarization_count += 1

            if item.llm_applied:
                llm_applied_count += 1

            is_today = item.ts.startswith(today_iso)
            if is_today:
                today_count += 1
                today_text_chars += text_len
            item_dt = self._parse_ts_to_naive_utc(item.ts) if item.ts else None
            if item_dt is not None and item_dt != datetime.min and item_dt >= last_24h_threshold:
                last_24h_count += 1

        total = len(active)
        top_modes = sorted(mode_counts.items(), key=lambda pair: pair[1], reverse=True)[:3]
        top_modes_payload = [{"mode": mode, "count": count} for mode, count in top_modes]
        top_source_langs = sorted(source_lang_counts.items(), key=lambda pair: pair[1], reverse=True)[:5]
        top_target_langs = sorted(target_lang_counts.items(), key=lambda pair: pair[1], reverse=True)[:5]

        return {
            "active_count": total,
            "paste_ok": paste_ok,
            "paste_failed": paste_failed,
            "translated_ok": translated_ok,
            "translated_error": translated_error,
            "no_translation": no_translation,
            "today_count": today_count,
            "last_24h_count": last_24h_count,
            "top_modes": top_modes_payload,
            # Языковая статистика
            "source_langs": [{"lang": lang, "count": cnt} for lang, cnt in top_source_langs],
            "target_langs": [{"lang": lang, "count": cnt} for lang, cnt in top_target_langs],
            # Диаризация и LLM
            "diarization_count": diarization_count,
            "llm_applied_count": llm_applied_count,
            # Объём текста
            "avg_text_chars": round(total_text_chars / total) if total else 0,
            "today_text_chars": today_text_chars,
        }

    def _load_active_items_with_lock(self) -> list[HistoryItem]:
        """Возвращает все активные записи с захватом lock (публичный API для агрегации).

        2026-08-13 (shared read lock, первая волна): ``shared=True`` —
        ``_load_active_items_unlocked()`` доказано ЧИСТОЕ чтение (грепом по
        всей транзитивной цепочке вызовов — ни одного ``.write``/``.replace(``/
        ``flock``/вложенного ``self._lock(`` вне этого самого внешнего —
        см. отчёт волны). Живой отказ 12:07 был ИМЕННО этим держателем
        (10.2с эксклюзива на 12 600 записях), блокировавшим параллельные
        чтения настроек privacy-гейтом.
        """
        with self._lock(shared=True):
            return self._load_active_items_unlocked()

    def count_active_items(self, lock_timeout_sec: float | None = None, nowait: bool = False) -> int:
        """Возвращает количество активных (не удаленных) записей.

        Переиспользует инкрементально поддерживаемый ``_active_ids`` (см.
        ``_ensure_active_ids_unlocked``) вместо полного O(n) скана
        history.ndjson + delta-журналов на КАЖДЫЙ вызов — этот метод
        вызывается из ``handle_ping`` на каждый 3с heartbeat HealthMonitor.

        ``lock_timeout_sec``: опциональный override read-path бюджета
        ожидания flock ИМЕННО для этого вызова (спека 2026-08-12
        ping-nonblocking — тот же приём, что ``load_settings(lock_timeout_sec=
        ...)`` для read-path настроек). ``None`` (по умолчанию) — обычное
        поведение, общий инстанс-таймаут, поведение остальных call sites
        (``auto_backup.py``, ``history_service.py``, ``health_checker.py``)
        не меняется. При истечении заданного бюджета бросает
        ``StateStoreLockTimeout`` — вызывающая сторона сама решает fail-closed
        фоллбэк.

        ``nowait``: спека 2026-08-12 ping-zero-wait — см. ``_lock(nowait=...)``.
        РОВНО одна неблокирующая попытка, ``lock_timeout_sec`` игнорируется.
        ``HealthCheckService.handle_ping`` теперь использует ИМЕННО этот режим
        (не бюджет) — живой замер под контенцией показал, что сумма НЕСКОЛЬКИХ
        бюджетированных попыток на пути ping (settings read + count read) может
        доходить до 2с и более, что уже сравнимо со Swift-таймаутом ping (2с).
        ``lock_timeout_sec`` остаётся для прочих call sites, которым нужен
        именно ограниченный, но НЕнулевой бюджет ожидания.
        """
        with self._lock(timeout_sec=lock_timeout_sec, nowait=nowait):
            return len(self._ensure_active_ids_unlocked())

    def _compact_unlocked(self) -> None:
        """Собирает активные записи в новый основной журнал и очищает дельты.

        После компактирования вызывает опциональный хук ``_on_compact_hook``
        (если задан через late-injection) с множеством активных item_id-ов,
        что позволяет внешним сервисам (напр. TranscriptVersionManager) удалить
        orphaned-данные для tombstone-записей.
        """
        active = self._load_active_items_unlocked()
        _active_ids = {item.id for item in active}
        _tombstoned_ids = {
            str(payload.get("id", "")).strip()
            for payload in self._read_history_ndjson_unlocked(self.tombstones_path)
            if str(payload.get("id", "")).strip()
        } - _active_ids
        already_purged = {
            str(payload.get("id", "")).strip()
            for payload in self._read_history_ndjson_unlocked(self.purged_ids_path)
        }

        # A5: чтение и crypto preparation завершаются до первой live-записи.
        # Повреждение sidecar или отказ encrypt не должны менять активные файлы.
        history_lines = [
            self._maybe_encrypt(json.dumps(item.to_dict(), ensure_ascii=False))
            for item in active
        ]
        surviving_lines: dict[Path, list[str]] = {}
        for journal_path in (self.annotations_path, self.calendar_links_path):
            surviving_lines[journal_path] = [
                self._maybe_encrypt(json.dumps(payload, ensure_ascii=False)) + "\n"
                for payload in self._read_history_ndjson_unlocked(journal_path)
                if str(payload.get("id", "")).strip() in _active_ids
            ]
        purged_lines = [
            self._maybe_encrypt(json.dumps({"id": item_id}, ensure_ascii=False))
            for item_id in sorted(_tombstoned_ids - already_purged)
        ]

        # Permanent ledger должен быть durable ДО очистки tombstones.
        # Не подавляем IO/crypto failure: это разрешило бы resurrection.
        for line in purged_lines:
            self._append_ndjson_raw(self.purged_ids_path, line)
        if _tombstoned_ids:
            # Предыдущий append мог записать ID, но упасть на fsync. Повтор
            # синхронизирует ledger даже при отсутствии новых строк.
            with self.purged_ids_path.open("r+b") as ledger_file:
                os.fsync(ledger_file.fileno())

        tmp_history = self.history_path.with_suffix(".ndjson.tmp")
        _history_replaced = False

        try:
            with tmp_history.open("w", encoding="utf-8") as fh:
                for line in history_lines:
                    fh.write(line + "\n")
                fh.flush()
                # W853 fix 1: fsync before the atomic rename so the data is
                # guaranteed to be on disk if a crash occurs during replace().
                os.fsync(fh.fileno())

            tmp_history.replace(self.history_path)
            _history_replaced = True
        finally:
            # W1715 BUG 3 fix: clean up the tmp file if the atomic replace did
            # not happen (e.g. json.dumps raised or fsync failed due to disk
            # full).  After a successful replace() the file is gone, so guard
            # with .exists() to avoid a spurious unlink error.
            if not _history_replaced and tmp_history.exists():
                try:
                    tmp_history.unlink()
                except OSError:
                    pass

        # W853 fix 2: truncate each delta journal atomically via tmp-file +
        # fsync + rename.  A plain write_text("") is not atomic — a crash
        # between two truncations leaves some journals cleared and others
        # intact, producing orphaned overrides on the next load.
        for journal_path in [
            self.tombstones_path, self.status_path, self.tags_path,
            self.favorites_path, self.text_updates_path, self.action_items_path,
        ]:
            _tmp = journal_path.with_suffix(".tmp")
            _tmp.write_text("", encoding="utf-8")
            with _tmp.open("r+", encoding="utf-8") as _fh:
                _fh.flush()
                os.fsync(_fh.fileno())
            _tmp.replace(journal_path)

        # W1715 BUG 1 fix: rewrite annotations and calendar_links journals
        # keeping only entries for items that are still active.  Before this
        # fix both journals were never truncated on compaction, so deleted
        # items' entries accumulated forever (unbounded growth proportional to
        # cumulative deletes) and were scanned in full on every IPC read.
        #
        # We use a selective-rewrite strategy (matching how annotations and
        # calendar_links are last-write-wins by id) rather than a plain
        # truncation: the journals may contain entries for items that are *not*
        # being deleted in this compaction cycle, so we must keep those.
        for journal_path, prepared_lines in surviving_lines.items():
            _tmp = journal_path.with_suffix(".tmp")
            _tmp.write_text("".join(prepared_lines), encoding="utf-8")
            with _tmp.open("r+", encoding="utf-8") as _fh:
                _fh.flush()
                os.fsync(_fh.fileno())
            _tmp.replace(journal_path)

        # Вызываем хук постобработки, если он подключён (напр. TranscriptVersionManager).
        on_compact = getattr(self, "_on_compact_hook", None)
        if on_compact is not None:
            try:
                active_ids = {item.id for item in active}
                on_compact(active_ids)
            except Exception:
                logger.exception("_compact_unlocked: ошибка в _on_compact_hook")

        _versioner = getattr(self, "_transcript_versioner", None)
        if _versioner is not None and _tombstoned_ids:
            for _item_id in _tombstoned_ids:
                try:
                    _versioner.purge_versions_for_item(_item_id)
                except Exception:
                    logger.exception("_compact_unlocked: версии id=%s", _item_id)

        # D1 (wave-35): reset the in-memory active-ids cache after compaction so
        # _ensure_active_ids_unlocked() rebuilds it from the freshly compacted
        # history.ndjson on the next call — delta journals (tombstones, status,
        # tags, etc.) have been cleared, making a stale cached set incorrect.
        self._active_ids = _active_ids  # _active_ids was already built above

    def _history_stats_unlocked(self) -> dict[str, int]:
        """Собирает метрики журналов истории без повторного захвата lock."""
        history_lines = self._count_ndjson_entries_unlocked(self.history_path)
        tombstones_lines = self._count_ndjson_entries_unlocked(self.tombstones_path)
        status_lines = self._count_ndjson_entries_unlocked(self.status_path)
        history_bytes = self._safe_file_size(self.history_path)
        tombstones_bytes = self._safe_file_size(self.tombstones_path)
        status_bytes = self._safe_file_size(self.status_path)
        active_count = len(self._load_active_items_unlocked())
        return {
            "active_count": active_count,
            "history_lines": history_lines,
            "tombstones_lines": tombstones_lines,
            "status_lines": status_lines,
            "history_bytes": history_bytes,
            "tombstones_bytes": tombstones_bytes,
            "status_bytes": status_bytes,
            "total_bytes": history_bytes + tombstones_bytes + status_bytes,
        }

    def _load_active_items_unlocked(self) -> list[HistoryItem]:
        """Читает активные записи с применением tombstone, status-override, tags-override, favorites-override, text-override и action_items-override."""
        deleted = self._load_deleted_ids_unlocked()
        statuses = self._load_status_overrides_unlocked()
        tags_overrides = self._load_tags_overrides_unlocked()
        favorites_overrides = self._load_favorites_overrides_unlocked()
        text_overrides = self._load_text_overrides_unlocked()
        action_items_overrides = self._load_action_items_overrides_unlocked()

        items: list[HistoryItem] = []
        for item in self._iter_history_items_unlocked():
            if item.id in deleted:
                continue
            if item.id in statuses:
                item.paste_status = statuses[item.id]
            if item.id in tags_overrides:
                item.tags = tags_overrides[item.id]
            if item.id in favorites_overrides:
                item.favorite = favorites_overrides[item.id]
            if item.id in text_overrides:
                override = text_overrides[item.id]
                item.text = override["text"]
                if override.get("confidence") is not None:
                    item.confidence = float(override["confidence"])
            if item.id in action_items_overrides:
                override = action_items_overrides[item.id]
                item.action_items = override.get("action_items")
                item.decisions = override.get("decisions")
                item.questions = override.get("questions")
            items.append(item)
        return items

    def _load_text_overrides_unlocked(self) -> dict[str, dict]:
        """Собирает последние text/confidence overrides из журнала bulk-reprocess."""
        result: dict[str, dict] = {}
        if not self.text_updates_path.exists():
            return result
        for payload in self._read_history_ndjson_unlocked(self.text_updates_path):
            item_id = str(payload.get("id", "")).strip()
            if item_id and "text" in payload:
                result[item_id] = {
                    "text": str(payload["text"]),
                    "confidence": payload.get("confidence"),
                }
        return result

    def _load_action_items_overrides_unlocked(self) -> dict[str, dict]:
        """Собирает последние action_items/decisions/questions overrides из журнала."""
        result: dict[str, dict] = {}
        if not self.action_items_path.exists():
            return result
        for payload in self._read_history_ndjson_unlocked(self.action_items_path):
            item_id = str(payload.get("id", "")).strip()
            if item_id:
                result[item_id] = {
                    "action_items": payload.get("action_items"),
                    "decisions": payload.get("decisions"),
                    "questions": payload.get("questions"),
                }
        return result

    def update_history_item_action_items(
        self,
        item_id: str,
        action_items: list,
        decisions: list,
        questions: list,
    ) -> bool:
        """Сохраняет action_items/decisions/questions через delta-журнал (last-write-wins).

        Returns True если запись с таким id существует, False иначе.
        """
        clean_id = (item_id or "").strip()
        if not clean_id:
            return False
        with self._lock():
            active_ids = {item.id for item in self._load_active_items_unlocked()}
            if clean_id not in active_ids:
                return False
            entry = {
                "id": clean_id,
                "action_items": list(action_items) if action_items is not None else [],
                "decisions": list(decisions) if decisions is not None else [],
                "questions": list(questions) if questions is not None else [],
            }
            # W1715 BUG 2 fix: use _append_ndjson so the write is fsynced,
            # matching every other delta-journal write path.
            self._append_ndjson(self.action_items_path, entry)
        return True

    def update_history_item_text(self, item_id: str, text: str, confidence: float | None = None) -> bool:
        """Сохраняет text/confidence override для записи через delta-журнал bulk-reprocess.

        Returns True если запись с таким id существует, False иначе.
        """
        clean_id = item_id.strip()
        if not clean_id:
            return False
        with self._lock():
            # Verify item exists
            active_ids = {item.id for item in self._load_active_items_unlocked()}
            if clean_id not in active_ids:
                return False
            entry: dict[str, Any] = {"id": clean_id, "text": text}
            if confidence is not None:
                entry["confidence"] = round(float(confidence), 4)
            # W1715 BUG 2 fix: use _append_ndjson so the write is fsynced,
            # matching every other delta-journal write path.
            self._append_ndjson(self.text_updates_path, entry)
            return True

    def _load_tags_overrides_unlocked(self) -> dict[str, list[str]]:
        """Собирает последние значения tags по id из журнала тегов."""
        result: dict[str, list[str]] = {}
        for payload in self._read_history_ndjson_unlocked(self.tags_path):
            item_id = str(payload.get("id", "")).strip()
            tags = payload.get("tags")
            if item_id and isinstance(tags, list):
                result[item_id] = [str(t) for t in tags]
        return result

    def _load_favorites_overrides_unlocked(self) -> dict[str, bool]:
        """Собирает последние значения favorite по id из журнала избранного."""
        result: dict[str, bool] = {}
        for payload in self._read_history_ndjson_unlocked(self.favorites_path):
            item_id = str(payload.get("id", "")).strip()
            if item_id and "favorite" in payload:
                result[item_id] = bool(payload["favorite"])
        return result

    def set_annotation(self, item_id: str, note: str) -> bool:
        """Сохраняет пользовательскую заметку для записи (last-write-wins по id)."""
        clean_id = item_id.strip()
        if not clean_id:
            return False
        with self._lock():
            active = self._load_active_items_unlocked()
            if not any(item.id == clean_id for item in active):
                return False
            self._append_ndjson(self.annotations_path, {"id": clean_id, "note": str(note)})
        return True

    def get_annotation(self, item_id: str) -> str | None:
        """Возвращает заметку для записи или None, если заметки нет."""
        clean_id = item_id.strip()
        if not clean_id:
            return None
        with self._lock():
            active = self._load_active_items_unlocked()
            if not any(item.id == clean_id for item in active):
                return None
            overrides = self._load_annotation_overrides_unlocked()
        return overrides.get(clean_id)

    def delete_annotation(self, item_id: str) -> bool:
        """Удаляет заметку записи (записывает пустую строку — tombstone)."""
        clean_id = item_id.strip()
        if not clean_id:
            return False
        with self._lock():
            active = self._load_active_items_unlocked()
            if not any(item.id == clean_id for item in active):
                return False
            self._append_ndjson(self.annotations_path, {"id": clean_id, "note": ""})
        return True

    def search_annotations(self, query: str) -> list[dict[str, Any]]:
        """Полнотекстовый поиск по заметкам. Возвращает список {id, note}."""
        needle = query.strip().lower()
        with self._lock():
            overrides = self._load_annotation_overrides_unlocked()
        if not needle:
            return [{"id": k, "note": v} for k, v in overrides.items() if v]
        return [
            {"id": k, "note": v}
            for k, v in overrides.items()
            if v and needle in v.lower()
        ]

    def _load_annotation_overrides_unlocked(self) -> dict[str, str]:
        """Собирает последние заметки по id из журнала аннотаций (last-write-wins)."""
        result: dict[str, str] = {}
        for payload in self._read_history_ndjson_unlocked(self.annotations_path):
            item_id = str(payload.get("id", "")).strip()
            note = payload.get("note")
            if item_id and note is not None:
                result[item_id] = str(note)
        # Отфильтровываем пустые (удалённые) заметки из результата
        return {k: v for k, v in result.items() if v}

    def _load_deleted_ids_unlocked(self) -> set[str]:
        """Собирает множество удалённых идентификаторов.

        W1756: читает как живые tombstones (tombstones_path), так и
        постоянный реестр (purged_ids_path), записанный compact() перед
        очисткой tombstones.  Гарантирует, что import_history_ndjson
        не воскрешает записи даже после компактирования.
        """
        deleted: set[str] = set()
        # Оба deletion-журнала используют тот же codec, что и история:
        # постоянный реестр ID также подчиняется encryption policy.
        for payload in self._read_history_ndjson_unlocked(self.tombstones_path):
            item_id = str(payload.get("id", "")).strip()
            if item_id:
                deleted.add(item_id)
        for payload in self._read_history_ndjson_unlocked(self.purged_ids_path):
            item_id = str(payload.get("id", "")).strip()
            if item_id:
                deleted.add(item_id)
        return deleted

    def _load_status_overrides_unlocked(self) -> dict[str, str]:
        """Собирает последние значения paste_status по id."""
        result: dict[str, str] = {}
        for payload in self._read_history_ndjson_unlocked(self.status_path):
            item_id = str(payload.get("id", "")).strip()
            status = str(payload.get("paste_status", "")).strip()
            if item_id and status:
                result[item_id] = status
        return result

    def _read_history_ndjson_unlocked(self, path: Path) -> Iterator[dict[str, Any]]:
        """Читает NDJSON-файл истории с опциональной расшифровкой строк.

        Используется для всех управляемых журналов, которые могут содержать
        смесь legacy открытых и зашифрованных строк. Plaintext строки
        проходят без изменений через ``_maybe_decrypt``.

        P2 (bounded guard): чтение защищено от зависания на FIFO/сокетах/нерегулярных
        записях под общим flock. Открытие выполняется с O_NONBLOCK и проверкой fstat.
        Нерегулярная запись пропускается с warning без зависания и без сноса файла.
        """
        try:
            fd = os.open(
                path,
                os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_CLOEXEC", 0),
            )
        except FileNotFoundError:
            return
        except OSError as exc:
            # Ошибка открытия НЕ равна «журнал пуст»: пустой поток дошёл бы до
            # компактации и она перезаписала бы history.ndjson пустым результатом
            # со сбросом tombstones/дельт. Падаем громко, файлы остаются нетронутыми.
            logger.error(
                "_read_history_ndjson_unlocked: не удалось открыть %s: %s",
                path.name,
                exc,
            )
            raise

        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                logger.warning(
                    "_read_history_ndjson_unlocked: %s — нерегулярная запись "
                    "(тип %s), open() пропущен во избежание зависания под flock",
                    path.name,
                    oct(stat.S_IFMT(st.st_mode)),
                )
                return

            if hasattr(fcntl, "F_SETFL") and hasattr(fcntl, "F_GETFL"):
                flags = fcntl.fcntl(fd, fcntl.F_GETFL)
                fcntl.fcntl(fd, fcntl.F_SETFL, flags & ~os.O_NONBLOCK)

            with open(fd, "r", encoding="utf-8", closefd=True) as fh:
                fd = -1  # open теперь владеет дескриптором и закроет его
                for line in fh:
                    raw = line.strip()
                    if not raw:
                        continue
                    decrypted = self._maybe_decrypt(raw)
                    payload = safe_json_loads(decrypted)
                    if payload is None:
                        continue
                    if isinstance(payload, dict):
                        yield payload
        finally:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass

    def _iter_history_items_unlocked(self) -> Iterator[HistoryItem]:
        """Итератор по основному журналу истории (с расшифровкой если включено)."""
        for payload in self._read_history_ndjson_unlocked(self.history_path):
            try:
                item = HistoryItem.from_dict(payload)
            except Exception:
                continue
            if item.id and item.ts and item.text:
                yield item

    @staticmethod
    def _parse_cursor(cursor: str | None) -> int:
        """Преобразует курсор пагинации в безопасный integer offset."""
        if cursor is None:
            return 0
        try:
            value = int(cursor)
        except ValueError:
            return 0
        return max(0, value)

    def _append_history_ndjson(self, payload: dict[str, Any]) -> None:
        """Append к history.ndjson с опциональным шифрованием строки.

        Шифрование применяется к JSON-строке ДО передачи в _append_ndjson_raw
        (sink записи), что позволяет тестам патчить _append_ndjson_raw и
        перехватывать ошибки записи на диск.
        """
        self._append_ndjson(self.history_path, payload)

    def _append_tombstone_ndjson(self, payload: dict[str, Any]) -> None:
        """Append к tombstones с опциональным шифрованием строки."""
        self._append_ndjson(self.tombstones_path, payload)

    @staticmethod
    def _append_ndjson_raw(path: Path, line: str) -> None:
        """Атомарный append уже готовой строки (без JSON-сериализации) с flush/fsync.

        P2: перед append проверяется, что путь не является нерегулярной записью
        (FIFO, каталог, сокет), чтобы предотвратить зависание на open(..., 'a').
        """
        try:
            st = os.lstat(path)
            if not stat.S_ISREG(st.st_mode):
                raise OSError(
                    f"{path.name}: нерегулярная запись (тип {oct(stat.S_IFMT(st.st_mode))}), "
                    "запись отклонена во избежание зависания"
                )
        except FileNotFoundError:
            pass
        with path.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
            fh.flush()
            os.fsync(fh.fileno())

    def _append_ndjson(self, path: Path, payload: dict[str, Any]) -> None:
        """Append журнала через общий codec; вызывающий код держит history lock."""
        line = self._maybe_encrypt(json.dumps(payload, ensure_ascii=False))
        self._append_ndjson_raw(path, line)

    def _count_ndjson_entries_unlocked(self, path: Path) -> int:
        """Считает валидные записи managed-журнала, включая ENC1."""
        return sum(1 for _ in self._read_history_ndjson_unlocked(path))

    @staticmethod
    def _safe_file_size(path: Path) -> int:
        """Возвращает размер файла или 0, если файл не найден."""
        try:
            return path.stat().st_size
        except FileNotFoundError:
            return 0

    @staticmethod
    def _safe_mtime_ns(path: Path) -> int:
        """Возвращает mtime в ns или 0, если файл не найден."""
        try:
            return int(path.stat().st_mtime_ns)
        except FileNotFoundError:
            return 0

    @staticmethod
    def _read_ndjson_unlocked(path: Path) -> Iterator[dict[str, Any]]:
        """Итерация по корректным JSON-строкам файла."""
        if not path.exists():
            return
        with path.open("r", encoding="utf-8") as fh:
            for line in fh:
                raw = line.strip()
                if not raw:
                    continue
                payload = safe_json_loads(raw)
                if payload is None:
                    continue
                if isinstance(payload, dict):
                    yield payload

    def update_history_item_tags(self, item_id: str, tags: list[str]) -> bool:
        """Записывает теги для записи в отдельный журнал (last-write-wins по id)."""
        clean_id = item_id.strip()
        if not clean_id:
            return False
        with self._lock():
            active = self._load_active_items_unlocked()
            if not any(item.id == clean_id for item in active):
                return False
            self._append_ndjson(self.tags_path, {"id": clean_id, "tags": list(tags)})
        return True

    def update_history_item_favorite(self, item_id: str, favorite: bool) -> bool:
        """Записывает флаг избранного для записи в отдельный журнал (last-write-wins по id)."""
        clean_id = item_id.strip()
        if not clean_id:
            return False
        with self._lock():
            active = self._load_active_items_unlocked()
            if not any(item.id == clean_id for item in active):
                return False
            self._append_ndjson(self.favorites_path, {"id": clean_id, "favorite": bool(favorite)})
        return True

    def get_history_item_by_id(self, item_id: str) -> "HistoryItem | None":
        """Возвращает активную запись по ID или None."""
        clean_id = item_id.strip()
        with self._lock():
            active = self._load_active_items_unlocked()
        for item in active:
            if item.id == clean_id:
                return item
        return None

    def get_history_item_action_items(self, item_id):
        clean_id = item_id.strip()
        if not clean_id:
            return None
        with self._lock():
            overrides = self._load_action_items_overrides_unlocked()
        return overrides.get(clean_id)

    def get_all_pending_action_items(self):
        """Возвращает все незакрытые action items из журнала."""
        with self._lock():
            overrides = self._load_action_items_overrides_unlocked()
        return [a for a in overrides.values() if not a.get("done", False)]

    def is_idempotent(self, chat_id: str | int | None, message_id: str | int | None) -> bool:
        """Проверяет, было ли уже успешно обработано сообщение с такими ID.

        Использует внутренний индекс для быстрого поиска по последним записям.
        """
        if chat_id is None or message_id is None:
            return False

        cid = str(chat_id).strip()
        mid = str(message_id).strip()
        if not cid or not mid:
            return False

        with self._lock():
            active = self._load_active_items_unlocked()
            # Проверяем последние 1000 записей
            for item in reversed(active[-1000:]):
                if item.chat_id == cid and item.message_id == mid:
                    logger.info("Обнаружен дубликат запроса: chat=%s, msg=%s", cid, mid)
                    return True
        return False

    # ------------------------------------------------------------------ #
    # Calendar auto-link delta journal                                     #
    # ------------------------------------------------------------------ #

    def update_history_item_calendar(self, item_id: str, event: "dict[str, Any]") -> bool:
        """Сохраняет ссылку на событие Calendar для записи (last-write-wins по id)."""
        clean_id = item_id.strip()
        if not clean_id:
            return False
        if not isinstance(event, dict) or not event.get("title"):
            return False
        with self._lock():
            active = self._load_active_items_unlocked()
            if not any(item.id == clean_id for item in active):
                return False
            self._append_ndjson(
                self.calendar_links_path,
                {"id": clean_id, "calendar_event": event},
            )
        return True

    def get_history_item_calendar(self, item_id: str) -> "dict[str, Any] | None":
        """Возвращает словарь события Calendar для записи или None."""
        clean_id = item_id.strip()
        if not clean_id:
            return None
        with self._lock():
            active = self._load_active_items_unlocked()
            if not any(item.id == clean_id for item in active):
                return None
            overrides = self._load_calendar_overrides_unlocked()
        return overrides.get(clean_id)

    def search_by_calendar_event(self, event_title: str) -> "list[dict[str, Any]]":
        """Ищет записи, связанные с событием Calendar по подстроке в названии."""
        needle = event_title.strip().lower()
        with self._lock():
            overrides = self._load_calendar_overrides_unlocked()
        results = []
        for item_id, cal_event in overrides.items():
            title = str(cal_event.get("title", "")).lower()
            if not needle or needle in title:
                results.append({"item_id": item_id, "calendar_event": cal_event})
        return results

    def _load_calendar_overrides_unlocked(self) -> "dict[str, dict[str, Any]]":
        """Собирает последние ссылки на события Calendar (last-write-wins по id)."""
        result: "dict[str, dict[str, Any]]" = {}
        for payload in self._read_history_ndjson_unlocked(self.calendar_links_path):
            item_id = str(payload.get("id", "")).strip()
            cal_event = payload.get("calendar_event")
            if item_id and isinstance(cal_event, dict) and cal_event.get("title"):
                result[item_id] = cal_event
        return result

    # ------------------------------------------------------------------
    # At-rest encryption migration
    # ------------------------------------------------------------------

    def migrate_history_encryption(self, progress_cb=None):
        """Encrypt all plaintext lines in history.ndjson using AES-256-GCM.

        Data-safety guarantees:
        - Reads raw lines without decrypting (preserves ENC1: lines as-is).
        - Creates a .bak copy BEFORE touching the live file (transient, not permanent).
        - Writes to a .migration_tmp then atomically renames (os.replace).
        - Self-verifies: decrypts every line in the new encrypted file back to a
          non-empty value; if any line fails, rolls back by restoring .bak as
          history.ndjson and returns {"ok": False, "reason": "verification_failed"}.
        - On successful verification, securely removes the .bak (best-effort overwrite
          with zeros then unlink); cleanup failure reports backup_cleanup_failed,
          because a plaintext backup may remain beside the encrypted live file.
        - The .bak is intentionally transient: the recovery mechanism for
          encryption-at-rest is the Keychain key (HistoryCrypto), not a permanent
          plaintext sidecar sitting on disk.
        - Fully idempotent: already-encrypted ENC1: lines are passed through unchanged.
        - Tombstone/delete lines are preserved exactly.

        Args:
            progress_cb: optional callable(total, done, encrypted, pct, status)
                         called after each line and once more at completion.

        Returns:
            {"ok": True, "encrypted": int, "total": int, "already_encrypted": int}
            {"ok": False, "reason": str}
        """
        import shutil as _shutil
        from backend.history_crypto import HistoryCrypto

        with self._lock():
            if self._history_writes_wait_for_repair_unlocked():
                # Миграция переписывает историю и создаёт ключ — только после ремонта.
                return {"ok": False, "reason": HistoryWriteRefusedUntilRepair.code}
            if not self._read_encryption_flag_unlocked():
                return {"ok": False, "reason": "encryption_disabled"}
            # Policy, profile scan, provider и запись имеют один EX-lock.
            self._history_crypto_initialized = False
            crypto = self._get_history_crypto(allow_create=True)
            if crypto is None:
                return {"ok": False, "reason": "encryption_unavailable"}
            if not self._read_encryption_flag_unlocked():
                return {"ok": False, "reason": "encryption_disabled"}
            if not self.history_path.exists() or self.history_path.stat().st_size == 0:
                return {"ok": False, "reason": "empty_file"}

            # Step 1: read all raw lines without decrypting
            raw_lines = []
            with self.history_path.open("r", encoding="utf-8") as fh:
                for line in fh:
                    stripped = line.rstrip("\n")
                    if stripped:
                        raw_lines.append(stripped)

            total = len(raw_lines)
            encrypted_count = 0
            already_count = 0
            out_lines = []

            # Step 2: encrypt plaintext only; ENC1: lines pass through unchanged
            for idx, raw in enumerate(raw_lines):
                if HistoryCrypto.is_encrypted(raw):
                    out_lines.append(raw)
                    already_count += 1
                else:
                    out_lines.append(crypto.encrypt_line(raw))
                    encrypted_count += 1
                if progress_cb is not None:
                    done = idx + 1
                    pct = int(done * 100 / total)
                    try:
                        progress_cb(total, done, encrypted_count, pct, "encrypting")
                    except Exception:
                        pass

            # Step 3: write .bak BEFORE touching the live file
            bak_path = self.history_path.with_suffix(".ndjson.bak")
            # Step 4: write tmp, then atomic replace
            tmp_path = self.history_path.with_suffix(".ndjson.migration_tmp")
            try:
                _shutil.copy2(str(self.history_path), str(bak_path))
                with tmp_path.open("w", encoding="utf-8") as fh:
                    for out_line in out_lines:
                        fh.write(out_line + "\n")
                    fh.flush()
                    os.fsync(fh.fileno())
                os.replace(str(tmp_path), str(self.history_path))
            except Exception:
                try:
                    tmp_path.unlink(missing_ok=True)
                except Exception:
                    pass
                try:
                    # До успешного os.replace исходный live-файл не тронут;
                    # дополнительная plaintext-копия не нужна для rollback.
                    bak_path.unlink(missing_ok=True)
                except Exception:
                    logger.exception("migrate_history_encryption: backup cleanup failed")
                raise

            # Step 5: self-verify — decrypt every ENC1 line back; roll back on failure
            verification_ok = True
            try:
                with self.history_path.open("r", encoding="utf-8") as fh:
                    for vline in fh:
                        vline = vline.rstrip("\n")
                        if not vline:
                            continue
                        if HistoryCrypto.is_encrypted(vline):
                            decrypted = crypto.decrypt_line(vline)
                            if not decrypted:
                                verification_ok = False
                                break
                        # Plaintext pass-through lines (should be 0 after migration) are OK
            except Exception:
                verification_ok = False

            if not verification_ok:
                # Roll back: restore plaintext original from .bak
                try:
                    os.replace(str(bak_path), str(self.history_path))
                except Exception as restore_exc:
                    logger.error(
                        "migrate_history_encryption: verification failed AND rollback failed",
                        extra={"restore_error": str(restore_exc)},
                    )
                return {"ok": False, "reason": "verification_failed"}

            # Step 6: verification passed — securely remove the plaintext .bak
            # G3-MEM-03: отказ ПЕРЕЗАПИСИ (права, I/O) не повод оставлять plaintext
            # рядом с зашифрованной историей — пробуем хотя бы удалить файл. ok=False
            # (backup_cleanup_failed) только если файл так и остался.
            backup_cleanup_failed = False
            backup_wipe = "overwritten"
            try:
                bak_size = bak_path.stat().st_size
                with bak_path.open("r+b") as fh:
                    fh.write(b"\x00" * bak_size)
                    fh.flush()
                    os.fsync(fh.fileno())
                bak_path.unlink()
            except Exception as wipe_exc:
                logger.warning(
                    "migrate_history_encryption: не удалось перезаписать .bak — пробуем удалить",
                    extra={"bak_path": str(bak_path), "error": str(wipe_exc)},
                )
                try:
                    bak_path.unlink()
                    backup_wipe = "unlinked_only"
                except FileNotFoundError:
                    backup_wipe = "unlinked_only"
                except Exception as unlink_exc:
                    # Live уже зашифрован, но оставшийся plaintext backup означает,
                    # что миграцию нельзя объявлять завершённой.
                    logger.warning(
                        "migrate_history_encryption: не удалось безопасно удалить .bak",
                        extra={"bak_path": str(bak_path), "error": str(unlink_exc)},
                    )
                    backup_cleanup_failed = True

        # Step 7: reset crypto cache (file changed on disk)
        self._history_crypto_initialized = False
        self._search_index.clear()
        self._recent_search_index = []
        self._recent_search_index_signature = None

        if backup_cleanup_failed:
            return {"ok": False, "reason": "backup_cleanup_failed"}

        if progress_cb is not None:
            try:
                progress_cb(total, total, encrypted_count, 100, "done")
            except Exception:
                pass

        result = {
            "ok": True,
            "encrypted": encrypted_count,
            "total": total,
            "already_encrypted": already_count,
        }
        if backup_wipe != "overwritten":
            # G3-MEM-03: перезапись .bak не удалась, файл только удалён.
            result["backup_wipe"] = backup_wipe
        return result

    def get_history_encryption_status(self):
        """Return encryption statistics for history.ndjson.

        Scans raw lines to count ENC1: vs plaintext.
        No lock needed — read-only scan of the live file.

        Returns:
            {
                "enabled": bool,
                "total": int,
                "encrypted": int,
                "plaintext": int,
                "pct": int,
            }
        """
        from backend.history_crypto import HistoryCrypto

        enabled = self._read_encryption_flag_unlocked()
        total = 0
        encrypted = 0
        is_reg = False
        try:
            st = os.lstat(self.history_path)
            is_reg = stat.S_ISREG(st.st_mode)
        except OSError:
            pass
        if is_reg:
            with self.history_path.open("r", encoding="utf-8") as fh:
                for line in fh:
                    raw = line.strip()
                    if not raw:
                        continue
                    total += 1
                    if HistoryCrypto.is_encrypted(raw):
                        encrypted += 1
        plaintext = total - encrypted
        pct = int(encrypted * 100 / total) if total > 0 else 0
        return {
            "enabled": enabled,
            "total": total,
            "encrypted": encrypted,
            "plaintext": plaintext,
            "pct": pct,
        }
