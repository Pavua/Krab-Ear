"""Долговечное свидетельство шифрования, сохраняемое перед очисткой.

Вызывающий сериализует изменение признака с очисткой и записью настроек.
Файл не содержит пользовательских данных или копии настроек.
"""

import errno
import os
import stat
from pathlib import Path

_NAME = ".purge-encryption-evidence"
_CONTENT = b"ENC1\n"


def _read_checked(directory: Path, *, sync: bool = False) -> bool:
    path = directory / _NAME
    try:
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return False
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise OSError(errno.EINVAL, "invalid encryption evidence")
        if os.read(fd, len(_CONTENT) + 1) != _CONTENT:
            raise OSError(errno.EINVAL, "invalid encryption evidence")
        if sync:
            os.fsync(fd)
        current = os.stat(path, follow_symlinks=False)
        if (current.st_dev, current.st_ino) != (info.st_dev, info.st_ino):
            raise OSError(errno.ESTALE, "encryption evidence changed")
        return True
    finally:
        os.close(fd)


def evidence_present(directory: Path) -> bool:
    """False только при отсутствии; непроверяемый файл — ошибка."""
    return _read_checked(Path(directory))


def retire_evidence(directory: Path) -> None:
    """Убрать свидетельство после долговечного commit известной политики."""
    directory = Path(directory)
    if not _read_checked(directory):
        return
    os.unlink(directory / _NAME)
    dir_fd = os.open(directory, os.O_RDONLY | os.O_CLOEXEC)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)


def preserve_evidence(directory: Path) -> None:
    """Создать и синхронизировать свидетельство до удаления исходных данных."""
    directory = Path(directory)
    path = directory / _NAME
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
    except FileExistsError:
        if not _read_checked(directory, sync=True):
            raise OSError(errno.ESTALE, "encryption evidence disappeared")
    else:
        try:
            if os.write(fd, _CONTENT) != len(_CONTENT):
                raise OSError(errno.EIO, "short encryption evidence write")
            os.fsync(fd)
        finally:
            os.close(fd)
    dir_fd = os.open(directory, os.O_RDONLY | os.O_CLOEXEC)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)


def preserve_before_purge(store, backup) -> None:
    """Зафиксировать свидетельство UNKNOWN до первого разрушительного шага.

Вызывающий удерживает timeline purge guard; исключение запрещает очистку.
"""
    from backend.plaintext_export_authorization import PolicySnapshot, PolicyState, REASON_UNKNOWN_MISSING_SETTINGS
    from backend.settings_backup import SettingsBackup
    from backend.settings_service import SettingsService
    from backend.state_store import _corrupt_settings_enable_encryption

    chosen = backup if backup is not None else SettingsBackup.for_store(store)
    profile_backup = SettingsBackup(Path(store.data_dir) / "settings_backups")
    scanners = [SettingsService(store, backup=chosen)]
    if Path(chosen.get_backup_dir()).absolute() != profile_backup.get_backup_dir().absolute():
        scanners.append(SettingsService(store, backup=profile_backup))

    with store._lock():
        policy = store._read_plaintext_policy_snapshot_unlocked()
        if policy.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON):
            return
        if SettingsBackup.legacy_ownership_ambiguous(store):
            raise OSError(errno.EINVAL, "ambiguous legacy settings backups")
        hint = False
        for scanner in scanners:
            base, _, backup_hint = scanner._latest_valid_backup_for_repair()
            hint = hint or backup_hint or bool(base and base.get("history_encryption_enabled") is True)
        evidence = store._encryption_evidence_unlocked(None, backup_encryption_hint=hint)
        if policy.reason != REASON_UNKNOWN_MISSING_SETTINGS:
            raw = store._read_settings_bytes_unlocked()
            if isinstance(raw, PolicySnapshot):
                raise OSError(errno.EIO, "settings evidence unavailable")
            if _corrupt_settings_enable_encryption(raw[0]):
                evidence.append("corrupt_settings_flag")
        key_present = scanners[0]._probe_history_key_present()
        if key_present is None and not evidence:
            raise OSError(errno.EIO, "history key evidence unavailable")
        if evidence or key_present is True:
            preserve_evidence(store.data_dir)
