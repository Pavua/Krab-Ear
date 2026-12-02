"""Atomic file write helper (crash-safe + concurrent-writer-safe).

`atomic_write_text` writes to a UNIQUE temp file in the same directory
(`tempfile.mkstemp`), fsyncs it, then `os.replace`s it onto the target — an
atomic rename on the same filesystem. Crash/power-loss between truncate and
write can never zero the target (the target is only ever swapped whole), and a
unique temp per call removes the shared-`.tmp` race where two writers clobber
one another's temp file. On any error the temp file is removed.

После `os.replace` best-effort делается fsync родительского каталога: без него
сам rename (публикация) может не пережить внезапную потерю питания, и после
перезагрузки останется предыдущая версия файла. Сбой этого fsync не ломает
запись (файл уже опубликован целиком), поэтому ошибки только логируются на
debug. Горячие пути могут отключить его через ``fsync_dir=False``.
"""
import logging
import os
import tempfile
from contextlib import contextmanager
from pathlib import Path

logger = logging.getLogger("KrabEar.Core.AtomicIO")


def atomic_write_text(path, text, *, encoding="utf-8", fsync_dir=True):
    """Atomically write *text* to *path* (unique temp → fsync → os.replace)."""
    atomic_write_bytes(path, text.encode(encoding), fsync_dir=fsync_dir)


def atomic_write_bytes(path, content, *, fsync_dir=True):
    """Atomically write bytes with owner-only permissions."""
    with atomic_binary_writer(path, fsync_dir=fsync_dir) as output:
        output.write(content)


def _fsync_directory(directory):
    """Best-effort fsync каталога после rename; ошибки не пробрасываются."""
    fd = None
    try:
        fd = os.open(directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        os.fsync(fd)
    except OSError as exc:
        logger.debug("atomic_io: fsync каталога %s не выполнен: %s", directory, exc)
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass


@contextmanager
def atomic_binary_writer(path, *, fsync_dir=True):
    """Yield a private temporary file and publish it only on normal exit."""
    path = Path(path)
    parent_dir = path.parent
    parent_dir.mkdir(parents=True, exist_ok=True)

    fd, tmp_path = tempfile.mkstemp(dir=parent_dir, prefix=path.name + "-", suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as f:
            yield f
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    # Публикация уже состоялась: временного файла нет, откатывать нечего.
    if fsync_dir:
        _fsync_directory(parent_dir)
