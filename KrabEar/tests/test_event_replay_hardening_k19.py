"""K19-G1: устойчивость EventReplayManager — честный purge и компакция.

Находки (проверены на 7c823ca0, источник — K19_py_audit_error_event_bus):
  P1-03  clear() проглатывал сбой truncate → privacy-purge рапортовал успех при
         выжившем открытом тексте в event_replay.ndjson;
  P1-02  неудачная компакция оставляла закрытый дескриптор → ValueError на каждой
         следующей записи, персистенция мертва до рестарта;
  P1-01  при сбое компакции пересборка шла на КАЖДОЕ событие (I/O-шторм под
         локом в потоке эмиттера); при кольце > лимита — тоже на каждое событие;
  P2-12  несериализуемые данные портили кольцо и роняли компакцию.

Все тесты работают в tmp-каталоге, без сети, без sleep, без живых данных.
"""

from __future__ import annotations

import json
import pathlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[2]
KRABEAR_ROOT = PROJECT_ROOT / "KrabEar"
for _p in (str(PROJECT_ROOT), str(KRABEAR_ROOT)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import backend.event_replay as er  # noqa: E402
from backend.event_replay import EventReplayManager  # noqa: E402

_SECRET = "hunter2-секрет"


class _TmpDirCase(unittest.TestCase):
    def setUp(self) -> None:
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.dir = Path(td.name)
        self.path = self.dir / "events.ndjson"

    def _mgr(self, **kw) -> EventReplayManager:
        mgr = EventReplayManager(persist_path=self.path, **kw)
        self.addCleanup(mgr.close)
        return mgr

    def _file_events(self) -> list[dict]:
        text = self.path.read_text(encoding="utf-8")
        return [json.loads(ln) for ln in text.splitlines() if ln]


class _FailingTruncateHandle:
    """Обёртка над реальным дескриптором: truncate падает с EIO."""

    def __init__(self, real) -> None:
        self._real = real

    def truncate(self, *_a, **_k):
        raise OSError(5, "EIO synthetic")

    def __getattr__(self, name):
        return getattr(self._real, name)


# ---------------------------------------------------------------------------
# P1-03: clear() обязан сообщать о выжившем открытом тексте
# ---------------------------------------------------------------------------


class ClearHonestyTests(_TmpDirCase):
    def test_clear_success_zeroes_file_and_ring(self) -> None:
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"secret": _SECRET})
        mgr.clear()
        self.assertEqual(self.path.read_text(encoding="utf-8"), "")
        self.assertEqual(mgr.get_events(), [])

    def test_clear_raises_when_every_truncate_path_fails(self) -> None:
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"secret": _SECRET})
        mgr._file_handle = _FailingTruncateHandle(mgr._file_handle)
        with mock.patch.object(er.os, "truncate", side_effect=OSError(5, "EIO")):
            with self.assertRaises(OSError):
                mgr.clear()
        # кольцо в RAM очищено в любом случае, а файл честно признан грязным
        self.assertEqual(mgr._snapshot(), [])
        self.assertIn(_SECRET, self.path.read_text(encoding="utf-8"))

    def test_clear_raises_when_fallback_leaves_nonzero_file(self) -> None:
        """os.truncate «успешен», но файл не пуст — это тоже неуспех."""
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"secret": _SECRET})
        mgr._file_handle = _FailingTruncateHandle(mgr._file_handle)
        with mock.patch.object(er.os, "truncate", return_value=None):
            with self.assertRaises(OSError):
                mgr.clear()

    def test_clear_falls_back_to_path_truncate_and_stays_usable(self) -> None:
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"secret": _SECRET})
        mgr._file_handle = _FailingTruncateHandle(mgr._file_handle)
        mgr.clear()  # запасной путь os.truncate по пути файла — без исключения
        self.assertEqual(self.path.read_text(encoding="utf-8"), "")
        mgr.record_event("after", {"n": 1})
        events = self._file_events()  # без «дыры» из нулей от старого смещения
        self.assertEqual([e["type"] for e in events], ["after"])

    def test_clear_after_close_raises_when_file_cannot_be_truncated(self) -> None:
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"secret": _SECRET})
        mgr.close()
        with mock.patch.object(er.os, "truncate", side_effect=OSError(30, "EROFS")):
            with mock.patch.object(pathlib.Path, "write_text", side_effect=OSError(30, "EROFS")):
                with self.assertRaises(OSError):
                    mgr.clear()

    def test_clear_after_close_truncates_directly(self) -> None:
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"secret": _SECRET})
        mgr.close()
        mgr.clear()
        self.assertEqual(self.path.read_text(encoding="utf-8"), "")

    def test_clear_raises_when_compaction_tmp_with_cleartext_survives(self) -> None:
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"ok": 1})
        tmp = self.path.with_name(self.path.name + ".tmp")
        tmp.write_text(json.dumps({"secret": _SECRET}) + "\n", encoding="utf-8")
        with mock.patch.object(pathlib.Path, "unlink", side_effect=OSError(1, "EPERM")):
            with self.assertRaises(OSError):
                mgr.clear()

    def test_clear_removes_leftover_compaction_tmp(self) -> None:
        mgr = self._mgr(max_buffer=50)
        tmp = self.path.with_name(self.path.name + ".tmp")
        tmp.write_text(json.dumps({"secret": _SECRET}) + "\n", encoding="utf-8")
        mgr.clear()
        self.assertFalse(tmp.exists())


