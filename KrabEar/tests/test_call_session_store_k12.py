"""K12-B: долговечность журнала звонков (call_session_store.py).

P1-04: append после оборванной (без LF) последней строки не должен склеивать
       новую запись с обрывком; compact не должен безвозвратно стирать битые
       строки (перед переписыванием остаётся бэкап); replay остаётся терпимым.
P2-a:  ошибка compact после успешного append не делает операцию неуспешной.
Бэкап повреждённого журнала содержит ПДн, поэтому privacy-purge обязан его стирать.

Все тесты работают в tmp-каталоге, без сети и без живых данных.
"""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend import call_session_store  # noqa: E402
from backend.call_session_store import CallSessionStore  # noqa: E402


class _TmpStoreCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.data_dir = Path(self._tmp.name)
        self.store = CallSessionStore(self.data_dir)

    def _backups(self) -> list[Path]:
        return sorted(self.data_dir.glob("call_sessions.ndjson.corrupt-*"))


class TestAppendAfterTornLine(_TmpStoreCase):
    """P1-04 (1): append обязан сначала дописать LF к оборванной строке."""

    def test_create_after_torn_tail_keeps_new_record_readable(self) -> None:
        a = self.store.create("+34600000001", "A")
        self.store.update_status(a.id, "dialing")
        torn = '{"id": "%s", "_update": true, "status": "conn' % a.id
        with self.store.sessions_path.open("a", encoding="utf-8") as fh:
            fh.write(torn)  # без завершающего LF: имитация обрыва записи

        b = self.store.create("+34600000002", "B")

        got_b = self.store.get(b.id)
        self.assertIsNotNone(got_b, "новая запись склеилась с обрывком")
        self.assertEqual(got_b.goal_text, "B")
        got_a = self.store.get(a.id)
        self.assertIsNotNone(got_a)
        self.assertEqual(got_a.status, "dialing")

    def test_update_after_torn_tail_is_applied(self) -> None:
        a = self.store.create("+34600000001", "A")
        with self.store.sessions_path.open("a", encoding="utf-8") as fh:
            fh.write('{"id": "x", "_upd')
        self.store.update_status(a.id, "dialing")
        self.assertEqual(self.store.get(a.id).status, "dialing")

    def test_torn_multibyte_tail_does_not_break_reads(self) -> None:
        a = self.store.create("+1", "A")
        with self.store.sessions_path.open("ab") as fh:
            fh.write('{"id": "x", "goal_text": "при'.encode("utf-8")[:-1])  # режем байт кириллицы
        b = self.store.create("+2", "B")
        self.assertIsNotNone(self.store.get(a.id))
        self.assertIsNotNone(self.store.get(b.id))
        self.assertEqual(len(self.store.list_sessions()), 2)

    def test_clean_file_gets_no_extra_blank_line(self) -> None:
        self.store.create("+1", "A")
        self.store.create("+2", "B")
        raw = self.store.sessions_path.read_bytes()
        self.assertTrue(raw.endswith(b"\n"))
        self.assertNotIn(b"\n\n", raw)

    def test_empty_file_gets_no_leading_newline(self) -> None:
        self.store.create("+1", "A")
        self.assertFalse(self.store.sessions_path.read_bytes().startswith(b"\n"))


