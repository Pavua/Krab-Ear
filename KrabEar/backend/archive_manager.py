"""ArchiveManager — архивирование старых записей истории Krab Ear.

Архивированные записи перемещаются из активной истории в отдельный файл
{data_dir}/archive/archive.ndjson. Записи можно восстановить обратно.
"""

from __future__ import annotations

import fcntl
import json
import logging
import os
import tempfile
import threading
from contextlib import nullcontext
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from backend.history_encryption_policy import (
    OPERATION_UNAVAILABLE_REASON as _ENC_OP_UNAVAILABLE,
    policy_blocks,
    store_policy_reader,
)

logger = logging.getLogger("KrabEar.Backend.ArchiveManager")

_ARCHIVE_SUBDIR = "archive"
_ARCHIVE_FILE = "archive.ndjson"
_ARCHIVE_LOCK_FILE = "archive.ndjson.lock"  # sibling lock file for cross-process flock

# wave-25 (B1-b): жёсткие границы на batch архивирования, чтобы держать store-flock
# bounded. Гигантский item_ids держал бы межпроцессную fcntl.flock истории на всё
# время итерации (lock starvation для записи/компактирования). Все id валидируются
# ДО захвата lock; превышение MAX_ARCHIVE_BATCH отклоняется.
_MAX_ARCHIVE_BATCH = 100        # макс. item_ids за один archive_items()
_MAX_ITEM_ID_LEN = 200          # макс. длина одного id (отсекает мусорные строки)
# MAJOR (adversarial review, 2026-09-26): unarchive держит store-flock на весь
# цикл восстановления (включая semantic index_item → ML _encode), поэтому его
# батч тоже обязан быть капнут ДО захвата lock — зеркально archive_items.
_MAX_UNARCHIVE_BATCH = 100      # макс. item_ids за один unarchive_items()
# wave-25 (B1-c): защита от unbounded-load archive.ndjson на каждый list/stats/unarchive.
_MAX_ARCHIVE_LOAD = 50_000      # выше — warn + truncate (защита памяти)


# Поля HistoryItem, которые принимает StateStore.add_history_item (кроме text).
_RESTORABLE_FIELDS = (
    "paste_status", "source_text", "translated_text", "translation_mode", "source_lang",
    "target_lang", "translation_status", "translation_engine", "chat_id", "message_id",
    "cleaned_text", "llm_applied", "llm_latency_ms", "diarization", "audio_duration_sec",
    "confidence", "emotion", "word_timestamps", "speaker_turns", "tags", "favorite",
    "audio_path", "is_protected", "reasoning", "action_items", "decisions", "questions",
    "privacy_mode",
)
_RESTORE_DEFAULTS = {
    "paste_status": "failed", "translation_mode": "off", "translation_status": "not_requested",
}


def _restorable_fields(restore_dict: dict) -> dict:
    """Известные поля архивной записи для add_history_item (G3-MEM-04)."""
    out = {k: restore_dict[k] for k in _RESTORABLE_FIELDS if k in restore_dict}
    for key, default in _RESTORE_DEFAULTS.items():
        out.setdefault(key, default)
    return out


@dataclass
class ArchiveResult:
    """Результат операции архивирования."""

    archived_count: int
    archive_path: str
    size_mb: float
    # Follow-up #2229 F6: id, чей эмбеддинг не удалён из semantic-индекса надёжно
    # (вернётся после рестарта). Пусто — побочные эффекты полные.
    incomplete_ids: list[str] = field(default_factory=list)
    # semantic_index_cleanup_failed (сбой эмбеддинга) | cascade_cleanup_failed (прочие шаги).
    incomplete_reason: str = ""


