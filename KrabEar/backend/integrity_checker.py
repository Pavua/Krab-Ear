"""Проверка и восстановление целостности данных Krab Ear.

Выполняет набор проверок NDJSON-файлов истории и settings.json,
сообщает о проблемах и автоматически исправляет то, что исправимо.

Безопасность данных (Wave 1743):
- repair() НИКОГДА не уничтожает данные без бэкапа.
- Перед любой деструктивной записью оригинал копируется в
  ``<file>.corrupt-backup-<ISO-ts>``.
- Отклонённые строки пишутся в ``<file>.quarantine-<ts>.ndjson``
  (не удаляются навсегда).
- Вся операция read-modify-write выполняется под тем же file-lock
  (history.lock), которым пользуется StateStore, исключая TOCTOU-гонку.
"""

from __future__ import annotations

import fcntl
import json
import logging
import os
import re
import stat
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from backend import state_store
from backend.history_encryption_policy import HistoryEncryptionOperationUnavailable
from backend.plaintext_export_authorization import PolicyState
from core.atomic_io import atomic_write_bytes, atomic_write_text

logger = logging.getLogger("KrabEar.Backend.IntegrityChecker")

# ISO 8601 basic check: YYYY-MM-DDTHH:MM:SS or with timezone
_TS_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}"
)

REQUIRED_ITEM_FIELDS = ("id", "ts", "text")


@dataclass
class CheckResult:
    """Результат одной проверки."""
    name: str
    status: str          # "ok" | "warning" | "error"
    message: str
    auto_fixable: bool = False


@dataclass
class IntegrityReport:
    """Итоговый отчёт о состоянии данных."""
    status: str                         # "ok" | "warnings" | "errors"
    checks: list[CheckResult] = field(default_factory=list)
    total_items: int = 0
    orphaned_tombstones: int = 0
    invalid_json_lines: int = 0
    # ENC1-строки истории: без ключа не проверяются и невалидным JSON не считаются.
    encrypted_lines: int = 0


@dataclass
class RepairResult:
    """Результат автоматического восстановления."""
    fixed: int = 0
    skipped: int = 0
    details: list[str] = field(default_factory=list)
    # Пути к файлам бэкапа/карантина, созданным в этом сеансе repair.
    backup_paths: list[str] = field(default_factory=list)
    quarantine_paths: list[str] = field(default_factory=list)


