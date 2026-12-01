"""bulk_reprocess._load_audio: подмена пути на симлинк после проверки (P2-02, 28.11).

`_validate_audio_read_path` делает resolve() и проверяет allowlist, затем
`read_audio_capped` открывал файл ЗАНОВО по пути. Между проверкой и открытием
последний компонент или промежуточный каталог можно подменить симлинком —
и прочитать файл вне проверенного места (тот же класс, что A07 в аналитике,
закрыт там `_open_pinned_regular_file`).

Теперь файл открывается обходом от корня с O_NOFOLLOW по каждому компоненту
(`core.pinned_file.open_pinned_regular_file`), проверяется fstat на обычный
файл, и PCM читается из этого дескриптора. Подмена → ValueError, цель
симлинка не декодируется. Файлы синтетические и малые.
"""
from __future__ import annotations

import contextlib
import errno
import os
import shutil
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

import numpy as np
import soundfile as sf

PROJECT_ROOT = Path(__file__).parent.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend import bulk_reprocess as br  # noqa: E402

LEGIT_LEN = 1_000
SECRET_LEN = 3_000


def _wav(path: Path, n: int, value: float) -> None:
    sf.write(str(path), np.full(n, value, dtype=np.float32), 16_000, format="WAV", subtype="FLOAT")


def _reprocessor(data_dir: Path) -> br.BulkReprocessor:
    store = MagicMock()
    store.data_dir = str(data_dir)
    store._lock = MagicMock(return_value=contextlib.nullcontext())
    return br.BulkReprocessor(store, MagicMock(), MagicMock())


@contextlib.contextmanager
def _spy_pcm_reads():
    real = sf.SoundFile.read
    calls: list[int] = []

    def spy(self_, *args, **kwargs):
        data = real(self_, *args, **kwargs)
        calls.append(len(data))
        return data

    with patch.object(sf.SoundFile, "read", spy):
        yield calls


class _Tree(unittest.TestCase):
    def setUp(self) -> None:
        # Внутри разрешённого корня (tempdir), чтобы исходная проверка проходила.
        self.root = Path(tempfile.mkdtemp(prefix="ke_p202_")).resolve()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.outside = self.root / "outside"
        self.outside.mkdir()
        self.secret = self.outside / "secret.wav"
        _wav(self.secret, SECRET_LEN, 0.5)
        self.rep = _reprocessor(self.root)


class TestSymlinkSwapAfterValidation(_Tree):
    def _swap_after_validation(self, swap, done: list):
        real = br._validate_audio_read_path

        def validate_then_swap(p, data_dir=None):
            resolved = real(p, data_dir)
            swap()
            done.append(True)  # подмена реально выполнилась
            return resolved

        return patch.object(br, "_validate_audio_read_path", side_effect=validate_then_swap)

    def _assert_refused_without_decode(self, path: Path, swap) -> None:
        done: list = []
        with self._swap_after_validation(swap, done), _spy_pcm_reads() as reads:
            # Узкий ValueError: OSError самой подмены не должен сойти за отказ.
            with self.assertRaises(ValueError, msg="подмена после проверки не отклонена"):
                self.rep._load_audio(str(path))
        self.assertEqual(done, [True], "callback подмены не выполнился")
        self.assertEqual(reads, [], f"PCM декодирован после подмены: {reads}")

    def test_final_component_symlink_swap_is_refused(self) -> None:
        target = self.root / "rec.wav"
        _wav(target, LEGIT_LEN, 0.25)

        def swap() -> None:
            link = target.with_name("rec.lnk")
            os.symlink(self.secret, link)
            os.replace(link, target)

        self._assert_refused_without_decode(target, swap)

    def test_intermediate_directory_symlink_swap_is_refused(self) -> None:
        sub = self.root / "sub"
        sub.mkdir()
        _wav(sub / "a.wav", LEGIT_LEN, 0.25)
        decoy = self.root / "decoy"
        decoy.mkdir()
        _wav(decoy / "a.wav", SECRET_LEN, 0.5)

        def swap() -> None:
            sub.rename(sub.with_name("sub.moved"))
            os.symlink(decoy, sub)

        self._assert_refused_without_decode(sub / "a.wav", swap)


