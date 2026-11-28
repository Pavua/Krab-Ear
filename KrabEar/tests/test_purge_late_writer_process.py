"""P02-04: отдельный писатель переживает purge без старого ключа и RAM-кэшей."""
from contextlib import ExitStack, contextmanager
import fcntl
import json
import multiprocessing
import os
from pathlib import Path
import socket
import subprocess
from types import SimpleNamespace
from unittest.mock import patch

import pytest


@contextmanager
def _synthetic_world(root):
    """Файловая подмена keystore; внешние команды и соединения запрещены."""
    root = Path(root)
    key_path = root / "synthetic-key.bin"

    def forbidden(*_args, **_kwargs):
        raise AssertionError("Внешний эффект запрещён в изолированном тесте")

    with ExitStack() as stack:
        stack.enter_context(patch.object(subprocess, "Popen", forbidden))
        stack.enter_context(patch.object(socket.socket, "connect", forbidden))
        stack.enter_context(patch.object(socket.socket, "connect_ex", forbidden))
        stack.enter_context(patch.dict(os.environ, {
            "KRAB_EAR_PRIVACY_AUDIT_DIR": str(root / "audit"),
            "KRAB_EAR_SETTINGS_BACKUP_DIR": str(root / "settings-backups"),
        }))
        from backend import crypto_keystore, history_crypto, history_service, privacy_audit
        from backend.state_store import StateStore
        from backend import observability

        def build(*, allow_create=True):
            if not key_path.exists():
                if not allow_create:
                    return None
                key_path.write_bytes(os.urandom(32))
            return history_crypto.HistoryCrypto(key_path.read_bytes())

        def delete():
            key_path.unlink(missing_ok=True)
            return True

        stack.enter_context(patch.object(crypto_keystore, "_run_security", forbidden))
        stack.enter_context(patch.object(crypto_keystore, "delete_history_key", delete))
        stack.enter_context(patch.object(history_crypto, "build_history_crypto", build))
        stack.enter_context(patch.object(history_service, "add_breadcrumb", lambda **_kw: None))
        stack.enter_context(patch.object(observability, "add_breadcrumb", lambda **_kw: None))
        audit = SimpleNamespace(log_event_strict=lambda **_kw: "confirmed")
        stack.enter_context(patch.object(privacy_audit, "get_privacy_audit_logger", lambda: audit))
        yield StateStore, history_service.HistoryService, key_path


def _late_writer(root, old_id, ready, attempt, blocked, resume, output):
    """Прогревает независимый Store до purge, затем действительно ждёт его flock."""
    try:
        with _synthetic_world(root) as (StateStore, _HistoryService, _key_path):
            store = StateStore(Path(root) / "profile", lock_acquire_timeout_sec=60)
            assert store.get_history_page(None, 10)[0][0]["id"] == old_id
            store.search_history("до удаления", None, 10)
            with store._lock():
                assert store._ensure_active_ids_unlocked() == {old_id}
            old_crypto = store._history_crypto_instance
            assert old_crypto is not None
            ready.set()
            assert attempt.wait(20), "Purge не дошёл до shred"
            real_flock = fcntl.flock

            def observed_flock(fd, operation):
                try:
                    return real_flock(fd, operation)
                except BlockingIOError:
                    # Это подтверждение контенции от ядра, а не сигнал перед вызовом.
                    blocked.set()
                    assert resume.wait(20), "Purge не разрешил продолжить запись"
                    raise

            with patch.object(fcntl, "flock", observed_flock):
                item = store.add_history_item(text="после удаления")
                assert store._history_crypto_instance is not old_crypto
                with store._lock():
                    assert store._ensure_active_ids_unlocked() == {item.id}
                    assert store._recent_search_index == []
            output.send((os.getpid(), item.id))
    finally:
        output.close()


def _seed(root, StateStore, key_path):
    """Создаёт только синтетический зашифрованный профиль в tmp_path."""
    profile = root / "profile"
    profile.mkdir()
    (profile / "settings.json").write_text(
        json.dumps({"history_encryption_enabled": True}), encoding="utf-8"
    )
    key_path.write_bytes(os.urandom(32))
    store = StateStore(profile)
    item = store.add_history_item(text="до удаления")
    return store, item


