"""Межпроцессный барьер публикации timeline и очистки профиля."""
from contextlib import contextmanager, suppress
from functools import wraps
import fcntl
import hashlib
import os
import secrets
import stat
import threading
import time
from weakref import WeakValueDictionary

from backend.plaintext_export_authorization import PlaintextExportDenied


class TimelinePurgeGuard:
    _WAIT_SECONDS = 10.0
    _FILE = ".timeline-purge-guard"
    _SIZE = 32

    def __init__(self, directory):
        self.directory = directory
        self.lock = threading.Lock()
        self._operation_local = threading.local()

    @contextmanager
    def _locked(self, *, repair=False):
        deadline = time.monotonic() + self._WAIT_SECONDS
        if not self.lock.acquire(timeout=self._WAIT_SECONDS):
            raise PlaintextExportDenied("timeline_purge_in_progress")
        fd = None
        try:
            path = os.path.join(self.directory, self._FILE)
            flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
            try:
                fd = os.open(path, flags | os.O_CREAT | os.O_EXCL, 0o600)
                created = True
            except FileExistsError:
                fd = os.open(path, flags)
                created = False
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise PlaintextExportDenied("timeline_purge_in_progress")
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        raise PlaintextExportDenied("timeline_purge_in_progress") from None
                    time.sleep(min(0.02, max(0, deadline - time.monotonic())))
            current = os.stat(path, follow_symlinks=False)
            if (current.st_dev, current.st_ino) != (info.st_dev, info.st_ino):
                raise PlaintextExportDenied("timeline_purge_in_progress")
            if created:
                self._write_epoch(fd, secrets.token_bytes(self._SIZE))
            os.lseek(fd, 0, os.SEEK_SET)
            epoch = os.read(fd, self._SIZE + 1)
            if len(epoch) != self._SIZE:
                if not repair:
                    raise PlaintextExportDenied("timeline_purge_in_progress")
                epoch = secrets.token_bytes(self._SIZE)
                self._write_epoch(fd, epoch)
            yield fd, epoch
        finally:
            try:
                if fd is not None:
                    os.close(fd)
            finally:
                self.lock.release()

    @staticmethod
    def _write_epoch(fd, epoch):
        os.lseek(fd, 0, os.SEEK_SET)
        os.ftruncate(fd, 0)
        if os.write(fd, epoch) != len(epoch):
            raise OSError("short timeline purge epoch write")
        os.fsync(fd)

    _PENDING = ".purge-pending"

    def recovery_pending(self):
        # lstat видит и повреждённый/висячий marker: неизвестное не значит clean.
        try:
            os.lstat(os.path.join(self.directory, self._PENDING))
        except FileNotFoundError:
            return False
        return True

    def _sync_directory(self):
        fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    #: Пометка без путей: очистка снимала ссылку на месте копий, цель могла уцелеть.
    _BACKUPS_LINK = ".purge-settings-backups-link"

    def _pending_identity(self, *, lexical=False):
        """Содержимое intent: к какому каталогу копий привязана операция.

        ``lexical`` не разыменовывает последнюю часть пути: таким реальный путь
        станет после снятия ссылки на месте самого каталога копий.
        """
        from types import SimpleNamespace
        from backend.settings_backup import SettingsBackup

        backup = SettingsBackup.for_store(SimpleNamespace(data_dir=self.directory)).get_backup_dir()
        backup_path = os.path.abspath(os.fspath(backup))
        if lexical:
            parent, name = os.path.split(backup_path)
            backup_path = os.path.join(os.path.realpath(parent), name)
        else:
            backup_path = os.path.realpath(backup_path)
        return b"KEP1:" + hashlib.sha256(os.fsencode(backup_path)).hexdigest().encode("ascii")

    def _write_atomic(self, name, content):
        """Долговечная запись marker'а: обрыв не оставляет обрывок под рабочим именем."""
        path = os.path.join(self.directory, name)
        temporary = path + ".tmp"
        try:
            os.unlink(temporary)  # остаток убитой записи
        except FileNotFoundError:
            pass
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            try:
                if os.write(fd, content) != len(content):
                    raise OSError("short purge marker write")
                os.fsync(fd)
            finally:
                os.close(fd)
            os.replace(temporary, path)
        except BaseException:
            with suppress(OSError):
                os.unlink(temporary)
            raise
        self._sync_directory()

    def backups_link_removal_recorded(self):
        try:
            os.lstat(os.path.join(self.directory, self._BACKUPS_LINK))
        except FileNotFoundError:
            return False
        return True

    def prepare_backups_link_removal(self):
        """Всё долговечное ДО снятия ссылки на месте копий; ошибка — ссылку не снимать.

        Сначала пометка (следующие очистки продолжают предупреждать о цели), затем
        перепривязка intent на путь, который получится после снятия: обрыв в любой
        точке оставляет повтор очистки возможным. Перепривязка действует только
        внутри выполняющейся очистки.
        """
        self._write_atomic(self._BACKUPS_LINK, b"LINK\n")
        if getattr(self._operation_local, "active", False) and self.recovery_pending():
            self._write_atomic(self._PENDING, self._pending_identity(lexical=True))

    def _begin_pending(self):
        identity = self._pending_identity()
        path = os.path.join(self.directory, self._PENDING)
        try:
            fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            self._write_atomic(self._PENDING, identity)
            return True
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise RuntimeError("purge_recovery_required")
            stored = os.read(fd, len(identity) + 1)
            if stored != identity and not (
                    self.backups_link_removal_recorded()
                    and stored == self._pending_identity(lexical=True)):
                # Пустой/битый или с другим путём: владелец копий неизвестен.
                raise RuntimeError("purge_recovery_required")
            os.fsync(fd)
        finally:
            os.close(fd)
        self._sync_directory()
        return False

    def resumed_purge(self):
        """Текущая очистка — повтор: intent остался от прежнего незавершённого прохода."""
        return bool(getattr(self._operation_local, "active", False)
                    and getattr(self._operation_local, "resumed", False))

    def run_purge(self, callback, *, only_pending=False, after_complete=None):
        # Backend wrapper и HistoryService образуют ОДНУ операцию. Только внешний
        # scope снимает intent, после RAM-cleanup и результата всех шагов.
        if getattr(self._operation_local, "active", False):
            return callback()
        with self._locked(repair=True) as (fd, _):
            if only_pending and not self.recovery_pending():
                return None
            created = self._begin_pending()
            self._write_epoch(fd, secrets.token_bytes(self._SIZE))
            self._operation_local.resumed = not created
            self._operation_local.active = True
            try:
                result = callback()
                if (isinstance(result, dict) and result.get("complete") is True
                        and result.get("ok") is not False and not result.get("errors")):
                    self._sync_directory()
                    os.unlink(os.path.join(self.directory, self._PENDING))
                    try:
                        self._sync_directory()
                    except BaseException:
                        self._begin_pending()
                        raise
                    # Разморозить backup до отпускания lock: следующий purge
                    # не должен получить запоздалый clear_purged предыдущего.
                    if after_complete is not None:
                        after_complete()
                return result
            finally:
                self._operation_local.active = False

    def _deny_pending(self):
        if self.recovery_pending():
            raise PlaintextExportDenied("purge_recovery_required")

    @contextmanager
    def snapshot(self):
        with self._locked(repair=True) as (_, epoch):
            self._deny_pending()
            yield epoch

    @contextmanager
    def publish(self, generation):
        with self._locked() as (_, epoch):
            self._deny_pending()
            if epoch != generation:
                raise PlaintextExportDenied("timeline_purge_in_progress")
            yield

    @contextmanager
    def purge(self):
        with self._locked(repair=True) as (fd, _):
            self._write_epoch(fd, secrets.token_bytes(self._SIZE))
            yield


_registry_lock = threading.Lock()
_registry = WeakValueDictionary()


def timeline_guard(store):
    """Все StateStore одного пути делят локальный lock и файловый barrier."""
    with _registry_lock:
        guard = getattr(store, "_timeline_purge_guard", None)
        if isinstance(guard, TimelinePurgeGuard):
            return guard
        key = os.path.realpath(os.fspath(store.data_dir))
        guard = _registry.get(key)
        if guard is None:
            guard = TimelinePurgeGuard(key)
            _registry[key] = guard
        store._timeline_purge_guard = guard
        return guard


def guard_timeline_purge(method):
    @wraps(method)
    def wrapped(self, params):
        confirm = params.get("confirm")
        if confirm is not True and confirm != "PURGE_ALL":
            return method(self, params)
        return timeline_guard(self.store).run_purge(lambda: method(self, params))
    return wrapped