class TestPinnedReadContract(_Tree):
    def test_regular_file_reads_validated_samples(self) -> None:
        target = self.root / "ok.wav"
        _wav(target, LEGIT_LEN, 0.25)
        data = self.rep._load_audio(str(target))
        self.assertEqual((len(data), data.dtype), (LEGIT_LEN, np.float32))
        np.testing.assert_array_equal(data, np.full(LEGIT_LEN, 0.25, dtype=np.float32))

    def test_symlink_resolved_before_validation_still_reads_its_target(self) -> None:
        """Легитимный симлинк внутри allowlist: resolve() снимает его ДО проверки."""
        real_file = self.root / "real.wav"
        _wav(real_file, LEGIT_LEN, 0.25)
        link = self.root / "link.wav"
        os.symlink(real_file, link)
        self.assertEqual(len(self.rep._load_audio(str(link))), LEGIT_LEN)

    def test_symlink_pointing_outside_allowlist_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            link = Path(tmp) / "x.wav"
            os.symlink("/etc/hosts", link)
            with self.assertRaises(ValueError):
                self.rep._load_audio(str(link))

    def test_missing_file_is_runtime_error(self) -> None:
        with self.assertRaises(RuntimeError):
            self.rep._load_audio(str(self.root / "nope.wav"))

    def test_directory_is_refused(self) -> None:
        with self.assertRaises((ValueError, RuntimeError)):
            self.rep._load_audio(str(self.outside))

    def test_fifo_is_refused_without_blocking(self) -> None:
        fifo = self.root / "pipe.wav"
        os.mkfifo(fifo)
        outcome: dict[str, object] = {}

        def call() -> None:
            try:
                self.rep._load_audio(str(fifo))
                outcome["result"] = "no-error"
            except Exception as exc:  # noqa: BLE001 — фиксируем тип исхода
                outcome["result"] = exc

        t = threading.Thread(target=call, daemon=True)
        t.start()
        t.join(5.0)
        if t.is_alive():
            # Разблокировать зависший open(), чтобы не оставить поток навсегда.
            fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
            os.close(fd)
            t.join(5.0)
            self.fail("_load_audio заблокировался на FIFO")
        self.assertIsInstance(outcome.get("result"), ValueError)

    @contextlib.contextmanager
    def _fd_spy(self):
        """Шпион владения fd: какой fd отдал open_pinned_regular_file и сколько раз закрыт.

        Обход каталогов внутри open закрывает свои fd, и номера переиспользуются:
        считаем только закрытия ПОСЛЕ того, как файловый fd отдан вызывающему.
        """
        real_close = os.close
        from core import pinned_file
        real_open = pinned_file.open_pinned_regular_file
        spy = {"opened": [], "closed": []}

        def counting_close(fd: int) -> None:
            spy["closed"].append(fd)
            real_close(fd)

        def spy_open(*args, **kwargs):
            fd = real_open(*args, **kwargs)
            spy["closed"].clear()
            spy["opened"].append(fd)
            return fd

        with patch.object(br, "open_pinned_regular_file", side_effect=spy_open), \
                patch.object(br.os, "close", side_effect=counting_close):
            yield spy

    def _assert_pinned_fd_released_once(self, spy) -> None:
        self.assertEqual(len(spy["opened"]), 1)
        fd = spy["opened"][0]
        self.assertEqual(spy["closed"].count(fd), 1,
                         f"pinned fd {fd} закрыт {spy['closed'].count(fd)} раз")
        # Реальная недействительность: fd закрыт в ядре, а не только «посчитан».
        with self.assertRaises(OSError) as cm:
            os.fstat(fd)
        self.assertEqual(cm.exception.errno, errno.EBADF)

    def test_pinned_fd_closed_once_after_successful_read(self) -> None:
        target = self.root / "ok.wav"
        _wav(target, LEGIT_LEN, 0.25)
        with self._fd_spy() as spy, patch.object(br, "MAX_AUDIO_FRAMES", LEGIT_LEN):
            data = self.rep._load_audio(str(target))
        self.assertEqual(len(data), LEGIT_LEN)
        self._assert_pinned_fd_released_once(spy)

    def test_pinned_fd_closed_once_when_over_limit(self) -> None:
        target = self.root / "ok.wav"
        _wav(target, LEGIT_LEN, 0.25)
        with self._fd_spy() as spy, patch.object(br, "MAX_AUDIO_FRAMES", LEGIT_LEN - 1):
            with self.assertRaises(ValueError):
                self.rep._load_audio(str(target))
        self._assert_pinned_fd_released_once(spy)

    def test_pinned_fd_closed_once_when_fdopen_fails(self) -> None:
        target = self.root / "ok.wav"
        _wav(target, LEGIT_LEN, 0.25)
        boom = OSError(errno.EMFILE, "fdopen упал до возврата обёртки")
        with self._fd_spy() as spy, patch.object(br.os, "fdopen", side_effect=boom):
            with self.assertRaises(RuntimeError) as cm:
                self.rep._load_audio(str(target))
        self.assertIs(cm.exception.__cause__, boom)
        self._assert_pinned_fd_released_once(spy)

    def test_pinned_fd_closed_once_on_corrupt_header(self) -> None:
        target = self.root / "broken.wav"
        target.write_bytes(b"RIFF\x00\x00\x00\x00JUNKnot-a-real-wave-header" * 4)
        with self._fd_spy() as spy, _spy_pcm_reads() as reads:
            with self.assertRaises(RuntimeError):
                self.rep._load_audio(str(target))
        self.assertEqual(reads, [])
        self._assert_pinned_fd_released_once(spy)


if __name__ == "__main__":
    unittest.main()
