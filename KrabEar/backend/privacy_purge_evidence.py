"""Долговечное свидетельство шифрования, сохраняемое перед очисткой.

Вызывающий сериализует изменение признака с очисткой и записью настроек.
Файл не содержит пользовательских данных или копии настроек.
"""

import contextlib
import errno
import logging
import os
import stat
import sys
from dataclasses import dataclass, field
from pathlib import Path

_log = logging.getLogger(__name__)

#: Итог признака после очистки (поле ``encryption_evidence`` ответа purge).
EVIDENCE_NOT_NEEDED = "not_needed"
EVIDENCE_PRESERVED = "preserved"
EVIDENCE_NOT_PRESERVED = "not_preserved"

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


@dataclass
class PurgeEvidencePlan:
    """Что очистка обязана оставить после себя и что не удалось проверить."""

    #: после очистки должен остаться признак «шифрование могло быть включено»
    needed: bool = False
    #: стартовый маркер профиля записан до очистки
    profile_marked: bool = True
    #: машинные пометки для ответа purge (без путей и пользовательских данных)
    warnings: list[str] = field(default_factory=list)


def preserve_before_purge(store, backup) -> PurgeEvidencePlan:
    """Зафиксировать свидетельство UNKNOWN до первого разрушительного шага.

    Вызывающий удерживает timeline purge guard. Непрошедшая проверка очистку не
    отменяет (решение владельца 04.12): остаётся консервативный признак. Наружу
    выходят только сбои самого store-lock — он защищает от параллельных писателей.
    """
    from backend.state_store import StateStoreLockReplaced, StateStoreLockTimeout

    plan = PurgeEvidencePlan()
    with store._lock():
        # Файл барьера очистки служебный и пустой профиль от очищенного не отличает:
        # факт «профиль уже жил» фиксируется своим маркером до первого удаления.
        plan.profile_marked = _mark_profile(store)
        try:
            plan.needed = _encryption_possible(store, backup)
        except (StateStoreLockReplaced, StateStoreLockTimeout):
            raise
        except Exception:  # noqa: BLE001 — непроверенное считаем возможным шифрованием
            _log.warning("purge_all_data: свидетельства шифрования проверить нельзя", exc_info=True)
            plan.needed = True
            plan.warnings.append("encryption_evidence_unverified")
        if plan.needed:
            _try_preserve(store)  # неудача повторяется после стирания
        # Только после свидетельства: снимаемое здесь само могло им быть.
        discard = getattr(store, "discard_unsafe_settings_unlocked", None)
        if callable(discard):
            plan.warnings.extend(discard())
    return plan


def settle_after_purge(store, plan: PurgeEvidencePlan) -> dict:
    """Повторить несостоявшиеся записи после стирания и честно назвать итог."""
    warnings = list(plan.warnings)
    status = EVIDENCE_NOT_NEEDED
    if plan.needed or not plan.profile_marked:
        with store._lock():
            if not plan.profile_marked and not _mark_profile(store):
                warnings.append("profile_marker_not_written")
            if plan.needed:
                # Повторная запись заодно перепроверяет и синхронизирует уже записанное.
                if _try_preserve(store):
                    status = EVIDENCE_PRESERVED
                else:
                    status = EVIDENCE_NOT_PRESERVED
                    warnings.append("encryption_evidence_not_preserved")
    return {"encryption_evidence": status, "warnings": warnings}


def _mark_profile(store) -> bool:
    try:
        store.require_profile_marker_unlocked()
    except OSError:
        _log.warning("purge_all_data: стартовый маркер профиля не записан", exc_info=True)
        return False
    return True


def _try_preserve(store) -> bool:
    try:
        preserve_evidence(store.data_dir)
    except OSError:
        _log.error("purge_all_data: признак шифрования записать не удалось", exc_info=True)
        # Пока процесс жив, ремонт всё равно не подтвердит «шифрование выключено».
        store._unpersisted_purge_evidence = True
        return False
    store._unpersisted_purge_evidence = False
    return True


def _encryption_possible(store, backup) -> bool:
    """Нужен ли признак после очистки; исключение — проверить нельзя."""
    from backend.plaintext_export_authorization import PolicySnapshot, PolicyState, REASON_UNKNOWN_MISSING_SETTINGS
    from backend.settings_backup import SettingsBackup
    from backend.settings_service import SettingsService
    from backend.state_store import _corrupt_settings_enable_encryption

    policy = store._read_plaintext_policy_snapshot_unlocked()
    if policy.state in (PolicyState.KNOWN_OFF, PolicyState.KNOWN_ON):
        return False
    # Копии нужны только при неизвестной политике: при известной их сбой не
    # касается признака (он попадёт в errors на шаге удаления копий).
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
    if evidence:
        return True
    # Файловых свидетельств нет: очистка удалит ключ, и без пробы ремонт
    # потом счёл бы, что шифрования не было.
    key_present = scanners[0]._probe_history_key_present()
    if key_present is None and sys.platform == "darwin":
        raise OSError(errno.EIO, "history key evidence unavailable")
    # Не-macOS без Keychain: ключу негде лежать (так же считает шаг его удаления).
    return key_present is True
