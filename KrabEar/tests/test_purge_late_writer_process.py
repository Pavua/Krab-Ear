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


@pytest.mark.parametrize(
    "failure", ["short_write", "partial_write", "ftruncate", "fsync", "symlink", "hardlink"]
)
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
        if failure in {"short_write", "partial_write"} or linked:
            target = "pwrite"
        else:
            target = failure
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
                if failure == "partial_write":
                    data, offset = args
                    # Реально частичная запись: 0 < n < len, байты легли на диск.
                    return real(fd, data[: len(data) // 2], offset)
                raise OSError(f"Синтетический отказ {failure} поколения")
            return real(fd, *args)

        if linked:
            from backend.state_store import StateStoreLockReplaced

            history_before = store.history_path.read_bytes()
            # rev3: flock по ссылке не исключает другие процессы — purge
            # отклоняется на первом же входе в lock, до любых удалений.
            with patch.object(os, target, fail_lock_fd), pytest.raises(StateStoreLockReplaced):
                HistoryService(store=store).handle_purge_all_data({"confirm": True})
            assert not reached, "Запись по ссылке запрещена до pwrite"
            assert outside.read_bytes() == b"PRIVATE_TEST_CANARY"
            assert store.history_path.read_bytes() == history_before
            assert key_path.read_bytes() == old_key
            return
        with patch.object(os, target, fail_lock_fd):
            result = HistoryService(store=store).handle_purge_all_data({"confirm": True})
        assert reached, "Проба обязана попасть в запись поколения"
        assert result["complete"] is False
        assert result["encryption_key_shredded"] is False
        assert "encryption_key" in result["errors"]
        assert key_path.read_bytes() == old_key


def _warm_child(root, old_id):
    """Независимый Store прогревает ключ, ленту, поиск и множество ID до purge."""
    store = __import__("backend.state_store", fromlist=["StateStore"]).StateStore(
        Path(root) / "profile", lock_acquire_timeout_sec=60
    )
    assert store.get_history_page(None, 10)[0][0]["id"] == old_id
    assert store.search_history("до удаления", None, 10)[0][0]["id"] == old_id
    with store._lock():
        assert store._ensure_active_ids_unlocked() == {old_id}
    assert store._history_crypto_instance is not None
    return store, store._history_crypto_instance


def _late_reader(root, old_id, ready, purged, output):
    """Первая операция после purge — только чтение и поиск (shared lock), без записи."""
    try:
        with _synthetic_world(root) as (_StateStore, _HistoryService, key_path):
            store, old_crypto = _warm_child(root, old_id)
            ready.set()
            assert purged.wait(20), "Purge не завершился"
            rows, _ = store.get_history_page(None, 10)
            found, _ = store.search_history("до удаления", None, 10)
            output.send({
                "pid": os.getpid(),
                "rows": [row["id"] for row in rows],
                "found": [row["id"] for row in found],
                "crypto_reset": store._history_crypto_instance is not old_crypto,
                "key_recreated": key_path.exists(),
            })
    finally:
        output.close()


def _keyless_writer(root, old_id, ready, purged, output):
    """После purge ключ недоступен: запись обязана отказать, а не уйти в plaintext."""
    try:
        with _synthetic_world(root) as (_StateStore, _HistoryService, _key_path):
            from backend import history_crypto
            from backend.state_store import HistoryEncryptionUnavailable

            store, old_crypto = _warm_child(root, old_id)
            ready.set()
            assert purged.wait(20), "Purge не завершился"
            outcome = "written"
            with patch.object(history_crypto, "build_history_crypto", lambda **_kw: None):
                try:
                    store.add_history_item(text="PLAINTEXT_CANARY после удаления")
                except HistoryEncryptionUnavailable:
                    outcome = "refused"
            output.send({
                "pid": os.getpid(),
                "outcome": outcome,
                "crypto_reset": store._history_crypto_instance is not old_crypto,
            })
    finally:
        output.close()


def _run_child_around_purge(tmp_path, target):
    """Запускает spawn-ребёнка, делает полный purge в родителе и возвращает отчёт."""
    ctx = multiprocessing.get_context("spawn")
    ready, purged = ctx.Event(), ctx.Event()
    receiver, sender = ctx.Pipe(duplex=False)
    process = None
    try:
        with _synthetic_world(tmp_path) as (StateStore, HistoryService, key_path):
            store, old_item = _seed(tmp_path, StateStore, key_path)
            process = ctx.Process(target=target, args=(
                str(tmp_path), old_item.id, ready, purged, sender,
            ))
            process.start()
            sender.close()
            assert ready.wait(20), "Дочерний Store не прогрел ключ и кэши"
            result = HistoryService(store=store).handle_purge_all_data({"confirm": True})
            assert result["complete"] is True
            assert result["encryption_key_shredded"] is True
            assert not key_path.exists()
            purged.set()
            assert receiver.poll(20), "Дочерний процесс не прислал отчёт"
            report = receiver.recv()
            process.join(5)
            assert process.exitcode == 0 and report["pid"] != os.getpid()
            return report, store, old_item, key_path
    finally:
        purged.set()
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


def test_reader_after_purge_drops_caches_without_recreating_key(tmp_path):
    """P2-01: read-only вход другого процесса видит пустую историю и не создаёт ключ."""
    report, _store, _old_item, key_path = _run_child_around_purge(tmp_path, _late_reader)
    assert report["rows"] == []
    assert report["found"] == []
    assert report["crypto_reset"] is True
    assert report["key_recreated"] is False
    assert not key_path.exists()


def test_writer_without_key_after_purge_refuses_instead_of_plaintext(tmp_path):
    """Q5: сброс кэша + удалённый ключ + недоступный keystore → отказ записи."""
    report, store, _old_item, _key_path = _run_child_around_purge(tmp_path, _keyless_writer)
    assert report["outcome"] == "refused"
    assert report["crypto_reset"] is True
    journals = [path for path in store._history_journal_paths() if path.exists()]
    for path in journals:
        assert b"PLAINTEXT_CANARY" not in path.read_bytes()


def test_missing_or_non_callable_publisher_retains_key(tmp_path):
    """P1-01: без публикатора поколения shred запрещён; удаление ключа не вызывается."""
    with _synthetic_world(tmp_path) as (StateStore, HistoryService, key_path):
        from backend import crypto_keystore

        store, _item = _seed(tmp_path, StateStore, key_path)
        old_key = key_path.read_bytes()
        deletes = []
        for variant in ("missing", "not_callable"):
            if variant == "missing":
                real_getattribute = type(store).__getattribute__

                def hide(self, name, _real=real_getattribute):
                    if name == "_advance_history_crypto_epoch_unlocked":
                        raise AttributeError(name)
                    return _real(self, name)

                hidden = patch.object(type(store), "__getattribute__", hide)
            else:
                hidden = patch.object(type(store), "_advance_history_crypto_epoch_unlocked", "nope")
            with hidden, patch.object(
                crypto_keystore, "delete_history_key", lambda: deletes.append(True) or True
            ):
                result = HistoryService(store=store).handle_purge_all_data({"confirm": True})
            assert result["complete"] is False, variant
            assert result["encryption_key_shredded"] is False, variant
            assert "encryption_key" in result["errors"], variant
            assert deletes == [], variant
            assert key_path.read_bytes() == old_key, variant


def test_lock_swapped_during_fsync_retains_key(tmp_path):
    """P1-02(б): подмена inode после успешной валидации и записи запрещает shred."""
    with _synthetic_world(tmp_path) as (StateStore, HistoryService, key_path):
        from backend import crypto_keystore

        store, _item = _seed(tmp_path, StateStore, key_path)
        old_key = key_path.read_bytes()
        lock_stat = store.lock_path.stat()
        real_fsync = os.fsync
        swapped = []
        deletes = []

        def fsync_then_swap(fd):
            real_fsync(fd)
            status = os.fstat(fd)
            if not swapped and (status.st_dev, status.st_ino) == (lock_stat.st_dev, lock_stat.st_ino):
                store.lock_path.rename(tmp_path / "orphaned.lock")
                store.lock_path.write_bytes(b"")
                swapped.append(True)

        with patch.object(os, "fsync", fsync_then_swap), patch.object(
            crypto_keystore, "delete_history_key", lambda: deletes.append(True) or True
        ):
            result = HistoryService(store=store).handle_purge_all_data({"confirm": True})
        assert swapped, "Подмена обязана случиться внутри записи поколения"
        assert result["complete"] is False
        assert result["encryption_key_shredded"] is False
        assert "encryption_key" in result["errors"]
        assert deletes == []
        assert key_path.read_bytes() == old_key


def test_each_purge_publishes_a_new_epoch(tmp_path):
    """Два purge подряд: поколение в lock-файле меняется каждый раз."""
    with _synthetic_world(tmp_path) as (StateStore, HistoryService, key_path):
        store, _item = _seed(tmp_path, StateStore, key_path)
        epochs = []
        for round_no in range(2):
            if round_no:
                store.add_history_item(text="между удалениями")
            result = HistoryService(store=store).handle_purge_all_data({"confirm": True})
            assert result["complete"] is True, round_no
            assert result["encryption_key_shredded"] is True, round_no
            epochs.append(store.lock_path.read_bytes())
        assert all(len(epoch) == 32 for epoch in epochs)
        assert epochs[0] != epochs[1]


def _poison_caches(store):
    """Кладёт в кэши маркеры, чтобы проверить их сброс при отказе входа."""
    from unittest.mock import MagicMock

    store._history_crypto_initialized = True
    store._history_crypto_instance = object()
    store._active_ids = {"stale-id"}
    store._search_index = MagicMock()
    store._recent_search_index = ["stale"]
    store._recent_search_index_signature = ("stale",)
    return store._search_index


def test_lock_path_swapped_between_open_and_flock_refuses_operation(tmp_path):
    """P2-02 rev3: flock на осиротевшем inode не пускает тело операции."""
    with _synthetic_world(tmp_path) as (StateStore, _HistoryService, key_path):
        from backend.state_store import StateStoreLockReplaced

        store, _item = _seed(tmp_path, StateStore, key_path)
        search_index = _poison_caches(store)
        real_flock = fcntl.flock
        orphan_fds = []

        def swap_before_flock(fd, operation):
            if not orphan_fds and not operation & fcntl.LOCK_UN:
                # Путь подменяется ПОСЛЕ open и ДО flock: fd смотрит на сироту.
                store.lock_path.rename(tmp_path / "orphaned.lock")
                store.lock_path.write_bytes(b"")
                orphan_fds.append(fd)
            return real_flock(fd, operation)

        entered = []
        with patch.object(fcntl, "flock", swap_before_flock):
            with pytest.raises(StateStoreLockReplaced):
                with store._lock():
                    entered.append(True)
        assert orphan_fds, "Подмена обязана случиться между open и flock"
        assert entered == [], "Тело операции не должно выполняться"
        assert store._history_crypto_instance is None
        assert store._history_crypto_initialized is False
        assert store._active_ids is None
        assert store._recent_search_index == []
        assert store._recent_search_index_signature is None
        search_index.clear.assert_called()
        assert store._lock_depth == {} and store._lock_fileobj == {} and store._lock_mode == {}
        with pytest.raises(OSError):
            os.fstat(orphan_fds[0])
        with open(tmp_path / "orphaned.lock", "rb") as orphan:
            real_flock(orphan.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        with store._lock():
            entered.append(True)
        assert entered == [True], "Следующий вход на валидном inode обязан пройти"


def test_persistent_hardlink_warning_is_rate_limited(tmp_path):
    """P2-01 rev3: устойчивый отказ identity не спамит warning на каждый вход."""
    with _synthetic_world(tmp_path) as (StateStore, _HistoryService, key_path):
        from backend import state_store as state_store_module
        from backend.state_store import StateStoreLockReplaced

        store, _item = _seed(tmp_path, StateStore, key_path)
        os.link(store.lock_path, tmp_path / "extra-link.lock")
        warnings = []
        with patch.object(state_store_module.logger, "warning",
                          lambda msg, *args, **_kw: warnings.append(msg % args if args else msg)):
            for _ in range(5):
                with pytest.raises(StateStoreLockReplaced):
                    with store._lock(shared=True):
                        pytest.fail("Тело операции не должно выполняться")
        replaced = [text for text in warnings if "lock-файл" in text]
        assert len(replaced) == 1, replaced
        assert store._lock_depth == {} and store._lock_fileobj == {}
        (tmp_path / "extra-link.lock").unlink()
        with store._lock(shared=True):
            pass