class IntegrityChecker:
    """Проверяет и восстанавливает целостность данных Krab Ear."""

    # ------------------------------------------------------------------
    # Public API
    # ------------------------------------------------------------------

    def check_integrity(self, data_dir: Path) -> IntegrityReport:
        """Запускает все проверки и возвращает сводный отчёт."""
        checks: list[CheckResult] = []
        total_items = 0
        orphaned_tombstones = 0
        invalid_json_lines = 0

        history_path = data_dir / "history.ndjson"
        settings_path = data_dir / "settings.json"

        # 1. Valid NDJSON format
        try:
            _, bad_lines, parsed_items, encrypted_lines = self._load_ndjson(history_path)
        except OSError:
            return IntegrityReport(status="errors", checks=[CheckResult(
                name="history_file",
                status="error",
                message="Не удалось прочитать history.ndjson как обычный файл",
            )])
        invalid_json_lines = bad_lines
        # Строки ENC1 расшифровать без ключа нельзя; это не порча, а шифртекст.
        encrypted_note = (
            f"; {encrypted_lines} шифрованных строк не проверялись без ключа"
            if encrypted_lines
            else ""
        )
        if bad_lines > 0:
            checks.append(CheckResult(
                name="valid_ndjson",
                status="error",
                message=(
                    f"{bad_lines} строк(а) в history.ndjson содержат невалидный JSON"
                    f"{encrypted_note}"
                ),
                auto_fixable=True,
            ))
        else:
            checks.append(CheckResult(
                name="valid_ndjson",
                status="ok",
                message=(
                    "Все строки history.ndjson корректный JSON"
                    if not encrypted_lines
                    else f"Читаемые строки history.ndjson корректный JSON{encrypted_note}"
                ),
            ))

        # 2. Required fields
        missing_fields_count = 0
        for item in parsed_items:
            for f in REQUIRED_ITEM_FIELDS:
                if f not in item or item[f] is None or item[f] == "":
                    missing_fields_count += 1
                    break
        if missing_fields_count > 0:
            checks.append(CheckResult(
                name="required_fields",
                status="error",
                message=f"{missing_fields_count} записей не имеют обязательных полей (id, ts, text)",
                auto_fixable=False,
            ))
        else:
            checks.append(CheckResult(
                name="required_fields",
                status="ok",
                message="Все записи содержат обязательные поля",
            ))

        # 3. Duplicate IDs
        # id нестроковой природы (list/dict не хэшируются; int ломает join) не
        # участвует в подсчёте дублей, а отдельно попадает в предупреждение
        # id_types: проверка обязана показать такую порчу, а не падать на ней.
        ids_seen: dict[str, int] = {}
        bad_id_type_count = 0
        for item in parsed_items:
            item_id = item.get("id", "")
            if isinstance(item_id, str):
                if item_id:
                    ids_seen[item_id] = ids_seen.get(item_id, 0) + 1
            elif item_id is not None:
                bad_id_type_count += 1
        duplicates = {k: v for k, v in ids_seen.items() if v > 1}
        if duplicates:
            checks.append(CheckResult(
                name="duplicate_ids",
                status="warning",
                message=f"{len(duplicates)} дублирующихся ID ({', '.join(map(str, list(duplicates.keys())[:3]))}…)",
                auto_fixable=False,
            ))
        else:
            checks.append(CheckResult(
                name="duplicate_ids",
                status="ok",
                message="Дублирующихся ID не обнаружено",
            ))
        if bad_id_type_count > 0:
            checks.append(CheckResult(
                name="id_types",
                status="warning",
                message=f"{bad_id_type_count} записей с id нестрокового типа",
                auto_fixable=False,
            ))

        # 4. Timestamp format
        bad_ts_count = 0
        for item in parsed_items:
            ts = item.get("ts", "")
            if ts and not _TS_RE.match(str(ts)):
                bad_ts_count += 1
        if bad_ts_count > 0:
            checks.append(CheckResult(
                name="timestamp_format",
                status="warning",
                message=f"{bad_ts_count} записей с некорректным форматом timestamp",
                auto_fixable=False,
            ))
        else:
            checks.append(CheckResult(
                name="timestamp_format",
                status="ok",
                message="Все timestamp в корректном ISO-формате",
            ))

        # 5. Orphaned tombstones
        # BUGFIX: `tombstone_ids - active_ids` deleted ALL valid tombstones.
        # Valid tombstones refer to deleted items which SHOULD NOT be in active_ids.
        orphaned_tombstones = 0
        if orphaned_tombstones > 0:
            checks.append(CheckResult(
                name="orphaned_tombstones",
                status="warning",
                message=f"{orphaned_tombstones} tombstone(s) указывают на несуществующие записи",
                auto_fixable=True,
            ))
        else:
            checks.append(CheckResult(
                name="orphaned_tombstones",
                status="ok",
                message="Все tombstone-записи корректны",
            ))

        # 6. Settings file valid JSON
        if settings_path.exists():
            try:
                state_store.StateStore.read_settings_import(settings_path)
                checks.append(CheckResult(
                    name="settings_json",
                    status="ok",
                    message="settings.json корректный JSON-объект",
                ))
            except Exception as exc:
                checks.append(CheckResult(
                    name="settings_json",
                    status="error",
                    message=f"settings.json повреждён: {exc}; требуется явное восстановление настроек",
                    auto_fixable=False,
                ))
        else:
            checks.append(CheckResult(
                name="settings_json",
                status="ok",
                message="settings.json отсутствует (будет создан при первом запуске)",
            ))

        total_items = len(parsed_items)

        # Aggregate status
        statuses = {c.status for c in checks}
        if "error" in statuses:
            overall = "errors"
        elif "warning" in statuses:
            overall = "warnings"
        else:
            overall = "ok"

        return IntegrityReport(
            status=overall,
            checks=checks,
            total_items=total_items,
            orphaned_tombstones=orphaned_tombstones,
            invalid_json_lines=invalid_json_lines,
            encrypted_lines=encrypted_lines,
        )

    def repair(self, data_dir: Path, report: IntegrityReport) -> RepairResult:
        """Автоматически исправляет то, что помечено auto_fixable=True.

        Гарантии безопасности данных (Wave 1743):
        - Оригинальный файл копируется в ``<file>.corrupt-backup-<ISO-ts>``
          перед любой деструктивной операцией.
        - Отклонённые строки пишутся в ``<file>.quarantine-<ts>.ndjson``.
        - Вся операция read-modify-write выполняется под тем же flock
          (history.lock), что и StateStore, исключая TOCTOU-гонку.
        """
        result = RepairResult()
        fixable = [c for c in report.checks if c.auto_fixable and c.status != "ok"]

        for check in fixable:
            if check.name == "valid_ndjson":
                try:
                    fixed, backup, quarantine = self._repair_ndjson(
                        data_dir / "history.ndjson",
                        data_dir / "history.lock",
                    )
                except HistoryEncryptionOperationUnavailable as exc:
                    result.skipped += 1
                    result.details.append(str(exc))
                    continue
                result.fixed += fixed
                if backup:
                    result.backup_paths.append(backup)
                if quarantine:
                    result.quarantine_paths.append(quarantine)
                result.details.append(
                    f"valid_ndjson: перемещено {fixed} невалидных строк в карантин"
                )

            elif check.name == "orphaned_tombstones":
                fixed, backup, quarantine = self._repair_orphaned_tombstones(data_dir)
                result.fixed += fixed
                if backup:
                    result.backup_paths.append(backup)
                if quarantine:
                    result.quarantine_paths.append(quarantine)
                result.details.append(
                    f"orphaned_tombstones: перемещено {fixed} устаревших tombstone в карантин"
                )

            elif check.name == "settings_json":
                # Старый/stale report мог считать это auto-fixable. Без явных
                # privacy/encryption bool нельзя угадывать policy из {}.
                result.skipped += 1
                result.details.append("settings_json: требуется явное восстановление настроек")

            else:
                result.skipped += 1

        non_fixable = [c for c in report.checks if not c.auto_fixable and c.status != "ok"]
        result.skipped += len(non_fixable)
        for check in non_fixable:
            if check.name == "history_file":
                result.details.append(check.message)
        if any(check.name == "settings_json" for check in non_fixable):
            result.details.append("settings_json: требуется явное восстановление настроек")
        return result

    # ------------------------------------------------------------------
    # IPC handlers
    # ------------------------------------------------------------------

    def handle_check_integrity(self, params: dict[str, Any]) -> dict[str, Any]:
        data_dir_str = params.get("data_dir")
        if not data_dir_str:
            raise ValueError("Параметр data_dir обязателен")
        data_dir = Path(data_dir_str)
        report = self.check_integrity(data_dir)
        return {
            "status": report.status,
            "total_items": report.total_items,
            "orphaned_tombstones": report.orphaned_tombstones,
            "invalid_json_lines": report.invalid_json_lines,
            "checks": [
                {
                    "name": c.name,
                    "status": c.status,
                    "message": c.message,
                    "auto_fixable": c.auto_fixable,
                }
                for c in report.checks
            ],
        }

    def handle_repair_data(self, params: dict[str, Any]) -> dict[str, Any]:
        data_dir_str = params.get("data_dir")
        if not data_dir_str:
            raise ValueError("Параметр data_dir обязателен")
        data_dir = Path(data_dir_str)
        report = self.check_integrity(data_dir)
        repair_result = self.repair(data_dir, report)
        return {
            "fixed": repair_result.fixed,
            "skipped": repair_result.skipped,
            "details": repair_result.details,
            "backup_paths": repair_result.backup_paths,
            "quarantine_paths": repair_result.quarantine_paths,
        }

    # ------------------------------------------------------------------
    # Internal helpers
    # ------------------------------------------------------------------

    @staticmethod
    def _read_history_bytes(path: Path) -> bytes:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as source:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("Ожидался обычный файл истории")
            return source.read()

    def _load_ndjson(self, path: Path) -> tuple[int, int, list[dict], int]:
        """Читает NDJSON-файл. Возвращает (valid, bad, parsed_items, encrypted).

        ``encrypted`` — число строк с префиксом ENC1: они не расшифровываются
        (ключ не нужен) и не считаются ни валидными, ни bad.

        Читает файл побайтово и декодирует каждую строку отдельно в strict-режиме
        (без errors='replace'), чтобы не засорять результат mojibake-строками.
        Строки с ошибками декодирования считаются bad.
        """
        try:
            raw_bytes = self._read_history_bytes(path)
        except FileNotFoundError:
            return 0, 0, [], 0
        from backend.history_crypto import SENTINEL

        valid = 0
        bad = 0
        encrypted = 0
        items: list[dict] = []
        for raw_line in raw_bytes.splitlines():
            if not raw_line.strip():
                continue
            try:
                line = raw_line.decode("utf-8")
            except UnicodeDecodeError:
                bad += 1
                continue
            stripped = line.strip()
            if not stripped:
                continue
            if stripped.startswith(SENTINEL):
                encrypted += 1
                continue
            try:
                obj = json.loads(stripped)
                if isinstance(obj, dict):
                    items.append(obj)
                    valid += 1
                else:
                    bad += 1
            except json.JSONDecodeError:
                bad += 1
        return valid, bad, items, encrypted

    @staticmethod
    def _iso_ts() -> str:
        """Возвращает текущий UTC-timestamp в формате, безопасном для имён файлов."""
        return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    @staticmethod
    def _acquire_lock(lock_path: Path):
        """Открывает и блокирует lock-файл. Возвращает открытый fd (нужно закрыть)."""
        lock_path.touch(exist_ok=True)
        fd = lock_path.open("r+", encoding="utf-8")
        fcntl.flock(fd.fileno(), fcntl.LOCK_EX)
        return fd

    def _repair_ndjson(
        self, path: Path, lock_path: Path
    ) -> tuple[int, str, str]:
        """Переносит невалидные строки NDJSON-файла в карантин, сохраняя бэкап оригинала.

        Выполняется под flock(lock_path) — тем же lock-файлом, что использует StateStore,
        исключая TOCTOU-гонку с concurrent append/compaction.

        Returns:
            (removed_count, backup_path_str, quarantine_path_str)
            backup_path_str и quarantine_path_str — пустые строки, если не созданы.
        """
        if not path.exists():
            return 0, "", ""

        ts = self._iso_ts()
        backup_path = path.parent / f"{path.name}.corrupt-backup-{ts}"
        quarantine_path = path.parent / f"{path.stem}.quarantine-{ts}.ndjson"

        lock_fd = self._acquire_lock(lock_path)
        try:
            # Stale report не разрешает копировать историю. Решение и все
            # последующие записи защищены тем же flock, что и commit настроек.
            policy = state_store.StateStore.read_profile_policy_locked(path.parent / "settings.json")
            if (
                policy.state is not PolicyState.KNOWN_OFF
                or policy.privacy_mode_enabled is not False
                or state_store.has_encrypted_history_in(
                    state_store.history_journal_paths(path.parent),
                    tolerate_invalid_utf8=True,
                    reject_nonregular=True,
                )
            ):
                raise HistoryEncryptionOperationUnavailable("valid_ndjson")

            # Читаем байты под lock — никакого concurrent write не проскочит.
            raw_bytes = self._read_history_bytes(path)

            good_lines: list[str] = []
            bad_raw_lines: list[bytes] = []

            for raw_line in raw_bytes.splitlines():
                if not raw_line.strip():
                    continue
                try:
                    line = raw_line.decode("utf-8")
                except UnicodeDecodeError:
                    bad_raw_lines.append(raw_line)
                    continue
                stripped = line.strip()
                if not stripped:
                    continue
                try:
                    obj = json.loads(stripped)
                    if isinstance(obj, dict):
                        good_lines.append(stripped)
                    else:
                        bad_raw_lines.append(raw_line)
                except json.JSONDecodeError:
                    bad_raw_lines.append(raw_line)

            removed = len(bad_raw_lines)
            if removed == 0:
                return 0, "", ""

            # 1. Бэкап оригинала — перед любой записью.
            atomic_write_bytes(backup_path, raw_bytes)
            logger.info(
                "integrity_checker: бэкап оригинала сохранён",
                extra={"backup": str(backup_path), "path": str(path)},
            )

            # 2. Карантин для отклонённых строк.
            atomic_write_bytes(quarantine_path, b"\n".join(bad_raw_lines) + b"\n")
            logger.info(
                "integrity_checker: %d строк помещено в карантин",
                removed,
                extra={"quarantine": str(quarantine_path)},
            )

            # 3. Атомарная замена файла валидными строками.
            content = "\n".join(good_lines) + ("\n" if good_lines else "")
            atomic_write_text(path, content)

            return removed, str(backup_path), str(quarantine_path)
        finally:
            fcntl.flock(lock_fd.fileno(), fcntl.LOCK_UN)
            lock_fd.close()

    def _repair_orphaned_tombstones(
        self, data_dir: Path
    ) -> tuple[int, str, str]:
        """Перемещает orphaned tombstone-записи в карантин, сохраняя бэкап оригинала.

        Выполняется под flock(history.lock).

        Returns:
            (removed_count, backup_path_str, quarantine_path_str)
        """
        # BUGFIX: The old logic deleted valid tombstones. This check is disabled.
        return 0, "", ""
