"""SettingsService — управление настройками Krab Ear.

Выделен из backend/service.py. Отвечает за:
- get_settings / set_settings (IPC-методы)
- apply_profile_preset / list_profile_presets
- TTL-кэш настроек (5 сек)
- Вспомогательные coerce-хелперы
"""

from __future__ import annotations

import ipaddress as _ipaddress
import json
import logging
import math
import os
import tempfile
import threading
import time
from contextlib import nullcontext
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

from backend.models import DEFAULT_SETTINGS
from backend.plaintext_export_authorization import (
    POLICY_REVISION_KEY, PlaintextExportDenied, is_valid_policy_revision,
)
from backend.observability import add_breadcrumb
from backend.settings_backup import (
    SENSITIVE_FIELDS as _SENSITIVE_FIELDS_BACKUP,
    BackupOversizeError,
    BackupUnreadableError,
    SettingsBackup,
)
from backend.settings_validator import CURRENT_SCHEMA_VERSION, SettingsValidator
from backend.state_store import (
    REPAIRABLE_POLICY_REASONS,
    PolicyState,
    StateStore,
    StateStoreLockReplaced,
    StateStoreLockTimeout,
    StateStoreSettingsCorruptError,
)

_log = logging.getLogger(__name__)

#: Сколько последних копий настроек просматривает ремонт privacy UNKNOWN.
MAX_BACKUPS_FOR_REPAIR_SCAN = 50

# ---------------------------------------------------------------------------
# Path-traversal allowlist for settings export / import (W1736)
# ---------------------------------------------------------------------------
# Settings files may only be read from / written to these root directories.
# The list mirrors history_service._EXPORT_ALLOWED_ROOTS but is intentionally
# kept local so changes here don't silently widen the history allowlist.
_SETTINGS_IO_ALLOWED_ROOTS: tuple[str, ...] = (
    "~/Library/Application Support/KrabEar",
    "~/.krab_ear_data",
    "~/Documents",
    "~/Desktop",
    "~/Downloads",
    "/tmp",
    "/private/tmp",  # macOS: /tmp symlinks to /private/tmp
    tempfile.gettempdir(),  # macOS $TMPDIR = /private/var/folders/.../T/ (used by pytest tmp_path)
)


# Токены HuggingFace: нестроковое значение с диска читается как «токена нет».
_HF_TOKEN_FIELDS: tuple[str, ...] = ("hf_token", "stt_gigaam_hf_token")


# E5 п.2: каталоги ДАННЫХ Ear из экспорта настроек исключены — они входят в allowlist (чтение/
# импорт), но писать туда экспорт нельзя: рядом лежат settings.json, history.ndjson и т.д.
_SETTINGS_EXPORT_FORBIDDEN_ROOTS: tuple[str, ...] = (
    "~/Library/Application Support/KrabEar",
    "~/.krab_ear_data",
)


def _validate_settings_export_target(p: Path, *, data_dir: Path | None = None) -> None:
    """Raise RuntimeError, если *p* внутри каталога данных Ear (экспорт туда запрещён).

    Помимо стандартных каталогов исключается фактический `data_dir` хранилища (кастомный/тестовый).
    """
    roots: list[Path] = [Path(r).expanduser().resolve() for r in _SETTINGS_EXPORT_FORBIDDEN_ROOTS]
    if data_dir is not None:
        roots.append(Path(data_dir).expanduser().resolve())
    for forbidden in roots:
        try:
            p.relative_to(forbidden)
        except ValueError:
            continue
        raise RuntimeError(
            f"settings export: каталог данных Krab Ear недоступен для экспорта: {p!s}"
        )


def _write_export_file(out_path: Path, payload: str) -> None:
    """Создаёт файл экспорта эксклюзивно: без перезаписи, без симлинков, права 0600.

    Раньше открывался режим "w": существующий файл (в т.ч. из allowlist) затирался, а права
    получались по umask (0644) для файла с настройками.
    """
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(out_path, flags, 0o600)
    except FileExistsError as exc:
        raise RuntimeError(
            f"settings export: файл уже существует и не будет перезаписан: {out_path!s}"
        ) from exc
    created = os.fstat(fd)
    try:
        os.fchmod(fd, 0o600)  # итоговые права не зависят от umask процесса
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(payload)
    except BaseException:
        # Удаляем только СВОЙ файл: имя могло быть подменено другим процессом.
        try:
            now = os.stat(out_path, follow_symlinks=False)
            if (now.st_dev, now.st_ino) == (created.st_dev, created.st_ino):
                out_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _validate_settings_path(p: Path, *, operation: str) -> None:
    """Raise RuntimeError if *p* is outside the settings I/O allowlist.

    Args:
        p:         Already-resolved (expanduser + resolve) Path to validate.
        operation: Human-readable label used in the error message ("export" / "import").
    """
    for root_str in _SETTINGS_IO_ALLOWED_ROOTS:
        allowed = Path(root_str).expanduser().resolve()
        try:
            p.relative_to(allowed)
            return  # inside this root → allowed
        except ValueError:
            continue
    raise RuntimeError(
        f"settings {operation}: путь {p!s} находится за пределами разрешённых директорий. "
        f"Разрешённые корни: {list(_SETTINGS_IO_ALLOWED_ROOTS)}"
    )


