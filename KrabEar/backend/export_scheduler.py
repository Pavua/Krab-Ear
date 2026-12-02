"""Планировщик автоматического экспорта истории Krab Ear.

ExportScheduler выполняет экспорт оппортунистически — при вызове
check_and_export() — без фоновых потоков.
Расписание хранится в файле export_schedule.json в data_dir.
Поддерживает форматы: srt, csv, markdown, json, obsidian, html.
"""

from __future__ import annotations

import html
import json
import logging
import os
import threading
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable

from backend.plaintext_export_sinks import (
    BackendSink, PlaintextExportDenied, precheck_export, run_export_write,
)

logger = logging.getLogger("KrabEar.Backend.ExportScheduler")

# Форматы, поддерживаемые планировщиком
SUPPORTED_FORMATS = {"srt", "csv", "markdown", "json", "obsidian", "html"}

# Максимальное количество хранимых экспортов
MAX_EXPORTS_DEFAULT = 30

# Сколько отложенных нечитаемых копий расписания хранить.
_CORRUPT_KEEP = 5

# Размер страницы при чтении истории. StateStore.get_history_page_filtered
# сам режет limit до 500, поэтому запрашиваем ровно потолок и идём по курсору.
EXPORT_PAGE_LIMIT = 500

# Предохранитель обхода страниц (500 * 2000 = 1 млн записей). Превышение — это
# ошибка чтения, а не повод молча выдать усечённый экспорт за полный.
MAX_EXPORT_PAGES = 2000

# Не чаще одного warning о постоянном сбое чтения за этот период (тик = 5 мин).
_READ_FAILURE_LOG_PERIOD_SEC = 3600.0

# Причина отказа для сбоя/неполноты чтения истории.
EXPORT_READ_FAILED_REASON = "export_read_failed"


class ExportReadError(RuntimeError):
    """История прочитана не полностью: экспорт нельзя выдавать за успешный."""