class ArchiveManager:
    """Управление архивным хранилищем записей истории.

    Архив хранится в {data_dir}/archive/archive.ndjson отдельно от активной
    истории. Удалённые из активной истории записи могут быть восстановлены.
    """

    def __init__(
        self,
        store: Any,
        semantic_searcher: Any | None = None,
        transcript_versioner: Any | None = None,
        settings_get: Any | None = None,
    ) -> None:
        self._store = store
        self._semantic_searcher = semantic_searcher
        self._transcript_versioner = transcript_versioner  # W1259
        # settings_get(key, default) → runtime settings lookup (privacy_mode_enabled gate).
        self._settings_get = settings_get or (lambda k, d: d)
        data_dir = Path(getattr(store, "data_dir", "."))
        self._archive_dir = data_dir / _ARCHIVE_SUBDIR
        self._archive_path = self._archive_dir / _ARCHIVE_FILE
        self._lock_path = self._archive_dir / _ARCHIVE_LOCK_FILE
        self._lock = threading.Lock()
        # A5.2a: guard plaintext archive при Encryption ON. Конструирование НЕ
        # создаёт storage, но backend assembly завершается (archive_items /
        # unarchive_items откажут; explicit purge остаётся разрешён).
        self._encryption_policy_read = store_policy_reader(store)
        if not policy_blocks(self._encryption_policy_read):
            self._archive_dir.mkdir(parents=True, exist_ok=True)
            self._archive_path.touch(exist_ok=True)
            self._lock_path.touch(exist_ok=True)
        # wave-25 (B1-a): purge-epoch счётчик для закрытия TOCTOU-окна между
        # снимком активной истории и записью в архив. Инкрементируется в clear_all()
        # (privacy-purge). archive_items() снимает значение ДО захвата store-flock и
        # перепроверяет ПОСЛЕ — если purge произошёл, операция отменяется, иначе
        # purge-followed-by-archive воскресил бы PII-записи. Защищён _epoch_lock,
        # т.к. clear_all() и archive_items() могут гонять из разных потоков.
        self._epoch_lock = threading.Lock()
        self._purge_epoch = 0
        # Окно privacy-purge (begin_purge..end_purge): archive/unarchive, взявшие epoch уже ПОСЛЕ begin_purge,
        # по одному epoch неотличимы от обычных — отказывает им этот флаг. Меняется под _epoch_lock.
        self._purge_active = False
        # K13-A (R-06): id записей архива, УЖЕ восстановленных в активную историю, но чья строка осталась в
        # archive.ndjson из-за сбоя перезаписи. Повторный unarchive не создаёт дубль, а только дочищает архив.
        # Хранит только id (не текст); меняется под self._lock; сбрасывается в clear_all().
        self._restored_pending_removal: set[str] = set()
        # Late-injection: RecordingChainManager для каскадной очистки ghost item_ids (W1253 RC-3).
        self._recording_chain_mgr = None

    def _current_epoch(self) -> int:
        """Текущее значение purge-epoch (thread-safe чтение)."""
        with self._epoch_lock:
            return self._purge_epoch

    def begin_purge(self) -> None:
        """Сигнал о начале privacy-purge: инкремент purge-epoch ДО первого разрушающего шага.

        K13-A (R-04): clear_all() — единственное место, меняющее epoch, а он вызывается на шаге 5 purge,
        уже ПОСЛЕ ``semantic_searcher.purge_all()``. Конкурентный unarchive_items, успевший восстановить
        записи и индексировать их между этими шагами, воскрешал бы эмбеддинги. Ранний инкремент заставляет
        его re-check остановить индексацию и (если lock ещё не взят) отменить восстановление.
        Операции, начатые уже после вызова, отклоняет флаг окна до ``end_purge()``, который вызывающий
        обязан выполнить в ``finally`` при любом исходе purge.
        """
        with self._epoch_lock:
            self._purge_epoch += 1
            self._purge_active = True

    def end_purge(self) -> None:
        """Конец окна privacy-purge (успех, неполный результат или исключение).

        Epoch поднимается ещё раз: операция, взявшая снимок внутри окна, но получившая locks уже после
        его закрытия, тоже отменяется.
        """
        with self._epoch_lock:
            self._purge_epoch += 1
            self._purge_active = False

    def _purge_conflicts(self, epoch_before: int) -> bool:
        """True — идёт privacy-purge или он прошёл после снимка ``epoch_before``."""
        with self._epoch_lock:
            active = self._purge_active
        return active or self._current_epoch() != epoch_before

    # ------------------------------------------------------------------
    # Внутренние хелперы
    # ------------------------------------------------------------------

    def _read_archive(self) -> list[dict[str, Any]]:
        """Загружает записи архива.

        wave-25 (B1-c): на каждый list/stats/unarchive вызов мы парсим весь
        archive.ndjson. На раздутом архиве это unbounded-память. Жёстко обрезаем
        при _MAX_ARCHIVE_LOAD (warn + truncate), чтобы один гигантский файл не
        исчерпал RAM бэкенда.
        """
        items: list[dict[str, Any]] = []
        truncated = False
        try:
            for line in self._archive_path.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                    if isinstance(obj, dict) and obj.get("id"):
                        items.append(obj)
                        if len(items) >= _MAX_ARCHIVE_LOAD:
                            truncated = True
                            break
                except json.JSONDecodeError:
                    continue
        except Exception as exc:
            logger.warning("Не удалось прочитать архив: %s", exc)
        if truncated:
            logger.warning(
                "archive: загружено %d записей (достигнут предел %d) — список усечён; "
                "архив следует уплотнить/проредить",
                len(items),
                _MAX_ARCHIVE_LOAD,
            )
        return items

    def _append_ndjson(self, path: Path, payload: dict[str, Any]) -> None:
        """Атомарный append JSON-строки с cross-process flock на sibling lock file."""
        with self._lock_path.open("a", encoding="utf-8") as lock_f:
            fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
            try:
                # O_NOFOLLOW: подложенный симлинк на сам archive.ndjson не должен уводить дозапись
                # в чужой файл (ревью Opus #2306, P3); новый файл — сразу 0600.
                fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
                with os.fdopen(fd, "a", encoding="utf-8") as fh:
                    fh.write(json.dumps(payload, ensure_ascii=False) + "\n")
            finally:
                fcntl.flock(lock_f.fileno(), fcntl.LOCK_UN)

    def _rewrite_archive(self, items: "list[dict[str, Any] | str | bytes]") -> None:
        """Перезаписывает файл архива атомарно через tmp-файл с cross-process flock.

        K13-A: элемент — dict (сериализуется), либо готовая строка NDJSON (str/bytes) — сырые строки
        архива, которые мы не смогли разобрать, сохраняются как есть, без пересериализации.
        """
        lines: list[str | bytes] = []
        for item in items:
            if isinstance(item, dict):
                lines.append(json.dumps(item, ensure_ascii=False) + "\n")
            else:
                lines.append(item)
        with self._lock_path.open("a", encoding="utf-8") as lock_f:
            fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
            try:
                self._write_archive_atomic(lines)
            finally:
                fcntl.flock(lock_f.fileno(), fcntl.LOCK_UN)

    # ------------------------------------------------------------------
    # Публичный API
    # ------------------------------------------------------------------

    def clear_all(self) -> int:
        """Полностью очищает архив (privacy-purge / wipe-all).

        Перезаписывает archive.ndjson пустым файлом под cross-process flock,
        гарантируя что НИ ОДНОГО транскрипта не остаётся на диске.

        Используется ТОЛЬКО из handle_purge_all_data. Не вызывать из других мест.

        Returns:
            Количество удалённых архивных записей (до очистки).
        """
        # wave-25 (B1-a): инкремент purge-epoch ДО любой работы. archive_items(),
        # снявший старое значение и ещё не дошедший до записи, перепроверит epoch
        # под store-flock, увидит расхождение и отменит запись — закрывает TOCTOU,
        # при котором purge-followed-by-archive воскресил бы PII в archive.ndjson.
        with self._epoch_lock:
            self._purge_epoch += 1
        with self._lock:
            # A5.2a: explicit owner purge не блокируется Encryption ON и должен
            # работать даже если конструктор при ON не создавал storage.
            self._archive_dir.mkdir(parents=True, exist_ok=True)
            archived_before = len(self._read_archive())
            with self._lock_path.open("a", encoding="utf-8") as lock_f:
                fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
                try:
                    # Truncate to empty via atomic unique-tmp replace
                    self._write_archive_atomic()
                finally:
                    fcntl.flock(lock_f.fileno(), fcntl.LOCK_UN)
            # Архив пуст: ожидающие дочистки id больше не относятся ни к одной строке.
            self._restored_pending_removal.clear()
        return archived_before

    def _sweep_orphan_tmps(self) -> int:
        """Удаляет осиротевшие ``.archive_*.tmp`` и legacy ``archive.ndjson.tmp`` рядом с архивом.

        Краш между mkstemp и replace оставлял файл с ПОЛНЫМ текстом архива, который не удаляли ни
        следующая запись, ни privacy-purge (ревью Opus #2306, P2). unlink не следует по симлинку.
        Вызывать только под flock (см. ``_write_archive_atomic``).
        """
        parent = self._archive_path.parent
        removed = 0
        try:
            candidates = list(parent.glob(".archive_*.tmp"))
            candidates.append(parent / (self._archive_path.name + ".tmp"))
        except OSError:
            return 0
        for tmp in candidates:
            try:
                os.unlink(tmp)
                removed += 1
            except FileNotFoundError:
                continue
            except OSError as exc:
                logger.warning("archive: не удалось удалить осиротевший tmp %s: %s", tmp.name, exc)
        return removed

    def _write_archive_atomic(self, lines: "list[str | bytes] | None" = None) -> None:
        """Атомарно записать archive.ndjson через УНИКАЛЬНЫЙ временный файл рядом (mkstemp, 0600).

        Фиксированное имя ``archive.ndjson.tmp`` позволяло заранее подложить симлинк: ``open("w")``
        шёл по нему и перезаписывал чужой файл, а ``replace`` превращал сам архив в симлинк.
        mkstemp создаёт файл с O_EXCL и правами 0600 и не следует по подложенным именам.

        Метод (а не функция модуля) намеренно пишет ``self._archive_path``: аудит purge-покрытия
        засчитывает очистку ``archive.ndjson`` только по _write*-методу, чей replace видит этот атрибут.
        """
        # Вызывается ТОЛЬКО под cross-process flock: сирота прошлого процесса (kill -9/питание между
        # mkstemp и replace) не может быть живым tmp соседнего писателя — их мы не заденем.
        self._sweep_orphan_tmps()
        fd, tmp_name = tempfile.mkstemp(
            dir=str(self._archive_path.parent), prefix=".archive_", suffix=".tmp"
        )
        try:
            # Бинарная запись: сырые строки (bytes) K13-A должны лечь на диск байт-в-байт.
            with os.fdopen(fd, "wb") as fh:
                for line in lines or ():
                    fh.write(line if isinstance(line, bytes) else line.encode("utf-8"))
            os.replace(tmp_name, self._archive_path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise

    def _store_supports_atomic_archive(self, store: Any) -> bool:
        """Проверяет, что store предоставляет unlocked-API StateStore для атомарного пути.

        Реальный StateStore выставляет `_lock()` (fcntl.flock, сериализующий ВСЕ
        записи истории), `_load_active_items_unlocked()`, статический `_append_ndjson`
        и `tombstones_path`.  Тестовые двойники (FakeStore) их не имеют — для них
        используется устаревший per-item fallback через публичный API.
        """
        return (
            hasattr(store, "_lock")
            and hasattr(store, "_load_active_items_unlocked")
            and hasattr(store, "_append_ndjson")
            and hasattr(store, "tombstones_path")
        )

    def _archive_side_effects(self, clean_id: str) -> list[str]:
        """Побочные эффекты после удаления записи из активной истории.

        Каскадная очистка версий транскрипта, semantic-индекса и цепочек записей.
        Любая ошибка здесь не должна прерывать архивирование (data-loss было бы
        хуже, чем рассинхрон вторичных индексов) — поэтому всё в try/except.

        Возвращает имена упавших шагов (``versions`` / ``semantic`` /
        ``recording_chain``); пустой список — каскад полный. Непустой — вызывающий
        помечает результат неполным (эмбеддинг мог не удалиться надёжно, в т.ч.
        SnapshotNotPersistedError; ghost-ссылки в цепочках; версии с текстом).
        """
        failed: list[str] = []
        if self._transcript_versioner is not None:
            try:
                self._transcript_versioner.purge_versions_for_item(clean_id)
            except Exception:
                failed.append("versions")
                logger.exception("archive_items: версии id=%s", clean_id)
        if self._semantic_searcher is not None:
            try:
                self._semantic_searcher.remove_item(clean_id)
            except Exception as exc:
                failed.append("semantic")
                logger.warning(
                    "archive_items: не удалось удалить %s из semantic index: %s",
                    clean_id, exc,
                )
        # Каскадное удаление ghost item_id из цепочек (W1253 RC-3). Без try ошибка
        # цепочек вылетала из archive_items после tombstone: часть записей уже в
        # архиве, остальные нет, а вызывающий получал «отказ».
        if self._recording_chain_mgr is not None:
            try:
                self._recording_chain_mgr.remove_item_from_all_chains(clean_id)
            except Exception:
                failed.append("recording_chain")
                logger.exception("archive_items: цепочки id=%s", clean_id)
        return failed

    def _validate_archive_ids(
        self,
        item_ids: list[str],
        *,
        max_batch: int = _MAX_ARCHIVE_BATCH,
    ) -> list[str] | dict[str, Any]:
        """Валидирует item_ids ДО захвата store-flock (wave-25 B1-b).

        Lock starvation fix: раньше итерация по item_ids (включая мусорные/гигантские
        списки) шла ВНУТРИ store._lock() — межпроцессной fcntl.flock, сериализующей
        ВСЕ записи/компактирование истории. Огромный список держал бы lock сколь угодно
        долго. Теперь все id чистятся и проверяются заранее; flock держится только на
        ограниченный (≤ ``max_batch``) валидный набор.

        ``max_batch``: archive_items → ``_MAX_ARCHIVE_BATCH`` (default);
        unarchive_items → ``_MAX_UNARCHIVE_BATCH`` — тот же паттерн, т.к. unarchive
        дополнительно держит lock на semantic ML-индексацию.

        Отклоняем не-строки, пустые после strip, длиннее _MAX_ITEM_ID_LEN. Если число
        валидных id превышает ``max_batch`` — возвращаем ошибку (батч слишком велик).

        Returns:
            Список очищенных id (с сохранением порядка, без дубликатов) ИЛИ
            dict с ok=False и reason при превышении лимита.
        """
        clean_ids: list[str] = []
        seen: set[str] = set()
        for raw in item_ids:
            if not isinstance(raw, str):
                # Молча пропускаем не-строки (мусор), чтобы не держать lock на них.
                continue
            clean = raw.strip()
            if not clean or len(clean) > _MAX_ITEM_ID_LEN:
                continue
            if clean in seen:
                continue
            seen.add(clean)
            clean_ids.append(clean)
        if len(clean_ids) > max_batch:
            return {
                "ok": False,
                "reason": "too_many_ids",
                "max": max_batch,
                "got": len(clean_ids),
            }
        return clean_ids

    def archive_items(
        self, item_ids: list[str], store: Any | None = None
    ) -> ArchiveResult | dict[str, Any]:
        """Перемещает записи из активной истории в архив.

        W1768 (data-loss race fix): чтение активной записи, дозапись в архив и
        tombstone-удаление выполняются под ОДНИМ захватом `store._lock()` —
        той же межпроцессной fcntl.flock, что сериализует все записи/компактирование
        истории.  Раньше read (`get_history_item_by_id`) и delete
        (`delete_history_item`) были отдельными locked-операциями: конкурентная
        запись или `compact()` между ними могла потерять или продублировать записи
        (TOCTOU).  Архив дописывается ВНУТРИ этого lock через `_append_ndjson` —
        если он упадёт, tombstone не пишется и запись остаётся в активной истории
        (fail-safe: дублирование лучше потери).

        Внимание: `store._lock()` — fcntl.flock и НЕ реентрантна (повторный
        `LOCK_EX` на втором file-description из этого же процесса заблокируется
        навсегда).  Поэтому внутри lock используются ТОЛЬКО `_unlocked`-внутренности
        StateStore, а не публичные `get_history_item_by_id` / `delete_history_item`,
        которые сами захватывают `_lock()`.

        wave-25 (B1-a/b): item_ids валидируются и кэпируются (≤ _MAX_ARCHIVE_BATCH)
        ДО захвата lock (bounded flock-hold). purge-epoch снимается ДО store-flock и
        перепроверяется ПОСЛЕ его захвата — если конкурентный privacy-purge произошёл
        в окне, операция отменяется (purge-followed-by-archive воскресил бы PII).

        Args:
            item_ids: Список ID записей для архивирования.
            store: StateStore (по умолчанию используется self._store).

        Returns:
            ArchiveResult при успехе; либо dict с ok=False и reason при
            переполнении батча (too_many_ids) или гонке с purge (purge_in_progress).
        """
        _store = store if store is not None else self._store
        # A5.2a: archive создаёт plaintext-копию истории. При Encryption ON
        # отказ до любых append/rewrite; tombstones не трогаются.
        if policy_blocks(self._encryption_policy_read):
            logger.warning(
                "archive_items: history encryption on — plaintext archive refused (%s)",
                _ENC_OP_UNAVAILABLE,
            )
            return {"ok": False, "reason": _ENC_OP_UNAVAILABLE}
        if not item_ids:
            return ArchiveResult(
                archived_count=0,
                archive_path=str(self._archive_path),
                size_mb=0.0,
            )

        # wave-25 (B1-b): валидация + кэп ДО любого lock — flock-hold ограничен.
        validated = self._validate_archive_ids(item_ids)
        if isinstance(validated, dict):
            return validated  # too_many_ids
        if not validated:
            return ArchiveResult(
                archived_count=0,
                archive_path=str(self._archive_path),
                size_mb=0.0,
            )

        # wave-25 (B1-a): снимок purge-epoch ДО захвата store-flock.
        epoch_before = self._current_epoch()

        archived_count = 0
        incomplete_ids: list[str] = []
        semantic_failed = False
        # self._lock сериализует архивные операции (archive/unarchive/list) внутри процесса.
        with self._lock:
            if self._store_supports_atomic_archive(_store):
                # Атомарный путь: весь read-modify-delete под единым store._lock()
                # (межпроцессная fcntl.flock). Снимок активных записей берётся один
                # раз, чтобы конкурентный compact() не вклинился между чтениями.
                with _store._lock():
                    # A5.2a: OFF→ON через второй StateStore до захвата store-lock —
                    # повторная проверка блокирует plaintext sink.
                    if policy_blocks(self._encryption_policy_read):
                        logger.warning(
                            "archive_items: encryption включён до lock — "
                            "plaintext archive refused (%s)",
                            _ENC_OP_UNAVAILABLE,
                        )
                        return {"ok": False, "reason": _ENC_OP_UNAVAILABLE}
                    # wave-25 (B1-a): перепроверяем epoch ПОД store-flock. Если purge
                    # инкрементировал его в окне между снимком и захватом (или ещё идёт) —
                    # отменяем, иначе только что очищенный архив получил бы PII обратно.
                    if self._purge_conflicts(epoch_before):
                        logger.warning(
                            "archive_items: обнаружен конкурентный purge (epoch %d→%d) — отмена",
                            epoch_before, self._current_epoch(),
                        )
                        return {"ok": False, "reason": "purge_in_progress"}
                    active_by_id = {
                        item.id: item
                        for item in _store._load_active_items_unlocked()
                    }
                    for clean_id in validated:
                        item = active_by_id.get(clean_id)
                        if item is None:
                            logger.debug("archive_items: запись не найдена id=%s", clean_id)
                            continue
                        item_dict = item.to_dict() if hasattr(item, "to_dict") else item
                        item_dict = dict(item_dict)
                        item_dict["archived_at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
                        # Сначала дозапись в архив (отдельный sibling-flock на архивном
                        # файле — другой файл, конфликта с store._lock нет). Только если
                        # архивная запись прошла — пишем tombstone (фиксируем удаление).
                        self._append_ndjson(self._archive_path, item_dict)
                        # Новая строка архива ещё не восстанавливалась: старая пометка «ждёт дочистки»
                        # выбросила бы её без восстановления (дубль старой строки лучше потери новой).
                        self._restored_pending_removal.discard(clean_id)
                        _store._append_ndjson(_store.tombstones_path, {"id": clean_id})
                        archived_count += 1
                        # Снимаем из снимка, чтобы повторный id в item_ids не дублировался.
                        active_by_id.pop(clean_id, None)
                        failed = self._archive_side_effects(clean_id)
                        if failed:
                            incomplete_ids.append(clean_id)
                            semantic_failed = semantic_failed or "semantic" in failed
            else:
                # Fallback для тестовых двойников без unlocked-API StateStore.
                # wave-25 (B1-a): epoch-перепроверка и здесь (purge мог пройти между
                # снимком и началом работы); store-flock в этой ветке нет.
                # A5.2a: повторная policy-проверка симметрично atomic-ветке.
                if policy_blocks(self._encryption_policy_read):
                    return {"ok": False, "reason": _ENC_OP_UNAVAILABLE}
                if self._purge_conflicts(epoch_before):
                    logger.warning(
                        "archive_items: обнаружен конкурентный purge (epoch %d→%d) — отмена",
                        epoch_before, self._current_epoch(),
                    )
                    return {"ok": False, "reason": "purge_in_progress"}
                for clean_id in validated:
                    item = _store.get_history_item_by_id(clean_id)
                    if item is None:
                        logger.debug("archive_items: запись не найдена id=%s", clean_id)
                        continue
                    item_dict = item.to_dict() if hasattr(item, "to_dict") else item
                    item_dict = dict(item_dict)
                    item_dict["archived_at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
                    self._append_ndjson(self._archive_path, item_dict)
                    self._restored_pending_removal.discard(clean_id)
                    _store.delete_history_item(clean_id)
                    archived_count += 1
                    failed = self._archive_side_effects(clean_id)
                    if failed:
                        incomplete_ids.append(clean_id)
                        semantic_failed = semantic_failed or "semantic" in failed

        size_bytes = self._archive_path.stat().st_size if self._archive_path.exists() else 0
        return ArchiveResult(
            archived_count=archived_count,
            archive_path=str(self._archive_path),
            size_mb=round(size_bytes / (1024 * 1024), 3),
            incomplete_ids=incomplete_ids,
            incomplete_reason=(
                "" if not incomplete_ids
                else "semantic_index_cleanup_failed" if semantic_failed
                else "cascade_cleanup_failed"
            ),
        )

    def unarchive_items(self, item_ids: list[str], store: Any | None = None) -> dict[str, Any]:
        """Восстанавливает записи из архива обратно в активную историю.

        wave-33 (B2): зеркалит purge-epoch проверку из archive_items.
        Без этой проверки конкурентный purge_all_data между чтением архива и
        записью в активную историю мог бы воскресить только что очищенные PII-записи.
        Снимок epoch берётся ДО захвата self._lock; перепроверка — внутри.

        Args:
            item_ids: Список ID записей для восстановления.
            store: StateStore (по умолчанию используется self._store).

        Returns:
            Словарь с ключами unarchived_count, not_found, restored_ids, failed_ids, complete
            (+ reason="restore_failed" при сбое восстановления отдельных записей;
            reason="archive_rewrite_failed" + complete=False, если записи восстановлены, но перезапись
            архива не удалась — строки остались в архиве, повтор их не дублирует;
            semantic_cleanup_failed_ids + complete=False (reason="semantic_cleanup_failed", если других причин
            нет) — purge прошёл во время индексации, а эмбеддинг уже стёртой записи убрать не удалось).
            Ошибка чтения архива — ok=False, reason="archive_read_failed" (архив не изменён).
            Файл архива читается байтами построчно (без усечения ``_MAX_ARCHIVE_LOAD``); нераспознанные
            строки сохраняются как есть; перезапись — только если хотя бы одна запись ушла из архива.
            При обнаружении конкурентного purge возвращает ok=False, reason=purge_in_progress.
            При превышении ``_MAX_UNARCHIVE_BATCH`` — ok=False, reason=too_many_ids
            (проверка ДО захвата store-flock).

        MAJOR (adversarial review): item_ids валидируются/капятся ДО store-flock;
        semantic ``index_item`` (синхронный ML ``_encode``) выполняется ПОСЛЕ
        отпускания lock с re-check purge-epoch, чтобы не держать глобальный
        history.lock на ML-путь.
        """
        _store = store if store is not None else self._store
        # A5.2a: unarchive возвращает plaintext-записи в активную историю и
        # rewrite'ит archive.ndjson. При Encryption ON — отказ.
        if policy_blocks(self._encryption_policy_read):
            logger.warning(
                "unarchive_items: history encryption on — plaintext unarchive refused (%s)",
                _ENC_OP_UNAVAILABLE,
            )
            return {"ok": False, "reason": _ENC_OP_UNAVAILABLE}
        # MAJOR (adversarial review, 2026-09-26): валидация + кап ДО store-flock
        # (зеркально archive_items). Без капа цикл восстановления держал бы
        # межпроцессный history.lock на весь список до _MAX_ARCHIVE_LOAD.
        validated = self._validate_archive_ids(
            item_ids, max_batch=_MAX_UNARCHIVE_BATCH
        )
        if isinstance(validated, dict):
            return validated
        if not validated:
            return {
                "unarchived_count": 0, "not_found": [], "restored_ids": [], "failed_ids": [],
                "semantic_cleanup_failed_ids": [], "complete": True,
            }
        ids_set = set(validated)

        # wave-33 (B2): снимок purge-epoch ДО захвата self._lock.
        epoch_before = self._current_epoch()

        unarchived_count = 0
        restored_ids: list[str] = []  # id записей АРХИВА, реально восстановленных (карта ревью dots 26.11)
        failed_ids: list[str] = []    # восстановление упало — запись осталась в архиве
        not_found: list[str] = []
        # MAJOR: semantic index_item (синхронный ML _encode) выносится ИЗ-ПОД
        # store-flock. Копим успешно восстановленные записи, индексируем после
        # отпускания lock с re-check purge-epoch.
        to_index: list[tuple[str, str]] = []
        rewrite_failed = False
        # id в semantic-индексе, чей эмбеддинг не удалось убрать после purge, прошедшего во время индексации.
        semantic_cleanup_failed: list[str] = []

        store_lock_factory = getattr(_store, "_lock", None)
        store_lock_ctx = (
            store_lock_factory() if callable(store_lock_factory) else nullcontext()
        )
        # A5.2a (MAJOR-1): policy перепроверяется ПОД store-flock (общий
        # lock-контракт с save_settings/archive_items atomic-веткой).
        # nullcontext — для fake-store без _lock.
        with self._lock, store_lock_ctx:
            if policy_blocks(self._encryption_policy_read):
                logger.warning(
                    "unarchive_items: encryption включён до store-lock — "
                    "plaintext unarchive refused (%s)",
                    _ENC_OP_UNAVAILABLE,
                )
                return {"ok": False, "reason": _ENC_OP_UNAVAILABLE}
            # wave-33 (B2): перепроверяем epoch под self._lock. Если конкурентный
            # purge инкрементировал его между снимком и захватом — отменяем:
            # иначе только что очищенный архив получил бы PII обратно в active.
            # То же — пока purge ещё идёт (вызов начат уже после begin_purge).
            if self._purge_conflicts(epoch_before):
                logger.warning(
                    "unarchive_items: обнаружен конкурентный purge (epoch %d→%d) — отмена",
                    epoch_before, self._current_epoch(),
                )
                return {"ok": False, "reason": "purge_in_progress"}

            # K13-A (P0-01/P0-02): НЕ через _read_archive() — он усекает список по _MAX_ARCHIVE_LOAD,
            # молча пропускает битые строки и глотает ошибки чтения, а результат шёл в полную перезапись
            # файла (потеря хвоста/нечитаемых строк/всего архива). Здесь файл читается как БАЙТЫ, каждая
            # строка разбирается отдельно; всё, что не является восстанавливаемой записью, сохраняется
            # байт-в-байт. Ошибка чтения — явный отказ ДО любых изменений.
            try:
                with self._archive_path.open("rb") as archive_fh:
                    raw_lines = archive_fh.readlines()
            except FileNotFoundError:
                raw_lines = []
            except OSError as exc:
                logger.error("unarchive_items: не удалось прочитать архив: %s", exc)
                return {"ok": False, "reason": "archive_read_failed"}

            pending_before = set(self._restored_pending_removal)
            found_ids: set[str] = set()
            kept_lines: list[bytes] = []

            for raw_line in raw_lines:
                if not raw_line.strip():
                    continue  # пустая строка не несёт данных
                item: Any = None
                try:
                    item = json.loads(raw_line)
                except (ValueError, RecursionError):
                    item = None  # битый JSON / невалидный UTF-8: сохраняем как есть
                item_id = item.get("id") if isinstance(item, dict) else None
                if not isinstance(item_id, str) or item_id not in ids_set:
                    kept_lines.append(raw_line if raw_line.endswith(b"\n") else raw_line + b"\n")
                    continue
                found_ids.add(item_id)
                if item_id in pending_before:
                    # R-06: запись уже в активной истории (прошлый вызов не смог перезаписать архив):
                    # повторно НЕ создаём, только дочищаем строку архива.
                    unarchived_count += 1
                    restored_ids.append(item_id)
                    continue
                # W1047/W1542b: восстанавливаем полный словарь без поля archived_at,
                # сохраняя ВСЕ оригинальные поля (id, ts, chat_id, message_id, llm_applied,
                # diarization, tags, favorite и т.д.). Без этого ветка add_history_item
                # роняла 10+ полей метаданных и генерировала новый UUID.
                restore_dict = {k: v for k, v in item.items() if k != "archived_at"}
                try:
                    # G3-MEM-04: id для индекса — ФАКТИЧЕСКИ созданной записи.
                    restored_id = item_id
                    if hasattr(_store, "restore_history_item_raw"):
                        # Предпочтительный путь: сохранить все поля + оригинальный id.
                        # При коллизии id со существующей активной записью store
                        # добавляет суффикс '-restored' (новый UUID не генерируется).
                        raw_result = _store.restore_history_item_raw(restore_dict)
                        if isinstance(raw_result, str) and raw_result:
                            restored_id = raw_result
                    else:
                        # Путь прода: StateStore.restore_history_item_raw не существует,
                        # поэтому запись создаётся через add_history_item с НОВЫМ id.
                        # Передаём все известные поля (теги, избранное, диаризация, …) —
                        # раньше терялись 10+ полей. ts и id add_history_item не принимает.
                        created = _store.add_history_item(
                            text=restore_dict.get("text", ""),
                            **_restorable_fields(restore_dict),
                        )
                        created_id = getattr(created, "id", None)
                        if isinstance(created_id, str) and created_id:
                            restored_id = created_id
                    unarchived_count += 1
                    restored_ids.append(item_id)
                    # Запись уже в истории: до подтверждённой перезаписи архива помечаем её как
                    # «ждёт удаления из архива» (идемпотентность повтора при сбое rewrite).
                    self._restored_pending_removal.add(item_id)
                    if self._semantic_searcher is not None:
                        restore_text = restore_dict.get("text", "")
                        if restore_text and restore_text.strip():
                            # Индексация выполняется ПОСЛЕ store-flock (ниже):
                            # index_item → синхронный ML _encode не должен
                            # держать глобальный history.lock.
                            to_index.append((restored_id, restore_text))
                except Exception as exc:
                    logger.error("Не удалось восстановить запись id=%s: %s", item_id, exc)
                    failed_ids.append(item_id)
                    kept_lines.append(raw_line if raw_line.endswith(b"\n") else raw_line + b"\n")

            not_found = sorted(ids_set - found_ids)
            # Перезапись ТОЛЬКО когда хотя бы одна строка реально ушла из архива (восстановлена
            # подтверждённо либо дочищается после прошлого сбоя). Иначе файл не трогаем вообще.
            if restored_ids:
                try:
                    self._rewrite_archive(kept_lines)
                except Exception as exc:
                    # R-06: записи уже в активной истории; строки остались в архиве. Не бросаем наружу
                    # (клиент потерял бы restored_ids и повторил вслепую) — честный неполный ответ.
                    logger.error("unarchive_items: не удалось перезаписать архив: %s", exc)
                    rewrite_failed = True
                else:
                    self._restored_pending_removal.difference_update(restored_ids)

        # Индексация ВНЕ store-flock. Re-check purge-epoch: если между отпусканием
        # lock и индексацией прошёл clear_all (epoch++), записи уже удалены —
        # индексировать нечего, иначе semantic-индекс воскресил бы PII-метаданные.
        if to_index:
            if self._current_epoch() != epoch_before:
                logger.warning(
                    "unarchive_items: purge во время индексации (epoch %d→%d) — "
                    "semantic index пропущен",
                    epoch_before, self._current_epoch(),
                )
            else:
                for item_id, restore_text in to_index:
                    # K13-A (R-04): epoch перепроверяется на КАЖДОЙ записи: индексация — синхронный ML
                    # (до 100 записей), purge может начаться посреди неё; иначе хвост воскресил бы эмбеддинги.
                    if self._current_epoch() != epoch_before:
                        logger.warning(
                            "unarchive_items: purge посреди индексации (epoch %d→%d) — "
                            "остаток semantic index пропущен",
                            epoch_before, self._current_epoch(),
                        )
                        break
                    try:
                        self._semantic_searcher.index_item(item_id, restore_text)
                    except Exception as exc:
                        logger.warning(
                            "unarchive_items: не удалось переиндексировать %s: %s",
                            item_id, exc,
                        )
                    # index_item грузит модель лениво (секунды) до своего purge-барьера: purge мог
                    # пройти целиком между проверкой выше и записью эмбеддинга — убираем его.
                    # Purge, начавшийся после этой проверки, сотрёт запись своим purge_all().
                    if self._current_epoch() != epoch_before:
                        try:
                            self._semantic_searcher.remove_item(item_id)
                        except Exception as exc:
                            # Эмбеддинг записи, которую purge уже стёр, остался в индексе: итог не полный.
                            semantic_cleanup_failed.append(item_id)
                            logger.warning(
                                "unarchive_items: не удалось убрать эмбеддинг %s после purge: %s",
                                item_id, exc,
                            )
                        break

        # Итог привязан к ID, а не к счётчику: клиент видит, КАКАЯ запись осталась в архиве (раньше сбой
        # одной записи не попадал ни в unarchived_count, ни в not_found).
        response: dict[str, Any] = {
            "unarchived_count": unarchived_count,
            "not_found": not_found,
            "restored_ids": restored_ids,
            "failed_ids": failed_ids,
            "semantic_cleanup_failed_ids": semantic_cleanup_failed,
            "complete": not failed_ids and not rewrite_failed and not semantic_cleanup_failed,
        }
        if semantic_cleanup_failed:
            # Низший приоритет причины: restore_failed / archive_rewrite_failed ниже перекрывают её
            # (клиенту важнее судьба записей архива), но complete=False остаётся в любом случае.
            response["reason"] = "semantic_cleanup_failed"
        if failed_ids:
            response["reason"] = "restore_failed"
        if rewrite_failed:
            # Приоритетнее restore_failed: клиенту важно НЕ повторять вслепую уже восстановленные записи
            # (повтор дочистит архив без дубля, но только в рамках этого запуска backend).
            response["reason"] = "archive_rewrite_failed"
        return response

    def list_archived(self, limit: int = 50) -> list[dict[str, Any]]:
        """Возвращает список архивированных записей (от новых к старым).

        Args:
            limit: Максимальное количество записей (1–500).

        Returns:
            Список словарей записей с полем archived_at.
        """
        safe_limit = max(1, min(limit, 500))
        with self._lock:
            items = self._read_archive()
        # Сортируем по archived_at (новые первыми)
        items_sorted = sorted(
            items,
            key=lambda x: x.get("archived_at", ""),
            reverse=True,
        )
        return items_sorted[:safe_limit]

    def get_archive_stats(self) -> dict[str, Any]:
        """Возвращает статистику архива.

        Returns:
            Словарь с ключами:
            - total_archived: общее количество архивированных записей
            - size_mb: размер файла архива в МБ
            - oldest_ts: временная метка самой старой записи (ISO8601) или None
            - newest_ts: временная метка самой новой записи (ISO8601) или None
            - archive_path: путь к файлу архива
        """
        with self._lock:
            items = self._read_archive()

        total = len(items)
        size_bytes = self._archive_path.stat().st_size if self._archive_path.exists() else 0

        oldest_ts: str | None = None
        newest_ts: str | None = None
        if items:
            timestamps = [item.get("archived_at") or item.get("ts", "") for item in items]
            timestamps = [t for t in timestamps if t]
            if timestamps:
                oldest_ts = min(timestamps)
                newest_ts = max(timestamps)

        return {
            "total_archived": total,
            "size_mb": round(size_bytes / (1024 * 1024), 3),
            "oldest_ts": oldest_ts,
            "newest_ts": newest_ts,
            "archive_path": str(self._archive_path),
        }

    # ------------------------------------------------------------------
    # IPC-обработчики
    # ------------------------------------------------------------------

    def handle_archive_items(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC-обработчик archive_items.

        wave-25: archive_items может вернуть dict ошибки (ok=False) при переполнении
        батча (too_many_ids) или гонке с privacy-purge (purge_in_progress) — в этом
        случае прокидываем dict как есть; иначе нормализуем ArchiveResult в dict.

        wave-33 (B3): в режиме privacy_mode архивирование запрещено — оно перемещало
        бы PII-записи в archive.ndjson, скрывая их от handle_purge_all_data.
        """
        # wave-33 (B3): privacy gate — не архивировать в режиме приватности.
        # FIXED: was checking params.get("privacy_mode") which is never injected;
        # use runtime settings lookup instead (same pattern as all other gates).
        if self._settings_get("privacy_mode_enabled", False):
            return {"ok": False, "reason": "privacy_mode_enabled"}

        raw_ids = params.get("item_ids", [])
        if not isinstance(raw_ids, list):
            raise ValueError("Параметр item_ids должен быть списком")
        result = self.archive_items(item_ids=raw_ids)
        if isinstance(result, dict):
            return result  # {"ok": False, "reason": ...}
        response: dict[str, Any] = {
            "archived_count": result.archived_count,
            "archive_path": result.archive_path,
            "size_mb": result.size_mb,
        }
        if result.incomplete_ids:
            # Follow-up #2229 F6: записи в архиве, но вторичные индексы очищены не
            # полностью (эмбеддинги могут вернуться, ghost-ссылки в цепочках…).
            response.update(complete=False,
                            reason=result.incomplete_reason or "cascade_cleanup_failed",
                            incomplete_ids=list(result.incomplete_ids))
        return response

    def handle_unarchive_items(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC-обработчик unarchive_items.

        Privacy gate (Antigravity audit wave-1770): unarchiving during privacy mode
        would move old PII-bearing records back into the active store, breaking
        session isolation. Blocked symmetrically with handle_archive_items.
        """
        if self._settings_get("privacy_mode_enabled", False):
            return {"ok": False, "reason": "privacy_mode_enabled"}
        raw_ids = params.get("item_ids", [])
        if not isinstance(raw_ids, list):
            raise ValueError("Параметр item_ids должен быть списком")
        return self.unarchive_items(item_ids=raw_ids)

    def handle_list_archived(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC-обработчик list_archived.

        Privacy gate (wave-1770 HIGH): returns archived items including transcript
        text and translated_text — must be blocked in privacy mode.
        """
        if self._settings_get("privacy_mode_enabled", False):
            return {"items": [], "total": 0, "reason": "privacy_mode_active"}
        limit = int(params.get("limit", 50))
        items = self.list_archived(limit=limit)
        return {"items": items, "total": len(items)}

    def handle_get_archive_stats(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC-обработчик get_archive_stats.

        Privacy gate (wave-1770 HIGH): archive stats expose item count/timing
        which reveals recording activity patterns in privacy mode.
        """
        if self._settings_get("privacy_mode_enabled", False):
            return {
                "total_archived": 0,
                "archive_size_mb": 0.0,
                "oldest_ts": None,
                "newest_ts": None,
                "reason": "privacy_mode_active",
            }
        return self.get_archive_stats()
