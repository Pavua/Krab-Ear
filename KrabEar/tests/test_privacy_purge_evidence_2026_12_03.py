"""Изолированные проверки долговечного признака шифрования при очистке."""

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from backend.privacy_purge_evidence import evidence_present, preserve_evidence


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
        preserve_evidence(self.profile)
        next(self.profile.iterdir()).write_bytes(b"corrupt")
        with self.assertRaises(OSError):
            evidence_present(self.profile)
        with self.assertRaises(OSError):
            preserve_evidence(self.profile)

    def test_symlink_is_never_followed_or_overwritten(self):
        preserve_evidence(self.profile)
        marker = next(self.profile.iterdir())
        marker.unlink()
        target = self.profile / "target"
        target.write_bytes(b"keep")
        marker.symlink_to(target)
        with self.assertRaises(OSError):
            evidence_present(self.profile)
        with self.assertRaises(OSError):
            preserve_evidence(self.profile)
        self.assertEqual(target.read_bytes(), b"keep")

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