class TestCompactKeepsCorruptBackup(_TmpStoreCase):
    """P1-04 (2): compact не стирает битые строки без бэкапа."""

    def test_compact_with_garbage_leaves_backup_with_original_content(self) -> None:
        x = self.store.create("+34600000003", "X")
        with self.store.sessions_path.open("a", encoding="utf-8") as fh:
            fh.write("{garbage\n")
        original = self.store.sessions_path.read_bytes()

        stats = self.store.compact()

        self.assertEqual(stats["sessions_kept"], 1)
        backups = self._backups()
        self.assertEqual(len(backups), 1, "нет бэкапа повреждённого журнала")
        self.assertEqual(backups[0].read_bytes(), original)
        self.assertIn(b"{garbage", backups[0].read_bytes())
        # сам журнал очищен от мусора, сессия читается
        self.assertNotIn(b"garbage", self.store.sessions_path.read_bytes())
        self.assertIsNotNone(self.store.get(x.id))

    def test_compact_of_clean_file_makes_no_backup(self) -> None:
        self.store.create("+1", "A")
        self.store.compact()
        self.assertEqual(self._backups(), [])

    def test_two_corrupt_compacts_do_not_overwrite_each_other(self) -> None:
        self.store.create("+1", "A")
        for _ in range(2):
            with self.store.sessions_path.open("a", encoding="utf-8") as fh:
                fh.write("{garbage\n")
            self.store.compact()
        self.assertEqual(len(self._backups()), 2)

    def test_backup_failure_refuses_to_rewrite_corrupt_journal(self) -> None:
        self.store.create("+1", "A")
        with self.store.sessions_path.open("a", encoding="utf-8") as fh:
            fh.write("{garbage\n")
        original = self.store.sessions_path.read_bytes()

        with patch.object(call_session_store.shutil, "copy2", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                self.store.compact()

        self.assertEqual(self.store.sessions_path.read_bytes(), original)

    def test_replay_still_tolerates_corrupt_lines(self) -> None:
        s = self.store.create("+1", "A")
        with self.store.sessions_path.open("a", encoding="utf-8") as fh:
            fh.write("}{NOT_VALID_JSON::\n")
        self.assertIsNotNone(self.store.get(s.id))
        self.assertEqual(len(self.store.list_sessions()), 1)


class TestPurgeRemovesCorruptBackups(_TmpStoreCase):
    """Бэкап повреждённого журнала — ПДн: delete_all (privacy-purge) обязан стереть."""

    def test_delete_all_removes_backups_and_stale_tmp(self) -> None:
        self.store.create("+34600000009", "secret goal")
        with self.store.sessions_path.open("a", encoding="utf-8") as fh:
            fh.write("{garbage\n")
        self.store.compact()
        self.assertEqual(len(self._backups()), 1)
        stale_tmp = self.data_dir / "call_sessions.ndjson.tmp"
        stale_tmp.write_text("+34600000009\n", encoding="utf-8")

        self.store.delete_all()

        self.assertEqual(self._backups(), [])
        self.assertFalse(stale_tmp.exists())
        self.assertEqual(self.store.sessions_path.read_text(encoding="utf-8"), "")

    def test_backup_stays_inside_data_dir_purge_scope(self) -> None:
        self.store.create("+1", "A")
        with self.store.sessions_path.open("a", encoding="utf-8") as fh:
            fh.write("{garbage\n")
        self.store.compact()
        for b in self._backups():
            self.assertEqual(b.parent, self.data_dir)


class TestCompactFailureDoesNotFailClose(_TmpStoreCase):
    """P2-a: сбой compact после успешного append не отменяет закрытие."""

    def _live_session(self) -> str:
        s = self.store.create("+34600000004", "G")
        self.store.update_status(s.id, "dialing")
        self.store.update_status(s.id, "connected")
        self.store.update_status(s.id, "ending")
        return s.id

    def test_mark_completed_survives_compact_oserror(self) -> None:
        sid = self._live_session()
        with patch.object(call_session_store, "_COMPACT_LINE_THRESHOLD", 0), patch.object(
            self.store, "_compact_unlocked", side_effect=OSError("no space")
        ):
            result = self.store.mark_completed(sid, "x")
        self.assertEqual(result.status, "completed")
        self.assertEqual(self.store.get(sid).status, "completed")

    def test_mark_failed_survives_compact_oserror(self) -> None:
        sid = self._live_session()
        with patch.object(call_session_store, "_COMPACT_LINE_THRESHOLD", 0), patch.object(
            self.store, "_compact_unlocked", side_effect=OSError("no space")
        ):
            result = self.store.mark_failed(sid, "x")
        self.assertEqual(result.status, "failed")
        self.assertEqual(self.store.get(sid).status, "failed")

    def test_compact_failure_is_logged_without_content(self) -> None:
        sid = self._live_session()
        with patch.object(call_session_store, "_COMPACT_LINE_THRESHOLD", 0), patch.object(
            self.store, "_compact_unlocked", side_effect=OSError("secret +34600000004")
        ), self.assertLogs("KrabEar.Backend.CallSessionStore", level="WARNING") as cm:
            self.store.mark_completed(sid, "x")
        joined = "\n".join(cm.output)
        self.assertIn("OSError", joined)
        self.assertNotIn("+34600000004", joined)

    def test_explicit_compact_still_raises(self) -> None:
        """Явный compact()/maybe_compact() ошибку не глотают: глотание только после закрытия."""
        self.store.create("+1", "A")
        with patch.object(self.store, "_compact_unlocked", side_effect=OSError("no space")):
            with self.assertRaises(OSError):
                self.store.compact()


if __name__ == "__main__":
    unittest.main()
