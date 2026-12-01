"""K13-C / P1-06: авто-бэкап пишется в staging и публикуется только целиком.

Контракт:
  - каталог ``auto_backup_<ts>`` появляется ТОЛЬКО после успешной записи
    ``backup_meta.json`` (атомарный rename из ``.staging_auto_backup_*``);
  - сбой на любом шаге (copy2 / запись метаданных / rename) убирает staging,
    исключение пробрасывается, неполных ``auto_backup_*`` не остаётся;
  - retention не считает staging бэкапом, не удаляет свежий staging, подметает
    только устаревший и вытесняет осиротевшие каталоги раньше полных копий;
  - purge сносит staging вместе с backups/ (set_purged и строгий шаг 12);
  - restore/список бэкапов не видят staging (classify_backup_dir → unsupported).

Все файловые операции — только в tmp-каталогах.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

PROJECT_ROOT = Path(__file__).resolve().parents[2]
PACKAGE_ROOT = Path(__file__).resolve().parents[1]
for _p in (str(PROJECT_ROOT), str(PACKAGE_ROOT)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from backend import auto_backup as auto_backup_mod
from backend.auto_backup import AutoBackupManager
from backend.encrypted_snapshot import classify_backup_dir

_REAL_DUMPS = json.dumps


class _BackupStore:
    """Минимальный store для AutoBackupManager (файлы + count_active_items)."""

    def __init__(self, data_dir: Path) -> None:
        self.data_dir = str(data_dir)
        d = data_dir
        d.mkdir(parents=True, exist_ok=True)
        self.history_path = d / "history.ndjson"
        self.tombstones_path = d / "history_tombstones.ndjson"
        self.status_path = d / "history_status.ndjson"
        self.settings_path = d / "settings.json"
        for p in (self.history_path, self.tombstones_path, self.status_path):
            p.write_text('{"id": "a"}\n', encoding="utf-8")
        self.settings_path.write_text("{}", encoding="utf-8")

    def count_active_items(self, lock_timeout_sec=None, nowait=False) -> int:
        return 1


def _meta_failing_dumps(obj, *args, **kwargs):
    """json.dumps, который падает только на сериализации backup_meta.json."""
    if isinstance(obj, dict) and "backup_ts" in obj and "files" in obj:
        raise OSError("disk full (meta)")
    return _REAL_DUMPS(obj, *args, **kwargs)


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.data_dir = Path(self._tmp.name) / "data"
        self.store = _BackupStore(self.data_dir)
        self.mgr = AutoBackupManager(store=self.store, interval_hours=0, max_copies=7)
        self.backups = self.mgr.backups_dir

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _names(self) -> list[str]:
        if not self.backups.exists():
            return []
        return sorted(p.name for p in self.backups.iterdir() if p.is_dir())

    def _final_dirs(self) -> list[str]:
        return [n for n in self._names() if n.startswith("auto_backup_")]

    def _staging_dirs(self) -> list[str]:
        return [n for n in self._names() if n.startswith(auto_backup_mod.STAGING_PREFIX)]

    def _make_complete(self, name: str) -> Path:
        d = self.backups / name
        d.mkdir(parents=True)
        (d / "history.ndjson").write_text("{}\n", encoding="utf-8")
        (d / "backup_meta.json").write_text('{"auto": true}', encoding="utf-8")
        return d

    def _make_incomplete(self, name: str) -> Path:
        d = self.backups / name
        d.mkdir(parents=True)
        (d / "history.ndjson").write_text("partial", encoding="utf-8")
        return d


class TestFailureLeavesNoPartialDirs(_Base):
    def test_copy_failure_leaves_no_dirs_and_raises(self) -> None:
        with patch("backend.auto_backup.shutil.copy2", side_effect=[None, OSError("disk full")]):
            with self.assertRaises(OSError):
                self.mgr.check_and_backup()
        self.assertEqual(self.mgr._list_auto_backups(), [])
        self.assertEqual(self._final_dirs(), [])
        self.assertEqual(self._staging_dirs(), [])

    def test_meta_write_failure_leaves_no_dirs_and_no_checkpoint(self) -> None:
        with patch("backend.auto_backup.json.dumps", side_effect=_meta_failing_dumps):
            with self.assertRaises(OSError):
                self.mgr.check_and_backup()
        self.assertEqual(self._final_dirs(), [])
        self.assertEqual(self._staging_dirs(), [])
        # Контрольная точка не сдвинулась: следующая попытка не получит too_soon.
        self.assertIsNone(self.mgr._load_meta()["last_backup_ts"])

    def test_publish_failure_leaves_no_dirs(self) -> None:
        with patch("backend.auto_backup.os.rename", side_effect=OSError("EIO")):
            with self.assertRaises(OSError):
                self.mgr.check_and_backup()
        self.assertEqual(self._final_dirs(), [])
        self.assertEqual(self._staging_dirs(), [])

    def test_failed_attempt_does_not_evict_good_backups(self) -> None:
        mgr = AutoBackupManager(store=self.store, interval_hours=0, max_copies=2)
        good = [self._make_complete("auto_backup_20260101_000001"),
                self._make_complete("auto_backup_20260101_000002")]
        for _ in range(3):
            with patch("backend.auto_backup.shutil.copy2", side_effect=OSError("disk full")):
                with self.assertRaises(OSError):
                    mgr.check_and_backup()
        for d in good:
            self.assertTrue((d / "backup_meta.json").is_file(), d)
        self.assertEqual(self._final_dirs(), [d.name for d in good])

    def test_next_attempt_after_failure_succeeds(self) -> None:
        with patch("backend.auto_backup.shutil.copy2", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                self.mgr.check_and_backup()
        res = self.mgr.check_and_backup()
        self.assertTrue(res["backed_up"], res)
        self.assertEqual(len(self._final_dirs()), 1)
        self.assertEqual(self._staging_dirs(), [])


class TestPublishOnlyAfterMeta(_Base):
    def test_final_dir_absent_until_meta_written(self) -> None:
        seen: dict[str, object] = {}

        def _probe(obj, *args, **kwargs):
            if isinstance(obj, dict) and "backup_ts" in obj and "files" in obj:
                seen["final_during_meta"] = self._final_dirs()
                seen["listed_during_meta"] = self.mgr._list_auto_backups()
                seen["staging_during_meta"] = self._staging_dirs()
            return _REAL_DUMPS(obj, *args, **kwargs)

        with patch("backend.auto_backup.json.dumps", side_effect=_probe):
            res = self.mgr.check_and_backup()

        self.assertTrue(res["backed_up"], res)
        self.assertEqual(seen["final_during_meta"], [])
        self.assertEqual(seen["listed_during_meta"], [])
        self.assertEqual(len(seen["staging_during_meta"]), 1)  # type: ignore[arg-type]

    def test_success_publishes_complete_backup_and_removes_staging(self) -> None:
        res = self.mgr.check_and_backup()
        self.assertTrue(res["backed_up"], res)
        final = Path(res["backup_path"])
        self.assertTrue(final.name.startswith("auto_backup_"))
        self.assertTrue((final / "backup_meta.json").is_file())
        meta = json.loads((final / "backup_meta.json").read_text(encoding="utf-8"))
        self.assertEqual(
            sorted(meta["files"]),
            ["history.ndjson", "history_status.ndjson", "history_tombstones.ndjson", "settings.json"],
        )
        self.assertEqual(self._staging_dirs(), [])
        self.assertEqual(self.mgr._list_auto_backups(), [final])
        self.assertEqual(oct(final.stat().st_mode & 0o777), "0o700")
        self.assertEqual(oct((final / "history.ndjson").stat().st_mode & 0o777), "0o600")
        self.assertEqual(oct((final / "backup_meta.json").stat().st_mode & 0o777), "0o600")

    def test_same_second_collision_gets_suffix_and_keeps_existing(self) -> None:
        ts = "20260101_000001"
        existing = self._make_complete(f"auto_backup_{ts}")
        staging = self.mgr._make_staging_dir()
        (staging / "history.ndjson").write_text("new\n", encoding="utf-8")

        final = self.mgr._publish_staging(staging, ts)

        self.assertEqual(final.name, f"auto_backup_{ts}-1")
        self.assertEqual((final / "history.ndjson").read_text(encoding="utf-8"), "new\n")
        self.assertEqual((existing / "history.ndjson").read_text(encoding="utf-8"), "{}\n")
        # суффикс сортируется после базового имени => считается новее
        self.assertEqual(self.mgr._list_auto_backups(), [existing, final])


class TestRetentionAndStaging(_Base):
    def test_incomplete_dirs_evicted_before_complete(self) -> None:
        mgr = AutoBackupManager(store=self.store, interval_hours=0, max_copies=2)
        full = [self._make_complete("auto_backup_20260101_000001"),
                self._make_complete("auto_backup_20260101_000002")]
        self._make_incomplete("auto_backup_20260102_000001")
        self._make_incomplete("auto_backup_20260102_000002")

        removed = mgr._prune_old_backups()

        self.assertEqual(removed, 2)
        self.assertEqual(self._final_dirs(), [d.name for d in full])

    def test_fresh_staging_not_counted_and_not_deleted(self) -> None:
        mgr = AutoBackupManager(store=self.store, interval_hours=0, max_copies=2)
        self._make_complete("auto_backup_20260101_000001")
        self._make_complete("auto_backup_20260101_000002")
        staging = self.backups / f"{auto_backup_mod.STAGING_PREFIX}20260103_000000_x"
        staging.mkdir()
        (staging / "history.ndjson").write_text("in-flight", encoding="utf-8")

        removed = mgr._prune_old_backups()

        self.assertEqual(removed, 0)
        self.assertTrue((staging / "history.ndjson").is_file())
        self.assertEqual(len(self._final_dirs()), 2)
        self.assertEqual(len(mgr._list_auto_backups()), 2)

    def test_fresh_staging_survives_retention_of_new_backup(self) -> None:
        """Чужой (свежий) staging переживает полный цикл check_and_backup + prune."""
        mgr = AutoBackupManager(store=self.store, interval_hours=0, max_copies=1)
        self._make_complete("auto_backup_20260101_000001")
        other = self.backups / f"{auto_backup_mod.STAGING_PREFIX}20260103_000000_y"
        other.mkdir()
        (other / "history.ndjson").write_text("in-flight", encoding="utf-8")

        res = mgr.check_and_backup()

        self.assertTrue(res["backed_up"], res)
        self.assertTrue(other.is_dir())
        self.assertEqual(len(self._final_dirs()), 1)

    def test_stale_staging_is_swept(self) -> None:
        stale = self.backups / f"{auto_backup_mod.STAGING_PREFIX}20250101_000000_z"
        stale.mkdir(parents=True)
        (stale / "history.ndjson").write_text("orphan", encoding="utf-8")
        old = time.time() - 2 * auto_backup_mod.STAGING_STALE_SECONDS
        os.utime(stale, (old, old))

        removed = self.mgr._prune_old_backups()

        self.assertEqual(removed, 0)  # staging не считается бэкапом
        self.assertFalse(stale.exists())

    def test_staging_is_not_a_restorable_backup(self) -> None:
        staging = self.backups / f"{auto_backup_mod.STAGING_PREFIX}20260103_000000_q"
        staging.mkdir(parents=True)
        (staging / "history.ndjson").write_text("{}\n", encoding="utf-8")
        (staging / "backup_meta.json").write_text("{}", encoding="utf-8")
        self.assertEqual(classify_backup_dir(staging), "unsupported")
        self.assertEqual(self.mgr._list_auto_backups(), [])
        self.assertEqual(self.mgr.get_auto_backup_status()["total_backups"], 0)


class TestPurgeCoversStaging(_Base):
    def test_set_purged_removes_staging(self) -> None:
        staging = self.backups / f"{auto_backup_mod.STAGING_PREFIX}20260103_000000_p"
        staging.mkdir(parents=True)
        (staging / "history.ndjson").write_text("PII", encoding="utf-8")

        self.mgr.set_purged()

        self.assertFalse(self.backups.exists())

    def test_purge_all_data_strict_step_removes_staging(self) -> None:
        from tests.test_purge_all_data_w1730 import _make_svc

        staging = Path(self._tmp.name) / "purge" / "backups" / (
            f"{auto_backup_mod.STAGING_PREFIX}20260103_000000_s"
        )
        staging.mkdir(parents=True)
        (staging / "history.ndjson").write_text("PII", encoding="utf-8")
        complete = staging.parent / "auto_backup_20260101_000001"
        complete.mkdir()
        (complete / "backup_meta.json").write_text("{}", encoding="utf-8")
        svc = _make_svc(str(Path(self._tmp.name) / "purge"), item_ids=["a"])
        try:
            result = svc.handle_purge_all_data({"confirm": True})
        finally:
            close = getattr(svc, "close", None)
            if callable(close):
                close()

        self.assertNotIn("backups", result["errors"], result)
        self.assertFalse(staging.exists())
        self.assertFalse(staging.parent.exists())
        shutil.rmtree(Path(self._tmp.name) / "purge", ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
