"""Поздний STT-результат записи, начатой до purge, не воскрешает данные.

Было (замечание гейта #2445–#2447): purge поднимал ``terminal_cache_epoch``
только на последнем шаге и только для replay-кэша. Хвост остановки, у
которого STT шёл во время purge, после purge всё равно писал транскрипт в
history (``_stop_recording_phase_e``) и отдавал текст клиенту на вставку:
стёртая пользователем запись появлялась снова.

Контракт:
  * purge поднимает epoch ДО первого разрушающего шага истории;
  * phase E сверяет epoch поколения с текущим под ``_persist_lock`` и при
    несовпадении не пишет history, не отдаёт текст и стирает spill;
  * запись без purge сохраняется как раньше (контроль).

Синтетический звук, временный каталог, без микрофона и сети.
"""
from __future__ import annotations

import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
TESTS_ROOT = Path(__file__).resolve().parent
for import_root in (PROJECT_ROOT, TESTS_ROOT):
    if str(import_root) not in sys.path:
        sys.path.insert(0, str(import_root))

from backend.history_service import HistoryService  # noqa: E402
from backend.recording_core_service import RecordingCoreService  # noqa: E402
from test_recording_stop_gate import (  # noqa: E402
    _CountingRecorder,
    _make_service,
)


class LateSttAfterPurgeTest(unittest.TestCase):
    def setUp(self) -> None:
        # E02: профиль без settings.json = неизвестная политика, и purge спрашивает,
        # есть ли ключ; неотвеченная проба = отказ. Модель теста: ключа нет.
        key_probe = patch("backend.crypto_keystore.history_key_present", return_value=False)
        key_probe.start()
        self.addCleanup(key_probe.stop)
        tmp_ctx = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(tmp_ctx.cleanup)
        self.recorder = _CountingRecorder()
        self.core: RecordingCoreService = _make_service(
            Path(tmp_ctx.name) / "core",
            recorder=self.recorder,
            settings_overrides={"recording_spill_enabled": True},
        )
        self.addCleanup(self.core.close_background_workers)
        self.history = HistoryService(
            store=self.core.store, recording_core=self.core
        )

    def _history_count(self) -> int:
        items, _ = self.core.store.get_history_page(None, 100)
        return len(items)

    def _start(self) -> dict:
        started = self.core.handle_start_recording({"source": "dictation"})
        spill = self.core._active_spill
        self.assertIsNotNone(spill, "spill не открыт")
        # Фейковый рекордер звук не пишет — дописываем синтетический чанк сами.
        spill.append(np.full(1600, 0.2, dtype=np.float32))
        return started

    def _rescue_files(self) -> list[Path]:
        rescue = Path(self.core._rescue_dir)
        return [p for p in rescue.iterdir() if p.is_file()] if rescue.exists() else []

    def _stop_with_purge_during_stt(
        self, *, purge: bool, refuse: bool = False
    ) -> dict:
        started = self._start()
        entered = threading.Event()
        release = threading.Event()
        result: dict = {}
        errors: list[BaseException] = []
        original_phase_b = self.core._stop_recording_phase_b

        def _blocked_phase_b(*args, **kwargs):
            entered.set()
            if not release.wait(timeout=3.0):
                raise TimeoutError("тест не отпустил phase B")
            return original_phase_b(*args, **kwargs)

        def _stop() -> None:
            try:
                result.update(self.core.handle_stop_recording(
                    {"generation_token": started["generation_token"]}
                ))
            except BaseException as exc:  # pragma: no cover - диагностика
                errors.append(exc)

        with patch.object(
            self.core, "_stop_recording_phase_b", side_effect=_blocked_phase_b
        ):
            thread = threading.Thread(target=_stop, daemon=True)
            thread.start()
            self.assertTrue(entered.wait(timeout=2.0))
            if refuse:
                refusal = {"ok": False, "error": "preflight_failed"}
                with patch.object(
                    self.history,
                    "_purge_tombstone_history",
                    return_value=(refusal, 0),
                ):
                    refused = self.history.handle_purge_all_data({"confirm": True})
                self.assertFalse(refused["ok"], refused)
            elif purge:
                purged = self.history.handle_purge_all_data({"confirm": True})
                self.assertTrue(purged["ok"], purged)
            release.set()
            thread.join(timeout=5.0)
        self.assertFalse(thread.is_alive())
        self.assertEqual(errors, [])
        return result

    def test_stt_finished_after_purge_is_not_persisted_or_returned(self) -> None:
        result = self._stop_with_purge_during_stt(purge=True)

        self.assertEqual(self._history_count(), 0, "purge воскрешён поздним STT")
        self.assertIsNone(result.get("history_id"))
        self.assertEqual(result.get("text") or "", "")
        self.assertEqual(result.get("original_text") or "", "")
        self.assertEqual(self._rescue_files(), [], "звук пережил настоящий purge")

    def test_control_without_purge_persists_transcript(self) -> None:
        result = self._stop_with_purge_during_stt(purge=False)

        self.assertEqual(result.get("status"), "ok", result)
        self.assertTrue(result.get("history_id"))
        self.assertEqual(self._history_count(), 1)

    def test_refused_purge_keeps_dictation_audio_for_rescue(self) -> None:
        """Отказ purge после подъёма epoch: текст отброшен, но звук не теряется."""
        result = self._stop_with_purge_during_stt(purge=False, refuse=True)

        self.assertEqual(result.get("skipped"), "purged", result)
        self.assertEqual(result.get("text") or "", "")
        files = self._rescue_files()
        self.assertTrue(files, "spill стёрт, хотя purge ничего не удалил")
        self.assertTrue(any(f.stat().st_size > 0 for f in files))

    def test_corrupt_epoch_drops_text_but_keeps_audio(self) -> None:
        started = self._start()
        self.core._active_generation["terminal_cache_epoch"] = "мусор"
        result = self.core.handle_stop_recording(
            {"generation_token": started["generation_token"]}
        )

        self.assertEqual(result.get("skipped"), "purged", result)
        self.assertIsNone(result.get("history_id"))
        self.assertEqual(self._history_count(), 0)
        self.assertTrue(self._rescue_files(), "звук потерян на испорченном epoch")

    def test_purge_closes_epoch_before_wiping_history(self) -> None:
        """Иначе хвост, дописавший history между стиранием и концом purge, выживает."""
        before = self.core._terminal_cache_epoch_snapshot()
        seen: list[int] = []
        original = self.history._purge_tombstone_history

        def _spy(*args, **kwargs):
            seen.append(self.core._terminal_cache_epoch_snapshot())
            return original(*args, **kwargs)

        with patch.object(self.history, "_purge_tombstone_history", side_effect=_spy):
            self.history.handle_purge_all_data({"confirm": True})

        self.assertEqual(len(seen), 1)
        self.assertGreater(seen[0], before)


if __name__ == "__main__":
    unittest.main()