class SettingsService:
    """Управляет чтением, записью и кэшированием пользовательских настроек."""

    _PROFILE_PRESETS: dict[str, dict[str, Any]] = {
        "default": {
            "quality_profile": "balanced",
            "cleanup_profile": "soft",
            "translation_mode": "off",
            "realtime_preview_enabled": True,
            "auto_paste": True,
        },
        "meeting": {
            "quality_profile": "max",
            "cleanup_profile": "strict",
            "translation_mode": "off",
            "realtime_preview_enabled": True,
            "auto_paste": False,
        },
        "translation": {
            "quality_profile": "balanced",
            "cleanup_profile": "soft",
            "translation_mode": "auto",
            "translate_and_paste": True,
            "realtime_preview_enabled": True,
            "auto_paste": True,
        },
        "call_recording": {
            "quality_profile": "max",
            "cleanup_profile": "strict",
            "translation_mode": "off",
            "realtime_preview_enabled": False,
            "auto_paste": False,
        },
    }

    _PROFILE_PRESET_DESCRIPTIONS: dict[str, str] = {
        "default": "Стандартный режим: сбалансированное качество, мягкая очистка, автовставка включена",
        "meeting": "Режим митинга: максимальное качество, строгая очистка, автовставка отключена",
        "translation": "Режим перевода: авто-перевод с автовставкой результата",
        "call_recording": "Режим записи звонка: максимальное качество, без превью и автовставки",
    }

    def __init__(self, store: Any, backup: SettingsBackup | None = None) -> None:
        self.store = store
        self._cache: dict[str, Any] | None = None
        self._cache_ts: float = 0.0
        self._cache_ttl: float = 5.0
        # Сброс кэша меняет поколение: опоздавшее чтение не возвращает в кэш прежнее.
        self._cache_generation = 0
        self._cache_lock = threading.RLock()
        self._validator = SettingsValidator()
        self._backup = backup if backup is not None else SettingsBackup.for_store(store)
        # W1437: RLock serialises all 5 save paths to prevent concurrent race conditions.
        self._save_lock = threading.RLock()
        # Hooks called with (old_settings, new_settings) after a successful save.
        # BackendService registers a hook to propagate hot-reloaded values to
        # live collaborators (e.g. LLMRewriter.set_api_key).
        self._after_save_hooks: list[Any] = []
        # Спека 2026-08-12 settings-read-nonblocking: гасит лог-шторм при
        # затяжной контенции — WARNING пишется один раз на эпизод (пока не
        # придёт УСПЕШНОЕ чтение), а не на каждый промах TTL-кэша.
        self._read_lock_timeout_warned: bool = False

    def register_after_save_hook(self, hook: Any) -> None:
        """Register a callable(old_settings, new_settings) fired after each set_settings save."""
        self._after_save_hooks.append(hook)

    # ------------------------------------------------------------------
    # Кэш
    # ------------------------------------------------------------------

    def cached_settings(self, nowait: bool = False) -> dict[str, Any]:
        """Возвращает копию настроек с TTL-кэшем (5 сек). Избегает повторного чтения файла.

        На промахе TTL раньше уходил в ``StateStore.load_settings()`` без
        ограничения ожидания — тот берёт эксклюзивный flock, общий со всей
        историей (спека 2026-08-12 settings-read-nonblocking). Долгая
        операция с историей в другом потоке подвешивала privacy-гейт КАЖДОГО
        IPC-хендлера на десятки секунд. Теперь чтение ограничено коротким
        read-path бюджетом (``settings_read_lock_timeout_sec``); не уложились
        — ``_on_read_lock_timeout()`` отдаёт fail-closed фоллбэк вместо
        блокировки.

        ``nowait``: спека 2026-08-12 ping-zero-wait. Тёплый TTL-кэш ведёт себя
        как обычно (StateStore не трогается вовсе); на промахе TTL — РОВНО
        ОДНА неблокирующая попытка (``StateStore.load_settings(nowait=True)``)
        вместо ожидания ``settings_read_lock_timeout_sec`` (до 60с по
        валидатору). Единственный текущий вызывающий —
        ``HealthCheckService._is_privacy_mode_nowait()`` внутри
        ``handle_ping``: ping не может себе позволить ждать read-path бюджет
        при высокой контенции (живой замер — сумма НЕСКОЛЬКИХ бюджетированных
        попыток на одном пути ping доходила до ~2с, сравнимо со Swift-
        таймаутом ping в 2с). Fail-closed направление отказа — то же самое,
        что и у обычного пути (см. ``_on_read_lock_timeout``), WARNING
        делит один общий эпизод-флаг с budgeted-путём.
        """
        now = time.monotonic()
        if self._cache is not None and (now - self._cache_ts) < self._cache_ttl:
            return dict(self._cache)

        generation = self._cache_generation
        if nowait:
            try:
                raw = self.store.load_settings(nowait=True)
            except (StateStoreLockTimeout, StateStoreLockReplaced):
                return self._on_read_lock_timeout(0.0, nowait=True)
        else:
            read_timeout = self._read_lock_timeout_budget()
            try:
                if read_timeout > 0:
                    raw = self.store.load_settings(lock_timeout_sec=read_timeout)
                else:
                    # 0 = прежнее поведение (без read-path override — просто
                    # обычный call site, ждёт сколько нужно инстансу StateStore).
                    raw = self.store.load_settings()
            except (StateStoreLockTimeout, StateStoreLockReplaced):
                # Подменённый lock-файл — тот же privacy-fail-closed фоллбэк.
                return self._on_read_lock_timeout(read_timeout)

        # Успешное чтение закрывает эпизод контенции (если он был) — следующий
        # промах TTL снова получит ровно одну WARNING, а не тишину навсегда.
        self._read_lock_timeout_warned = False
        # Validate and auto-fix on load — warnings only, no hard errors
        result_v = self._validator.validate(raw)
        if result_v.warnings:
            for w in result_v.warnings:
                _log.debug("settings load: %s", w)
        fixed = result_v.fixed
        # Валидатор намеренно не подменяет текстовые поля неверного типа (запись отвергается
        # ошибкой). Но null в HF-токенах, УЖЕ лежащий в settings.json, попадал бы из кэша в
        # слитый словарь каждого set_settings/import/restore и блокировал изменение ЛЮБОЙ
        # настройки. Чтение деградирует к «токена нет»; ближайшее сохранение лечит файл.
        # Литерал, а не модульная константа: контрактный harness запуска исполняет исходник
        # этого метода в изолированном namespace без глобалов модуля.
        for _token_key in ("hf_token", "stt_gigaam_hf_token"):
            if _token_key in fixed and not isinstance(fixed[_token_key], str):
                fixed[_token_key] = ""
        with self._cache_lock:
            # Пока читали, кэш сбросили (запись или очистка): прочитанное в нём не оставляем.
            if self._cache_generation == generation:
                self._cache = fixed
                self._cache_ts = now
        return dict(fixed)

    def _read_lock_timeout_budget(self) -> float:
        """Бюджет ожидания flock для текущего чтения (settings_read_lock_timeout_sec).

        Источник: последнее известное (пусть протухшее по TTL) значение
        кэша, если оно уже было хоть раз успешно прочитано; иначе — дефолт
        модуля ``DEFAULT_SETTINGS`` (холодный старт). Само значение уже
        приходит клампленным диапазоном ``_RANGE_FIELDS`` из предыдущего
        ``validate()`` — здесь только защита от испорченного/нечислового
        значения, которое могло попасть сюда до первой валидации.
        """
        source = self._cache if self._cache is not None else DEFAULT_SETTINGS
        try:
            budget = float(source.get("settings_read_lock_timeout_sec", 0.5))
        except (TypeError, ValueError):
            budget = 0.5
        if not math.isfinite(budget) or budget < 0:
            budget = 0.5
        return budget

    def _on_read_lock_timeout(self, read_timeout: float, nowait: bool = False) -> dict[str, Any]:
        """Fail-closed фоллбэк на StateStoreLockTimeout из read-path бюджета.

        Направление отказа — ВСЕГДА в сторону приватности (спека §"Направление
        отказа — fail-closed по приватности"): неизвестность настроек под
        контенцией трактуется как «приватность включена», никогда как
        privacy_mode_enabled=False по умолчанию.

        1. Есть последнее известное значение кэша (даже протухшее по TTL) —
           отдаём его как есть: оно уже прошло валидацию и несёт РЕАЛЬНОЕ
           значение privacy_mode_enabled, которое владелец выставил в прошлый
           успешный раз.
        2. Известного значения нет вовсе (холодный старт backend-а + контенция
           settings.json сразу же) — отдаём дефолты, но с принудительным
           privacy_mode_enabled=True: неизвестность ВСЕГДА трактуется как
           «приватность включена», иначе транскрипты потекут в
           аналитику/экспорт/Sentry, пока не разрешится контенция.

        ``nowait``: спека 2026-08-12 ping-zero-wait — только для формулировки
        WARNING (вызывающая сторона попала сюда через ``cached_settings(
        nowait=True)``, а не через бюджет), сам фоллбэк-механизм идентичен.
        ``_read_lock_timeout_warned`` — ОБЩИЙ эпизод-флаг для обоих путей:
        контендящийся nowait-вызов гасит WARNING для последующего budgeted-
        вызова той же контенции и наоборот (не два независимых лог-шторма).
        """
        if not self._read_lock_timeout_warned:
            if nowait:
                budget_desc = "нулевым ожиданием (nowait, ровно одна неблокирующая попытка)"
            else:
                # read_timeout<=0 значит read-path бюджет выключен (0 = прежнее
                # поведение) — реально сработал ОБЩИЙ инстанс-таймаут StateStore,
                # а не этот бюджет, поэтому не печатаем вводящие в заблуждение
                # "0.00с" — это отдельная формулировка.
                budget_desc = f"{read_timeout:.2f}с" if read_timeout > 0 else "выключенным read-path бюджетом"
            _log.warning(
                "SettingsService.cached_settings(): не удалось прочитать настройки за "
                "%s (StateStore._lock() занят другим держателем) — отдаём %s вместо "
                "блокировки хендлера",
                budget_desc,
                "последнее известное значение" if self._cache is not None else
                "fail-closed дефолты (privacy_mode_enabled=True)",
                extra={"read_timeout_sec": read_timeout, "nowait": nowait, "has_cache": self._cache is not None},
            )
            self._read_lock_timeout_warned = True
        if self._cache is not None:
            return dict(self._cache)
        fallback = dict(DEFAULT_SETTINGS)
        fallback["privacy_mode_enabled"] = True
        return fallback

    def invalidate_cache(self) -> None:
        """Сбрасывает кэш настроек (вызывать после save_settings)."""
        with self._cache_lock:
            # Новое поколение: уже идущее чтение не вернёт в кэш прежние значения.
            self._cache_generation += 1
            self._cache = None
            self._cache_ts = 0.0

    def purge_generation(self) -> bytes:
        """Поколение очистки профиля: берётся ДО чтения настроек и проверяется при записи.

        Идущая или незавершённая очистка — ``PlaintextExportDenied``.
        """
        from backend.timeline_purge_guard import timeline_guard
        with timeline_guard(self.store).snapshot() as generation:
            return generation

    def _purge_publish(self, generation: bytes):
        """Запись только того, что прочитано после последней очистки профиля."""
        from backend.timeline_purge_guard import timeline_guard
        return timeline_guard(self.store).publish(generation)

    # ------------------------------------------------------------------
    # W1308: after-save hooks helper
    # ------------------------------------------------------------------

    def _fire_after_save_hooks(self, old_settings: dict[str, Any], new_settings: dict[str, Any]) -> None:
        """Call all registered after-save hooks with (old, new). Exceptions are swallowed."""
        for hook in self._after_save_hooks:
            try:
                hook(old_settings, new_settings)
            except Exception as exc:  # noqa: BLE001
                _log.warning("after_save_hook failed: %s", exc)

    def _reload_and_fire_hooks(self, old_settings: dict[str, Any], new_settings: dict[str, Any]) -> None:
        """W1341/W1436: Hot-reload pydantic settings, then fire hooks.

        Single point of truth called on ALL 5 save paths so pydantic Settings
        never stays stale and hooks always fire after reload.
        """
        try:
            from core.config import reload_settings_from_json  # noqa: PLC0415
            updated = reload_settings_from_json()
            if updated:
                _log.info("settings: hot-reloaded %d pydantic fields", updated)
        except Exception as exc:  # noqa: BLE001
            _log.warning("settings: hot-reload failed: %s", exc)
        self._fire_after_save_hooks(old_settings, new_settings)

    def _maybe_disable_sentry_for_privacy(
        self, old_settings: dict[str, Any], new_settings: dict[str, Any]
    ) -> None:
        """W1763 MED 2: централизованный kill-switch Sentry при включении privacy-режима.

        Вызывается из ВСЕХ путей изменения настроек, которые могут изменить
        privacy_mode_enabled (set_settings, import_settings, restore_settings_backup).
        Если privacy_mode_enabled переключается True→True (уже было True — ничего не делаем).
        Если False→True — сбрасываем Sentry SDK, чтобы телеметрия замолчала немедленно.

        Метод идемпотентен: повторный вызов с теми же значениями — no-op.
        """
        old_privacy = bool(old_settings.get("privacy_mode_enabled", False))
        new_privacy = bool(new_settings.get("privacy_mode_enabled", False))
        if new_privacy and not old_privacy:
            # Privacy mode только что включился — отключаем Sentry.
            try:
                import backend.observability as _obs  # noqa: PLC0415
                if _obs._sentry_initialized:
                    try:
                        import sentry_sdk as _sdk  # noqa: PLC0415
                        _sdk.flush(timeout=2)
                        _sdk.init(dsn=None)  # type: ignore[call-overload]
                    except Exception:  # noqa: BLE001
                        pass
                    _obs._sentry_initialized = False
                    _log.info(
                        "_maybe_disable_sentry_for_privacy: Sentry отключён — privacy_mode_enabled=True",
                        extra={"trigger": "privacy_mode_flip"},
                    )
            except Exception as exc:  # noqa: BLE001
                _log.warning(
                    "_maybe_disable_sentry_for_privacy: ошибка отключения Sentry: %s", exc
                )

    # ------------------------------------------------------------------
    # W1457: migration helper
    # ------------------------------------------------------------------

    def _maybe_migrate(self, settings: dict[str, Any]) -> dict[str, Any]:
        """Migrate settings to current schema version if needed.

        W1457: After write-back to store, invalidates cache so subsequent
        cached_settings() calls always return the latest schema version.

        This method does NOT call store.save_settings itself — callers are
        responsible for the final save after validation. The write-back (and
        invalidate_cache) only happens when settings were loaded from store
        (i.e. when this is called from the regular load path, not restore).
        For restore path: migrate only, caller validates+saves.
        """
        schema_ver = settings.get("schema_version", "1.0")
        if schema_ver == CURRENT_SCHEMA_VERSION:
            return settings
        try:
            migrated = self._validator.migrate(settings, from_version=schema_ver, to_version=CURRENT_SCHEMA_VERSION)
            _log.info("_maybe_migrate: migrated settings %s→%s", schema_ver, CURRENT_SCHEMA_VERSION)
            return migrated
        except Exception as exc:  # noqa: BLE001
            _log.warning("_maybe_migrate: migration %s→%s failed: %s", schema_ver, CURRENT_SCHEMA_VERSION, exc)
            return settings

    # ------------------------------------------------------------------
    # IPC handlers
    # ------------------------------------------------------------------

    def handle_get_settings(self, params: dict[str, Any]) -> dict[str, Any]:
        # wave-35 CRIT: redact secrets before sending over unauthenticated IPC socket.
        # Non-empty credential fields are replaced with 'REDACTED'; empty/absent fields
        # are left as-is so the UI can distinguish "not configured" from "set".
        settings = self.cached_settings()
        # UI-дефолты и протухший кэш не подтверждают разрешение захвата.
        policy = self.store.read_plaintext_policy_snapshot(timeout_sec=0.5)
        settings["privacy_mode_enabled"] = policy.privacy_mode_enabled is not False
        settings["live_subs_policy_epoch"] = policy.live_subs_policy_epoch
        # UNKNOWN выглядит для UI как «приватность ВКЛ»; причина и возможность
        # ремонта нужны, чтобы показать баннер вместо молчаливого отказа записи.
        known = policy.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON)
        settings["privacy_policy_state"] = "known" if known else "unknown"
        settings["privacy_policy_reason"] = None if known else policy.reason
        settings["privacy_policy_repairable"] = (
            not known and policy.reason in REPAIRABLE_POLICY_REASONS
        )
        for k in self._SENSITIVE_FIELDS:
            if settings.get(k):
                settings[k] = "REDACTED"
        return settings

    def handle_repair_privacy_policy(self, params: dict[str, Any]) -> dict[str, Any]:
        """Явный ремонт privacy UNKNOWN владельцем (баннер раздела приватности).

        Params: ``confirm`` (строго ``True``). Итог ремонта всегда privacy ON;
        прочие настройки — из последней целой копии ``settings_backups/`` с явной
        парой флагов и действительной ревизией policy (решение владельца 02.12),
        иначе дефолты. Секреты в копиях не хранятся и не восстанавливаются;
        env-пины не переписываются значением из копии. Шифрование — по
        доказательствам (``StateStore.repair_privacy_policy``), наличие ключа
        проверяется read-only пробой keystore.

        Returns: ``{ok, already_known}`` | ``{ok: True, previous_reason,
        history_encryption_enabled, encryption_evidence, source, completion_audit}`` |
        ``{ok: False, reason}`` с reason ∈ not_repairable / encryption_unavailable /
        encryption_state_unknown / audit_unconfirmed.
        """
        if params.get("confirm") is not True:
            raise ValueError("repair_privacy_policy требует confirm=true")
        with self._save_lock:
            from backend.timeline_purge_guard import timeline_guard
            guard = timeline_guard(self.store)
            try:
                with guard.snapshot() as purge_generation:
                    pass
            except PlaintextExportDenied as exc:
                return {"ok": False, "reason": exc.reason}
            old_settings = self.cached_settings()
            try:
                base, source, backup_encryption_hint = self._latest_valid_backup_for_repair()
            except BackupUnreadableError:
                # Копии есть, но не читаются: «последняя целая копия» неизвестна —
                # отказ, а не дефолты (иначе можно потерять шифрование и настройки).
                _log.warning("repair_privacy_policy: копии настроек не читаются", exc_info=True)
                return {"ok": False, "reason": "backups_unreadable"}
            base = self._without_env_pinned(base)
            self._check_env_pinned_changes(base or {}, old_settings)
            key_present = self._probe_history_key_present()

            def audit(action: str, details: dict[str, Any]) -> bool:
                from backend.privacy_audit import AUDIT_CONFIRMED, get_privacy_audit_logger
                try:
                    outcome = get_privacy_audit_logger().log_event_strict(
                        category="privacy", action=action, details=details)
                except Exception:  # noqa: BLE001 — исход неизвестен = не подтверждён
                    _log.warning("repair_privacy_policy: аудит недоступен", exc_info=True)
                    return False
                return outcome == AUDIT_CONFIRMED

            try:
                try:
                    with guard.publish(purge_generation):
                        result = self.store.repair_privacy_policy(
                            base, source=source, audit=audit, key_present=key_present,
                            backup_encryption_hint=backup_encryption_hint,
                        )
                except PlaintextExportDenied as exc:
                    return {"ok": False, "reason": exc.reason}
            finally:
                self.invalidate_cache()
            if result.get("ok") and not result.get("already_known"):
                new_settings = self.cached_settings()
                self._maybe_disable_sentry_for_privacy(old_settings, new_settings)
                self._reload_and_fire_hooks(old_settings, new_settings)
                _log.info("repair_privacy_policy: policy восстановлена (source=%s)", source)
            return result

    @staticmethod
    def _probe_history_key_present() -> bool | None:
        """Read-only проба наличия ключа истории: True/False, None — не определить."""
        try:
            from backend.crypto_keystore import history_key_present
            return history_key_present()
        except Exception:  # noqa: BLE001 — сбой пробы = неизвестно
            _log.warning("repair_privacy_policy: проба ключа не удалась", exc_info=True)
            return None

    def _without_env_pinned(self, base: dict[str, Any] | None) -> dict[str, Any] | None:
        """Копия не переписывает настройки, закреплённые env (значение берётся из дефолтов)."""
        if not base:
            return base
        pinned = {key for key, env in self._ENV_PINNED_SETTINGS.items() if os.environ.get(env) is not None}
        return {k: v for k, v in base.items() if k not in pinned}

    def _policy_known_for_backup(self) -> bool:
        """Известна ли policy (снимок настроек отражает владельца, а не дефолты)."""
        reader = getattr(self.store, "read_plaintext_policy_snapshot", None)
        if reader is None:  # упрощённые хранилища без policy
            return True
        try:
            policy = reader(timeout_sec=0.5)
        except Exception:  # noqa: BLE001 — не знаем = синтетику не пишем
            return False
        return policy.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON)

    def _latest_valid_backup_for_repair(self) -> tuple[dict[str, Any] | None, str, bool]:
        """Самая новая настоящая копия: явная пара флагов, валидная ревизия, валидатор.

        Синтетические снимки (дефолты без ревизии, сделанные при UNKNOWN) не
        выбираются. Третий элемент — был ли в какой-либо прочитанной копии
        явный булев флаг включённого шифрования истории.

        Битое содержимое копии — копия не целая, пропускается. Копия сверх предела
        чтения не читается: базой не становится, но считается возможным признаком
        шифрования (отсутствие признака в ней не доказано). Нечитаемый каталог
        или копия (ввод-вывод) — ``BackupUnreadableError``: это не «копий нет».
        """
        strict_list = getattr(self._backup, "list_backups_strict", None)
        strict_read = getattr(self._backup, "read_backup_for_repair", None)
        if strict_list is not None and strict_read is not None:
            entries = strict_list(limit=MAX_BACKUPS_FOR_REPAIR_SCAN + 1)
            read = strict_read
        else:  # упрощённые хранилища копий в тестах
            entries = self._backup.list_backups(limit=MAX_BACKUPS_FOR_REPAIR_SCAN + 1)
            read = self._backup.restore_backup
        if len(entries) > MAX_BACKUPS_FOR_REPAIR_SCAN:
            raise BackupUnreadableError("слишком много копий для полной проверки")
        chosen: tuple[dict[str, Any], str] | None = None
        encryption_hint = False
        for entry in entries:
            backup_id = str(entry.get("backup_id") or "")
            try:
                raw = read(backup_id)
            except BackupUnreadableError:
                raise
            except FileNotFoundError as exc:
                raise BackupUnreadableError("перечисленная копия исчезла при чтении") from exc
            except BackupOversizeError:
                # Не отказ: очистка не должна из-за такой копии запирать приложение.
                _log.warning("repair_privacy_policy: копия сверх предела не прочитана")
                encryption_hint = True
                continue
            except ValueError:
                continue  # битое содержимое копии
            if isinstance(raw, dict) and raw.get("history_encryption_enabled") is True:
                encryption_hint = True
            try:
                StateStore.validate_raw_policy_flags(raw, require_pair=True)
            except Exception:  # noqa: BLE001 — без явной пары флагов копия не целая
                continue
            if chosen is not None or not is_valid_policy_revision(raw.get(POLICY_REVISION_KEY)):
                continue
            try:
                candidate = self._maybe_migrate(dict(raw))
                vr = self._validator.validate(candidate)
            except Exception:  # noqa: BLE001
                continue
            if not vr.valid:
                continue
            fixed = {k: v for k, v in vr.fixed.items() if k not in self._SENSITIVE_FIELDS}
            chosen = (fixed, f"backup:{backup_id}")
        if chosen is None:
            return None, "defaults", encryption_hint
        return chosen[0], chosen[1], encryption_hint

    def handle_get_voice_gateway_credential(self, params: dict[str, Any]) -> dict[str, Any]:
        """W1892: узкоскоуповый НЕредактированный источник VG-креденшела.

        Swift открывает WS к Voice Gateway напрямую (минуя Python-бэкенд), поэтому
        ему нужно реальное значение ``voice_gateway_api_key`` для заголовка
        ``Authorization: Bearer`` — общий ``get_settings`` его редактирует
        (wave-35 CRIT, верно для всех остальных клиентов/полей). Возвращает ТОЛЬКО
        эти два поля, ничего сверх — не расширяет отображение секрета ни в UI, ни в
        бэкапах (``settings_backup.py`` продолжает редактировать поле на диске).
        """
        settings = self.cached_settings()
        return {
            "ok": True,
            "voice_gateway_url": settings.get("voice_gateway_url", ""),
            "voice_gateway_api_key": settings.get("voice_gateway_api_key", ""),
        }

    def handle_set_settings(
        self, params: dict[str, Any], *, force_history_crypto_preflight: bool = False,
        purge_generation: bytes | None = None,
    ) -> dict[str, Any]:
        """``purge_generation`` — от ``purge_generation()``, если ``params`` собраны из
        уже прочитанных настроек: очистка после того чтения запрещает запись.
        """
        with self._save_lock:  # W1437
            return self._handle_set_settings_locked(
                params, force_history_crypto_preflight=force_history_crypto_preflight,
                purge_generation=purge_generation,
            )

    # ---------------------------------------------------------------------------
    # ENV-PIN guard: these settings may be locked by the operator via env vars.
    # If the env var is set the IPC caller must NOT be allowed to overwrite it.
    # ---------------------------------------------------------------------------
    _ENV_PINNED_SETTINGS: dict[str, str] = {
        "ipc_signing_secret": "KRAB_EAR_IPC_SIGNING_SECRET",
        "ipc_signing_enabled": "KRAB_EAR_IPC_SIGNING_ENABLED",
    }

    def _check_env_pinned(self, params: dict[str, Any]) -> None:
        """Raise ValueError for any key in *params* that is pinned by an env var.

        The error message names the env var the operator must unset to allow
        the update, so callers get a clear action item.
        """
        for key, env_var in self._ENV_PINNED_SETTINGS.items():
            if key in params and os.environ.get(env_var) is not None:
                raise ValueError(
                    f"{key} is pinned by env; "
                    f"remove {env_var} to allow updates"
                )

    def _check_env_pinned_changes(self, incoming: dict[str, Any], current: dict[str, Any]) -> None:
        """E5 V2: import/restore не меняют env-пин. Раньше его соблюдал только set_settings.

        Конфликтом считается только ИЗМЕНЕНИЕ значения: повторный импорт собственного
        экспорта (то же значение) проходит.
        """
        def _norm(value: Any) -> Any:
            coerced = self._coerce_bool(value, default=None)  # type: ignore[arg-type]
            return coerced if coerced is not None else value

        for key, env_var in self._ENV_PINNED_SETTINGS.items():
            if key in incoming and os.environ.get(env_var) is not None and _norm(incoming[key]) != _norm(current.get(key)):
                raise ValueError(
                    f"{key} is pinned by env; "
                    f"remove {env_var} to allow updates"
                )

    def _handle_set_settings_locked(
        self, params: dict[str, Any], *, force_history_crypto_preflight: bool = False,
        purge_generation: bytes | None = None,
    ) -> dict[str, Any]:
        from backend.timeline_purge_guard import timeline_guard
        guard = timeline_guard(self.store)
        if purge_generation is None:
            with guard.snapshot() as purge_generation:
                pass
        StateStore.validate_raw_policy_flags(params)
        old_settings = self.cached_settings()

        # A2: refuse to overwrite env-pinned security settings via IPC.
        self._check_env_pinned(params)

        # wave-36 HIGH: a client that previously received 'REDACTED' must not write
        # the string 'REDACTED' back to disk, silently overwriting the real credential.
        # Strip any sensitive-field entry whose value is exactly 'REDACTED' before merge.
        params = {
            k: v for k, v in params.items()
            if k != "live_subs_policy_epoch" and not (k in self._SENSITIVE_FIELDS and v == "REDACTED")
        }

        # При UNKNOWN old_settings — синтетика (дефолты), а не настройки владельца:
        # такая копия выглядела бы самой новой «целой» и вытеснила бы настоящие.
        with guard.publish(purge_generation):
            if self._policy_known_for_backup():
                try:
                    self._backup.create_backup(old_settings, reason="before_set")
                except Exception as exc:  # noqa: BLE001
                    _log.warning("handle_set_settings: auto-backup failed: %s", exc)
            else:
                _log.info("handle_set_settings: policy UNKNOWN — снимок before_set не создаётся")

        settings = dict(old_settings)
        settings.update(params)

        # Нормализуем критичные поля, чтобы UI и агент не расходились по форматам.
        if settings.get("mode") not in {"headless", "menubar"}:
            settings["mode"] = "headless"

        if settings.get("quality_profile") not in {"balanced", "max"}:
            settings["quality_profile"] = "balanced"
        if settings.get("cleanup_profile") not in {"soft", "strict"}:
            settings["cleanup_profile"] = "soft"
        if settings.get("translation_mode") not in {
            "off",
            "ru_to_es",
            "es_to_ru",
            "en_to_ru",
            "auto",
            "auto_to_ru",
            "bilingual_ru_es",
        }:
            settings["translation_mode"] = "off"
        if settings.get("translation_style") not in {"neutral", "chat", "formal"}:
            settings["translation_style"] = "neutral"
        if settings.get("clipboard_mode") not in {"always_copy", "copy_on_fail", "never_copy"}:
            settings["clipboard_mode"] = "always_copy"
        if settings.get("update_channel") not in {"stable", "beta"}:
            settings["update_channel"] = "stable"
        if not isinstance(settings.get("translation_glossary"), dict):
            settings["translation_glossary"] = {}
        if not isinstance(settings.get("text_templates"), dict):
            settings["text_templates"] = dict(DEFAULT_SETTINGS.get("text_templates", {}))
        else:
            normalized_templates: dict[str, str] = {}
            for key, value in settings.get("text_templates", {}).items():
                clean_key = str(key).strip()
                clean_value = str(value).strip()
                if clean_key and clean_value:
                    normalized_templates[clean_key] = clean_value
            settings["text_templates"] = (
                normalized_templates or dict(DEFAULT_SETTINGS.get("text_templates", {}))
            )

        if settings.get("network_mode") not in {"offline_default", "offline_strict", "online_opt_in"}:
            settings["network_mode"] = "offline_default"
        if settings.get("hotkey_profile") not in {"default", "meeting", "translation"}:
            settings["hotkey_profile"] = "default"

        if settings.get("history_policy") not in {"unlimited"}:
            settings["history_policy"] = "unlimited"
        if settings.get("history_text_density") not in {"normal", "compact"}:
            settings["history_text_density"] = "normal"
        if settings.get("capture_source_mode") not in {"mic", "system_audio", "mic_plus_system"}:
            settings["capture_source_mode"] = "mic"
        if settings.get("ui_last_tab") not in {"dictation", "live_translation", "history", "conversation", "call_automation", "diagnostics", "archive", "settings"}:
            settings["ui_last_tab"] = "dictation"

        settings["auto_start_enabled"] = self._coerce_bool(settings.get("auto_start_enabled", False), default=False)
        settings["show_dock_icon"] = self._coerce_bool(settings.get("show_dock_icon", True), default=True)
        settings["auto_paste"] = self._coerce_bool(settings.get("auto_paste", True), default=True)
        settings["play_start_sound"] = self._coerce_bool(settings.get("play_start_sound", True), default=True)
        settings["realtime_preview_enabled"] = self._coerce_bool(settings.get("realtime_preview_enabled", True), default=True)
        settings["translate_and_paste"] = self._coerce_bool(settings.get("translate_and_paste", False), default=False)
        settings["onboarding_completed"] = self._coerce_bool(settings.get("onboarding_completed", False), default=False)
        settings["audio_ducking_enabled"] = self._coerce_bool(settings.get("audio_ducking_enabled", True), default=True)
        settings["silence_guard_enabled"] = self._coerce_bool(settings.get("silence_guard_enabled", True), default=True)
        settings["background_guard_enabled"] = self._coerce_bool(settings.get("background_guard_enabled", True), default=True)
        settings["call_notify_default"] = self._coerce_bool(settings.get("call_notify_default", True), default=True)
        settings["call_auto_summary"] = self._coerce_bool(settings.get("call_auto_summary", True), default=True)
        settings["history_focus_mode"] = self._coerce_bool(settings.get("history_focus_mode", True), default=True)
        _gw_url = str(settings.get("voice_gateway_url", "http://127.0.0.1:8090")).strip()
        # W1763 MED 1: точная проверка хоста через urlparse предотвращает sibling-prefix bypass.
        # Старый startswith("http://localhost") пропускал http://localhost.evil.com/ и
        # http://127.0.0.1.evil.com/ — они проходили проверку, но резолвились на атакующий сервер.
        # Теперь проверяем только схему и точный hostname после парсинга.
        _gw_parsed = urlparse(_gw_url)
        _gw_scheme = _gw_parsed.scheme
        _gw_hostname = (_gw_parsed.hostname or "").lower()
        _localhost_hostnames = {"localhost", "127.0.0.1", "::1"}
        if not (
            (_gw_scheme == "http" and _gw_hostname in _localhost_hostnames)
            or _gw_scheme == "https"
        ):
            raise ValueError(f"Voice Gateway URL must be localhost or HTTPS: {_gw_url}")
        settings["voice_gateway_url"] = _gw_url
        settings["voice_gateway_api_key"] = str(settings.get("voice_gateway_api_key") or "").strip()  # null -> "", не "None"

        # wave-1770 HIGH: validate smtp_host to prevent SSRF to cloud metadata endpoints.
        # An attacker with IPC access can set smtp_host=169.254.169.254 to trigger TCP
        # connections to AWS/GCP instance-metadata services when recap email fires.
        # Allow: empty (SMTP disabled), hostnames, loopback/localhost (local relay),
        # RFC 1918 (internal corporate mail servers).
        # Block: link-local 169.254.0.0/16 (cloud metadata), multicast, ::.
        _smtp_host_raw = str(settings.get("smtp_host") or "").strip()  # null -> "", не "None"
        if _smtp_host_raw:
            try:
                _smtp_addr = _ipaddress.ip_address(_smtp_host_raw)
                if _smtp_addr.is_link_local:
                    raise ValueError(
                        f"smtp_host {_smtp_host_raw!r} отклонён: link-local адрес "
                        "(169.254.0.0/16 / fe80::/10) — cloud metadata endpoint запрещён"
                    )
                if _smtp_addr.is_multicast:
                    raise ValueError(
                        f"smtp_host {_smtp_host_raw!r} отклонён: multicast адрес запрещён"
                    )
            except ValueError as _ve:
                if "отклонён" in str(_ve):
                    raise
                # Not an IP address (hostname) — allow
        settings["smtp_host"] = _smtp_host_raw

        try:
            page_size = int(settings.get("history_page_size", 50))
        except (TypeError, ValueError):
            page_size = 50
        settings["history_page_size"] = max(10, min(page_size, 500))

        try:
            duck_percent = int(settings.get("audio_ducking_percent", 50))
        except (TypeError, ValueError):
            duck_percent = 50
        settings["audio_ducking_percent"] = max(0, min(duck_percent, 100))

        settings["stop_tail_trim_ms"] = self._coerce_bounded(
            value=settings.get("stop_tail_trim_ms", 180),
            default=180,
            min_value=0,
            max_value=1200,
        )
        settings["silence_guard_rms_threshold"] = self._coerce_bounded(
            value=settings.get("silence_guard_rms_threshold", 0.0020),
            default=0.0020,
            min_value=0.0003,
            max_value=0.05,
        )
        settings["silence_guard_peak_threshold"] = self._coerce_bounded(
            value=settings.get("silence_guard_peak_threshold", 0.0120),
            default=0.0120,
            min_value=0.001,
            max_value=0.2,
        )
        settings["silence_guard_active_ratio_threshold"] = self._coerce_bounded(
            value=settings.get("silence_guard_active_ratio_threshold", 0.015),
            default=0.015,
            min_value=0.001,
            max_value=0.30,
        )
        settings["background_guard_min_peak"] = self._coerce_bounded(
            value=settings.get("background_guard_min_peak", 0.025),
            default=0.025,
            min_value=0.003,
            max_value=0.25,
        )
        settings["background_guard_min_rms"] = self._coerce_bounded(
            value=settings.get("background_guard_min_rms", 0.0040),
            default=0.0040,
            min_value=0.0008,
            max_value=0.08,
        )
        settings["background_guard_uniform_frame_threshold"] = self._coerce_bounded(
            value=settings.get("background_guard_uniform_frame_threshold", 0.0060),
            default=0.0060,
            min_value=0.001,
            max_value=0.20,
        )
        settings["background_guard_max_uniform_active_ratio"] = self._coerce_bounded(
            value=settings.get("background_guard_max_uniform_active_ratio", 0.92),
            default=0.92,
            min_value=0.40,
            max_value=0.99,
        )

        try:
            overlay_percent = int(settings.get("overlay_opacity_percent", 45))
        except (TypeError, ValueError):
            overlay_percent = 45
        settings["overlay_opacity_percent"] = max(15, min(overlay_percent, 90))

        # Нормализация STT hotwords: убираем пустые строки и дублирование.
        raw_hotwords = settings.get("stt_hotwords", [])
        if not isinstance(raw_hotwords, list):
            raw_hotwords = []
        settings["stt_hotwords"] = list(dict.fromkeys(
            w.strip() for w in raw_hotwords if str(w).strip()
        ))
        settings["stt_hotwords_enabled"] = bool(settings.get("stt_hotwords_enabled", True))

        # Final validation pass before persisting — raises on hard errors
        vr = self._validator.validate(settings)
        if not vr.valid:
            raise ValueError(f"Настройки содержат ошибки: {'; '.join(vr.errors)}")
        if vr.warnings:
            for w in vr.warnings:
                _log.warning("settings save: %s", w)
        settings = vr.fixed

        with guard.publish(purge_generation):
            result = self._save_partial_settings(
                settings, old_settings, raw_input=params,
                force_history_crypto_preflight=force_history_crypto_preflight,
            )
        self.invalidate_cache()
        add_breadcrumb(
            category="settings",
            message="set_settings",
            data={
                "keys": sorted(params.keys()),
                "key_count": len(params),
            },
        )
        # W1763 MED 2: централизованный kill-switch Sentry (вынесен в _maybe_disable_sentry_for_privacy).
        # Покрывает set_settings, import_settings, restore_settings_backup одним методом.
        self._maybe_disable_sentry_for_privacy(old_settings, settings)
        # W1341/W1436: hot-reload pydantic settings then fire hooks (single point of truth).
        self._reload_and_fire_hooks(old_settings, settings)
        # wave-36 HIGH: redact secrets before sending result over IPC socket.
        return self._redact_secrets(result)

    def handle_apply_profile_preset(self, params: dict[str, Any]) -> dict[str, Any]:
        """Применяет пресет настроек профиля, сохраняет и сбрасывает кэш.

        После успешного применения эмитирует preset.changed через EventBus.
        """
        profile = str(params.get("profile", "")).strip()
        preset = self._PROFILE_PRESETS.get(profile)
        if preset is None:
            available = ", ".join(self._PROFILE_PRESETS.keys())
            raise ValueError(f"Неизвестный пресет профиля: '{profile}'. Доступные: {available}")

        with self._save_lock:  # W1437
            purge_generation = self.purge_generation()  # до чтения
            old_settings = self.cached_settings()
            settings = dict(old_settings)
            settings.update(preset)
            settings["active_preset"] = profile
            with self._purge_publish(purge_generation):
                result = self._save_partial_settings(settings, old_settings)
            self.invalidate_cache()
            add_breadcrumb(
                category="settings",
                message="apply_profile_preset",
                data={
                    "profile": profile,
                    "keys_changed": sorted(preset.keys()),
                },
            )
            try:
                import backend.event_bus as _ebus  # noqa: PLC0415
                _ebus.bus.emit("preset.changed", {
                    "profile": profile,
                    "description": self._PROFILE_PRESET_DESCRIPTIONS.get(profile, ""),
                })
            except Exception as exc:  # noqa: BLE001
                _log.warning("handle_apply_profile_preset: emit preset.changed failed: %s", exc)
            # W1308/W1341/W1436: reload pydantic settings and fire hooks
            self._reload_and_fire_hooks(old_settings, settings)
            # wave-36 HIGH: redact secrets before sending result over IPC socket.
            return self._redact_secrets(result)

    # ------------------------------------------------------------------
    # A1 — Рекомендованная настройка в один тап
    # (spec docs/superpowers/specs/2026-07-07-recommended-setup-design.md)
    # ------------------------------------------------------------------

    # 10 безусловных («ДА» черновика §4) — включаются всегда, кроме privacy-скипа
    # для трёх transcript-читающих ключей из этого набора.
    _RECOMMENDED_UNCONDITIONAL: tuple[str, ...] = (
        "smart_silence_skip_enabled",
        "realtime_silence_filter_enabled",
        "auto_dedup_enabled",
        "auto_save_transcripts",
        "phonetic_vocab_enabled",
        "text_snippets_enabled",
        "auto_learn_corrections_enabled",
        "quick_edit_enabled",
        "paste_undo_enabled",
        "calendar_link_enabled",
    )

    # Транскрипт-читающие ключи из безусловного набора — skip при privacy_mode_enabled=True
    # (финальная спека §4; см. Задача №0 плана A1 для подтверждения гейтов в местах исполнения).
    _RECOMMENDED_PRIVACY_SENSITIVE: frozenset[str] = frozenset({
        "auto_dedup_enabled", "auto_learn_corrections_enabled",
    })

    # 3 условных («УСЛОВНО-ДА») — probe-гейт применяется в _apply_conditional_candidates.
    _RECOMMENDED_CONDITIONAL: tuple[str, ...] = (
        "llm_rewrite_enabled",
        "action_items_auto_extract",
        "stt_sensevoice_enabled",
    )

    # GigaAM-пара — решение 9.7: ВСЕГДА skipped, без probe-логики вообще.
    _RECOMMENDED_GIGAAM_PAIR: tuple[str, ...] = (
        "stt_gigaam_enabled",
        "stt_language_routing_enabled",
    )
    _RECOMMENDED_GIGAAM_SKIP_REASON: str = "настройте GigaAM вручную в Настройках"

    def handle_apply_recommended_setup(
        self,
        params: dict[str, Any],
        *,
        probe_llm_fn: Any,
        sensevoice_cached_fn: Any,
    ) -> dict[str, Any]:
        """Применяет (или показывает превью) рекомендованный безопасный набор настроек.

        Скелет идентичен handle_apply_profile_preset (см. выше в этом файле):
        old_settings = cached_settings() -> merge -> save_settings -> invalidate_cache
        -> EventBus emit -> _reload_and_fire_hooks.

        Args:
            params: {"dry_run": bool = True, "keys": list[str] | None}.
            probe_llm_fn: callable() -> {"reachable": bool, ...} — обычно
                HealthCheckService.handle_probe_llm_http, инжектируется вызывающей
                стороной (service.py) чтобы SettingsService не зависел напрямую от
                HealthCheckService (избегаем циклических конструкторских зависимостей).
            sensevoice_cached_fn: callable() -> bool — обычно
                ModelDownloader.get_status("FunAudioLLM/SenseVoiceSmall")["cached"].

        Returns:
            Контракт финальной спеки §2: {ok, dry_run, tier, applied, skipped,
            rationale, snapshot_id, restart_required}.
        """
        dry_run = bool(params.get("dry_run", True))
        requested_keys = params.get("keys")
        requested_keys_set = set(requested_keys) if requested_keys else None

        with self._save_lock:  # W1437 — тот же lock, что и все остальные save-пути
            # До чтения: прочитанное до очистки не должно попасть ни в копию, ни в настройки.
            purge_generation = None if dry_run else self.purge_generation()
            old_settings = self.cached_settings()
            privacy_on = bool(old_settings.get("privacy_mode_enabled", False))

            applied: list[dict[str, Any]] = []
            skipped: list[dict[str, Any]] = []

            def _wants(key: str) -> bool:
                return requested_keys_set is None or key in requested_keys_set

            # 1) Безусловные «ДА»
            for key in self._RECOMMENDED_UNCONDITIONAL:
                if not _wants(key):
                    continue
                if key in self._RECOMMENDED_PRIVACY_SENSITIVE and privacy_on:
                    skipped.append({"key": key, "reason": "privacy_mode_enabled"})
                    continue
                old_value = old_settings.get(key, False)
                applied.append({
                    "key": key, "old_value": old_value, "new_value": True,
                    "restart_required": False,
                })

            # 2) Условные «УСЛОВНО-ДА» — probe-гейт
            self._apply_conditional_candidates(
                old_settings=old_settings, privacy_on=privacy_on, wants=_wants,
                probe_llm_fn=probe_llm_fn, sensevoice_cached_fn=sensevoice_cached_fn,
                applied=applied, skipped=skipped,
            )

            # 3) GigaAM-пара — решение 9.7, ВСЕГДА skipped, никакого probe
            for key in self._RECOMMENDED_GIGAAM_PAIR:
                if not _wants(key):
                    continue
                skipped.append({"key": key, "reason": self._RECOMMENDED_GIGAAM_SKIP_REASON})

            tier = self._detect_tier_for_recommended_setup()
            rationale = self._build_recommended_setup_rationale(tier, applied, skipped)
            restart_required = any(a["restart_required"] for a in applied)

            if dry_run:
                return {
                    "ok": True, "dry_run": True, "tier": tier,
                    "applied": applied, "skipped": skipped,
                    "rationale": rationale, "snapshot_id": None,
                    "restart_required": restart_required,
                }

            # dry_run=False — реально применяем
            if not self._policy_known_for_backup():
                raise ValueError("Нельзя создать копию: состояние политики приватности неизвестно")
            from backend.timeline_purge_guard import timeline_guard
            with timeline_guard(self.store).publish(purge_generation):
                snapshot_id = self._backup.create_backup(old_settings, reason="before_recommended_setup")
                merged = dict(old_settings)
                for item in applied:
                    merged[item["key"]] = item["new_value"]
                self._save_partial_settings(merged, old_settings)
            self.invalidate_cache()
            try:
                import backend.event_bus as _ebus  # noqa: PLC0415
                _ebus.bus.emit("recommended_setup.applied", {
                    "tier": tier,
                    "applied_keys": sorted(a["key"] for a in applied),
                    "skipped_keys": sorted(s["key"] for s in skipped),
                })
            except Exception as exc:  # noqa: BLE001
                _log.warning("handle_apply_recommended_setup: emit failed: %s", exc)
            self._reload_and_fire_hooks(old_settings, merged)

            return {
                "ok": True, "dry_run": False, "tier": tier,
                "applied": applied, "skipped": skipped,
                "rationale": rationale, "snapshot_id": snapshot_id,
                "restart_required": restart_required,
            }

    def _apply_conditional_candidates(
        self, *, old_settings, privacy_on, wants, probe_llm_fn, sensevoice_cached_fn,
        applied, skipped,
    ) -> None:
        """Probe-гейт для 3 условных кандидатов."""
        if wants("llm_rewrite_enabled"):
            self._apply_llm_probe_gated_key(
                "llm_rewrite_enabled", old_settings, probe_llm_fn, applied, skipped,
            )
        if wants("action_items_auto_extract"):
            if privacy_on:
                skipped.append({"key": "action_items_auto_extract", "reason": "privacy_mode_enabled"})
            else:
                self._apply_llm_probe_gated_key(
                    "action_items_auto_extract", old_settings, probe_llm_fn, applied, skipped,
                )
        if wants("stt_sensevoice_enabled"):
            try:
                cached = bool(sensevoice_cached_fn())
            except Exception:  # noqa: BLE001
                cached = False
            if cached:
                applied.append({
                    "key": "stt_sensevoice_enabled",
                    "old_value": old_settings.get("stt_sensevoice_enabled", False),
                    "new_value": True, "restart_required": False,
                })
            else:
                skipped.append({
                    "key": "stt_sensevoice_enabled",
                    "reason": "модель SenseVoice не найдена в HF-кэше",
                })

    @staticmethod
    def _apply_llm_probe_gated_key(key, old_settings, probe_llm_fn, applied, skipped) -> None:
        try:
            probe = probe_llm_fn() or {}
        except Exception:  # noqa: BLE001
            probe = {}
        if probe.get("reachable"):
            applied.append({
                "key": key, "old_value": old_settings.get(key, False),
                "new_value": True, "restart_required": False,
            })
        else:
            skipped.append({"key": key, "reason": "требует LM Studio, probe_llm_http не ответил"})

    @staticmethod
    def _detect_tier_for_recommended_setup() -> str:
        from core.hardware_profile import detect_hardware_profile  # noqa: PLC0415
        return detect_hardware_profile().tier

    @staticmethod
    def _build_recommended_setup_rationale(tier: str, applied: list, skipped: list) -> str:
        return (
            f"Железо: {tier}-класс. Включено безопасных настроек: {len(applied)}, "
            f"пропущено: {len(skipped)}."
        )

    def handle_get_notification_preferences(self, params: dict[str, Any]) -> dict[str, Any]:
        """Возвращает текущие настройки уведомлений из хранилища настроек."""
        settings = self.cached_settings()
        return {
            "notifications_enabled": bool(settings.get("notifications_enabled", True)),
            "notify_on_low_confidence": bool(settings.get("notify_on_low_confidence", True)),
            "notify_confidence_threshold": float(settings.get("notify_confidence_threshold", 0.5)),
            "notify_on_llm_failure": bool(settings.get("notify_on_llm_failure", True)),
            "notify_on_import_complete": bool(settings.get("notify_on_import_complete", True)),
            "notify_sound_enabled": bool(settings.get("notify_sound_enabled", True)),
        }

    def handle_set_notification_preferences(self, params: dict[str, Any]) -> dict[str, Any]:
        """Обновляет настройки уведомлений. Принимает любое подмножество полей."""
        with self._save_lock:  # W1437
            purge_generation = self.purge_generation()  # до чтения
            old_settings = self.cached_settings()
            settings = dict(old_settings)

            _BOOL_FIELDS = (
                "notifications_enabled",
                "notify_on_low_confidence",
                "notify_on_llm_failure",
                "notify_on_import_complete",
                "notify_sound_enabled",
            )
            for field in _BOOL_FIELDS:
                if field in params:
                    settings[field] = self._coerce_bool(params[field], default=bool(settings.get(field, True)))

            if "notify_confidence_threshold" in params:
                settings["notify_confidence_threshold"] = self._coerce_bounded(
                    value=params["notify_confidence_threshold"],
                    default=0.5,
                    min_value=0.0,
                    max_value=1.0,
                )

            with self._purge_publish(purge_generation):
                result = self._save_partial_settings(settings, old_settings)
            self.invalidate_cache()
            # W1308/W1341/W1436: reload pydantic settings and fire hooks
            self._reload_and_fire_hooks(old_settings, settings)
            # wave-36 HIGH: redact secrets before sending result over IPC socket.
            return self._redact_secrets(result)

    # W929 F4: single source of truth — imported from settings_backup.
    # Covers all 9 secret fields; local 4-field set was a subset causing leaks.
    _SENSITIVE_FIELDS: frozenset[str] = _SENSITIVE_FIELDS_BACKUP

    def _redact_secrets(self, d: dict) -> dict:
        """Return a shallow copy of *d* with all non-empty sensitive fields replaced by 'REDACTED'.

        wave-36 HIGH: write-path handlers (set_settings, apply_profile_preset,
        set_notification_preferences) previously returned the raw save_settings() result
        which contained plaintext credentials.  This helper is the single redaction point
        for all three paths.

        Empty / absent values are left as-is so the UI can distinguish
        'not configured' (empty string) from 'configured but hidden' (REDACTED).
        """
        result = dict(d)
        for k in self._SENSITIVE_FIELDS:
            if result.get(k):
                result[k] = "REDACTED"
        return result

    def handle_export_settings(self, params: dict[str, Any]) -> dict[str, Any]:
        """Экспортирует текущие настройки в JSON-файл, исключая чувствительные поля.

        Params:
            file (str, optional): путь к файлу. По умолчанию ~/krabear_settings_<ts>.json.

        Returns:
            {"file": path, "settings_count": N}
        """
        settings = self.cached_settings()
        safe = {k: v for k, v in settings.items() if k not in self._SENSITIVE_FIELDS}

        if params.get("file"):
            out_path = Path(str(params["file"])).expanduser().resolve()
            # W1736: reject writes to paths outside the settings I/O allowlist.
            _validate_settings_path(out_path, operation="export")
            _validate_settings_export_target(out_path, data_dir=getattr(self.store, "data_dir", None))
        else:
            ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
            out_path = Path.home() / f"krabear_settings_{ts}.json"

        out_path.parent.mkdir(parents=True, exist_ok=True)
        _write_export_file(out_path, json.dumps(safe, ensure_ascii=False, indent=2))

        _log.info("export_settings: %d settings → %s", len(safe), out_path)
        return {"file": str(out_path), "settings_count": len(safe)}

    def _save_partial_settings(
        self, settings: dict, previous: dict, *, raw_input: dict | None = None,
        force_history_crypto_preflight: bool = False,
    ) -> dict:
        """CAS под store lock: cache/probe не может откатить чужую новую policy.

        Не удерживаем store lock на время сетевых probes/hooks; конфликт требует
        перечитать настройки, а не молча повторять устаревшее решение.
        """
        try:
            return self.store.save_settings(
                settings,
                validated_repair=StateStore.has_explicit_policy_flags(raw_input),
                expected_revision=previous.get(POLICY_REVISION_KEY),
                **({"force_history_crypto_preflight": True} if force_history_crypto_preflight else {}),
            )
        finally:
            self.invalidate_cache()

    def _save_validated_settings(self, settings: dict, *, raw_input: dict) -> dict:
        """Repair — только явная пара bool, никогда validator-added defaults."""
        if StateStore.has_explicit_policy_flags(raw_input):
            return self.store.save_settings(settings, validated_repair=True)
        return self.store.save_settings(settings)

    def handle_import_settings(self, params: dict[str, Any]) -> dict[str, Any]:
        """Импортирует настройки из JSON-файла.

        Params:
            file (str): путь к JSON-файлу с настройками.

        Validates each key via SettingsValidator (run against merged dict).
        Never overwrites sensitive fields — they are silently skipped.
        Пока политика приватности неизвестна — отказ ``privacy_policy_unknown``
        до чтения файла и без записи (решение владельца 04.12).
        Returns {"imported": N, "skipped": N, "errors": [...]}
        """
        with self._known_policy_scope():
            pass
        file_path = params.get("file")
        if not file_path:
            raise ValueError("Параметр 'file' обязателен для import_settings")

        src = Path(str(file_path)).expanduser().resolve()
        # W1736: reject reads from paths outside the settings I/O allowlist.
        _validate_settings_path(src, operation="import")
        if not src.exists():
            raise FileNotFoundError(f"Файл настроек не найден: {src}")

        try:
            incoming = StateStore.read_settings_import(src)
            StateStore.validate_raw_policy_flags(incoming)
        except StateStoreSettingsCorruptError:
            raise ValueError("Невалидный JSON или небезопасный файл настроек") from None

        with self._save_lock:  # W1437
            errors: list[str] = []
            skipped = 0
            purge_generation = self.purge_generation()  # до чтения
            old_settings = self.cached_settings()
            self._check_env_pinned_changes(incoming, old_settings)
            merged = dict(old_settings)

            for key, value in incoming.items():
                if key in self._SENSITIVE_FIELDS:
                    skipped += 1
                    _log.debug("import_settings: пропуск чувствительного поля '%s'", key)
                    continue
                merged[key] = value

            # Validate the merged result
            vr = self._validator.validate(merged)
            if not vr.valid:
                # W1434: raise ValueError on hard validation failure
                raise ValueError(
                    f"Настройки содержат ошибки: {'; '.join(vr.errors)}"
                )
            if vr.warnings:
                for w in vr.warnings:
                    _log.warning("import_settings: %s", w)
                errors.extend(vr.warnings)
            merged = vr.fixed

            imported = len(incoming) - skipped
            # Повторно под тем же store-lock, что и запись.
            with self._purge_publish(purge_generation), self._known_policy_scope():
                self._save_partial_settings(merged, old_settings, raw_input=incoming)
            self.invalidate_cache()
            add_breadcrumb(
                category="settings",
                message="import_settings",
                level="info" if not errors else "warning",
                data={
                    "imported": imported,
                    "skipped": skipped,
                    "error_count": len(errors),
                },
            )

            _log.info("import_settings: imported=%d skipped=%d errors=%d from %s",
                      imported, skipped, len(errors), src)
            # W1763 MED 2: kill-switch Sentry если импорт включает privacy_mode_enabled=True.
            self._maybe_disable_sentry_for_privacy(old_settings, merged)
            # W1308/W1341/W1436: reload pydantic settings and fire hooks
            self._reload_and_fire_hooks(old_settings, merged)
            return {"imported": imported, "skipped": skipped, "errors": errors}

    def handle_list_profile_presets(self, params: dict[str, Any]) -> dict[str, Any]:
        """Возвращает список доступных пресетов профилей с описаниями и значениями."""
        presets = []
        for name, values in self._PROFILE_PRESETS.items():
            presets.append({
                "name": name,
                "description": self._PROFILE_PRESET_DESCRIPTIONS.get(name, ""),
                "settings": dict(values),
            })
        return {"presets": presets}

    # ------------------------------------------------------------------
    # Backup IPC handlers
    # ------------------------------------------------------------------

    def handle_list_settings_backups(self, params: dict[str, Any]) -> dict[str, Any]:
        """Возвращает список бэкапов настроек, от новых к старым.

        Params:
            limit (int, optional): максимальное количество записей (default=10, max=50).

        Returns:
            {"backups": [{backup_id, ts, reason, file_size, settings_count_keys}, ...]}
        """
        try:
            limit = int(params.get("limit", 10))
        except (TypeError, ValueError):
            limit = 10
        limit = max(1, min(limit, 50))

        backups = self._backup.list_backups(limit=limit)
        return {"backups": backups}

    def _known_policy_scope(self):
        """Store-lock с проверкой «политика известна»; упрощённые хранилища без policy — без неё."""
        scope = getattr(self.store, "known_policy_scope", None)
        return scope() if callable(scope) else nullcontext()

    def handle_restore_settings_backup(self, params: dict[str, Any]) -> dict[str, Any]:
        """Восстанавливает настройки из указанного бэкапа и сохраняет их.

        Pre-restore backup + validate; invalid input leaves settings unchanged.
        Пока политика приватности неизвестна — отказ ``privacy_policy_unknown`` без
        какой-либо записи (решение владельца 04.12); выход — ``repair_privacy_policy``.
        W1337 F2: preserve credential fields missing from backup.
        W1435: migrate old-schema backups before validate.
        W1437: RLock around save path.

        Params:
            backup_id (str): идентификатор бэкапа.

        Returns:
            {"restored_settings": {...}, "backup_id": str}
        """
        backup_id = str(params.get("backup_id", "")).strip()
        if not backup_id:
            raise ValueError("Параметр 'backup_id' обязателен для restore_settings_backup")

        with self._save_lock:  # W1437
            from backend.timeline_purge_guard import timeline_guard
            guard = timeline_guard(self.store)
            with guard.snapshot() as purge_generation:
                pass
            with self._known_policy_scope():
                pass  # ранний отказ: копию незачем даже читать
            old_settings = self.cached_settings()

            restored = self._backup.restore_backup(backup_id)
            # Полный restore требует исходное решение, до migrations/defaults.
            StateStore.validate_raw_policy_flags(restored, require_pair=True)
            raw_policy_input = dict(restored)

            self._check_env_pinned_changes(restored, old_settings)

            # W1337 F2: preserve credential fields missing from backup.
            current = self.cached_settings()
            dropped_fields = sorted(
                field for field in self._SENSITIVE_FIELDS
                if current.get(field) and not restored.get(field)
            )
            if dropped_fields:
                for field in dropped_fields:
                    restored[field] = current[field]
                _log.warning(
                    "handle_restore_settings_backup: backup '%s' missing credentials %s",
                    backup_id, dropped_fields,
                )

            # W1435: migrate old schema before validate
            restored = self._maybe_migrate(restored)

            # Validate до единственной записи; отказ не требует rollback.
            vr = self._validator.validate(restored)
            if not vr.valid:
                _log.warning("handle_restore_settings_backup: corrupt backup %s rejected: %s",
                             backup_id, vr.errors)
                # restore_backup лишь читает: записи ещё не было. Откат здесь
                # сам менял revision и мог записать cache вместо текущей policy.
                raise ValueError(
                    f"Восстановление отклонено — бэкап содержит невалидные настройки: "
                    f"{'; '.join(vr.errors)}"
                )
            restored = vr.fixed

            with guard.publish(purge_generation), self._known_policy_scope():
                # Копия тоже публикация: она не должна пережить очистку со старым содержимым.
                # Политика перепроверена под lock записи: при UNKNOWN нет и копии
                # (её ротация могла бы вытеснить свидетельства).
                if self._policy_known_for_backup():
                    try:
                        self._backup.create_backup(old_settings, reason="before_restore")
                    except Exception as exc:  # noqa: BLE001
                        _log.warning("handle_restore_settings_backup: pre-restore backup failed: %s", exc)
                self._save_validated_settings(restored, raw_input=raw_policy_input)
            self.invalidate_cache()

            _log.info("handle_restore_settings_backup: restored from %s", backup_id)
            # W1763 MED 2: kill-switch Sentry если восстановленный бэкап включает privacy_mode_enabled=True.
            self._maybe_disable_sentry_for_privacy(old_settings, restored)
            # W1308/W1341/W1436: reload pydantic settings and fire hooks
            self._reload_and_fire_hooks(old_settings, restored)
            # wave-35 CRIT: redact secrets in the IPC response (same logic as handle_get_settings).
            restored_safe = dict(restored)
            for k in self._SENSITIVE_FIELDS:
                if restored_safe.get(k):
                    restored_safe[k] = "REDACTED"
            result: dict = {"restored_settings": restored_safe, "backup_id": backup_id}
            if dropped_fields:
                result["warning"] = "credentials_dropped"
                result["dropped_fields"] = dropped_fields
            return result

    def handle_create_manual_settings_backup(self, params: dict[str, Any]) -> dict[str, Any]:
        """Создаёт ручной бэкап текущих настроек с произвольной причиной.

        Params:
            reason (str, optional): метка причины (default="manual").

        Returns:
            {"backup_id": str, "settings_count_keys": int}
        """
        reason = str(params.get("reason", "manual")).strip() or "manual"
        with self._save_lock:
            purge_generation = self.purge_generation()  # до чтения копируемых настроек
            if not self._policy_known_for_backup():
                raise ValueError("Нельзя создать копию: состояние политики приватности неизвестно")
            current = self.cached_settings()
            from backend.timeline_purge_guard import timeline_guard
            with timeline_guard(self.store).publish(purge_generation):
                backup_id = self._backup.create_backup(current, reason=reason)

        # Count non-sensitive keys
        safe_count = sum(
            1 for k in current
            if k not in SettingsService._SENSITIVE_FIELDS
        )
        _log.info(
            "handle_create_manual_settings_backup: %s (%d keys)",
            backup_id,
            safe_count,
        )
        return {"backup_id": backup_id, "settings_count_keys": safe_count}

    # ------------------------------------------------------------------
    # Coerce-хелперы
    # ------------------------------------------------------------------

    @staticmethod
    def _coerce_bool(value: Any, default: bool) -> bool:
        """Нормализует bool-поля из UI/JSON с поддержкой строковых значений."""
        if isinstance(value, bool):
            return value
        if value is None:
            return default
        if isinstance(value, (int, float)):
            # NaN/Inf не булевы: bool(nan) был бы True.
            if isinstance(value, float) and value != value or value in (float("inf"), float("-inf")):
                return default
            return bool(value)
        if isinstance(value, str):
            normalized = value.strip().lower()
            if normalized in {"1", "true", "on", "yes"}:
                return True
            if normalized in {"0", "false", "off", "no"}:
                return False
        return default

    @staticmethod
    def _coerce_bounded(
        value: Any,
        default: int | float,
        min_value: int | float,
        max_value: int | float,
    ) -> int | float:
        """Нормализует числовое значение в допустимый диапазон. Тип определяется default."""
        coerce = int if isinstance(default, int) else float
        try:
            parsed = coerce(value)
        except (TypeError, ValueError):
            parsed = coerce(default)
        # Reject non-finite floats (NaN / ±Inf) — max/min propagates NaN unchanged
        # because all comparisons with NaN return False.
        if isinstance(parsed, float) and not math.isfinite(parsed):
            parsed = coerce(default)
        return max(min_value, min(parsed, max_value))