def test_process_waiting_for_purge_discards_old_key_and_caches(tmp_path):
    """Поздняя запись шифруется новым ключом; старый ID остаётся в deletion ledger."""
    ctx = multiprocessing.get_context("spawn")
    ready, attempt, blocked, resume = (ctx.Event() for _ in range(4))
    receiver, sender = ctx.Pipe(duplex=False)
    process = None
    try:
        with _synthetic_world(tmp_path) as (StateStore, HistoryService, key_path):
            from backend import crypto_keystore
            from backend.history_crypto import HistoryCrypto
            from cryptography.exceptions import InvalidTag

            store, old_item = _seed(tmp_path, StateStore, key_path)
            old_key = key_path.read_bytes()
            process = ctx.Process(target=_late_writer, args=(
                str(tmp_path), old_item.id, ready, attempt, blocked, resume, sender,
            ))
            process.start()
            sender.close()
            assert ready.wait(20), "Дочерний Store не прогрел ключ и кэши"
            delete = crypto_keystore.delete_history_key

            def delete_after_contention():
                attempt.set()
                assert blocked.wait(20), "Настоящий flock не заблокировал писателя"
                return delete()

            with patch.object(crypto_keystore, "delete_history_key", delete_after_contention):
                result = HistoryService(store=store).handle_purge_all_data({"confirm": True})
            assert result["complete"] is True
            assert result["encryption_key_shredded"] is True
            assert not key_path.exists()
            resume.set()
            assert receiver.poll(20), "Писатель не завершил запись"
            pid, new_id = receiver.recv()
            process.join(5)
            assert process.exitcode == 0 and pid != os.getpid()
            assert key_path.read_bytes() != old_key
            reopened = StateStore(store.data_dir)
            rows, _ = reopened.get_history_page(None, 10)
            assert [(row["id"], row["text"]) for row in rows] == [(new_id, "после удаления")]
            with reopened._lock():
                assert old_item.id in reopened._load_deleted_ids_unlocked()
            ciphertext = reopened.history_path.read_text(encoding="utf-8").strip()
            with pytest.raises(InvalidTag):
                HistoryCrypto(old_key).decrypt_line(ciphertext)
    finally:
        resume.set()
        if process is not None and process.pid is not None:
            process.join(5)
            if process.is_alive():
                process.terminate()
                process.join(5)
            if process.is_alive():
                process.kill()
                process.join(5)
            assert not process.is_alive(), "Дочерний процесс не завершился"
            process.close()
        sender.close()
        receiver.close()


@pytest.mark.parametrize("failure", ["short_write", "fsync", "symlink", "hardlink"])
def test_epoch_failure_retains_key_and_marks_purge_incomplete(tmp_path, failure):
    """Небезопасный lock-файл или сбой записи поколения запрещает shred ключа."""
    with _synthetic_world(tmp_path) as (StateStore, HistoryService, key_path):
        store, _item = _seed(tmp_path, StateStore, key_path)
        old_key = key_path.read_bytes()
        linked = failure in {"symlink", "hardlink"}
        outside = tmp_path / "unrelated.txt"
        if linked:
            outside.write_bytes(b"PRIVATE_TEST_CANARY")
            store.lock_path.unlink()
            if failure == "symlink":
                store.lock_path.symlink_to(outside)
            else:
                os.link(outside, store.lock_path)
        lock_stat = store.lock_path.stat()
        target = "pwrite" if failure == "short_write" or linked else "fsync"
        real = getattr(os, target)
        reached = []

        def fail_lock_fd(fd, *args):
            status = os.fstat(fd)
            if (status.st_dev, status.st_ino) == (lock_stat.st_dev, lock_stat.st_ino):
                reached.append(True)
                if linked:
                    return real(fd, *args)
                if failure == "short_write":
                    return 0
                raise OSError("Синтетический отказ fsync поколения")
            return real(fd, *args)

        with patch.object(os, target, fail_lock_fd):
            result = HistoryService(store=store).handle_purge_all_data({"confirm": True})
        if linked:
            assert not reached, "Запись по ссылке запрещена до pwrite"
            assert outside.read_bytes() == b"PRIVATE_TEST_CANARY"
        else:
            assert reached, "Проба обязана попасть в запись поколения"
        assert result["complete"] is False
        assert result["encryption_key_shredded"] is False
        assert "encryption_key" in result["errors"]
        assert key_path.read_bytes() == old_key
