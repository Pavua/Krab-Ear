"""K13-C хвост: старые неполные ``auto_backup_*`` без метаданных не выдаются за бэкапы (02.12.2026).

До #2420 авто-бэкап копировал файлы сразу в ``auto_backup_<ts>``, а ``backup_meta.json`` писал
ПОСЛЕДНИМ (так было с первой версии модуля). Прерванная копия оставляла каталог без метаданных:
``classify_backup_dir`` называл его ``legacy``, ``list_backups`` показывал обычным бэкапом, а
``restore_history`` мог заменить живую историю пустой или неполной и рапортовать о восстановлении.

Контракт: такой каталог — ``incomplete`` (не в списке, restore отказывает, живая история цела);
сам каталог не удаляется; полные копии и ручные ``backup_*`` классифицируются как раньше.
Все файловые операции — только в tmp-каталогах.
"""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

PACKAGE_ROOT = Path(__file__).resolve().parents[1]
if str(PACKAGE_ROOT) not in sys.path:
    sys.path.insert(0, str(PACKAGE_ROOT))

from backend.auto_backup import AutoBackupManager
from backend.encrypted_snapshot import UNSUPPORTED_BACKUP_REASON, classify_backup_dir
from backend.history_service import HistoryService
from backend.state_store import StateStore

TRUNCATED = '{"id": "old-1", "text": "обрывок"'


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.data_dir = Path(self._tmp.name) / "profile"
        self.store = StateStore(self.data_dir)
        self.svc = HistoryService(store=self.store)
        self.mgr = AutoBackupManager(store=self.store, interval_hours=0)
        self.backups = Path(self.store.data_dir) / "backups"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _incomplete(self, name: str = "auto_backup_20200101_000000") -> Path:
        """Прерванный бэкап прежней версии: часть файлов есть, метаданных нет."""
        d = self.backups / name
        d.mkdir(parents=True)
        (d / "history.ndjson").write_text(TRUNCATED, encoding="utf-8")
        return d

    def _listed(self) -> list[str]:
        return [Path(b["path"]).name for b in self.svc.handle_list_backups({})["backups"]]


class IncompleteAutoBackupTest(_Base):
    def test_classified_as_incomplete(self) -> None:
        self.assertEqual(classify_backup_dir(self._incomplete()), "incomplete")

    def test_empty_directory_is_incomplete(self) -> None:
        d = self.backups / "auto_backup_20200101_000001"
        d.mkdir(parents=True)
        self.assertEqual(classify_backup_dir(d), "incomplete")

    def test_meta_that_is_not_a_file_is_incomplete(self) -> None:
        d = self._incomplete()
        (d / "backup_meta.json").mkdir()
        self.assertEqual(classify_backup_dir(d), "incomplete")

    def test_not_listed_as_restorable(self) -> None:
        d = self._incomplete()
        self.assertNotIn(d.name, self._listed())

    def test_restore_refused_and_live_history_untouched(self) -> None:
        d = self._incomplete()
        self.store.add_history_item(text="живая запись")
        before = self.store.history_path.read_bytes()

        result = self.svc.handle_restore_history({"backup_path": str(d)})

        self.assertIs(result.get("ok"), False, result)
        self.assertEqual(result.get("reason"), UNSUPPORTED_BACKUP_REASON)
        self.assertEqual(self.store.history_path.read_bytes(), before)

    def test_restore_from_dir_with_empty_history_does_not_wipe_live_history(self) -> None:
        """Копия оборвалась на создании файла: restore не вправе «успешно» стереть историю."""
        d = self._incomplete()
        (d / "history.ndjson").write_bytes(b"")
        self.store.add_history_item(text="живая запись")
        before = self.store.history_path.read_bytes()

        result = self.svc.handle_restore_history({"backup_path": str(d)})

        self.assertIs(result.get("ok"), False, result)
        self.assertEqual(self.store.history_path.read_bytes(), before)

    def test_directory_is_never_deleted_by_listing_or_refused_restore(self) -> None:
        d = self._incomplete()
        self.svc.handle_list_backups({})
        self.svc.handle_restore_history({"backup_path": str(d)})
        self.assertEqual((d / "history.ndjson").read_text(encoding="utf-8"), TRUNCATED)

    def test_status_reports_incomplete_count_and_no_phantom_kind(self) -> None:
        self._incomplete()
        status = self.mgr.get_auto_backup_status()
        self.assertEqual(status["total_backups"], 1)  # каталогов на диске — как раньше
        self.assertEqual(status["incomplete_backups"], 1)
        self.assertIsNone(status["last_backup_kind"])


class CompleteBackupsUnchangedTest(_Base):
    def test_fresh_auto_backup_is_listed_and_restorable(self) -> None:
        self.store.add_history_item(text="запись")
        made = self.mgr.check_and_backup()
        d = Path(made["backup_path"])

        self.assertEqual(classify_backup_dir(d), "legacy")
        self.assertIn(d.name, self._listed())
        result = self.svc.handle_restore_history({"backup_path": str(d)})
        self.assertNotEqual(result.get("ok"), False, result)
        self.assertEqual(self.mgr.get_auto_backup_status()["incomplete_backups"], 0)

    def test_old_format_auto_backup_with_meta_stays_legacy(self) -> None:
        """Формат первой версии: без ключей ``auto``/``files`` и прав 0600."""
        d = self._incomplete()
        (d / "history.ndjson").write_text('{"id": "old-1"}\n', encoding="utf-8")
        (d / "backup_meta.json").write_text(json.dumps({"backup_ts": "20200101_000000"}), encoding="utf-8")
        self.assertEqual(classify_backup_dir(d), "legacy")
        self.assertIn(d.name, self._listed())
        self.assertEqual(self.mgr.get_auto_backup_status()["last_backup_kind"], "legacy_plaintext")

    def test_auto_backup_with_damaged_meta_stays_legacy(self) -> None:
        # Метаданные писались после всех копий: битый файл не значит неполные данные.
        d = self._incomplete()
        (d / "backup_meta.json").write_text("{", encoding="utf-8")
        self.assertEqual(classify_backup_dir(d), "legacy")

    def test_manual_backup_without_meta_is_not_affected(self) -> None:
        d = self._incomplete("backup_20200101_000000")
        self.assertEqual(classify_backup_dir(d), "legacy")
        self.assertIn(d.name, self._listed())


if __name__ == "__main__":
    unittest.main()
