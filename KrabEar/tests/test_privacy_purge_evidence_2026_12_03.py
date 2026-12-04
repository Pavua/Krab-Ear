"""Изолированные проверки долговечного признака шифрования при очистке."""

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from backend.privacy_purge_evidence import (
    evidence_present, key_destruction_recorded, preserve_evidence, record_key_destroyed, retire_evidence,
)


class PurgeEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.profile = Path(self.tmp.name)

    def test_roundtrip_is_idempotent_and_contains_no_profile_data(self):
        self.assertFalse(evidence_present(self.profile))
        preserve_evidence(self.profile)
        preserve_evidence(self.profile)
        self.assertTrue(evidence_present(self.profile))
        self.assertEqual(len(list(self.profile.iterdir())), 1)
        self.assertEqual(next(self.profile.iterdir()).read_bytes(), b"ENC1\n")

    def test_corrupt_marker_is_not_treated_as_missing(self):
        """Битая запись — всё ещё свидетельство; повторное сохранение чинит её."""
        preserve_evidence(self.profile)
        marker = next(self.profile.iterdir())
        marker.write_bytes(b"corrupt")
        self.assertTrue(evidence_present(self.profile))
        self.assertFalse(key_destruction_recorded(self.profile))
        preserve_evidence(self.profile)
        self.assertEqual(marker.read_bytes(), b"ENC1\n")
        self.assertEqual(len(list(self.profile.iterdir())), 1)

    def test_symlink_is_never_followed_or_overwritten(self):
        """Симлинк считается свидетельством и заменяется сам; цель не читается и не пишется."""
        preserve_evidence(self.profile)
        marker = next(self.profile.iterdir())
        marker.unlink()
        target = self.profile / "target"
        target.write_bytes(b"ENC1 KEY_DESTROYED\n")
        marker.symlink_to(target)
        self.assertTrue(evidence_present(self.profile))
        self.assertFalse(key_destruction_recorded(self.profile))
        preserve_evidence(self.profile)
        self.assertFalse(marker.is_symlink())
        self.assertEqual(marker.read_bytes(), b"ENC1\n")
        self.assertEqual(target.read_bytes(), b"ENC1 KEY_DESTROYED\n")

    def test_destruction_record_survives_preserve_and_retire_removes_it(self):
        preserve_evidence(self.profile)
        record_key_destroyed(self.profile)
        preserve_evidence(self.profile)
        self.assertTrue(key_destruction_recorded(self.profile))
        retire_evidence(self.profile)
        self.assertFalse(evidence_present(self.profile))

    def test_failed_retire_of_a_valid_marker_is_reported(self):
        preserve_evidence(self.profile)
        with mock.patch("backend.privacy_purge_evidence.os.unlink", side_effect=OSError("unlink failed")):
            with self.assertRaises(OSError):
                retire_evidence(self.profile)
        self.assertTrue(evidence_present(self.profile))

    def test_failed_fsync_is_reported_and_retry_revalidates(self):
        with mock.patch("backend.privacy_purge_evidence.os.fsync", side_effect=OSError("fsync failed")):
            with self.assertRaises(OSError):
                preserve_evidence(self.profile)
        preserve_evidence(self.profile)
        self.assertTrue(evidence_present(self.profile))

    def test_failed_directory_fsync_is_reported_and_retry_synchronizes_again(self):
        real_fsync = os.fsync
        calls = []

        def fail_directory_once(fd):
            calls.append(fd)
            if len(calls) == 2:
                raise OSError("directory fsync failed")
            return real_fsync(fd)

        with mock.patch("backend.privacy_purge_evidence.os.fsync", side_effect=fail_directory_once):
            with self.assertRaises(OSError):
                preserve_evidence(self.profile)
        self.assertTrue(evidence_present(self.profile))
        with mock.patch("backend.privacy_purge_evidence.os.fsync", wraps=real_fsync) as sync:
            preserve_evidence(self.profile)
        self.assertEqual(sync.call_count, 2)