class PurgeCallerReportsPartialTests(unittest.TestCase):
    """Вызывающий handle_purge_all_data не рапортует успех при сбое clear()."""

    def test_purge_marks_event_replay_error_when_truncate_fails(self) -> None:
        from test_purge_cluster_w1770 import FakeStore
        from backend.history_service import HistoryService

        with tempfile.TemporaryDirectory() as tmpdir:
            replay = EventReplayManager(persist_path=Path(tmpdir) / "event_replay.ndjson")
            self.addCleanup(replay.close)
            replay.record_event("stt.result", {"text": _SECRET})
            replay._file_handle = _FailingTruncateHandle(replay._file_handle)
            svc = HistoryService(store=FakeStore(data_dir=tmpdir))
            svc._event_replay = replay
            with mock.patch.object(er.os, "truncate", side_effect=OSError(5, "EIO")):
                result = svc.handle_purge_all_data({"confirm": True})
            self.assertIn("event_replay", result["errors"])
            self.assertFalse(result["complete"])


# ---------------------------------------------------------------------------
# P1-02: сбой компакции не убивает персистенцию
# ---------------------------------------------------------------------------


class CompactionFailureRecoveryTests(_TmpDirCase):
    def test_replace_failure_does_not_break_record_event_and_recovers(self) -> None:
        mgr = self._mgr(max_buffer=100, max_file_bytes=300)
        with mock.patch.object(er.os, "replace", side_effect=OSError(13, "EACCES")):
            for i in range(12):  # заведомо за лимитом → компакция падает
                mgr.record_event("ev", {"i": i})  # не должно бросить
        self.assertFalse(mgr._file_handle is None or mgr._file_handle.closed)
        # Патч снят: новые события снова ложатся в файл на диске.
        mgr.record_event("after-failure", {"marker": True})
        mgr._file_handle.flush()
        types = [e["type"] for e in self._file_events()]
        self.assertIn("after-failure", types)

    def test_reopen_failure_after_replace_recovers_on_next_events(self) -> None:
        mgr = self._mgr(max_buffer=100, max_file_bytes=300)
        real_open = pathlib.Path.open
        state = {"fail_append": True}

        def flaky_open(self_path, mode="r", *a, **k):
            if mode == "a" and state["fail_append"]:
                state["fail_append"] = False
                raise OSError(24, "EMFILE synthetic")
            return real_open(self_path, mode, *a, **k)

        with mock.patch.object(pathlib.Path, "open", autospec=True, side_effect=flaky_open):
            for i in range(12):
                mgr.record_event("ev", {"i": i})  # компакция: replace ок, reopen упал
                if mgr._file_handle is None:
                    break
            self.assertIsNone(mgr._file_handle, "компакция должна была потерять дескриптор")
            for j in range(200):  # дальнейшие события не бросают и переоткрывают файл
                mgr.record_event("later", {"j": j})
            self.assertIsNotNone(mgr._file_handle)
        mgr._file_handle.flush()
        types = [e["type"] for e in self._file_events()]
        self.assertIn("later", types)

    def test_write_on_closed_handle_does_not_raise_and_reopens(self) -> None:
        mgr = self._mgr(max_buffer=100)
        mgr.record_event("a", {})
        mgr._file_handle.close()  # имитация ранее оставленного закрытого дескриптора
        for i in range(100):
            mgr.record_event("b", {"i": i})  # ValueError раньше вылетал наружу
        mgr._file_handle.flush()
        self.assertIn("b", [e["type"] for e in self._file_events()])

    def test_close_is_final_no_reopen_after_close(self) -> None:
        mgr = self._mgr(max_buffer=100)
        mgr.record_event("a", {})
        mgr.close()
        for i in range(200):
            mgr.record_event("b", {"i": i})
        self.assertIsNone(mgr._file_handle)
        self.assertEqual([e["type"] for e in self._file_events()], ["a"])

    def test_old_file_survives_replace_failure_intact(self) -> None:
        """Сбой replace не теряет уже записанные события (старый файл цел)."""
        mgr = self._mgr(max_buffer=100, max_file_bytes=300)
        with mock.patch.object(er.os, "replace", side_effect=OSError(13, "EACCES")):
            for i in range(12):
                mgr.record_event("ev", {"i": i})
        mgr._file_handle.flush()
        seen = [e["data"]["i"] for e in self._file_events() if e["type"] == "ev"]
        self.assertEqual(seen, list(range(12)))
        self.assertFalse(self.path.with_name(self.path.name + ".tmp").exists())


