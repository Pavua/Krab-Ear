import os
import stat

import pytest
from core.atomic_io import atomic_write_text
from unittest import mock


def test_atomic_write_text_success(tmp_path):
    target = tmp_path / "test.txt"
    atomic_write_text(target, "hello world")
    assert target.read_text() == "hello world"


def test_atomic_write_text_failure(tmp_path):
    target = tmp_path / "test2.txt"
    with mock.patch("os.replace", side_effect=OSError("Disk full")):
        with pytest.raises(OSError):
            atomic_write_text(target, "fail")

    assert not target.exists()

    # Check no temp files left
    temps = list(tmp_path.glob("*.tmp"))
    assert len(temps) == 0


def test_atomic_write_text_replace_existing(tmp_path):
    target = tmp_path / "test3.txt"
    target.write_text("old")
    atomic_write_text(target, "new")
    assert target.read_text() == "new"


# ── K15-B: fsync каталога после os.replace (durability публикации) ──────────


def _spy_fsync(monkeypatch):
    """Подменяет os.fsync/os.replace шпионами: пишет порядок событий и тип fd."""
    events = []
    real_fsync = os.fsync
    real_replace = os.replace

    def fsync(fd):
        kind = "dir" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file"
        events.append(("fsync", kind))
        return real_fsync(fd)

    def replace(src, dst):
        events.append(("replace", None))
        return real_replace(src, dst)

    monkeypatch.setattr("core.atomic_io.os.fsync", fsync)
    monkeypatch.setattr("core.atomic_io.os.replace", replace)
    return events


def test_parent_directory_is_fsynced_after_replace(tmp_path, monkeypatch):
    events = _spy_fsync(monkeypatch)

    atomic_write_text(tmp_path / "f.txt", "x")

    assert events == [("fsync", "file"), ("replace", None), ("fsync", "dir")]


def test_directory_fsync_can_be_disabled(tmp_path, monkeypatch):
    events = _spy_fsync(monkeypatch)

    atomic_write_text(tmp_path / "f.txt", "x", fsync_dir=False)

    assert events == [("fsync", "file"), ("replace", None)]


def test_directory_fsync_failure_does_not_fail_write(tmp_path, monkeypatch):
    real_fsync = os.fsync

    def fsync(fd):
        if stat.S_ISDIR(os.fstat(fd).st_mode):
            raise OSError("EINVAL: каталог не поддерживает fsync")
        return real_fsync(fd)

    monkeypatch.setattr("core.atomic_io.os.fsync", fsync)
    target = tmp_path / "f.txt"

    atomic_write_text(target, "данные")

    assert target.read_text(encoding="utf-8") == "данные"
    assert not list(tmp_path.glob("*.tmp"))


def test_directory_open_failure_does_not_fail_write(tmp_path, monkeypatch):
    real_open = os.open
    attempts = []

    def opener(path, flags, *args, **kwargs):
        if os.path.isdir(path):
            attempts.append(path)
            raise PermissionError("каталог недоступен для открытия")
        return real_open(path, flags, *args, **kwargs)

    monkeypatch.setattr("core.atomic_io.os.open", opener)
    target = tmp_path / "f.txt"

    atomic_write_text(target, "x")

    assert attempts, "fsync каталога должен был попытаться открыть каталог"
    assert target.read_text() == "x"


def test_symlink_target_is_replaced_not_followed(tmp_path):
    victim = tmp_path / "victim.txt"
    victim.write_text("нетронуто")
    link = tmp_path / "link.txt"
    link.symlink_to(victim)

    atomic_write_text(link, "новое")

    assert victim.read_text() == "нетронуто"
    assert not link.is_symlink()
    assert link.read_text() == "новое"


def test_failed_replace_does_not_fsync_directory(tmp_path, monkeypatch):
    events = _spy_fsync(monkeypatch)

    def failing_replace(src, dst):
        events.append(("replace", None))
        raise OSError("Disk full")

    monkeypatch.setattr("core.atomic_io.os.replace", failing_replace)

    with pytest.raises(OSError):
        atomic_write_text(tmp_path / "f.txt", "x")

    assert ("fsync", "dir") not in events
    assert not list(tmp_path.glob("*.tmp"))