class ExportScheduler:
    """Управляет автоматическим плановым экспортом истории.

    Thread-safe. Не создаёт фоновых потоков — экспорт происходит
    только при явном вызове check_and_export().
    """

    SCHEDULE_FILENAME = "export_schedule.json"

    def __init__(
        self,
        data_dir: Path | str,
        max_exports: int = MAX_EXPORTS_DEFAULT,
        settings_provider: Callable[[], dict] | None = None,
        *,
        plaintext_export_authorizer: Any = None,
    ) -> None:
        """
        Args:
            data_dir: директория данных (та же, что у StateStore).
            max_exports: максимальное количество файлов экспорта на диске.
            settings_provider: опциональный callable() → dict с runtime-настройками.
                Используется для проверки privacy_mode_enabled перед экспортом.
        """
        self.data_dir = Path(data_dir)
        self.max_exports = max_exports
        self._settings_provider = settings_provider
        self._plaintext_export_authorizer = plaintext_export_authorizer
        self._lock = threading.Lock()
        self._last_read_failure_log: float | None = None

    # ------------------------------------------------------------------
    # Вспомогательные свойства
    # ------------------------------------------------------------------

    @property
    def _schedule_path(self) -> Path:
        return self.data_dir / self.SCHEDULE_FILENAME

    @property
    def exports_dir(self) -> Path:
        return self.data_dir / "auto_exports"

    # ------------------------------------------------------------------
    # Внутренние методы
    # ------------------------------------------------------------------

    def _read_schedule_file(self) -> dict | None:
        """Читает расписание. None — файла нет; бросает исключение — файл нечитаем/не dict."""
        try:
            raw = self._schedule_path.read_text(encoding="utf-8")
        except FileNotFoundError:
            return None
        loaded = json.loads(raw)
        if not isinstance(loaded, dict):
            raise ValueError("export_schedule.json: ожидался JSON-объект")
        return loaded

    def _load_schedule(self, *, for_write: bool = False) -> dict:
        """Загружает расписание; read-only сбой даёт отключённые defaults.

        Mutation не заменяет журнал defaults при I/O-ошибке. Доказанную
        corruption откладываем, а исправленный между чтениями файл используем.
        """
        try:
            loaded = self._read_schedule_file()
        except (ValueError, UnicodeError) as exc:
            if for_write:
                loaded = self._rotate_corrupt_schedule()
            else:
                logger.warning("export_scheduler: битое расписание (%s) — отключено", type(exc).__name__)
                loaded = None
        except Exception as exc:
            if for_write:
                raise
            logger.warning("export_scheduler: расписание нечитаемо (%s) — отключено", type(exc).__name__)
            loaded = None
        if loaded is not None:
            return loaded
        return {
            "enabled": False,
            "format": "json",
            "interval_hours": 24,
            "output_dir": None,
            "last_export_ts": None,
            "exports": [],
        }

    def _rotate_corrupt_schedule(self, *, allow_checkpoint_read_error: bool = False) -> dict | None:
        """Откладывает доказанную corruption, ретеншн 5; возвращает healthy reread.

        I/O-ошибка не доказывает повреждение и запрещает ротацию. Только
        auto-checkpoint может записать уже прочитанный healthy schedule.
        """
        try:
            return self._read_schedule_file()
        except OSError:
            if not allow_checkpoint_read_error:
                raise
            return None
        except (ValueError, UnicodeError):
            pass
        try:
            backup = self._schedule_path.with_name(f"{self._schedule_path.name}.corrupt-{time.time_ns()}")
            os.replace(self._schedule_path, backup)
            siblings = sorted(self._schedule_path.parent.glob(f"{self._schedule_path.name}.corrupt-*"))
            for old in siblings[:-_CORRUPT_KEEP]:
                old.unlink(missing_ok=True)
            logger.error("export_scheduler: битое расписание сохранено как %s", backup.name)
        except OSError:
            # Не смогли сохранить оригинал — перезапись запрещена (fail-closed).
            logger.error("export_scheduler: не удалось отложить битое расписание", exc_info=True)
            raise
        return None

    def _save_schedule(self, schedule: dict, *, allow_checkpoint_read_error: bool = False) -> None:
        """Атомарная запись; auto-checkpoint отдельно допускает сбой guard-read."""
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self._rotate_corrupt_schedule(allow_checkpoint_read_error=allow_checkpoint_read_error)
        tmp = self._schedule_path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(schedule, ensure_ascii=False, indent=2), encoding="utf-8")
        tmp.replace(self._schedule_path)

    def _validate_output_dir(self, output_dir_str: str) -> Path:
        """Проверяет, что путь output_dir находится внутри data_dir.

        Args:
            output_dir_str: строковый путь к папке для экспортов.

        Returns:
            Абсолютный разрешённый Path, гарантированно внутри data_dir.

        Raises:
            ValueError: если путь выходит за пределы data_dir.
        """
        resolved = Path(output_dir_str).expanduser().resolve()
        data_dir_resolved = self.data_dir.resolve()
        if not resolved.is_relative_to(data_dir_resolved):
            raise ValueError(
                f"output_dir {resolved!r} должен находиться внутри data_dir"
                f" {data_dir_resolved!r}"
            )
        return resolved

    def _effective_output_dir(self, schedule: dict) -> Path:
        """Возвращает реальную папку для экспортов.

        Raises:
            ValueError: если output_dir из расписания выходит за пределы data_dir.
        """
        if schedule.get("output_dir"):
            return self._validate_output_dir(schedule["output_dir"])
        return self.exports_dir

    def _prune_old_exports(self, schedule: dict) -> dict:
        """Удаляет старые файлы экспорта, оставляя не более max_exports.

        Обновляет список exports в расписании и возвращает обновлённый dict.
        """
        precheck_export(self._plaintext_export_authorizer, None, BackendSink.SCHEDULER)
        exports: list[dict] = schedule.get("exports", [])

        # Удаляем записи с несуществующими файлами
        # Удаляем записи с несуществующими файлами и проверяем path traversal
        valid_exports = []
        data_dir_resolved = self.data_dir.resolve()
        for entry in exports:
            p = Path(entry.get("path", ""))
            try:
                if not p.resolve().is_relative_to(data_dir_resolved):
                    continue
            except Exception:
                continue
            if p.exists():
                valid_exports.append(entry)
            else:
                logger.debug("Удалена запись об удалённом экспорте: %s", entry.get("path"))

        # Отрезаем старые файлы сверх лимита
        to_remove = valid_exports[: max(0, len(valid_exports) - self.max_exports)]
        for entry in to_remove:
            p = Path(entry.get("path", ""))
            try:
                # Еще раз проверим перед удалением (защита от race conditions/symlinks)
                if p.resolve().is_relative_to(data_dir_resolved):
                    run_export_write(
                        self._plaintext_export_authorizer, None, BackendSink.SCHEDULER,
                        lambda: p.unlink(missing_ok=True),
                    )
                    logger.info("Удалён старый авто-экспорт: %s", p)
            except PlaintextExportDenied:
                raise
            except Exception as exc:
                logger.warning("Не удалось удалить авто-экспорт %s: %s", p, exc)

        schedule["exports"] = valid_exports[max(0, len(valid_exports) - self.max_exports):]
        return schedule

    def _do_export(self, store: Any, fmt: str, output_dir: Path) -> dict:
        """Выполняет один экспорт и возвращает метаданные файла."""
        precheck_export(self._plaintext_export_authorizer, None, BackendSink.SCHEDULER)
        ts = datetime.now(timezone.utc).strftime("%Y%m%d_%H%M%S")
        ext_map = {
            "srt": "srt",
            "csv": "csv",
            "markdown": "md",
            "json": "json",
            "obsidian": "md",
            "html": "html",
        }
        ext = ext_map.get(fmt, "txt")
        filename = f"auto_export_{ts}.{ext}"
        file_path = output_dir / filename

        content = self._generate_content(store, fmt)
        # Атомарная запись: пишем во временный файл, делаем fsync, затем rename.
        # Это предотвращает усечённый файл при падении в середине записи.
        tmp_path = file_path.with_suffix(file_path.suffix + ".tmp")

        def write_once() -> None:
            output_dir.mkdir(parents=True, exist_ok=True)
            try:
                with open(tmp_path, "w", encoding="utf-8") as fh:
                    fh.write(content)
                    fh.flush()
                    os.fsync(fh.fileno())
                os.replace(tmp_path, file_path)
            except Exception:
                # Убираем временный файл при ошибке, не оставляем мусор
                tmp_path.unlink(missing_ok=True)
                raise

        run_export_write(self._plaintext_export_authorizer, None, BackendSink.SCHEDULER, write_once)
        size_bytes = file_path.stat().st_size

        logger.info("Авто-экспорт создан: %s (%d байт)", file_path, size_bytes)
        return {
            "path": str(file_path),
            "format": fmt,
            "ts": ts,
            "size_bytes": size_bytes,
            "date": datetime.now(timezone.utc).isoformat(),
        }

    @staticmethod
    def _read_all_items(store: Any) -> list[dict]:
        """Читает ВСЮ активную историю одним консистентным снимком.

        Основной путь: ``store._load_active_items_with_lock()`` (StateStore) —
        ОДИН полный разбор под разделяемой блокировкой. Постраничный обход
        брал бы эксклюзивный lock и полный разбор на каждой странице (на
        12 600 записях ~26 разборов, десятки секунд), а удаление записи между
        страницами сдвигало бы смещения и тихо пропускало соседнюю запись.
        Порядок как у постраничного чтения: от новых к старым.

        Запасной путь (фейковые store без этого метода) — постраничный обход
        через курсор, см. ``_read_all_items_paged``.

        Raises:
            ExportReadError: историю не удалось прочитать полностью.
        """
        # Ищем метод на ТИПЕ: у MagicMock/случайных объектов атрибут экземпляра
        # «существует» всегда, и подмена снимка пустышкой была бы тихой.
        snapshot_loader = getattr(type(store), "_load_active_items_with_lock", None)
        if snapshot_loader is None:
            return ExportScheduler._read_all_items_paged(store)
        try:
            active = store._load_active_items_with_lock()
            return [item.to_dict() for item in reversed(active)]
        except Exception as exc:
            raise ExportReadError(
                f"чтение снимка истории не удалось ({type(exc).__name__})"
            ) from exc

    @staticmethod
    def _read_all_items_paged(store: Any) -> list[dict]:
        """Запасной путь: постраничный обход истории через курсор store.

        ``StateStore.get_history_page_filtered`` ограничивает страницу 500
        записями и отдаёт ``next_cursor`` (числовое смещение newest-first).
        Конкурентная запись сдвигает смещения, поэтому записи дедуплицируются
        по ``id``. Сбой чтения, курсор без продвижения, пустая страница при
        непустом курсоре и исчерпание MAX_EXPORT_PAGES дают ExportReadError.
        """
        items: list[dict] = []
        seen_ids: set[str] = set()
        seen_cursors: set[str] = set()
        cursor: str | None = None
        for _page_no in range(MAX_EXPORT_PAGES):
            try:
                page, next_cursor = store.get_history_page_filtered(
                    cursor=cursor,
                    limit=EXPORT_PAGE_LIMIT,
                    paste_status=None,
                    translation_mode=None,
                )
                page = list(page)
            except Exception as exc:
                raise ExportReadError(
                    f"чтение страницы истории не удалось ({type(exc).__name__})"
                ) from exc
            for item in page:
                item_id = item.get("id") if isinstance(item, dict) else None
                if item_id is not None:
                    key = str(item_id)
                    if key in seen_ids:
                        continue
                    seen_ids.add(key)
                items.append(item)
            if next_cursor is None:
                return items
            next_cursor = str(next_cursor)
            if not page or next_cursor == cursor or next_cursor in seen_cursors:
                raise ExportReadError("курсор истории не продвигается вперёд")
            seen_cursors.add(next_cursor)
            cursor = next_cursor
        raise ExportReadError(f"превышен предел страниц истории ({MAX_EXPORT_PAGES})")

    def _log_read_failure(self, exc: Exception) -> None:
        """Warning о сбое чтения не чаще раза в час: тики идут каждые 5 минут."""
        now = time.monotonic()
        last = self._last_read_failure_log
        if last is None or now - last >= _READ_FAILURE_LOG_PERIOD_SEC:
            self._last_read_failure_log = now
            logger.warning("export_scheduler: экспорт отложен — %s", exc)
        else:
            logger.debug("export_scheduler: экспорт отложен (повтор) — %s", exc)

    def _generate_content(self, store: Any, fmt: str) -> str:
        """Генерирует содержимое экспорта в указанном формате.

        Raises:
            ExportReadError: историю не удалось прочитать полностью.
        """
        items_dicts = self._read_all_items(store)

        if fmt == "json":
            return self._format_json(items_dicts)
        elif fmt == "csv":
            return self._format_csv(items_dicts)
        elif fmt in ("markdown", "obsidian"):
            return self._format_markdown(items_dicts, fmt)
        elif fmt == "srt":
            return self._format_srt(items_dicts)
        elif fmt == "html":
            return self._format_html(items_dicts)
        else:
            return self._format_json(items_dicts)

    def _format_json(self, items_dicts: list[dict]) -> str:
        """Форматирует записи как JSON."""
        export_ts = datetime.now(timezone.utc).isoformat()
        return json.dumps(
            {
                "export_ts": export_ts,
                "total": len(items_dicts),
                "items": items_dicts,
            },
            ensure_ascii=False,
            indent=2,
        )

    def _format_csv(self, items_dicts: list[dict]) -> str:
        """Форматирует записи как CSV."""
        import csv
        import io

        output = io.StringIO()
        writer = csv.writer(output)
        writer.writerow(["timestamp", "text", "translation", "language", "confidence",
                         "duration_sec", "paste_status"])
        for item in items_dicts:
            translation = ""
            if item.get("translation_status") == "ok":
                translation = item.get("translated_text") or item.get("translation", "")
            writer.writerow([
                item.get("ts", ""),
                item.get("text", ""),
                translation,
                item.get("source_lang") or item.get("lang", ""),
                item.get("confidence", ""),
                item.get("audio_duration_sec") or item.get("duration", ""),
                item.get("paste_status", ""),
            ])
        return output.getvalue()

    def _format_markdown(self, items_dicts: list[dict], fmt: str) -> str:
        """Форматирует записи как Markdown (обычный или Obsidian)."""
        export_ts = datetime.now().strftime("%Y-%m-%d %H:%M")
        lines: list[str] = [
            f"# Krab Ear — Авто-экспорт ({export_ts})",
            f"- Записей: {len(items_dicts)}",
            "",
            "---",
            "",
        ]

        if fmt == "obsidian":
            # Добавляем YAML frontmatter
            frontmatter = [
                "---",
                "tags: [transcription, krab-ear, auto-export]",
                f"export_date: {export_ts}",
                f"total: {len(items_dicts)}",
                "---",
                "",
            ]
            lines = frontmatter + lines

        for idx, item in enumerate(items_dicts, start=1):
            ts = item.get("ts", "")
            text = item.get("text", "")
            lines.append(f"## {idx}. [{ts}]")
            lines.append("")
            lines.append(text)
            if item.get("translated_text") and item.get("translation_status") == "ok":
                lines.append("")
                lines.append(f"**Перевод:** {item['translated_text']}")
            lines.append("")

        return "\n".join(lines)

    def _format_srt(self, items_dicts: list[dict]) -> str:
        """Форматирует записи как SRT-субтитры."""
        lines: list[str] = []
        for idx, item in enumerate(items_dicts, start=1):
            dur = item.get("audio_duration_sec") or item.get("duration") or 5.0
            try:
                dur = float(dur)
            except (TypeError, ValueError):
                dur = 5.0
            start_sec = 0.0
            start_str = self._sec_to_srt(start_sec)
            end_str = self._sec_to_srt(dur)
            text = item.get("text", "")
            lines.append(str(idx))
            lines.append(f"{start_str} --> {end_str}")
            lines.append(text)
            lines.append("")
        return "\n".join(lines)

    def _format_html(self, items_dicts: list[dict]) -> str:
        """Форматирует записи как автономный HTML-отчёт."""
        export_ts = datetime.now().strftime("%Y-%m-%d %H:%M")
        rows: list[str] = []
        for item in items_dicts:
            ts = html.escape(str(item.get("ts", "")))
            text = html.escape(str(item.get("text", "")))
            rows.append(f"<tr><td>{ts}</td><td>{text}</td></tr>")
        rows_html = "\n".join(rows)
        return f"""<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<title>Krab Ear — Авто-экспорт {export_ts}</title>
<style>body{{font-family:sans-serif;padding:20px}}table{{border-collapse:collapse;width:100%}}td,th{{border:1px solid #ccc;padding:8px;text-align:left}}</style>
</head>
<body>
<h1>Krab Ear — Авто-экспорт</h1>
<p>Дата: {export_ts} | Записей: {len(items_dicts)}</p>
<table>
<thead><tr><th>Время</th><th>Текст</th></tr></thead>
<tbody>
{rows_html}
</tbody>
</table>
</body>
</html>"""

    @staticmethod
    def _sec_to_srt(seconds: float) -> str:
        """Конвертирует секунды в формат SRT-временной метки."""
        h = int(seconds // 3600)
        m = int((seconds % 3600) // 60)
        s = int(seconds % 60)
        ms = int((seconds % 1) * 1000)
        return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"

    # ------------------------------------------------------------------
    # Публичный API
    # ------------------------------------------------------------------

    def configure(
        self,
        fmt: str,
        interval_hours: int = 24,
        output_dir: str | None = None,
        enabled: bool = True,
        interval_seconds: int | None = None,
    ) -> dict:
        """Настраивает расписание экспорта.

        Args:
            fmt: формат экспорта (srt, csv, markdown, json, obsidian, html).
            interval_hours: интервал между экспортами в часах (мин. 1).
            output_dir: папка для файлов экспорта (None = авто).
            enabled: True чтобы включить авто-экспорт.
            interval_seconds: если задан, должен быть >= 60 (мин. 1 минута).
                Переопределяет interval_hours (конвертируется в часы).

        Returns:
            Обновлённый статус расписания.
        """
        fmt = str(fmt).lower().strip()
        if fmt not in SUPPORTED_FORMATS:
            raise ValueError(f"Неподдерживаемый формат: {fmt!r}. Допустимые: {sorted(SUPPORTED_FORMATS)}")
        if interval_seconds is not None:
            interval_seconds = int(interval_seconds)
            if interval_seconds < 60:
                raise ValueError(
                    f"interval_seconds must be >= 60, got {interval_seconds}"
                )
            interval_hours = max(1, interval_seconds // 3600)
        interval_hours = max(1, int(interval_hours))

        # Validate output_dir before persisting — reject paths outside data_dir
        validated_output_dir: str | None = None
        if output_dir:
            validated_path = self._validate_output_dir(str(output_dir))
            validated_output_dir = str(validated_path)

        with self._lock:
            schedule = self._load_schedule(for_write=True)
            schedule["format"] = fmt
            schedule["interval_hours"] = interval_hours
            schedule["output_dir"] = validated_output_dir
            schedule["enabled"] = bool(enabled)
            self._save_schedule(schedule)

        return self.get_schedule_status()

    def check_and_export(self, store: Any) -> dict | None:
        """Выполняет экспорт, если с последнего прошло >= interval_hours.

        Args:
            store: StateStore для загрузки записей истории.

        Returns:
            dict с метаданными нового экспорта, или None если пропущен.
        """
        with self._lock:
            schedule = self._load_schedule()

            if not schedule.get("enabled", False):
                return None

            # F4: соблюдаем режим конфиденциальности — не экспортируем историю
            if self._settings_provider is not None:
                try:
                    current_settings = self._settings_provider()
                    if current_settings.get("privacy_mode_enabled", False):
                        logger.info(
                            "export_scheduler: пропуск экспорта (privacy mode активен)",
                        )
                        return {"exported": False, "reason": "privacy_mode_active"}
                except Exception as exc:
                    logger.warning(
                        "export_scheduler: не удалось получить настройки для проверки privacy mode: %s",
                        exc,
                    )
                    return {"exported": False, "reason": "privacy_mode_error"}

            interval_hours = int(schedule.get("interval_hours", 24))
            last_ts_str: str | None = schedule.get("last_export_ts")

            if last_ts_str is not None:
                try:
                    last_dt = datetime.fromisoformat(last_ts_str)
                    if last_dt.tzinfo is None:
                        last_dt = last_dt.replace(tzinfo=timezone.utc)
                    now = datetime.now(timezone.utc)
                    elapsed_hours = (now - last_dt).total_seconds() / 3600
                    if elapsed_hours < interval_hours:
                        return None
                except Exception:
                    pass  # Повреждённые метаданные — делаем экспорт

            fmt = str(schedule.get("format", "json"))
            output_dir = self._effective_output_dir(schedule)

            try:
                entry = self._do_export(store, fmt, output_dir)
            except PlaintextExportDenied as exc:
                return {"exported": False, "reason": exc.reason}
            except ExportReadError as exc:
                # Ни файла, ни last_export_ts, ни retention: следующий тик
                # повторит попытку, а прежние копии остаются нетронутыми.
                self._log_read_failure(exc)
                return {"exported": False, "reason": EXPORT_READ_FAILED_REASON}

            # Файл уже разрешён и сохранён. Отзыв не удаляет его и не даёт
            # права продолжать pruning или записывать новый checkpoint.
            try:
                precheck_export(self._plaintext_export_authorizer, None, BackendSink.SCHEDULER)
                schedule["last_export_ts"] = datetime.now(timezone.utc).isoformat()
                exports: list[dict] = schedule.get("exports", [])
                exports.append(entry)
                schedule["exports"] = exports
                schedule = self._prune_old_exports(schedule)
                run_export_write(
                    self._plaintext_export_authorizer, None, BackendSink.SCHEDULER,
                    # Только этот caller имеет healthy initial read + новую
                    # разрешённую entry; defaults никогда не доходят до payload.
                    lambda: self._save_schedule(schedule, allow_checkpoint_read_error=True),
                )
            except PlaintextExportDenied as exc:
                return {**entry, "exported": True, "partial": True, "reason": exc.reason}

            return entry

    def get_schedule_status(self) -> dict:
        """Возвращает текущий статус расписания.

        Returns:
            dict с ключами:
                enabled (bool)
                format (str)
                interval_hours (int)
                output_dir (str | None)
                last_export_ts (str | None)
                next_export_ts (str | None)
                total_exports (int)
        """
        with self._lock:
            schedule = self._load_schedule()

        last_ts_str: str | None = schedule.get("last_export_ts")
        next_ts_str: str | None = None

        if last_ts_str is not None:
            try:
                last_dt = datetime.fromisoformat(last_ts_str)
                if last_dt.tzinfo is None:
                    last_dt = last_dt.replace(tzinfo=timezone.utc)
                interval_hours = int(schedule.get("interval_hours", 24))
                next_dt = last_dt + timedelta(hours=interval_hours)
                next_ts_str = next_dt.isoformat()
            except Exception:
                pass

        return {
            "enabled": bool(schedule.get("enabled", False)),
            "format": str(schedule.get("format", "json")),
            "interval_hours": int(schedule.get("interval_hours", 24)),
            "output_dir": schedule.get("output_dir"),
            "last_export_ts": last_ts_str,
            "next_export_ts": next_ts_str,
            "total_exports": len(schedule.get("exports", [])),
        }

    def cancel(self) -> dict:
        """Отключает авто-экспорт (устанавливает enabled=False).

        Returns:
            Обновлённый статус расписания.
        """
        with self._lock:
            schedule = self._load_schedule(for_write=True)
            schedule["enabled"] = False
            self._save_schedule(schedule)
        return self.get_schedule_status()

    def list_exports(self) -> list[dict]:
        """Возвращает список прошлых экспортов.

        Returns:
            Список dict с ключами: path, format, ts, size_bytes, date.
            Записи о несуществующих файлах исключаются.
        """
        with self._lock:
            schedule = self._load_schedule()

        result = []
        data_dir_resolved = self.data_dir.resolve()
        for entry in schedule.get("exports", []):
            p = Path(entry.get("path", ""))
            try:
                if not p.resolve().is_relative_to(data_dir_resolved):
                    continue
            except Exception:
                continue
            if p.exists():
                result.append(dict(entry))

        # Новейшие — первыми
        result.sort(key=lambda x: x.get("ts", ""), reverse=True)
        return result
