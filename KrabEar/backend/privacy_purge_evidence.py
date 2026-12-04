"""Долговечное свидетельство шифрования, сохраняемое перед очисткой.

Вызывающий сериализует изменение признака с очисткой и записью настроек.
Файл не содержит пользовательских данных или копии настроек.
"""

import contextlib
import errno
import os
import stat
import sys
from pathlib import Path

_NAME = ".purge-encryption-evidence"
#: Суффикс ``.tmp``: остаток убитой записи снимает и сама очистка (производные копии).
_TMP_NAME = _NAME + ".tmp"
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


def _write_new(directory: Path) -> None:
    """Атомарная публикация: сбой записи не оставляет обрывок под рабочим именем.

    Обрывок читался бы как «непроверяемое свидетельство» и навсегда запирал бы
    и очистку, и ремонт.
    """
    temporary = directory / _TMP_NAME
    with contextlib.suppress(FileNotFoundError):
        os.unlink(temporary)  # остаток убитой записи
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
    try:
        try:
            if os.write(fd, _CONTENT) != len(_CONTENT):
                raise OSError(errno.EIO, "short encryption evidence write")
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(temporary, directory / _NAME)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temporary)
        raise


def preserve_evidence(directory: Path) -> None:
    """Создать и синхронизировать свидетельство до удаления исходных данных."""
    directory = Path(directory)
    # Существующая запись только перепроверяется: битую или подменённую не затираем.
    if not _read_checked(directory, sync=True):
        _write_new(directory)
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

    with store._lock():
        # Файл барьера очистки служебный и пустой профиль от очищенного не отличает:
        # факт «профиль уже жил» фиксируется своим маркером до первого удаления.
        store.require_profile_marker_unlocked()
        policy = store._read_plaintext_policy_snapshot_unlocked()
        if policy.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON):
            return
        # Копии нужны только при неизвестной политике: при известной их сбой не
        # должен отменять очистку (он попадёт в errors на шаге удаления копий).
        chosen = backup if backup is not None else SettingsBackup.for_store(store)
        profile_backup = SettingsBackup(Path(store.data_dir) / "settings_backups")
        scanners = [SettingsService(store, backup=chosen)]
        if Path(chosen.get_backup_dir()).absolute() != profile_backup.get_backup_dir().absolute():
            scanners.append(SettingsService(store, backup=profile_backup))
        # Старый общий каталог копий здесь не читается и очисткой не удаляется —
        # свидетельства в нём не теряются; об этом сообщает сам шаг удаления копий.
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
        if not evidence:
            # Файловых свидетельств нет: очистка удалит ключ, и без пробы ремонт
            # потом счёл бы, что шифрования не было.
            key_present = scanners[0]._probe_history_key_present()
            if key_present is None and sys.platform == "darwin":
                raise OSError(errno.EIO, "history key evidence unavailable")
            # Не-macOS без Keychain: ключу негде лежать (так же считает шаг его удаления).
            if key_present is not True:
                return
        preserve_evidence(store.data_dir)