# ---------------------------------------------------------------------------
# P1-01: компакция не штормит ни при сбое, ни при кольце больше лимита
# ---------------------------------------------------------------------------


class CompactionStormTests(_TmpDirCase):
    def test_ring_larger_than_limit_compacts_to_tail_without_storm(self) -> None:
        mgr = self._mgr(max_buffer=1000, max_file_bytes=10_000)
        calls = {"n": 0}
        real = mgr._compact_file_to_buffer_locked

        def counting() -> None:
            calls["n"] += 1
            real()

        mgr._compact_file_to_buffer_locked = counting  # type: ignore[method-assign]
        total = 1000
        with mock.patch.object(er.os, "fsync"):  # скорость: durability здесь не предмет
            for i in range(total):  # ~190 Б на событие: полное кольцо (~190 КБ) >> 10 КБ
                mgr.record_event("ev", {"i": i, "pad": "x" * 100})
        mgr._file_handle.flush()
        self.assertLessEqual(self.path.stat().st_size, 10_000)
        # Раньше — пересборка на КАЖДОЕ событие после заполнения лимита (~950).
        # Теперь файл хранит хвост кольца до половины лимита, и пересборка нужна
        # лишь раз на ~половину лимита прироста.
        self.assertLessEqual(calls["n"], 60, calls)
        file_is = [e["data"]["i"] for e in self._file_events()]
        self.assertEqual(file_is[-1], total - 1, "самое свежее событие должно быть в файле")
        self.assertEqual(file_is, sorted(file_is), "порядок старые→новые сохранён")
        # Ring при этом цел: файл — хвост, а не замена кольца.
        self.assertEqual(len(mgr.get_events(limit=2000)), total)

    def test_failing_compaction_backs_off(self) -> None:
        mgr = self._mgr(max_buffer=100, max_file_bytes=500)
        with mock.patch.object(er.os, "fsync", side_effect=OSError(28, "ENOSPC")) as fs:
            for i in range(50):  # ~4 КБ данных
                mgr.record_event("ev", {"i": i})
        # Раньше — ~по одной попытке на каждое событие сверх лимита (≈45).
        self.assertLessEqual(fs.call_count, 8, fs.call_count)
        self.assertGreaterEqual(fs.call_count, 1)
        self.assertFalse(self.path.with_name(self.path.name + ".tmp").exists())

    def test_backoff_resets_after_successful_compaction(self) -> None:
        mgr = self._mgr(max_buffer=20, max_file_bytes=600)
        with mock.patch.object(er.os, "fsync", side_effect=OSError(28, "ENOSPC")):
            for i in range(40):
                mgr.record_event("ev", {"i": i})
        for i in range(400):  # диск «освободился»: компакция снова работает
            mgr.record_event("ev2", {"i": i})
        mgr._file_handle.flush()
        self.assertLessEqual(self.path.stat().st_size, 600)

    def test_oversized_event_stays_in_ring_only(self) -> None:
        mgr = self._mgr(max_buffer=50, max_file_bytes=1000)
        mgr.record_event("small", {"n": 1})
        mgr.record_event("huge", {"blob": "y" * 5000})
        mgr.record_event("small2", {"n": 2})
        mgr._file_handle.flush()
        self.assertEqual([e["type"] for e in mgr.get_events()], ["small", "huge", "small2"])
        self.assertEqual([e["type"] for e in self._file_events()], ["small", "small2"])


# ---------------------------------------------------------------------------
# P2-12: несериализуемые данные
# ---------------------------------------------------------------------------


class UnserializablePayloadTests(_TmpDirCase):
    def test_non_serializable_data_does_not_raise_or_poison_ring(self) -> None:
        mgr = self._mgr(max_buffer=50)
        mgr.record_event("t", {"p": object(), "ok": 1})  # раньше TypeError наружу
        events = mgr.get_events()
        self.assertEqual(len(events), 1)
        json.dumps(events)  # кольцо сериализуемо (IPC get_event_log не падает)
        self.assertEqual(events[0]["data"]["ok"], 1)
        mgr._file_handle.flush()
        self.assertEqual(len(self._file_events()), 1)

    def test_unserializable_circular_data_replaced_by_placeholder(self) -> None:
        mgr = self._mgr(max_buffer=50)
        loop: dict = {}
        loop["self"] = loop
        mgr.record_event("t", loop)
        events = mgr.get_events()
        self.assertEqual(events[0]["data"], {"non_serializable": True})
        json.dumps(events)

    def test_compaction_succeeds_with_unserializable_entries_in_ring(self) -> None:
        mgr = self._mgr(max_buffer=100, max_file_bytes=600)
        mgr.record_event("bad", {"p": object()})
        for i in range(60):
            mgr.record_event("ev", {"i": i})
        mgr._file_handle.flush()
        self.assertLessEqual(self.path.stat().st_size, 600)
        self.assertFalse(self.path.with_name(self.path.name + ".tmp").exists())
        self.assertEqual(self._file_events()[-1]["data"]["i"], 59)


if __name__ == "__main__":
    unittest.main()
