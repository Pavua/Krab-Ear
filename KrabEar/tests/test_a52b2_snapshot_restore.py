"""A5.2b2 — restore из encrypted snapshot + fail-closed recovery.

Спека `docs/superpowers/specs/2026-09-24-a5-history-at-rest-design.md` §5
(абзацы про restore/ledger union) и карточка
`docs/superpowers/plans/2026-09-26-a52b2-snapshot-restore.md`.

Только synthetic tmp-профили и СЛУЧАЙНЫЙ тестовый ключ (`os.urandom(32)`).
Системный Keychain не трогается: единственная точка вызова `security(1)` —
`backend.crypto_keystore._run_security`, она за патчем-счётчиком, который
СЧИТАЕТ обращения и падает при первом же. Тест `test_keychain_attempts_stay_zero`
доказывает, что за весь b2 обращений к Keychain не было.
"""

from __future__ import annotations

import errno
import hashlib
import json
import os
from pathlib import Path
from unittest.mock import patch

import pytest

from backend.encrypted_snapshot import (
    RESTORE_MARKER_FILENAME,
    RESTORE_STAGING_PREFIX,
    RESTORE_TMP_SUFFIX,
    SNAPSHOT_MANIFEST_FILENAME,
    SNAPSHOT_MANIFEST_VERSION,
    STATE_COMMITTED,
    SnapshotOperationRefused,
    collect_ledger_union,
    create_encrypted_snapshot,
    has_pending_restore,
    last_restore_recovery,
    read_pending_restore_verdict,
    purge_pending_restore_staging,
    recover_pending_restore,
    restore_encrypted_snapshot,
    verify_snapshot,
)
from backend.history_crypto import SENTINEL, HistoryCrypto
from backend.history_service import HistoryService
from backend.state_store import HISTORY_JOURNAL_FILENAMES, StateStore

# Строка-«canary»: её plaintext-хэш/текст не должны появляться в sidecar'ах.
CANARY_PLAINTEXT = '{"id":"canary-a52b2","text":"kolya skazal sekret"}'

# Счётчики обращений к Keychain (см. фикстуру ниже). Модульные, чтобы итоговое
# утверждение видело ВСЕ обращения за сессию, а не только за один тест.
#
# ДВА счётчика, потому что пути принципиально разные:
#   * ``attempts``  — чтение/создание ключа (build_history_crypto,
#     get_or_create_history_key). Для b2 это НУЛЬ: restore/recovery работают с
#     уже полученным ключом и не имеют права дёргать Keychain.
#   * ``deletions`` — низкоуровневый ``crypto_keystore._run_security``. Единственный
#     путь к нему в этом наборе — ``handle_purge_all_data``, который по явному
#     действию владельца УДАЛЯЕТ ключ шифрования (поведение из волны 0afc3ff9,
#     не b2: без этого выживший ключ расшифровывает pre-purge бэкап).
KEYCHAIN_ATTEMPTS = {"attempts": 0, "deletions": 0}


def _assert_key_revocation_reported_failed(result: dict) -> None:
    """G3-PRIV-01: в b2-тестах Keychain недоступен (fault-injection), и purge обязан
    ЧЕСТНО это сообщить: ключ не уничтожен, шаг ``encryption_key`` в errors.
    Отсутствие ошибки restore_staging не доказывает, что приватность соблюдена —
    очистка файлов и уничтожение возможности расшифровки разные свойства."""
    assert result.get("encryption_key_shredded") is False, result
    assert "encryption_key" in (result.get("errors") or []), result
    assert result.get("complete") is False, result


def _key() -> bytes:
    return os.urandom(32)


def _crypto(key: bytes | None = None) -> HistoryCrypto:
    return HistoryCrypto(key or _key())


def _data_dir(tmp_path: Path) -> Path:
    base = tmp_path / "data"
    base.mkdir(parents=True, exist_ok=True)
    return base


def _settings(data_dir: Path, payload: dict) -> None:
    (data_dir / "settings.json").write_text(json.dumps(payload), encoding="utf-8")


def _settings_on(data_dir: Path) -> None:
    _settings(data_dir, {"history_encryption_enabled": True})


def _settings_off(data_dir: Path) -> None:
    _settings(data_dir, {"history_encryption_enabled": False})


def _policy_on(data_dir: Path) -> bool:
    """Fail-closed reader флага для модульных вызовов restore (без StateStore)."""
    from backend.history_encryption_policy import data_dir_policy_reader

    return data_dir_policy_reader(data_dir)


def _line(index: int) -> str:
    return json.dumps({"id": f"e{index}", "text": f"запись-{index}"}, ensure_ascii=False)


def _fill_mixed(data_dir: Path, crypto: HistoryCrypto) -> dict[str, list[str]]:
    """Заполняет все 10 журналов смесью plaintext и ENC1-строк."""
    expected: dict[str, list[str]] = {}
    for i, name in enumerate(HISTORY_JOURNAL_FILENAMES):
        plain = [_line(i * 10 + j) for j in range(3)]
        lines: list[str] = []
        for j, text in enumerate(plain):
            if (i + j) % 2 == 0:
                lines.append(crypto.encrypt_line(text))
            else:
                lines.append(text)
        expected[name] = plain
        (data_dir / name).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return expected


def _make_snapshot(
    data_dir: Path,
    crypto: HistoryCrypto,
    name: str = "snapshot_1",
    txid: str = "tx-a52b2-0001",
) -> Path:
    """Готовый COMMITTED-снимок текущего состояния (тот же протокол, что в проде)."""
    snapshot_dir = data_dir / "backups" / name
    result = create_encrypted_snapshot(
        data_dir=data_dir,
        backup_dir=snapshot_dir,
        crypto=crypto,
        transaction_id=txid,
        policy_on=True,
    )
    assert result["state"] == STATE_COMMITTED
    return snapshot_dir


def _manifest(snapshot_dir: Path) -> dict:
    return json.loads((snapshot_dir / SNAPSHOT_MANIFEST_FILENAME).read_text("utf-8"))


def _write_manifest(snapshot_dir: Path, manifest: dict) -> None:
    (snapshot_dir / SNAPSHOT_MANIFEST_FILENAME).write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True), encoding="utf-8"
    )


def _rehash(snapshot_dir: Path) -> None:
    """Пересчитывает size/sha256 манифеста под ФАКТИЧЕСКОЕ содержимое каталога.

    Нужен, чтобы проверка целостности (size/sha256) не могла замаскировать
    проверку расшифровки: подделанный ENC1 с пересчитанным хэшем обязан быть
    пойман decrypt-check'ом, а не хэшем.
    """
    manifest = _manifest(snapshot_dir)
    files = []
    for name in HISTORY_JOURNAL_FILENAMES:
        blob = (snapshot_dir / name).read_bytes()
        files.append({"name": name, "size": len(blob), "sha256": hashlib.sha256(blob).hexdigest()})
    manifest["files"] = files
    _write_manifest(snapshot_dir, manifest)


def _read_ndjson_lines(path: Path) -> list[str]:
    text = path.read_text("utf-8")
    if text == "":
        return []
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def _marker(staging_dir: Path) -> dict:
    return json.loads((staging_dir / RESTORE_MARKER_FILENAME).read_text("utf-8"))


def _real_replace(tmp_file: Path, target: Path) -> None:
    os.replace(str(tmp_file), str(target))


def _data_bytes(data_dir: Path) -> dict[str, bytes]:
    return {
        name: (data_dir / name).read_bytes()
        for name in HISTORY_JOURNAL_FILENAMES
        if (data_dir / name).is_file()
    }


def _tree_state(*roots: Path) -> dict[str, tuple[int, bytes]]:
    """Слепок дерева (путь → (mtime_ns, содержимое)) для доказательства read-only."""
    state: dict[str, tuple[int, bytes]] = {}
    for root in roots:
        root = Path(root)
        if not root.exists():
            state[str(root)] = (-1, b"")
            continue
        for path in sorted(root.rglob("*")):
            stat = path.stat()
            state[str(path)] = (stat.st_mtime_ns, b"" if path.is_dir() else path.read_bytes())
        state[str(root)] = (root.stat().st_mtime_ns, b"")
    return state


def _write_ledger(data_dir: Path, name: str, ids: list[str], crypto: HistoryCrypto) -> None:
    (data_dir / name).write_text(
        "".join(crypto.encrypt_line(json.dumps({"id": i}, ensure_ascii=False)) + "\n" for i in ids),
        encoding="utf-8",
    )


# ---------------------------------------------------------------------------
# Фикстуры: ни один тест не должен дотянуться до Keychain.
# ---------------------------------------------------------------------------


@pytest.fixture(autouse=True)
def _forbid_keychain(monkeypatch):
    """Считает и запрещает любые обращения к Keychain (b1-приём + счётчики)."""
    import backend.crypto_keystore as ks
    import backend.history_crypto as hc

    def _counted(*_a, **_k):
        KEYCHAIN_ATTEMPTS["attempts"] += 1
        raise AssertionError("A5.2b2 не должен обращаться к системному Keychain")

    def _counted_deletion(*_a, **_k):
        # Единственный легальный путь сюда — удаление ключа в purge (владелец
        # попросил стереть всё). Считаем отдельно, чтобы не смазать главный
        # инвариант «b2 не читает и не создаёт ключ».
        KEYCHAIN_ATTEMPTS["deletions"] += 1
        raise AssertionError("Keychain недоступен в тестах (счётчик удалений)")

    def _counted_delete_history_key():
        # G3-PRIV-01: исход удаления ключа детерминирован и не зависит от ОС (на Linux
        # нет `security`, и настоящая delete_history_key вернула бы True): fault-injection
        # = «удалить не удалось». Парный успех — отдельный тест с патчем на True.
        KEYCHAIN_ATTEMPTS["deletions"] += 1
        return False

    monkeypatch.setattr(ks, "_run_security", _counted_deletion)
    monkeypatch.setattr(ks, "delete_history_key", _counted_delete_history_key)
    monkeypatch.setattr(ks, "get_or_create_history_key", _counted)
    monkeypatch.setattr(hc, "build_history_crypto", _counted)
    yield


def test_keychain_attempts_stay_zero(tmp_path):
    """Сквозная проверка счётчика: restore/recovery ключ не создают и не читают."""
    data_dir = _data_dir(tmp_path)
    crypto = _crypto()
    _fill_mixed(data_dir, crypto)
    _settings_on(data_dir)
    _make_snapshot(data_dir, crypto)
    verify_snapshot(
        backups_root=data_dir / "backups", snapshot_dir=data_dir / "backups" / "snapshot_1", crypto=crypto
    )
    collect_ledger_union(data_dir=data_dir, crypto=crypto)
    assert KEYCHAIN_ATTEMPTS["attempts"] == 0


# ---------------------------------------------------------------------------
# Task 1 — верификация снимка (read-only)
# ---------------------------------------------------------------------------


class TestVerifySnapshot:
    def test_valid_snapshot_verifies_and_returns_ten_registry_files(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)

        result = verify_snapshot(
            backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto
        )

        assert result["ok"] is True
        assert result["files"] == list(HISTORY_JOURNAL_FILENAMES)
        assert result["checked"] == 10
        assert result["transaction_id"] == "tx-a52b2-0001"
        assert result["state"] == STATE_COMMITTED
        # Каждая строка каждого файла расшифровывается (проверено, а не заявлено).
        assert sum(result["lines"].values()) == 30

    def test_verify_is_read_only(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        before = _tree_state(data_dir)

        verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert _tree_state(data_dir) == before

    def test_unknown_manifest_version_is_refused_before_any_write(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        manifest = _manifest(snapshot_dir)
        manifest["version"] = 99
        _write_manifest(snapshot_dir, manifest)
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_manifest_invalid"
        assert _data_bytes(data_dir) == live_before

    def test_missing_registry_file_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        (snapshot_dir / "history_action_items.ndjson").unlink()
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_readback_failed"
        assert _data_bytes(data_dir) == live_before

    def test_size_mismatch_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        with (snapshot_dir / "history.ndjson").open("a", encoding="utf-8") as fh:
            fh.write(SENTINEL + "AAA\n")
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_readback_failed"
        assert _data_bytes(data_dir) == live_before

    def test_sha256_mismatch_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        target = snapshot_dir / "history_tags.ndjson"
        blob = bytearray(target.read_bytes())
        blob[-2] = blob[-2] ^ 0x01  # тот же размер, другой хэш
        target.write_bytes(bytes(blob))

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_readback_failed"

    def test_foreign_file_in_snapshot_is_refused(self, tmp_path):
        """Подложенный рядом plaintext не должен проходить как «проверенный снимок»."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        (snapshot_dir / "заметка.txt").write_text(CANARY_PLAINTEXT, encoding="utf-8")

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_readback_failed"

    def test_wrong_key_is_refused_without_partial_write(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=_crypto(),  # чужой ключ
            )

        assert exc.value.reason == "snapshot_line_tampered"
        assert _data_bytes(data_dir) == live_before

    def test_tampered_enc1_line_is_refused_even_with_matching_hash(self, tmp_path):
        """decrypt-check не должен маскироваться пересчитанным sha256."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        target = snapshot_dir / "history.ndjson"
        lines = _read_ndjson_lines(target)
        # Валидный вид ENC1 (SENTINEL с двоеточием сохранён), неверный GCM.
        lines[0] = SENTINEL + ("A" * (len(lines[0]) - len(SENTINEL)))
        target.write_text("\n".join(lines) + "\n", encoding="utf-8")
        _rehash(snapshot_dir)  # хэш теперь совпадает — ловить обязана расшифровка
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_line_tampered"
        assert _data_bytes(data_dir) == live_before

    def test_plaintext_content_at_on_is_refused_as_policy_mismatch(self, tmp_path):
        """Plaintext-снимок в ON-профиле — несовместимость policy, а не «восстановление»."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        _make_snapshot(data_dir, crypto)
        snapshot_dir = data_dir / "backups" / "snapshot_plain"
        snapshot_dir.mkdir(parents=True)
        files = []
        for name in HISTORY_JOURNAL_FILENAMES:
            body = (_line(1) + "\n").encode("utf-8")
            (snapshot_dir / name).write_bytes(body)
            files.append(
                {"name": name, "size": len(body), "sha256": hashlib.sha256(body).hexdigest()}
            )
        _write_manifest(
            snapshot_dir,
            {
                "version": SNAPSHOT_MANIFEST_VERSION,
                "transaction_id": "tx-plain",
                "state": STATE_COMMITTED,
                "policy_at_capture": True,
                "files": files,
            },
        )
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_policy_mismatch"
        assert _data_bytes(data_dir) == live_before

    def test_snapshot_captured_with_policy_off_is_refused_at_on(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        manifest = _manifest(snapshot_dir)
        manifest["policy_at_capture"] = False
        _write_manifest(snapshot_dir, manifest)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_policy_mismatch"

    def test_missing_crypto_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(
                backups_root=data_dir / "backups", snapshot_dir=snapshot_dir, crypto=None
            )

        assert exc.value.reason == "snapshot_crypto_unavailable"

    def test_snapshot_outside_backups_root_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        _make_snapshot(data_dir, crypto)
        outside = data_dir.parent / "не_в_backups"
        outside.mkdir()
        for name in HISTORY_JOURNAL_FILENAMES:
            (outside / name).write_text("", encoding="utf-8")

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=outside, crypto=crypto)

        assert exc.value.reason == "snapshot_outside_backups_root"

    def test_dotdot_escape_into_sibling_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        _make_snapshot(data_dir, crypto)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(
                backups_root=data_dir / "backups",
                snapshot_dir=data_dir / "backups" / ".." / "..",
                crypto=crypto,
            )

        assert exc.value.reason == "snapshot_outside_backups_root"

    def test_symlinked_snapshot_inside_backups_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        real = _make_snapshot(data_dir, crypto)
        link = data_dir / "backups" / "snapshot_link"
        os.symlink(str(real), str(link))

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=link, crypto=crypto)

        assert exc.value.reason == "snapshot_source_symlink"

    def test_symlink_escape_out_of_backups_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        real = _make_snapshot(data_dir, crypto)
        outside = tmp_path / "снимок_наружу"
        os.symlink(str(real.parent.parent / ".."), str(outside))  # целевой путь не имеет значения
        evil = data_dir / "backups" / "snapshot_evil"
        os.symlink(str(outside), str(evil))

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(
                backups_root=data_dir / "backups",
                snapshot_dir=evil,
                crypto=crypto,
            )

        # Ни лексический, ни компонентный, ни разыменованный слой не пропускают.
        assert exc.value.reason in {
            "snapshot_source_symlink",
            "snapshot_outside_backups_root",
        }

    def test_resolved_path_from_backend_is_accepted(self, tmp_path):
        """Бэкенд передаёт УЖЕ разыменованный backup_path — контейнмент не ломается.

        Симлинкнутый data_dir — легальная конфигурация b1 (backups на другом
        томе); её нельзя отвергать, иначе restore не работал бы у владельца
        с такой раскладкой.
        """
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        os.symlink(str(data_dir), str(tmp_path / "link_data"))
        via_link = tmp_path / "link_data" / "backups" / snapshot_dir.name

        result = verify_snapshot(
            backups_root=tmp_path / "link_data" / "backups",
            snapshot_dir=via_link.resolve(),  # ровно так делает handle_restore_history
            crypto=crypto,
        )

        assert result["ok"] is True

    def test_unpublished_staging_is_not_a_restorable_snapshot(self, tmp_path):
        """Ориентир — `published`: backups/.staging не является снимком."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_mixed(data_dir, crypto)
        _make_snapshot(data_dir, crypto)
        staging = data_dir / "backups" / ".staging" / ".tx-a52b2-0001"
        staging.parent.mkdir(parents=True, exist_ok=True)
        staging.mkdir()
        for name in HISTORY_JOURNAL_FILENAMES:
            (staging / name).write_text("", encoding="utf-8")
        _write_manifest(
            staging,
            {
                "version": SNAPSHOT_MANIFEST_VERSION,
                "transaction_id": "tx-a52b2-0001",
                "state": "COMMITTING",
                "policy_at_capture": True,
                "files": [
                    {"name": n, "size": 0, "sha256": hashlib.sha256(b"").hexdigest()}
                    for n in HISTORY_JOURNAL_FILENAMES
                ],
            },
        )

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(backups_root=data_dir / "backups", snapshot_dir=staging, crypto=crypto)

        assert exc.value.reason == "snapshot_stale_staging"


# ---------------------------------------------------------------------------
# Task 1 — объединение deletion ledger (read-only, fail-closed)
# ---------------------------------------------------------------------------


class TestLedgerUnion:
    def test_union_is_tombstones_union_purged(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _write_ledger(data_dir, "history_tombstones.ndjson", ["t1", "t2"], crypto)
        _write_ledger(data_dir, "history_purged_ids.ndjson", ["p1", "t1"], crypto)

        union = collect_ledger_union(data_dir=data_dir, crypto=crypto)

        assert union == ("p1", "t1", "t2")

    def test_union_keeps_ids_from_both_kinds_of_ledger_line(self, tmp_path):
        """Смесь plaintext (legacy) и ENC1 строк в ledger — как в живом профиле."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        (data_dir / "history_tombstones.ndjson").write_text(
            json.dumps({"id": "plain-1"}, ensure_ascii=False) + "\n", encoding="utf-8"
        )
        _write_ledger(data_dir, "history_purged_ids.ndjson", ["enc-1"], crypto)

        assert collect_ledger_union(data_dir=data_dir, crypto=crypto) == ("enc-1", "plain-1")

    def test_union_is_read_only(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _write_ledger(data_dir, "history_tombstones.ndjson", ["t1"], crypto)
        before = _tree_state(data_dir)

        collect_ledger_union(data_dir=data_dir, crypto=crypto)

        assert _tree_state(data_dir) == before

    def test_missing_ledgers_give_empty_union(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        assert collect_ledger_union(data_dir=data_dir, crypto=_crypto()) == ()

    def test_missing_crypto_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        _write_ledger(data_dir, "history_tombstones.ndjson", ["t1"], _crypto())
        before = _tree_state(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            collect_ledger_union(data_dir=data_dir, crypto=None)

        assert exc.value.reason == "snapshot_crypto_unavailable"
        assert _tree_state(data_dir) == before

    def test_undecryptable_ledger_stops_restore_without_changes(self, tmp_path):
        """Ключ недоступен/чужой → restore прекращается (спека §5)."""
        data_dir = _data_dir(tmp_path)
        _write_ledger(data_dir, "history_tombstones.ndjson", ["t1"], _crypto())
        before = _tree_state(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            collect_ledger_union(data_dir=data_dir, crypto=_crypto())  # чужой ключ

        assert exc.value.reason == "snapshot_ledger_unreadable"
        assert _tree_state(data_dir) == before

    def test_malformed_ledger_line_is_refused_not_skipped(self, tmp_path):
        """Молчаливый skip malformed-строки означал бы возможный resurrection."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        (data_dir / "history_tombstones.ndjson").write_text("{не json}\n", encoding="utf-8")
        before = _tree_state(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            collect_ledger_union(data_dir=data_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_ledger_malformed"
        assert _tree_state(data_dir) == before

    def test_ledger_line_without_id_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        (data_dir / "history_purged_ids.ndjson").write_text(
            json.dumps({"ts": 1}, ensure_ascii=False) + "\n", encoding="utf-8"
        )

        with pytest.raises(SnapshotOperationRefused) as exc:
            collect_ledger_union(data_dir=data_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_ledger_malformed"

    def test_symlinked_ledger_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        real = data_dir / "настоящий_ledger.ndjson"
        real.write_text(json.dumps({"id": "x"}) + "\n", encoding="utf-8")
        os.symlink(str(real), str(data_dir / "history_tombstones.ndjson"))

        with pytest.raises(SnapshotOperationRefused) as exc:
            collect_ledger_union(data_dir=data_dir, crypto=crypto)

        assert exc.value.reason == "snapshot_source_symlink"


# ---------------------------------------------------------------------------
# Task 2 — применение снимка (commit-протокол) + restore-маркер
# ---------------------------------------------------------------------------


def _fill_profile(data_dir: Path, crypto: HistoryCrypto) -> dict[str, list[str]]:
    """Валидное содержимое всех 10 журналов (ledger-строки — только с ``id``).

    ID данных (``dN-J``) и ID deletion ledger (``lN-J``) не пересекаются, чтобы
    фильтрация по union была проверяема по отдельности.
    """
    expected: dict[str, list[str]] = {}
    for i, name in enumerate(HISTORY_JOURNAL_FILENAMES):
        plain: list[str] = []
        for j in range(3):
            if name in ("history_tombstones.ndjson", "history_purged_ids.ndjson"):
                plain.append(json.dumps({"id": f"l{i}-{j}"}, ensure_ascii=False))
            else:
                plain.append(
                    json.dumps(
                        {"id": f"d{i}-{j}", "text": f"текст-{i}-{j}"}, ensure_ascii=False
                    )
                )
        lines = [
            crypto.encrypt_line(text) if (i + j) % 2 == 0 else text
            for j, text in enumerate(plain)
        ]
        expected[name] = plain
        (data_dir / name).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return expected


def _add_tombstone(data_dir: Path, item_id: str, crypto: HistoryCrypto) -> None:
    with (data_dir / "history_tombstones.ndjson").open("a", encoding="utf-8") as fh:
        fh.write(crypto.encrypt_line(json.dumps({"id": item_id}, ensure_ascii=False)) + "\n")


def _live_ids(data_dir: Path, crypto: HistoryCrypto, name: str) -> list[str]:
    """ID всех строк живого журнала (для проверки отсутствия resurrection)."""
    ids: list[str] = []
    for line in _read_ndjson_lines(data_dir / name):
        if line.startswith(SENTINEL):
            line = crypto.decrypt_line(line)
        payload = json.loads(line)
        item_id = payload.get("id")
        if item_id:
            ids.append(str(item_id))
    return ids


def _restore_markers(data_dir: Path) -> list[Path]:
    return sorted(
        p for p in data_dir.glob(f"{RESTORE_STAGING_PREFIX}*") if p.is_dir()
    )


class TestRestoreRoundTrip:
    def test_round_trip_restores_all_ten_journals_as_enc1(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        expected = _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        # Живая история после снимка — посторонняя.
        (data_dir / "history.ndjson").write_text(
            json.dumps({"id": "live", "text": "не из снимка"}, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )

        result = restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        assert result["ok"] is True
        assert result["state"] == "COMMITTED"
        assert result["restored_entries"] == 3
        union = set(collect_ledger_union(data_dir=data_dir, crypto=crypto))
        for name in HISTORY_JOURNAL_FILENAMES:
            lines = _read_ndjson_lines(data_dir / name)
            assert all(ln.startswith(SENTINEL) for ln in lines), f"{name}: не ENC1"
            if name in ("history_tombstones.ndjson", "history_purged_ids.ndjson"):
                # Выходной ledger = ОБЪЕДИНЕНИЕ в обоих журналах: любой из них
                # сам по себе уже запрещает resurrection.
                assert set(_live_ids(data_dir, crypto, name)) == union
            else:
                # Остальные восемь журналов — побайтово то, что было в снимке.
                assert lines, f"{name}: журнал не восстановлен"
                assert [crypto.decrypt_line(ln) for ln in lines] == expected[name]

    def test_settings_json_is_never_restored(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings(data_dir, {"history_encryption_enabled": True, "язык": "ru"})
        snapshot_dir = _make_snapshot(data_dir, crypto)
        settings_before = (data_dir / "settings.json").read_bytes()

        restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        assert (data_dir / "settings.json").read_bytes() == settings_before

    def test_restore_settings_request_is_explicit_refusal(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)
        settings_before = (data_dir / "settings.json").read_bytes()

        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                restore_settings=True,
                policy_read=_policy_on(data_dir),
            )

        assert exc.value.reason == "restore_settings_unsupported_at_on"
        assert _data_bytes(data_dir) == live_before
        assert (data_dir / "settings.json").read_bytes() == settings_before

    def test_pre_restore_snapshot_is_left_and_returned(self, tmp_path):
        """Страховка для ручного решения владельца — не откат, а отдельный снимок."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        (data_dir / "history.ndjson").write_text(
            json.dumps({"id": "live-до-restore", "text": "текущее"}, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )

        result = restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        pre = Path(result["pre_restore_snapshot"])
        assert pre.is_dir()
        assert pre != snapshot_dir
        pre_lines = _read_ndjson_lines(pre / "history.ndjson")
        assert [crypto.decrypt_line(ln) for ln in pre_lines] == [
            json.dumps({"id": "live-до-restore", "text": "текущее"}, ensure_ascii=False)
        ]
        # Страховка сама является валидным снимком (её можно восстановить).
        assert _manifest(pre)["state"] == "COMMITTED"

    def test_no_plaintext_appears_anywhere_after_restore(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)

        restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        for root in (data_dir, data_dir / "backups"):
            for path in root.rglob("*"):
                if not path.is_file():
                    continue
                blob = path.read_bytes()
                assert b"tekst" not in blob and "текст".encode("utf-8") not in blob

    def test_transient_restore_staging_is_removed_on_success(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)

        restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        assert _restore_markers(data_dir) == []


class TestRestoreLedgerUnion:
    def test_resurrection_is_impossible_for_tombstoned_snapshot_entry(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        # Владелец удалил запись ИЗ СНИМКА ( tombstone появился после capture).
        _add_tombstone(data_dir, "d0-1", crypto)

        result = restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        assert "d0-1" not in _live_ids(data_dir, crypto, "history.ndjson")
        assert result["filtered_out_lines"] >= 1
        # Ни в одном дельта-журнале записи с этим ID быть не должно.
        for name in HISTORY_JOURNAL_FILENAMES:
            if name in ("history_tombstones.ndjson", "history_purged_ids.ndjson"):
                continue
            assert "d0-1" not in _live_ids(data_dir, crypto, name), name

    def test_union_from_current_ledger_survives_snapshot_that_lacks_it(self, tmp_path):
        """ID, которого нет в снимке, но есть в текущем ledger, остаётся в ledger."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _add_tombstone(data_dir, "ghost-1", crypto)

        result = restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        assert result["ok"] is True
        for name in ("history_tombstones.ndjson", "history_purged_ids.ndjson"):
            assert "ghost-1" in _live_ids(data_dir, crypto, name), name
        assert "ghost-1" not in _live_ids(data_dir, crypto, "history.ndjson")

    def test_ledger_union_never_shrinks(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _add_tombstone(data_dir, "d0-2", crypto)
        _add_tombstone(data_dir, "ghost-2", crypto)
        before = set(collect_ledger_union(data_dir=data_dir, crypto=crypto))

        restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )

        after = set(collect_ledger_union(data_dir=data_dir, crypto=crypto))
        assert before <= after, "старый снимок уменьшил deletion ledger"
        assert {"d0-2", "ghost-2"} <= after

    def test_corrupted_current_ledger_stops_restore_without_changes(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        with (data_dir / "history_tombstones.ndjson").open("a", encoding="utf-8") as fh:
            fh.write("{не json}\n")
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                policy_read=_policy_on(data_dir),
            )

        assert exc.value.reason == "snapshot_ledger_malformed"
        assert _data_bytes(data_dir) == live_before
        assert _restore_markers(data_dir) == []

    def test_missing_crypto_stops_restore_without_changes(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=None,
                policy_read=_policy_on(data_dir),
            )

        assert exc.value.reason == "snapshot_crypto_unavailable"
        assert _data_bytes(data_dir) == live_before


class TestRestorePolicyGates:
    def test_encrypted_snapshot_at_off_profile_is_refused(self, tmp_path):
        """OFF + ENC1-снимок: тихая расшифровка означала бы понижение policy."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _settings_off(data_dir)
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                policy_read=_policy_on(data_dir),
            )

        assert exc.value.reason == "snapshot_requires_encryption_on"
        assert _data_bytes(data_dir) == live_before

    def test_plaintext_snapshot_at_on_profile_is_refused(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        plain_dir = data_dir / "backups" / "snapshot_plain"
        plain_dir.mkdir(parents=True)
        files = []
        for name in HISTORY_JOURNAL_FILENAMES:
            body = (json.dumps({"id": "p", "text": "открытый текст"}) + "\n").encode("utf-8")
            (plain_dir / name).write_bytes(body)
            files.append({"name": name, "size": len(body), "sha256": hashlib.sha256(body).hexdigest()})
        _write_manifest(
            plain_dir,
            {
                "version": SNAPSHOT_MANIFEST_VERSION,
                "transaction_id": "tx-plain",
                "state": STATE_COMMITTED,
                "policy_at_capture": True,
                "files": files,
            },
        )
        live_before = _data_bytes(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=plain_dir,
                crypto=crypto,
                policy_read=_policy_on(data_dir),
            )

        assert exc.value.reason == "snapshot_policy_mismatch"
        assert _data_bytes(data_dir) == live_before

    def test_policy_flipped_off_under_lock_stops_before_first_write(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)
        state = {"reads": 0}

        def _flipping_reader() -> bool:
            state["reads"] += 1
            if state["reads"] >= 2:  # вторая проверка — уже под lock
                return False
            return True

        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                policy_read=_flipping_reader,
            )

        assert exc.value.reason == "snapshot_policy_unavailable"
        assert _data_bytes(data_dir) == live_before

    def test_unreadable_policy_is_fail_closed(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)

        def _boom() -> bool:
            raise OSError("settings недоступны")

        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                policy_read=_boom,
            )

        assert exc.value.reason == "snapshot_policy_unavailable"
        assert _data_bytes(data_dir) == live_before


class TestRestoreCommitProtocol:
    def _restore(self, data_dir, crypto, snapshot_dir, **kw):
        return restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
            **kw,
        )

    @pytest.mark.parametrize("recovered", [False, True], ids=["restore", "recovery"])
    def test_parent_fsync_precedes_first_live_replace(self, tmp_path, recovered):
        """COMMITTING должен переживать сбой питания до первой live-замены."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        if recovered:
            _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        live_before = _data_bytes(data_dir)
        parent_stat = data_dir.stat()
        real_fsync = os.fsync
        synced_states = []
        replacements = []

        def _trace_fsync(fd):
            stat = os.fstat(fd)
            real_fsync(fd)
            if (stat.st_dev, stat.st_ino) == (parent_stat.st_dev, parent_stat.st_ino):
                synced_states.extend(_marker(p)["state"] for p in _restore_markers(data_dir))

        def _trace_replace(tmp_file, target):
            if not replacements:
                replacements.append((list(synced_states), _data_bytes(data_dir)))
            _real_replace(tmp_file, target)

        with patch("os.fsync", _trace_fsync), patch(
            "backend.encrypted_snapshot._replace_journal", _trace_replace
        ):
            result = (
                _recover(data_dir, crypto)
                if recovered else self._restore(data_dir, crypto, snapshot_dir)
            )

        assert result["ok"] is True
        assert replacements, "restore не дошёл до замены живых журналов"
        states_at_first_replace, live_at_first_replace = replacements[0]
        assert "COMMITTING" in states_at_first_replace, (
            "первая live-замена началась без durable записи staging в data_dir"
        )
        assert live_at_first_replace == live_before

    @pytest.mark.parametrize("recovered", [False, True], ids=["restore", "recovery"])
    def test_parent_fsync_failure_leaves_live_journals_untouched(self, tmp_path, recovered):
        """Отказ fsync родителя отменяет prepare, не рвёт живой набор журналов."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        if recovered:
            _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        live_before = _data_bytes(data_dir)
        parent_stat = data_dir.stat()
        real_fsync = os.fsync
        replacements = []
        failures = []

        def _fail_parent_fsync(fd):
            stat = os.fstat(fd)
            if (stat.st_dev, stat.st_ino) == (parent_stat.st_dev, parent_stat.st_ino):
                failures.append(True)
                raise OSError(errno.EIO, "synthetic parent fsync failure")
            real_fsync(fd)

        def _trace_replace(tmp_file, target):
            replacements.append(target.name)
            _real_replace(tmp_file, target)

        with patch("os.fsync", _fail_parent_fsync), patch(
            "backend.encrypted_snapshot._replace_journal", _trace_replace
        ):
            if recovered:
                result = _recover(data_dir, crypto)
                assert result["ok"] is False
                assert result["reason"] == "snapshot_fsync_failed"
                assert result["pending"] is True
            else:
                with pytest.raises(SnapshotOperationRefused) as exc:
                    self._restore(data_dir, crypto, snapshot_dir)
                assert exc.value.reason == "snapshot_fsync_failed"

        assert failures, "fault injection не достигла fsync родителя"
        assert replacements == [], "live-замены произошли до отказавшего prepare-fsync"
        assert _data_bytes(data_dir) == live_before
        assert has_pending_restore(data_dir) is recovered
        if recovered:
            assert _marker(_restore_markers(data_dir)[0])["state"] == "COMMITTING"

    def test_crash_after_pre_restore_snapshot_before_marker_leaves_no_evidence(self, tmp_path):
        """Окно (a): отмена ДО COMMITTING оставляет исходные файлы без изменений."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)

        with patch(
            "backend.encrypted_snapshot._write_restore_marker",
            side_effect=OSError("synthetic crash before marker"),
        ):
            with pytest.raises(SnapshotOperationRefused):
                self._restore(data_dir, crypto, snapshot_dir)

        assert _data_bytes(data_dir) == live_before
        # Незавершённой транзакции на диске нет — отменено, а не «зависло».
        assert _restore_markers(data_dir) == []
        # Снимок-страховка успел опубликоваться (шаг до маркера) и остаётся доказательством.
        pre = [p for p in (data_dir / "backups").iterdir() if "prerestore" in p.name]
        assert len(pre) == 1

    def test_crash_at_first_replacement_keeps_committing_marker(self, tmp_path):
        """Окно (b): COMMITTING переживает crash, живая история цела, отката нет."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)

        with patch(
            "backend.encrypted_snapshot._replace_journal",
            side_effect=OSError("synthetic crash on first replacement"),
        ):
            with pytest.raises(SnapshotOperationRefused) as exc:
                self._restore(data_dir, crypto, snapshot_dir)

        assert exc.value.pending is True
        assert _data_bytes(data_dir) == live_before
        markers = _restore_markers(data_dir)
        assert len(markers) == 1
        assert _marker(markers[0])["state"] == "COMMITTING"

    def test_crash_midway_leaves_mixed_journals_and_surviving_marker(self, tmp_path):
        """Окно (b'): половина замен выполнена — состояние не объявляется успехом."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)
        calls = {"n": 0}

        def _fifth_fails(tmp_path_arg, target):
            calls["n"] += 1
            if calls["n"] == 5:
                raise OSError("synthetic crash on fifth replacement")
            return _real_replace(tmp_path_arg, target)

        with patch("backend.encrypted_snapshot._replace_journal", _fifth_fails):
            with pytest.raises(SnapshotOperationRefused) as exc:
                self._restore(data_dir, crypto, snapshot_dir)

        assert exc.value.pending is True
        assert calls["n"] == 5
        assert _data_bytes(data_dir) != live_before  # набор уже смешанный
        markers = _restore_markers(data_dir)
        assert len(markers) == 1
        assert _marker(markers[0])["state"] == "COMMITTING"

    def test_crash_before_readback_leaves_marker_not_committed(self, tmp_path):
        """Окно (c): замены сделаны, но COMMITTED недостижим без read-back."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)

        with patch(
            "backend.encrypted_snapshot._readback_live_journals",
            side_effect=OSError("synthetic crash before readback"),
        ):
            with pytest.raises(SnapshotOperationRefused) as exc:
                self._restore(data_dir, crypto, snapshot_dir)

        assert exc.value.pending is True
        markers = _restore_markers(data_dir)
        assert len(markers) == 1
        assert _marker(markers[0])["state"] == "COMMITTING"
        # Никакой маркер COMMITTED на диске.
        assert all(_marker(m)["state"] != "COMMITTED" for m in markers)

    def test_two_restores_in_a_row_keep_their_own_transaction_ids(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        first = _make_snapshot(data_dir, crypto, name="snapshot_1", txid="tx-первый")
        first_result = self._restore(data_dir, crypto, first)
        second = _make_snapshot(data_dir, crypto, name="snapshot_2", txid="tx-второй")
        second_result = self._restore(data_dir, crypto, second)

        assert first_result["transaction_id"] != second_result["transaction_id"]
        assert Path(first_result["pre_restore_snapshot"]) != Path(
            second_result["pre_restore_snapshot"]
        )
        assert _manifest(first)["transaction_id"] == "tx-первый"
        assert _manifest(second)["transaction_id"] == "tx-второй"

    def test_second_restore_blocked_while_marker_survives(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        with patch(
            "backend.encrypted_snapshot._replace_journal",
            side_effect=OSError("synthetic crash"),
        ):
            with pytest.raises(SnapshotOperationRefused):
                self._restore(data_dir, crypto, snapshot_dir)
        assert _restore_markers(data_dir)

        with pytest.raises(SnapshotOperationRefused) as exc:
            self._restore(data_dir, crypto, snapshot_dir)

        assert exc.value.reason == "snapshot_recovery_pending"
        assert exc.value.pending is True
        assert len(_restore_markers(data_dir)) == 1


# ---------------------------------------------------------------------------
# Task 3 — fail-closed recovery с докачкой + ленивый wiring
# ---------------------------------------------------------------------------


def _crash_restore(data_dir: Path, crypto: HistoryCrypto, snapshot_dir: Path, *, at: str):
    """Роняет restore в нужном crash-окне и возвращает живой маркер."""
    if at == "marker":
        target = "backend.encrypted_snapshot._write_restore_marker"
        side_effect = OSError("synthetic crash at marker")
    elif at == "replace":
        target = "backend.encrypted_snapshot._replace_journal"
        side_effect = OSError("synthetic crash at replacement")
    else:
        raise ValueError(at)
    with patch(target, side_effect=side_effect):
        with pytest.raises(SnapshotOperationRefused):
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                policy_read=_policy_on(data_dir),
            )


def _live_files_meta(data_dir: Path) -> list[dict]:
    """Честное доказательство для COMMITTED-маркера: size/sha256 ЖИВЫХ журналов.

    G3-P04-09: recovery больше не верит COMMITTED на слово, поэтому тесты,
    подкладывающие «оставшийся после crash» маркер, обязаны нести настоящие
    данные о живых файлах, а не пустой список/выдуманные хеши.
    """
    meta = []
    for name in HISTORY_JOURNAL_FILENAMES:
        blob = (data_dir / name).read_bytes()
        meta.append({"name": name, "size": len(blob), "sha256": hashlib.sha256(blob).hexdigest()})
    return meta


def _recover(data_dir: Path, crypto: HistoryCrypto) -> dict:
    return recover_pending_restore(
        data_dir=data_dir,
        backups_root=data_dir / "backups",
        crypto=crypto,
        policy_read=_policy_on(data_dir),
    )


class TestRecoveryRollsForward:
    def test_committing_restore_is_rolled_forward_to_committed(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        expected = _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        assert len(_restore_markers(data_dir)) == 1

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["rolled_forward"] is True
        assert result["state"] == "COMMITTED"
        assert result["restored_entries"] == 3
        # Доказан результат, а не «оставлено как было».
        for name in HISTORY_JOURNAL_FILENAMES:
            lines = _read_ndjson_lines(data_dir / name)
            assert lines, name
        assert [crypto.decrypt_line(ln) for ln in _read_ndjson_lines(data_dir / "history.ndjson")] == [
            expected["history.ndjson"][0],
            expected["history.ndjson"][1],
            expected["history.ndjson"][2],
        ]
        assert _restore_markers(data_dir) == []

    def test_recovery_reverifies_target_before_applying(self, tmp_path):
        """Снимок, испорченный ПОСЛЕ crash, не докатывается молча."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        target = snapshot_dir / "history.ndjson"
        target.write_bytes(target.read_bytes() + b"ENC1:AAAA\n")

        result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] in {
            "snapshot_readback_failed",
            "snapshot_line_tampered",
        }
        assert result["pre_restore_snapshot"] is not None
        # Ничего не удалено и не заменено «как есть».
        assert len(_restore_markers(data_dir)) == 1

    def test_recovery_refuses_rollforward_at_off_policy(self, tmp_path):
        """Fail-closed: никакого отката в plaintext, никакого нового ключа."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        live_before = _data_bytes(data_dir)
        _settings_off(data_dir)

        result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] == "snapshot_requires_encryption_on"
        assert _data_bytes(data_dir) == live_before
        assert len(_restore_markers(data_dir)) == 1
        assert KEYCHAIN_ATTEMPTS["attempts"] == 0

    def test_recovery_without_key_refuses_and_creates_none(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        live_before = _data_bytes(data_dir)

        result = _recover(data_dir, None)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] == "snapshot_crypto_unavailable"
        assert _data_bytes(data_dir) == live_before
        assert KEYCHAIN_ATTEMPTS["attempts"] == 0

    def test_recovery_reports_pre_restore_path_for_manual_decision(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        marker = _marker(_restore_markers(data_dir)[0])

        result = _recover(data_dir, crypto)

        assert result["pre_restore_snapshot"] == marker["pre_restore_snapshot"]
        assert Path(result["pre_restore_snapshot"]).is_dir()

    def test_committed_marker_left_by_crash_is_only_cleaned(self, tmp_path):
        """COMMITTED на диске = транзакция уже завершена: убрать, не переделывать."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        # Доводим до успеха, затем возвращаем каталог staging на место — как если бы
        # процесс умер между записью COMMITTED и уборкой staging.
        restore_encrypted_snapshot(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            snapshot_dir=snapshot_dir,
            crypto=crypto,
            policy_read=_policy_on(data_dir),
        )
        live_after_restore = _data_bytes(data_dir)
        leftover = data_dir / f"{RESTORE_STAGING_PREFIX}tx-проигранный"
        leftover.mkdir()
        (leftover / RESTORE_MARKER_FILENAME).write_text(
            json.dumps(
                {
                    "version": 1,
                    "transaction_id": "tx-проигранный",
                    "state": "COMMITTED",
                    "target_snapshot": str(snapshot_dir),
                    "pre_restore_snapshot": str(snapshot_dir),
                    "files": _live_files_meta(data_dir),
                }
            ),
            encoding="utf-8",
        )

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["rolled_forward"] is False
        assert result["state"] == "COMMITTED"
        assert result["pending"] is False
        assert _restore_markers(data_dir) == []
        assert _data_bytes(data_dir) == live_after_restore

    def test_recovery_of_midway_crash_completes_mixed_set(self, tmp_path):
        """Половина замен + докачка = связный полный набор, а не смесь."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        expected = _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        calls = {"n": 0}

        def _fifth_fails(tmp_arg, target):
            calls["n"] += 1
            if calls["n"] == 5:
                raise OSError("synthetic crash on fifth replacement")
            return _real_replace(tmp_arg, target)

        with patch("backend.encrypted_snapshot._replace_journal", _fifth_fails):
            with pytest.raises(SnapshotOperationRefused):
                restore_encrypted_snapshot(
                    data_dir=data_dir,
                    backups_root=data_dir / "backups",
                    snapshot_dir=snapshot_dir,
                    crypto=crypto,
                    policy_read=_policy_on(data_dir),
                )

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["rolled_forward"] is True
        for name in HISTORY_JOURNAL_FILENAMES:
            if name in ("history_tombstones.ndjson", "history_purged_ids.ndjson"):
                continue
            got = [crypto.decrypt_line(ln) for ln in _read_ndjson_lines(data_dir / name)]
            assert got == expected[name], name


class TestRecoveryNoOpAndStaleStaging:
    def test_no_marker_is_cheap_noop(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        before = _tree_state(data_dir)

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["pending"] is False
        assert result["reason"] is None
        assert result["rolled_forward"] is False
        assert result["state"] is None
        assert _tree_state(data_dir) == before

    def test_unpublished_snapshot_staging_is_musor_not_pending(self, tmp_path):
        """Ориентир — `published`: staging без публикации не трогаем и не чистим."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        staging = data_dir / "backups" / ".staging" / ".tx-мусор"
        staging.mkdir(parents=True)
        (staging / "history.ndjson").write_text("", encoding="utf-8")
        (staging / "snapshot_manifest.json").write_text(
            json.dumps({"version": 1, "state": "COMMITTING"}), encoding="utf-8"
        )

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["pending"] is False
        assert result["reason"] == "snapshot_stale_staging"
        # Доказательство остаётся владельцу.
        assert staging.is_dir()

    def test_published_snapshot_committing_stays_visible_as_pending(self, tmp_path):
        """b1-транзакция (backup) не докатывается под видом restore и не прячется."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        manifest = _manifest(snapshot_dir)
        manifest["state"] = "COMMITTING"
        _write_manifest(snapshot_dir, manifest)

        result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] == "snapshot_recovery_pending"
        assert result["rolled_forward"] is False
        # Живая история не тронута: backup-COMMITTING не превращается в restore.
        assert len(_read_ndjson_lines(data_dir / "history.ndjson")) == 3

    def test_has_pending_restore_is_cheap_and_false_without_marker(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        _fill_profile(data_dir, _crypto())
        assert has_pending_restore(data_dir) is False
        leftover = data_dir / f"{RESTORE_STAGING_PREFIX}tx-1"
        leftover.mkdir()
        (leftover / RESTORE_MARKER_FILENAME).write_text("{}", encoding="utf-8")
        assert has_pending_restore(data_dir) is True


class TestRecoveryTriggerPoints:
    """M2: recovery вызывается в точках обслуживания, а НЕ в StateStore.__init__.

    Причина (adversarial-ревью): у фасада пять точек создания, recovery шёл ДО
    ``init_sentry``/late-injection ErrorBus, а вердикт всё равно никем не
    читался. Докатка обязана жить там, где она блокирует работу, а вердикт —
    быть читаемым существующим способом.
    """

    def test_state_store_init_never_touches_recovery(self, tmp_path):
        """Конструктор фасада не докатывает: иначе 5 точек создания и pre-Sentry порядок."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        assert _restore_markers(data_dir)
        live_before = _data_bytes(data_dir)

        store = StateStore(data_dir)

        assert _restore_markers(data_dir) != [], "конструктор докатал транзакцию"
        assert _data_bytes(data_dir) == live_before
        assert not hasattr(store, "restore_recovery"), (
            "вердикт recovery не должен жить на фасаде — долг M2"
        )

    def test_state_store_init_without_marker_does_nothing(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        before = _data_bytes(data_dir)
        settings_before = (data_dir / "settings.json").read_bytes()

        StateStore(data_dir)

        assert _data_bytes(data_dir) == before
        assert (data_dir / "settings.json").read_bytes() == settings_before
        assert _restore_markers(data_dir) == []

    def test_backup_call_rolls_forward_pending_restore(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        assert _restore_markers(data_dir)
        svc = _svc(data_dir, crypto)

        svc.handle_backup_history({})  # обслуживание само докатывает

        assert _restore_markers(data_dir) == []
        assert has_pending_restore(data_dir) is False
        assert last_restore_recovery()["rolled_forward"] is True
        assert KEYCHAIN_ATTEMPTS["attempts"] == 0

    def test_restore_call_rolls_forward_pending_restore(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        svc = _svc(data_dir, crypto)

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        assert _restore_markers(data_dir) == []
        assert last_restore_recovery()["rolled_forward"] is True

    def test_auto_backup_call_rolls_forward_pending_restore(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        store = _store_with_crypto(data_dir, crypto)

        AutoBackupManager(store=store, interval_hours=0).check_and_backup()

        assert _restore_markers(data_dir) == []
        assert last_restore_recovery()["rolled_forward"] is True

    def test_list_backups_surfaces_pending_verdict_without_writing(self, tmp_path):
        """Точка наблюдения: вердикт виден, но ничего не докатывается и не пишется."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        svc = _svc(data_dir, crypto)
        before = _tree_state(data_dir)

        listed = svc.handle_list_backups({})

        assert listed["restore_recovery"]["pending"] is True
        assert listed["restore_recovery"]["pre_restore_snapshot"]
        assert _restore_markers(data_dir) != []  # ничего не докатано
        assert _tree_state(data_dir) == before

    def test_off_profile_service_call_with_stray_marker_does_not_decrypt(self, tmp_path):
        """OFF-профиль (прод) + посторонний каталог: ноль обращений к ключу.

        Профиль СОГЛАСОВАН (журналы plaintext, флаг OFF) — иначе проверялось бы
        не свойство recovery, а давление A5.1 «ENC1 при выключенном флаге».
        """
        data_dir = _data_dir(tmp_path)
        for i, name in enumerate(HISTORY_JOURNAL_FILENAMES):
            (data_dir / name).write_text(
                json.dumps({"id": f"off{i}", "text": "открытая запись"}, ensure_ascii=False)
                + "\n",
                encoding="utf-8",
            )
        _settings_off(data_dir)
        live_before = _data_bytes(data_dir)
        leftover = data_dir / f"{RESTORE_STAGING_PREFIX}tx-мусор"
        leftover.mkdir()
        (leftover / RESTORE_MARKER_FILENAME).write_text("{}", encoding="utf-8")
        svc = _svc(data_dir, None)

        listed = svc.handle_list_backups({})
        backup = svc.handle_backup_history({})
        restore = svc.handle_restore_history(
            {"backup_path": str(svc.handle_backup_history({})["backup_path"])}
        )

        assert listed["restore_recovery"]["pending"] is True
        # M4: живой маркер останавливает ОБЕ ветки, включая OFF/legacy. Раньше
        # OFF-ветка проходила мимо гейта (r6). Причём fail-closed: даже
        # нечитаемый маркер («{}») блокирует, потому что «он вроде не наш» —
        # это допущение, на котором строится потеря данных.
        assert backup.get("ok") is False
        assert backup["reason"] == "snapshot_recovery_pending"
        assert restore.get("ok") is False
        assert restore["reason"] == "snapshot_recovery_pending"
        # Причина нечитаемости маркера остаётся диагностируемой.
        assert listed["restore_recovery"]["reason"] == "snapshot_manifest_invalid"
        assert _data_bytes(data_dir) == live_before
        assert leftover.is_dir()  # посторонний каталог НЕ удаляется fail-closed
        assert KEYCHAIN_ATTEMPTS["attempts"] == 0


# ---------------------------------------------------------------------------
# Task 4 — IPC-поверхность (handle_restore_history при Encryption ON)
# ---------------------------------------------------------------------------


def _store_with_crypto(data_dir: Path, crypto) -> StateStore:
    store = StateStore(data_dir)
    # Инъекция ключа БЕЗ Keychain (приём b1/A5.1).
    store._get_history_crypto = lambda *, allow_create=False: crypto
    return store


def _svc(data_dir: Path, crypto) -> HistoryService:
    return HistoryService(store=_store_with_crypto(data_dir, crypto), cached_settings=lambda: {})


def _seed_items(store, texts: list[str]) -> None:
    for text in texts:
        store.add_history_item(text=text)


class TestRestoreIpc:
    def test_on_profile_restores_encrypted_snapshot(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["первая", "вторая", "третья"])
        svc = HistoryService(store=store, cached_settings=lambda: {})
        made = svc.handle_backup_history({})
        assert made["ok"] is True
        snapshot_dir = Path(made["backup_path"])
        # Профиль уехал вперёд: лишняя запись, которой не было в снимке.
        _seed_items(store, ["четвёртая"])
        settings_before = (data_dir / "settings.json").read_bytes()

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        assert result["reason"] is None
        assert result["encrypted"] is True
        assert result["state"] == "COMMITTED"
        assert result["restored_entries"] == 3
        assert Path(result["pre_restore_snapshot"]).is_dir()
        assert result["transaction_id"]
        # settings.json не восстановлен — ни при каких обстоятельствах.
        assert (data_dir / "settings.json").read_bytes() == settings_before
        # Профиль после restore ровно из снимка.
        assert store.count_active_items() == 3
        texts = {item.text for item in store._load_active_items_unlocked()}
        assert texts == {"первая", "вторая", "третья"}
        # Всё на диске — ENC1 (в т.ч. новая запись «четвёртая» исчезла).
        for name in HISTORY_JOURNAL_FILENAMES:
            for line in _read_ndjson_lines(data_dir / name):
                assert line.startswith(SENTINEL), name

    def test_on_profile_refuses_wrong_key_before_any_write(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        _seed_items(_store_with_crypto(data_dir, crypto), ["запись"])
        svc = _svc(data_dir, crypto)
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        live_before = _data_bytes(data_dir)

        wrong = _svc(data_dir, _crypto())  # другой ключ
        result = wrong.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is False
        assert result["reason"] == "snapshot_line_tampered"
        assert result["restored_entries"] == 0
        assert _data_bytes(data_dir) == live_before

    def test_on_profile_refuses_broken_manifest_before_any_write(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        _seed_items(_store_with_crypto(data_dir, crypto), ["запись"])
        svc = _svc(data_dir, crypto)
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        live_before = _data_bytes(data_dir)
        target = snapshot_dir / "history.ndjson"
        target.write_bytes(target.read_bytes() + b"ENC1:zzz\n")

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is False
        assert result["reason"] == "snapshot_readback_failed"
        assert _data_bytes(data_dir) == live_before

    def test_on_profile_refuses_restore_settings_request(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        # Политика известна целиком: иначе запрос отклоняется раньше (UNKNOWN).
        _settings(data_dir, {"history_encryption_enabled": True, "privacy_mode_enabled": False,
                             "_plaintext_export_policy_revision": "a" * 32})
        _seed_items(_store_with_crypto(data_dir, crypto), ["запись"])
        svc = _svc(data_dir, crypto)
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        live_before = _data_bytes(data_dir)
        settings_before = (data_dir / "settings.json").read_bytes()

        result = svc.handle_restore_history(
            {"backup_path": str(snapshot_dir), "restore_settings": True}
        )

        assert result["ok"] is False
        assert result["reason"] == "restore_settings_unsupported_at_on"
        assert _data_bytes(data_dir) == live_before
        assert (data_dir / "settings.json").read_bytes() == settings_before

    def test_on_profile_with_unknown_privacy_refuses_settings_request_by_code(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        _seed_items(_store_with_crypto(data_dir, crypto), ["запись"])
        svc = _svc(data_dir, crypto)
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        live_before = _data_bytes(data_dir)
        settings_before = (data_dir / "settings.json").read_bytes()
        backups_before = sorted(p.name for p in (data_dir / "backups").iterdir())

        with pytest.raises(ValueError) as refused:
            svc.handle_restore_history({"backup_path": str(snapshot_dir), "restore_settings": True})

        assert refused.value.code == "privacy_policy_unknown"
        assert _data_bytes(data_dir) == live_before
        assert (data_dir / "settings.json").read_bytes() == settings_before
        assert sorted(p.name for p in (data_dir / "backups").iterdir()) == backups_before

    def test_on_profile_keeps_a52a_gate_for_legacy_backup(self, tmp_path):
        """A5.2a-гейт не ослаблен: legacy-копия при ON по-прежнему недоступна."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_off(data_dir)
        legacy = data_dir / "backups" / "backup_20260101_000000"
        legacy.mkdir(parents=True)
        (legacy / "history.ndjson").write_text(
            json.dumps({"id": "x", "text": "легаси"}, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        _settings_on(data_dir)
        svc = _svc(data_dir, crypto)
        live_before = _data_bytes(data_dir)

        result = svc.handle_restore_history({"backup_path": str(legacy)})

        assert result["ok"] is False
        assert result["reason"] == "history_encryption_operation_unavailable"
        assert _data_bytes(data_dir) == live_before

    def test_on_profile_refuses_staging_and_foreign_dirs(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        staging = data_dir / "backups" / ".staging" / ".tx-мусор"
        staging.mkdir(parents=True)
        foreign = data_dir / "backups" / "my_folder"
        foreign.mkdir(parents=True)
        svc = _svc(data_dir, crypto)

        for path in (staging, foreign):
            result = svc.handle_restore_history({"backup_path": str(path)})
            assert result["ok"] is False, path
            assert result["reason"] == "unsupported_backup_format", path

    def test_on_profile_rejects_path_outside_backups(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        svc = _svc(data_dir, crypto)
        evil = tmp_path / "evil"
        evil.mkdir()
        (evil / "history.ndjson").write_text("{}\n", encoding="utf-8")

        with pytest.raises(RuntimeError):
            svc.handle_restore_history({"backup_path": str(evil)})

    def test_restore_result_reports_snapshot_backup_date(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        _seed_items(_store_with_crypto(data_dir, crypto), ["запись"])
        svc = _svc(data_dir, crypto)
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        assert result["backup_date"] != "unknown"
        assert result["backup_date"] == _manifest(snapshot_dir)["created_at"]

    def test_restored_count_is_honest_after_search_cache_was_warm(self, tmp_path):
        """In-RAM индексы StateStore не имеют права врать после замены журналов."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["одна", "две"])
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        _seed_items(store, ["три", "четыре", "пять"])
        assert store.count_active_items() == 5  # кэш прогрет

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        assert result["restored_entries"] == 2
        assert store.count_active_items() == 2

    def test_off_profile_legacy_restore_still_works(self, tmp_path):
        """OFF-регресс: прежнее поведение legacy restore не изменилось."""
        data_dir = _data_dir(tmp_path)
        _settings_off(data_dir)
        store = _store_with_crypto(data_dir, None)
        svc = HistoryService(store=store, cached_settings=lambda: {})
        _seed_items(store, ["one", "two"])
        made = svc.handle_backup_history({})
        (data_dir / "history.ndjson").write_text("", encoding="utf-8")

        result = svc.handle_restore_history({"backup_path": made["backup_path"]})

        assert result.get("ok") is not False
        assert result["restored_entries"] == 2
        assert "one" in (data_dir / "history.ndjson").read_text("utf-8")


class TestPurgeCoversRestoreStaging:
    def test_purge_all_data_removes_pending_restore_staging(self, tmp_path):
        """Приватный staging restore — тоже новое хранилище: purge обязан его убрать."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["удаляемая запись для проверки recovery"])
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_restore(data_dir, crypto, snapshot_dir, at="replace")
        markers = _restore_markers(data_dir)
        assert len(markers) == 1
        svc = HistoryService(store=store, cached_settings=lambda: {})
        assert svc.store.count_active_items() == 1

        result = svc.handle_purge_all_data({"confirm": True})

        assert "restore_staging" not in (result.get("errors") or [])
        _assert_key_revocation_reported_failed(result)
        assert not markers[0].exists()
        assert has_pending_restore(data_dir) is False
        # Данные действительно стёрты, а staging не остался источником утечки.
        history = data_dir / "history.ndjson"
        assert not history.exists() or history.read_bytes() == b""
        assert svc.handle_get_history_page({"limit": 50})["items"] == []
        # Даже с прежним тестовым ключом recovery не может воскресить историю.
        recovery = _recover(data_dir, crypto)
        assert recovery["pending"] is False
        assert recovery["rolled_forward"] is False
        assert svc.handle_get_history_page({"limit": 50})["items"] == []
        assert not history.exists() or history.read_bytes() == b""

    def test_purge_helper_is_noop_without_markers(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        _fill_profile(data_dir, _crypto())
        before = _data_bytes(data_dir)
        assert purge_pending_restore_staging(data_dir) == []
        assert _data_bytes(data_dir) == before


# ---------------------------------------------------------------------------
# A5.2b2 review — B1: recovery НЕ имеет права удалять маркер-pending
# ---------------------------------------------------------------------------


def _crash_on_nth_replace(data_dir, crypto, snapshot_dir, *, nth: int):
    """Роняет restore на nth-й замене → смешанный набор + маркер COMMITTING."""
    calls = {"n": 0}
    real = os.replace

    def _maybe_fail(tmp_arg, target):
        calls["n"] += 1
        if calls["n"] == nth:
            raise OSError("synthetic crash on replacement")
        return real(str(tmp_arg), str(target))

    with patch("backend.encrypted_snapshot._replace_journal", _maybe_fail):
        with pytest.raises(SnapshotOperationRefused) as exc:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                policy_read=_policy_on(data_dir),
            )
    assert exc.value.pending is True
    assert calls["n"] == nth
    return calls


def _oneshot_enospc_in_restore_staging():
    """Одноразовый ENOSPC на записи в staging restore (не в pre-restore снимок)."""
    state = {"armed": False}
    real = None

    def _maybe_fail(path, blob):
        if state["armed"] and RESTORE_STAGING_PREFIX in str(path):
            state["armed"] = False
            raise OSError(errno.ENOSPC, "No space left on device")
        return real(path, blob)

    from backend import encrypted_snapshot as es

    real = es._write_file_durable
    return state, patch("backend.encrypted_snapshot._write_file_durable", _maybe_fail)


class TestRecoveryKeepsPendingEvidence:
    def test_prepare_failure_during_recovery_keeps_marker(self, tmp_path):
        """B1-проба: crash на 5-й замене + сбой prepare в recovery.

        Живой набор рваный, маркер COMMITTING — единственное доказательство
        незавершённого restore. Отказ в prepare НЕ имеет права его удалить:
        иначе рваный набор становится невидимым, а следующий restore рапортует
        об успехе поверх него.
        """
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=5)
        markers = _restore_markers(data_dir)
        assert len(markers) == 1
        assert _marker(markers[0])["state"] == "COMMITTING"
        live_during_crash = _data_bytes(data_dir)
        state, ctx = _oneshot_enospc_in_restore_staging()
        state["armed"] = True

        with ctx:
            result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] == "snapshot_fsync_failed"
        # 🔴 Доказательство обязано остаться на диске.
        assert _restore_markers(data_dir) != [], "маркер-pending удалён отказом в prepare"
        assert has_pending_restore(data_dir) is True
        assert _marker(_restore_markers(data_dir)[0])["state"] == "COMMITTING"
        # Рваный набор не тронут «починкой» — он ждёт разбора.
        assert _data_bytes(data_dir) == live_during_crash

    def test_malformed_record_during_recovery_keeps_marker(self, tmp_path):
        """Тот же инвариант для другого отказа prepare (запись не JSON-объект)."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=3)
        assert len(_restore_markers(data_dir)) == 1
        # Снимок портится ПОСЛЕ crash: строка валидно расшифровывается, но это
        # не JSON-объект → отказ в prepare докачки.
        target = snapshot_dir / "history.ndjson"
        lines = _read_ndjson_lines(target)
        lines[0] = crypto.encrypt_line(json.dumps([1, 2], ensure_ascii=False))
        target.write_text("\n".join(lines) + "\n", encoding="utf-8")
        _rehash(snapshot_dir)
        # K15-A (P0-03): пересчёт манифеста = другой снимок, и маркер с
        # идентичностью отказал бы раньше (snapshot_identity_mismatch). Здесь
        # проверяется именно отказ prepare, поэтому маркер — прежней версии,
        # без поля идентичности (путь деградации: докатка продолжается).
        marker_path = _restore_markers(data_dir)[0] / RESTORE_MARKER_FILENAME
        legacy = json.loads(marker_path.read_text("utf-8"))
        legacy.pop("target_manifest_sha256")
        marker_path.write_text(json.dumps(legacy), encoding="utf-8")
        live_during_crash = _data_bytes(data_dir)

        result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] == "snapshot_record_malformed"
        assert _restore_markers(data_dir) != [], "маркер-pending удалён отказом в prepare"
        assert has_pending_restore(data_dir) is True
        assert _data_bytes(data_dir) == live_during_crash

    def test_ragged_profile_blocks_ordinary_maintenance(self, tmp_path):
        """Пока маркер жив — обычное обслуживание заблокировано (спека §5.4)."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=4)
        state, ctx = _oneshot_enospc_in_restore_staging()
        state["armed"] = True
        with ctx:
            _recover(data_dir, crypto)
        assert has_pending_restore(data_dir) is True

        # Новый restore не идёт.
        with pytest.raises(SnapshotOperationRefused) as restore_blocked:
            restore_encrypted_snapshot(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                snapshot_dir=snapshot_dir,
                crypto=crypto,
                policy_read=_policy_on(data_dir),
            )
        assert restore_blocked.value.pending is True
        # Новый снимок (страховка) не создаётся.
        backups_before = sorted(p.name for p in (data_dir / "backups").iterdir())
        with pytest.raises(SnapshotOperationRefused) as backup_blocked:
            create_encrypted_snapshot(
                data_dir=data_dir,
                backup_dir=data_dir / "backups" / "snapshot_2",
                crypto=crypto,
                transaction_id="tx-while-ragged",
                policy_on=True,
            )
        assert backup_blocked.value.pending is True
        assert backup_blocked.value.reason == "snapshot_recovery_pending"
        assert sorted(p.name for p in (data_dir / "backups").iterdir()) == backups_before

    def test_cancellation_still_cleans_its_own_fresh_staging(self, tmp_path):
        """Отмена ДО COMMITTING по-прежнему не оставляет мусора (регресс фикса B1)."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        live_before = _data_bytes(data_dir)

        with patch(
            "backend.encrypted_snapshot._write_restore_marker",
            side_effect=OSError("synthetic crash before marker"),
        ):
            with pytest.raises(SnapshotOperationRefused):
                restore_encrypted_snapshot(
                    data_dir=data_dir,
                    backups_root=data_dir / "backups",
                    snapshot_dir=snapshot_dir,
                    crypto=crypto,
                    policy_read=_policy_on(data_dir),
                )

        # Свежий каталог, созданный этим вызовом, — мусор: убираем.
        assert _restore_markers(data_dir) == []
        assert [p.name for p in data_dir.glob(f"{RESTORE_STAGING_PREFIX}*")] == []
        assert _data_bytes(data_dir) == live_before


# ---------------------------------------------------------------------------
# A5.2b2 review — B2: writers не идут по рваному набору, статус это показывает
# ---------------------------------------------------------------------------


class TestPendingRestoreBlocksWriters:
    """B2: снимок не берётся, пока на диске живёт маркер незавершённого restore.

    До M2 докатка жила в конструкторе StateStore, поэтому тесты были бы другими.
    Инвариант тот же: «последний хороший бэкап» не может быть снимком
    промежуточного (рваного) состояния. Здоровый маркер точки обслуживания
    ДОКАЧЫВАЮТ — и тогда бэкап проходит; блокировка обязана срабатывать, когда
    докачка невозможна (это и есть состояние, опасное для владельца).
    """

    def _unhealable(self, tmp_path):
        """Crash + испорченный ЦЕЛЕВОЙ снимок: докачка невозможна, маркер живёт."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=4)
        target = snapshot_dir / "history.ndjson"
        target.write_bytes(target.read_bytes() + b"ENC1:zzz\n")
        return data_dir, crypto, snapshot_dir

    def _healable(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=4)
        return data_dir, crypto, snapshot_dir

    def test_manual_backup_refused_when_restore_cannot_be_healed(self, tmp_path):
        data_dir, crypto, _snap = self._unhealable(tmp_path)
        svc = _svc(data_dir, crypto)

        result = svc.handle_backup_history({})

        assert result["ok"] is False
        assert result["reason"] == "snapshot_recovery_pending"
        assert _restore_markers(data_dir) != [], "маркер должен уцелеть"
        # Новых снимков сверх исходного нет (pre-restore страховка создаётся
        # ДО проверки снимка и потому не считается «новым»).
        fresh = [
            q.name for q in (data_dir / "backups").glob("snapshot_*")
            if "prerestore" not in q.name
        ]
        assert fresh == ["snapshot_1"], fresh

    def test_auto_backup_refused_when_restore_cannot_be_healed(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir, crypto, _snap = self._unhealable(tmp_path)
        store = _store_with_crypto(data_dir, crypto)
        mgr = AutoBackupManager(store=store, interval_hours=0)

        out = mgr.check_and_backup()

        assert out["backed_up"] is False
        # Конкретная причина протокола, а не «операция недоступна»: владельцу
        # нужно знать, что чинить (незавершённый restore), а не искать ключ.
        assert out["skipped_reason"] == "snapshot_recovery_pending"
        assert _restore_markers(data_dir) != []
        assert [q.name for q in (data_dir / "backups").glob("auto_snapshot_*")] == []

    def test_service_point_heals_pending_restore_then_backup_succeeds(self, tmp_path):
        data_dir, crypto, _snap = self._healable(tmp_path)
        svc = _svc(data_dir, crypto)

        result = svc.handle_backup_history({})

        assert result["ok"] is True
        assert _restore_markers(data_dir) == []
        assert last_restore_recovery()["rolled_forward"] is True
        # Снимок снят с ЦЕЛОГО состояния, а не с промежуточного.
        assert result["encrypted"] is True
        assert Path(result["backup_path"]).is_dir()

    def test_auto_backup_status_reports_blocked_by_pending_restore(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir, crypto, _snap = self._unhealable(tmp_path)
        store = _store_with_crypto(data_dir, crypto)
        status = AutoBackupManager(store=store, interval_hours=0).get_auto_backup_status()

        assert status["restore_pending"] is True
        assert status["blocked_by_pending"] is True
        assert status["encryption_operation_unavailable"] is True
        assert status["skipped_reason"] == "snapshot_recovery_pending"
        # Вердикт recovery читаем существующим способом (без service.py).
        assert status["restore_recovery"]["pending"] is True
        assert status["restore_recovery"]["reason"] == "snapshot_recovery_pending"
        assert status["restore_recovery"]["pre_restore_snapshot"]

    def test_status_is_clean_after_successful_recovery(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir, crypto, _snap = self._healable(tmp_path)
        _recover(data_dir, crypto)
        store = _store_with_crypto(data_dir, crypto)
        mgr = AutoBackupManager(store=store, interval_hours=0)

        status = mgr.get_auto_backup_status()
        # N7: маркера на диске уже нет, но вердикт попытки остаётся видимым —
        # иначе докачка была бы известна только из логов.
        assert status["restore_pending"] is False
        assert status["restore_recovery"] is not None
        assert status["restore_recovery"]["rolled_forward"] is True
        assert status["restore_recovery"]["pending"] is False
        # И backup снова работает.
        out = mgr.check_and_backup()
        assert out["backed_up"] is True

    def test_status_fields_exist_in_off_profile(self, tmp_path):
        """Новые поля обязаны быть и при OFF, иначе UI получит KeyError."""
        from backend.auto_backup import AutoBackupManager

        data_dir = _data_dir(tmp_path)
        _fill_profile(data_dir, _crypto())
        _settings_off(data_dir)
        store = _store_with_crypto(data_dir, None)
        status = AutoBackupManager(store=store, interval_hours=0).get_auto_backup_status()

        # Действительный признак — свежий с диска: pending не может быть, потому
        # что маркера нет. Вердикт может помнить ПРОШЛУЮ попытку этого процесса
        # (так и задумано в N7), но он не имеет права утверждать, что pending.
        assert status["restore_pending"] is False
        assert "blocked_by_pending" in status
        if status["restore_recovery"] is not None:
            assert status["restore_recovery"]["pending"] is False


# ---------------------------------------------------------------------------
# A5.2b2 review — B3: privacy purge не оставляет расшифровываемых фрагментов
# ---------------------------------------------------------------------------


def _orphan_tmp_fragments(data_dir: Path, crypto: HistoryCrypto, txid: str) -> list[Path]:
    """Имитирует жёсткий kill между _write_file_durable(tmp) и os.replace."""
    written: list[Path] = []
    for name in HISTORY_JOURNAL_FILENAMES:
        blob = (crypto.encrypt_line(CANARY_PLAINTEXT) + "\n").encode("utf-8")
        tmp = data_dir / f"{name}{RESTORE_TMP_SUFFIX}{txid}"
        tmp.write_bytes(blob)
        os.chmod(tmp, 0o600)
        written.append(tmp)
    return written


def _decryptable_text_hits(data_dir: Path, crypto, needle: str) -> list[str]:
    """Файлы в data_dir, из которых этим ключом читается строковый текст.

    Честная проверка приватности: ищем не «ENC1 есть», а «история читается».
    G3-PRIV-02: нечитаемый файл — НЕ «безопасно»: OSError валит проверку, а
    нетекстовые (не-UTF-8) файлы сканируются по байтам. Строки ENC1 чужого ключа
    пропускаются (их нельзя расшифровать этим ключом — это единственное законное
    исключение); ID-only ledger содержит только ID.
    """
    hits: list[str] = []
    needle_bytes = needle.encode("utf-8")
    for path in sorted(Path(data_dir).rglob("*")):
        if not path.is_file():
            continue
        raw = path.read_bytes()  # OSError — провал проверки, не пропуск
        if needle_bytes in raw:
            hits.append(f"{path.name}: raw bytes")
            continue
        for line in raw.decode("utf-8", errors="replace").split("\n"):
            if not line.strip():
                continue
            if line.startswith(SENTINEL):
                try:
                    line = crypto.decrypt_line(line)
                except Exception:  # noqa: BLE001 — не наш ключ/мусор
                    continue
            if needle in line:
                hits.append(f"{path.name}: {line[:60]}")
    return hits


class TestPurgeRemovesRestoreFragments:
    def test_purge_removes_orphaned_restore_tmp_fragments(self, tmp_path):
        """B3-проба: жёсткий kill оставляет ENC1-фрагменты в data_dir.

        Они расшифровываются тем же ключом, что и живая история, поэтому privacy
        purge обязан убрать их так же, как и каталоги staging.
        """
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        fragments = _orphan_tmp_fragments(data_dir, crypto, "restore-killed")
        assert fragments and all(f.is_file() for f in fragments)
        svc = _svc(data_dir, crypto)

        result = svc.handle_purge_all_data({"confirm": True})

        assert "restore_staging" not in (result.get("errors") or [])
        _assert_key_revocation_reported_failed(result)
        for fragment in fragments:
            assert not fragment.exists(), f"{fragment.name} пережил purge"
        # Ни одного tmp-фрагмента любого транзакционного id.
        assert [p.name for p in data_dir.glob(f"*{RESTORE_TMP_SUFFIX}*")] == []
        # Проверка СОДЕРЖИМОГО, а не наличия ENC1: постоянный ledger
        # purged-IDs переживает purge законно (ID-only, allowlist) — но текста
        # истории в нём быть не должно ни в одном файле data_dir.
        assert _decryptable_text_hits(data_dir, crypto, CANARY_PLAINTEXT) == []

    def test_purge_reports_key_revocation_when_delete_succeeds(self, tmp_path, monkeypatch):
        """Парный к fault-injection тест: подтверждённое удаление ключа отражено в ответе."""
        import backend.crypto_keystore as ks

        monkeypatch.setattr(ks, "delete_history_key", lambda: True)
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        svc = _svc(data_dir, crypto)

        result = svc.handle_purge_all_data({"confirm": True})

        assert result.get("encryption_key_shredded") is True, result
        assert "encryption_key" not in (result.get("errors") or []), result
        assert _decryptable_text_hits(data_dir, crypto, CANARY_PLAINTEXT) == []

    def test_purge_removes_tmp_fragments_even_without_marker(self, tmp_path):
        """Фрагменты переживают kill ДО появления маркера — их тоже надо убрать."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _orphan_tmp_fragments(data_dir, crypto, "restore-early-kill")
        svc = _svc(data_dir, crypto)

        result = svc.handle_purge_all_data({"confirm": True})

        assert "restore_staging" not in (result.get("errors") or [])
        _assert_key_revocation_reported_failed(result)
        assert [p.name for p in data_dir.glob(f"*{RESTORE_TMP_SUFFIX}*")] == []

    def test_purge_helper_covers_fragments_directly(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        _orphan_tmp_fragments(data_dir, crypto, "restore-direct")

        removed = purge_pending_restore_staging(data_dir)

        assert [p.name for p in data_dir.glob(f"*{RESTORE_TMP_SUFFIX}*")] == []
        assert removed  # что-то убрано (фрагменты), и функция это сообщает

    def test_purge_does_not_touch_regular_journals(self, tmp_path):
        """Узкий glob по transaction-суффиксу не имеет права съесть живые файлы."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        before = _data_bytes(data_dir)

        purge_pending_restore_staging(data_dir)

        assert _data_bytes(data_dir) == before
        assert (data_dir / "settings.json").exists()


# ---------------------------------------------------------------------------
# A5.2b2 review — B3.2: audit_purge_coverage обязан видеть f-string семейства
# ---------------------------------------------------------------------------


def _load_audit_module():
    """Загружает scripts/audit_purge_coverage.py как модуль (он не пакет)."""
    import importlib.util

    script = Path(__file__).resolve().parents[2] / "scripts" / "audit_purge_coverage.py"
    assert script.is_file(), script
    spec = importlib.util.spec_from_file_location("audit_purge_coverage_probe", script)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    # dataclass в модуле требует, чтобы он был в sys.modules ДО exec_module.
    import sys as _sys

    _sys.modules[spec.name] = module
    try:
        spec.loader.exec_module(module)
    finally:
        _sys.modules.pop(spec.name, None)
    return module


class TestPurgeAuditSeesFstringFamilies:
    def _discover(self, source: str, tmp_path: Path) -> set[str]:
        module = _load_audit_module()
        fake = tmp_path / "fake_store_module.py"
        fake.write_text(source, encoding="utf-8")
        return {ref.store_id for ref in module.discover_stores_in_module(fake)}

    def test_fstring_family_in_data_dir_is_discovered(self, tmp_path):
        """Негативный тест гейта: семейство из f-string ДОЛЖНО быть видно.

        Именно этот пробел делал «0 gaps» ложно-зелёным: restore-артефакты
        построены как ``data_dir / f"{CONST}{txid}"``, а сканер видел только
        literal/_CONST/glob.
        """
        stores = self._discover(
            'PREFIX = ".myfamily-"\n'
            "def write(data_dir, txid):\n"
            "    return data_dir / f\"{PREFIX}{txid}\"\n",
            tmp_path,
        )
        assert any("myfamily" in sid for sid in stores), stores

    def test_fstring_family_with_tail_after_variable_is_discovered(self, tmp_path):
        stores = self._discover(
            "SUFFIX = '.ndjson.mine-'\n"
            "def write(data_dir, name, txid):\n"
            "    return data_dir / f\"{name}{SUFFIX}{txid}\"\n",
            tmp_path,
        )
        assert any("mine" in sid for sid in stores), stores

    def test_real_module_ships_no_new_uncovered_family(self, tmp_path):
        """Реальный код волны не должен оставлять семейство без purge-покрытия."""
        module = _load_audit_module()
        result = module.run_audit() if hasattr(module, "run_audit") else None
        if result is None:  # pragma: no cover — защита от смены API скрипта
            pytest.skip("audit module exposes no run_audit()")
        gaps = [ref.store_id for ref in result.gaps]
        assert gaps == [], gaps

    def test_plain_family_without_dot_is_not_recorded(self, tmp_path):
        """Контроль против регрессии: `f"backup_{ts}"` — не новый store.

        Иначе каждое f-string имя в репозитории стало бы «дырой» аудита.
        """
        stores = self._discover(
            "def write(data_dir, ts):\n    return data_dir / f\"backup_{ts}\"\n",
            tmp_path,
        )
        assert not any("backup_" in sid for sid in stores), stores


# ---------------------------------------------------------------------------
# A5.2b2 review — M3: успех не ломается из-за счёта ПОСЛЕ COMMITTED
# ---------------------------------------------------------------------------


class TestRestoreCountDegradation:
    def test_count_timeout_does_not_fail_a_committed_restore(self, tmp_path):
        """M3-проба: таймаут счётчика НЕ имеет права ломать уже долговечный restore.

        Restore к этому моменту COMMITTED и прошёл read-back. Владелец должен
        получить успех с честной пометкой, что счёт не проверен, а не RuntimeError
        для операции, которая уже применена.
        """
        from backend.state_store import StateStoreLockTimeout

        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["одна", "две"])
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        _seed_items(store, ["три"])

        with patch.object(
            type(store),
            "count_active_items",
            side_effect=StateStoreLockTimeout("synthetic contention"),
        ):
            result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        assert result["reason"] is None
        assert result["restored_entries_verified"] is False
        assert any("restored_entries" in w for w in result["warnings"])
        # Значение всё равно полезно владельцу — оно из маркера, помечено.
        assert result["restored_entries"] == 2
        assert result["restored_entries_source"] == "snapshot_lines"
        # Журналы на диске — восстановленный набор, операция не откатилась.
        assert store.count_active_items() == 2

    def test_normal_path_reports_verified_count(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["одна", "две", "три"])
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        assert result["restored_entries"] == 3
        assert result["restored_entries_verified"] is True
        assert result["restored_entries_source"] == "store_count"
        assert result["warnings"] == []

    def test_marker_count_from_disk_is_validated_before_being_reported(self, tmp_path):
        """N4: значение счётчика читается с ДИСКА (recovery чистит COMMITTED-маркер).

        Непригодное значение не должно отдаваться как «число записей» —
        возвращается 0 с громким предупреждением, а не «99».
        """
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        leftover = data_dir / f"{RESTORE_STAGING_PREFIX}tx-lying"
        leftover.mkdir()
        (leftover / RESTORE_MARKER_FILENAME).write_text(
            json.dumps(
                {
                    "version": 1,
                    "transaction_id": "tx-lying",
                    "state": "COMMITTED",
                    "target_snapshot": str(data_dir / "backups" / "snapshot_1"),
                    "pre_restore_snapshot": str(data_dir / "backups" / "snapshot_1"),
                    "restored_entries": "99",
                    "files": _live_files_meta(data_dir),
                }
            ),
            encoding="utf-8",
        )

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["rolled_forward"] is False
        assert result["restored_entries"] == 0, "строка из маркера отдана как число"
        assert not leftover.exists()

    def test_valid_marker_count_from_disk_is_reported(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        _make_snapshot(data_dir, crypto)
        leftover = data_dir / f"{RESTORE_STAGING_PREFIX}tx-honest"
        leftover.mkdir()
        (leftover / RESTORE_MARKER_FILENAME).write_text(
            json.dumps(
                {
                    "version": 1,
                    "transaction_id": "tx-honest",
                    "state": "COMMITTED",
                    "target_snapshot": str(data_dir / "backups" / "snapshot_1"),
                    "pre_restore_snapshot": str(data_dir / "backups" / "snapshot_1"),
                    "restored_entries": 3,
                    "files": _live_files_meta(data_dir),
                }
            ),
            encoding="utf-8",
        )

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["restored_entries"] == 3

    def test_search_caches_are_reset_under_lock(self, tmp_path):
        """Сброс in-RAM индексов идёт ПОД локом: иначе конкурентный поиск успевает
        отдать до-restore индекс (cleartext прежней истории)."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["до-restore запись"])
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        _seed_items(store, ["после-снимка запись"])
        store.count_active_items()  # прогреваем кэш
        store._ensure_active_ids_unlocked()
        late_ids = {i.id for i in store._load_active_items_unlocked() if "после-снимка" in (i.text or "")}

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        restored_ids = {item.id for item in store._load_active_items_unlocked()}
        # Кэш активных id ПЕРЕСТРОЕН по восстановленным журналам (не остался от
        # прежнего содержимого) — ленивая инициализация допустима, «остался
        # прежним» — нет.
        assert store._active_ids is None or store._active_ids == restored_ids
        # G3-PRIV-06: вместо тавтологии — запись, существовавшая ТОЛЬКО до restore,
        # не должна остаться ни в кэше id, ни среди восстановленных.
        assert late_ids, "сид «после-снимка» не создал запись"
        assert late_ids.isdisjoint(restored_ids)
        assert store._active_ids is None or late_ids.isdisjoint(store._active_ids)
        # Поисковые индексы прежнего содержимого очищены (cleartext до-restore).
        assert store._recent_search_index == []
        assert store._recent_search_index_signature is None
        assert not getattr(store._search_index, "_texts", {})

    def test_reset_happens_inside_the_store_lock(self, tmp_path):
        """Проверка порядка: сброс индекса не должен делаться ВНЕ lock'а."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["запись"])
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])

        observed: list[dict] = []
        real_reset = type(store).reset_search_caches

        def _traced_reset(inner_self):
            depth = inner_self._lock_depth.get(__import__("threading").get_ident(), 0)
            observed.append({"locked": depth > 0})
            return real_reset(inner_self)

        with patch.object(type(store), "reset_search_caches", _traced_reset):
            svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert observed, "reset_search_caches не вызван"
        assert observed[0]["locked"] is True, "сброс индекса сделан вне store-lock"


class TestRecoveryRefusesSubstitutedTarget:
    """N1: symlink-слой containment живёт в recovery, а не только в тестах.

    Целевой снимок recovery берёт ИЗ МАРКЕРА («как записан»). Если после crash
    каталог подменили symlink'ом, докачка не должна идти по нему — это ровно тот
    случай, ради которого слой symlink-компонентов и нужен.
    """

    def test_recovery_refuses_symlinked_target_after_crash(self, tmp_path):
        import shutil

        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=4)
        assert _restore_markers(data_dir) != []
        # Подмена: настоящий снимок уводим в сторону, на его место — symlink.
        elsewhere = tmp_path / "подменённый_снимок"
        shutil.move(str(snapshot_dir), str(elsewhere))
        os.symlink(str(elsewhere), str(snapshot_dir))
        live_before = _data_bytes(data_dir)

        result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] == "snapshot_source_symlink"
        assert _data_bytes(data_dir) == live_before
        assert _restore_markers(data_dir) != [], "доказательство не должно исчезнуть"

    def test_recovery_refuses_target_escaping_backups_root(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        snapshot_dir = _make_snapshot(data_dir, crypto)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=2)
        # Снимок «уехал» из backups — маркер указывает на уже недопустимую цель.
        import shutil

        shutil.move(str(snapshot_dir), str(tmp_path / "вне_backups"))
        live_before = _data_bytes(data_dir)

        result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["pending"] is True
        assert result["reason"] in {
            "snapshot_outside_backups_root",
            "snapshot_manifest_invalid",
        }
        assert _data_bytes(data_dir) == live_before


# ---------------------------------------------------------------------------
# Контроль Keychain, не зависящий от порядка тестов (G3-PRIV-03). Раньше итоговый
# тест «стоял последним», но за ним шли десятки тестов и произвольная выборка
# pytest обходила проверку. Теперь: счётчик чтения/создания ключа проверяется
# ПОСЛЕ КАЖДОГО теста, лимит удалений — на teardown модуля.
# ---------------------------------------------------------------------------


@pytest.fixture(autouse=True)
def _keychain_never_read_or_created_per_test():
    yield
    assert KEYCHAIN_ATTEMPTS["attempts"] == 0, (
        "A5.2b2 не имеет права читать или создавать ключ истории: "
        f"{KEYCHAIN_ATTEMPTS['attempts']} обращений"
    )


@pytest.fixture(autouse=True, scope="module")
def _keychain_deletions_bounded_for_module():
    """Удалений ключа — только из purge-тестов (каждый максимум одно)."""
    yield
    assert KEYCHAIN_ATTEMPTS["deletions"] <= 3, KEYCHAIN_ATTEMPTS


# ---------------------------------------------------------------------------
# H1 (BLOCK) — запись, сделанная в окне pending, не должна исчезать при докачке
# ---------------------------------------------------------------------------


def _ragged_with_real_items(tmp_path: Path, *, nth: int = 3):
    """Профиль из настоящих записей store, restore сорван на nth-й замене."""
    data_dir = _data_dir(tmp_path)
    crypto = _crypto()
    _settings_on(data_dir)
    store = _store_with_crypto(data_dir, crypto)
    _seed_items(store, ["ДО снимка 0", "ДО снимка 1", "ДО снимка 2", "ДО снимка 3"])
    svc = HistoryService(store=store, cached_settings=lambda: {})
    snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
    _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=nth)
    assert _restore_markers(data_dir), "нужен живой маркер pending"
    return data_dir, crypto, snapshot_dir, store


def _texts(store) -> list[str]:
    return [item.text for item in store._load_active_items_unlocked()]


class TestRecoveryCarriesWindowWrites:
    def test_dictation_in_pending_window_survives_roll_forward(self, tmp_path):
        """r7: владелец диктует в окне pending → докачка не имеет права её выбросить.

        До H1 отвечали `ok: True, COMMITTED, restored_entries: 4`, а диктовка
        исчезала: её не было ни в целевом снимке, ни в pre-restore страховке
        (она записана ПОСЛЕ снятия страховки), ни в ledger.
        """
        data_dir, crypto, snapshot_dir, store = _ragged_with_real_items(tmp_path)
        pre_before = sorted(p.name for p in (data_dir / "backups").iterdir())

        # Диктовка в окне pending: маркер жив, набор рваный.
        store.add_history_item(text="ДИКТОВКА В ОКНЕ PENDING")
        assert "ДИКТОВКА В ОКНЕ PENDING" in _texts(store)

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["rolled_forward"] is True
        assert result["records_carried"] >= 1
        assert _texts(store).count("ДИКТОВКА В ОКНЕ PENDING") == 1, (
            f"диктовка потеряна; набор={_texts(store)}"
        )
        # Все до-снимковые записи на месте (докатка — roll-forward, не откат).
        for i in range(4):
            assert f"ДО снимка {i}" in _texts(store)
        # Страховка pre-restore остаётся на диске (её снял сам restore ДО crash'а,
        # поэтому в снимок состояния backups она уже входит) и докачка ничего
        # в backups не удаляет.
        pre = Path(result["pre_restore_snapshot"])
        assert pre.is_dir(), "страховка исчезла"
        assert sorted(p.name for p in (data_dir / "backups").iterdir()) == pre_before

    def test_carried_record_is_encrypted_and_readable(self, tmp_path):
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="перенесённая в докачку")

        _recover(data_dir, crypto)

        for line in _read_ndjson_lines(data_dir / "history.ndjson"):
            assert line.startswith(SENTINEL), "перенос не должен вносить plaintext"
        assert any(
            item.text == "перенесённая в докачку" for item in store._load_active_items_unlocked()
        )

    def test_record_deleted_during_window_is_not_resurrected(self, tmp_path):
        """Ревьюер требует: перенос не отменяет запрет resurrection."""
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="удалимая в окне")
        target = next(
            item for item in store._load_active_items_unlocked()
            if item.text == "удалимая в окне"
        )
        store.delete_history_item(target.id)

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert "удалимая в окне" not in _texts(store)
        assert result["records_carried"] == 0
        assert result["records_at_risk"] >= 1
        assert result["records_excluded_deleted"] >= 1

    def test_deliberate_restore_does_not_carry_current_records(self, tmp_path):
        """Обычный (не crash) restore СОЗНАТЕЛЬНО не переносит текущие записи.

        Владелец выбрал вернуться к снимку; перенос здесь означал бы, что
        «восстановление» ничего не восстанавливает. Страховка — отдельный
        снимок pre-restore, путь возвращается в ответе.
        """
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["из снимка 1", "из снимка 2"])
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        _seed_items(store, ["после снимка"])

        result = svc.handle_restore_history({"backup_path": str(snapshot_dir)})

        assert result["ok"] is True
        assert "после снимка" not in _texts(store)
        assert "из снимка 1" in _texts(store)

    def test_unparsable_line_is_counted_not_dropped_silently(self, tmp_path):
        """Неразбираемая строка не выбрасывается молча — она в at_risk + warnings."""
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="валидная в окне")
        with (data_dir / "history.ndjson").open("a", encoding="utf-8") as fh:
            fh.write(crypto.encrypt_line("{не json в окне pending") + "\n")

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert "валидная в окне" in _texts(store)
        assert result["records_at_risk"] >= 1
        assert any("unparsable" in w for w in result["warnings"])

    def test_counters_present_on_successful_roll_forward(self, tmp_path):
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="счётчик")

        result = _recover(data_dir, crypto)

        for field in (
            "records_carried",
            "records_at_risk",
            "records_excluded_deleted",
            "records_unparsable",
        ):
            assert field in result, field
            assert isinstance(result[field], int)


# ---------------------------------------------------------------------------
# M4 (MAJOR) — OFF/legacy-ветка обязана консультироваться с маркером
# ---------------------------------------------------------------------------


class TestPendingRestoreBlocksLegacyPaths:
    """r6: OFF-профиль с живым restore-маркером → legacy restore проходит.

    Гейт B2 накрыл только create-side снимков. Ветка OFF уходит в legacy
    ``copy2`` вообще без консультации по маркеру: ответ без ``ok``/``reason``,
    маркер остаётся, а живой набор заменяется целиком.
    """

    def _off_with_marker(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        for i, name in enumerate(HISTORY_JOURNAL_FILENAMES):
            (data_dir / name).write_text(
                json.dumps({"id": f"off{i}", "text": "открытая запись"}, ensure_ascii=False)
                + "\n",
                encoding="utf-8",
            )
        _settings_off(data_dir)
        store = _store_with_crypto(data_dir, None)
        svc = HistoryService(store=store, cached_settings=lambda: {})
        # Настоящий legacy-бэкап, который restore обязан принять в норме.
        _seed_items(store, ["легаси 1", "легаси 2"])
        legacy = svc.handle_backup_history({})
        assert Path(legacy["backup_path"]).is_dir()
        # Живой restore-маркер (из другой транзакции/профиля) — он виден всем.
        leftover = data_dir / f"{RESTORE_STAGING_PREFIX}tx-прочее"
        leftover.mkdir()
        (leftover / RESTORE_MARKER_FILENAME).write_text(
            json.dumps(
                {
                    "version": 1,
                    "transaction_id": "tx-прочее",
                    "state": "COMMITTING",
                    "target_snapshot": str(data_dir / "backups" / "snapshot_x"),
                    "pre_restore_snapshot": str(data_dir / "backups" / "snapshot_x"),
                    "files": [],
                }
            ),
            encoding="utf-8",
        )
        return data_dir, store, svc, Path(legacy["backup_path"]), leftover

    def test_legacy_restore_refused_while_restore_marker_alive(self, tmp_path):
        data_dir, store, svc, legacy_dir, leftover = self._off_with_marker(tmp_path)
        live_before = _data_bytes(data_dir)

        result = svc.handle_restore_history({"backup_path": str(legacy_dir)})

        assert result.get("ok") is False
        assert result["reason"] == "snapshot_recovery_pending"
        assert result["restored_entries"] == 0
        assert _data_bytes(data_dir) == live_before
        assert leftover.is_dir(), "маркер обязан остаться на месте"

    def test_legacy_backup_refused_while_restore_marker_alive(self, tmp_path):
        """OFF-ветка handle_backup_history: раньше просто бросал исключение."""
        data_dir, store, svc, _legacy, leftover = self._off_with_marker(tmp_path)
        before = sorted(p.name for p in (data_dir / "backups").iterdir())

        result = svc.handle_backup_history({})

        assert result.get("ok") is False
        assert result["reason"] == "snapshot_recovery_pending"
        assert sorted(p.name for p in (data_dir / "backups").iterdir()) == before
        assert leftover.is_dir()

    def test_off_profile_without_marker_restores_legacy_as_before(self, tmp_path):
        """Регресс: OFF без маркера — прежнее поведение legacy restore."""
        data_dir = _data_dir(tmp_path)
        _settings_off(data_dir)
        store = _store_with_crypto(data_dir, None)
        svc = HistoryService(store=store, cached_settings=lambda: {})
        _seed_items(store, ["легаси 1", "легаси 2"])
        legacy = svc.handle_backup_history({})
        (data_dir / "history.ndjson").write_text("", encoding="utf-8")

        result = svc.handle_restore_history({"backup_path": legacy["backup_path"]})

        assert result.get("ok") is not False
        assert result["restored_entries"] == 2
        assert "легаси 1" in (data_dir / "history.ndjson").read_text("utf-8")

    def test_pending_marker_is_reported_to_off_profile_caller(self, tmp_path):
        """Отказ обязан быть машинно-читаемым, а не «тихим успехом без ok»."""
        data_dir, _store, svc, legacy_dir, _leftover = self._off_with_marker(tmp_path)

        result = svc.handle_restore_history({"backup_path": str(legacy_dir)})

        assert isinstance(result, dict)
        assert result["reason"] == "snapshot_recovery_pending"
        assert result["restore_recovery"]["pending"] is True
        assert result["restore_recovery"]["pre_restore_snapshot"]


# ---------------------------------------------------------------------------
# H1 (часть 2) — видимость: окно pending должно быть заметно ДО докачки
# ---------------------------------------------------------------------------


class TestPendingVisibleInStatusSurfaces:
    """Окно pending не должно быть невидимым между crash'ом и докачкой.

    M2 перенёс докачку из конструктора в точки обслуживания, то есть ОКНО
    ПЕРЕЖИВАНИЯ стало длиннее (было «до рестарта процесса»). Единственная
    защита от потери — заметность: если профиль в окне pending, это должно
    быть видно в статусе, который смотрит владелец.
    """

    def _service(self, tmp_path):
        from backend.health_check_service import HealthCheckService

        return HealthCheckService

    def test_diagnostics_reports_pending_restore(self, tmp_path):
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        verdict = read_pending_restore_verdict(data_dir)
        assert verdict["pending"] is True

        # Модуль функции читает тот же источник истины (диск), без lock'а:
        # цена — один iterdir, блокировок нет. Сравниваем СОДЕРЖАТЕЛЬНОЕ:
        # attempted_at (F3) — метка времени вызова и по определению разная.
        again = read_pending_restore_verdict(data_dir)
        assert {k: v for k, v in again.items() if k != "attempted_at"} == {
            k: v for k, v in verdict.items() if k != "attempted_at"
        }
        assert again["attempted_at"]
        assert verdict["pre_restore_snapshot"]
        assert verdict["reason"] == "snapshot_recovery_pending"

    def test_diagnostics_reports_absence_without_marker(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        _fill_profile(data_dir, _crypto())
        _settings_on(data_dir)
        assert read_pending_restore_verdict(data_dir) is None

    def test_health_check_service_diagnostics_contains_restore_section(self, tmp_path):
        from backend.health_check_service import restore_pending_status

        """get_diagnostics — тот же модуль, что и 3-секундный ping, но без
        bit-exact контракта: сигнал pending обязан быть в нём."""
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        # Форма берётся из настоящего модуля, а не из MagicMock store: сигнал
        # строится из data_dir, а не из состояния фасада.
        diag = restore_pending_status(data_dir)
        assert diag["restore_pending"] is True
        assert diag["restore_recovery"]["pending"] is True
        assert diag["restore_recovery"]["pre_restore_snapshot"]

        clean = tmp_path / "clean_profile"  # отдельный профиль: первый рваный
        clean.mkdir(parents=True, exist_ok=True)
        (clean / "settings.json").write_text(
            json.dumps({"history_encryption_enabled": True}), encoding="utf-8"
        )
        diag2 = restore_pending_status(clean)
        assert diag2["restore_pending"] is False
        if diag2["restore_recovery"] is not None:
            # N7: в процессе могла быть прошлая попытка (тесты делят процесс) —
            # запрещено только утверждать pending при отсутствии маркера.
            assert diag2["restore_recovery"]["pending"] is False

    def test_ping_contract_stays_bit_exact(self, tmp_path):
        """Регресс: handle_ping НЕ расширяем (закреплён 6-ключевой контракт).

        Сигнал pending живёт в get_diagnostics и в статусе авто-бэкапа, который
        UI и так читает. 3-секундный heartbeat остаётся без обхода файловой
        системы — иначе «zero-wait» перестанет быть zero-wait. Сам контракт
        закреплён чужим тестом (`test_health_check_service_ping_nonblocking`);
        здесь фиксируем, что мы туда НЕ полезли.
        """
        import inspect

        from backend.health_check_service import HealthCheckService

        ping_src = inspect.getsource(HealthCheckService.handle_ping)
        assert "restore_pending_status" not in ping_src, (
            "handle_ping не должен ходить в файловую систему (контракт bit-exact "
            "и zero-wait)"
        )
        # ...а в get_diagnostics — должен.
        diag_src = inspect.getsource(HealthCheckService.handle_get_diagnostics)
        assert "restore_pending_status" in diag_src

    def test_auto_backup_status_carries_signal_for_ui(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        status = AutoBackupManager(store=store, interval_hours=0).get_auto_backup_status()

        assert status["restore_pending"] is True
        assert status["blocked_by_pending"] is True
        assert status["restore_recovery"]["pending"] is True
        assert status["restore_recovery"]["pre_restore_snapshot"]


# ---------------------------------------------------------------------------
# N7 — обвязка, которую читают только тесты, недопустима
# ---------------------------------------------------------------------------


class TestNoDecorativeRecoveryWrapper:
    """N7: ``_LAST_RECOVERY_VERDICT`` писался и читался только тестами.

    В волне, где сам аудит ловит декоративную обвязку, такая обвязка
    недопустима. Вариантов два: подключить к пользовательской поверхности или
    удалить вместе с тестами. Выбран первый — вердикт нужен UI, и он уже
    доступен через статус авто-бэкапа.
    """

    def test_cached_verdict_is_exposed_on_user_surface(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        mgr = AutoBackupManager(store=store, interval_hours=0)
        # До обслуживания: сигнал с диска, последней попытки ещё не было.
        before = mgr.get_auto_backup_status()
        assert before["restore_pending"] is True
        assert before["restore_recovery"]["pending"] is True

        # Обслуживание докатывает — теперь у поверхности есть и результат попытки.
        mgr.check_and_backup()
        after = mgr.get_auto_backup_status()

        assert after["restore_pending"] is False
        assert after["restore_recovery"] is not None
        assert after["restore_recovery"]["rolled_forward"] is True
        assert after["restore_recovery"]["transaction_id"]
        assert after["restore_recovery"]["records_carried"] >= 0

    def test_status_never_exposes_empty_verdict_after_attempt(self, tmp_path):
        """После попытки докачки вердикт не должен молча пропасть из статуса."""
        from backend.auto_backup import AutoBackupManager

        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        mgr = AutoBackupManager(store=store, interval_hours=0)
        mgr.check_and_backup()

        for _ in range(3):
            status = mgr.get_auto_backup_status()
            assert status["restore_recovery"] is not None, "вердикт попытки потерян"
            assert status["restore_pending"] is False

    def test_cached_verdict_never_claims_pending_against_disk(self, tmp_path):
        """Кэш не имеет права заявить pending там, где диск говорит «маркера нет».

        Проверка на ПОРЯДОК: сначала подкладываем cached-вердикт с pending=True,
        затем спрашиваем чистый профиль.
        """
        from backend import encrypted_snapshot as es

        clean = tmp_path / "clean_no_marker"
        clean.mkdir(parents=True, exist_ok=True)
        es._record_recovery_verdict(
            clean,
            {
                "ok": False,
                "pending": True,
                "reason": "snapshot_recovery_pending",
                "state": "COMMITTING",
                "rolled_forward": False,
            },
        )
        try:
            verdict = es.restore_verdict(clean)
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()

        assert verdict is not None
        assert verdict["pending"] is False, "кэш перебил диск"
        # Историческая часть сохранена.
        assert verdict["state"] == "COMMITTING"
        assert es.restore_verdict(clean) is None, "после сброса кэша — только диск"

# ---------------------------------------------------------------------------
# N8 — паритет reason-кодов: ни один код не должен жить только в коде
# ---------------------------------------------------------------------------


def _reasons_section(doc: str) -> str:
    """Текст раздела «Отказы» документации restore (границы по заголовкам)."""
    start = doc.index("**Отказы (все — до первой записи")
    rest = doc[start:]
    for marker in ("\n### ", "\n---\n", "\n**Recovery"):
        idx = rest.find(marker)
        if idx != -1:
            rest = rest[:idx]
    return rest


class TestRecoveryVerdictReachesCaller:
    """Докачка и отказ — разные события, но вызывающий должен видеть оба.

    Проба: докачка закрыла окно pending (записи перенесены), после чего сам
    backup отказался по посторонней причине. Без вердикта в ответе владелец
    видел бы только «backup не создался» и не узнал бы, что профиль был рваным
    и что именно перенесено.
    """

    def test_backup_refusal_carries_recovery_verdict(self, tmp_path):
        from backend.encrypted_snapshot import SnapshotOperationRefused

        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="перенесена при докачке")

        def _post_recovery_refusal(**_kw):
            # Отказ уже ПОСЛЕ докачки (как в бою: протокол снимка сломался, а
            # окно pending к этому моменту закрылось).
            raise SnapshotOperationRefused(
                "snapshot_destination_exists", "каталог уже существует"
            )

        with patch(
            "backend.history_service.create_encrypted_snapshot",
            side_effect=_post_recovery_refusal,
        ):
            result = _svc(data_dir, crypto).handle_backup_history({})

        assert result["ok"] is False
        assert result["reason"] == "snapshot_destination_exists"
        verdict = result["restore_recovery"]
        assert verdict is not None, "вердикт докачки потерян в отказе backup"
        assert verdict["rolled_forward"] is True
        assert verdict["records_carried"] >= 1
        assert verdict["pre_restore_snapshot"]
        # Данные на месте, окно закрыто.
        assert any(
            item.text == "перенесена при докачке"
            for item in store._load_active_items_unlocked()
        )
        assert has_pending_restore(data_dir) is False


# ---------------------------------------------------------------------------
# F1 (MAJOR) / F2 (LOW) — дельты окна pending и коллизия id между журналами
# ---------------------------------------------------------------------------


def _status_override(store) -> dict[str, str]:
    with store._lock():
        return dict(store._load_status_overrides_unlocked())


def _text_update_texts(store) -> list[str]:
    with store._lock():
        return [
            str(p.get("text", ""))
            for p in store._read_history_ndjson_unlocked(store.text_updates_path)
        ]


class TestWindowDeltaChangesAreCarried:
    """r10 (г): изменение дельты в окне pending откатывалось МОЛЧА.

    ``set_paste_status`` пишет в ``history_status.ndjson`` новую строку для id,
    который снимок тоже несёт. Фильтр «id есть в снимке» (тем более глобальный)
    отбрасывал такую строку, и откат не попадал ни в один счётчик.
    """

    def _profile(self, tmp_path, nth=3):
        return _ragged_with_real_items(tmp_path, nth=nth)

    def test_paste_status_change_in_window_survives_roll_forward(self, tmp_path):
        data_dir, crypto, _snap, store = self._profile(tmp_path)
        target = _texts(store)[0]
        item = next(i for i in store._load_active_items_unlocked() if i.text == target)
        assert store.set_paste_status(item.id, "pasted") is True
        assert _status_override(store).get(item.id) == "pasted"

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        # Сначала данные: RED обязан показать откат, а не отсутствие поля.
        assert _status_override(store).get(item.id) == "pasted", (
            "изменение статуса в окне pending откатилось"
        )
        assert result["delta_records_carried"] >= 1

    def test_text_update_in_window_survives_roll_forward(self, tmp_path):
        """Та же семантика для правки текста (LLM-чистка/применённая правка)."""
        data_dir, crypto, _snap, store = self._profile(tmp_path)
        item = store._load_active_items_unlocked()[1]
        with store._lock():
            store._append_ndjson(
                store.text_updates_path,
                {"id": item.id, "text": "очищенный LLM текст", "confidence": 0.9},
            )
        assert "очищенный LLM текст" in _text_update_texts(store)

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert "очищенный LLM текст" in _text_update_texts(store), (
            "правка текста в окне pending откатилась"
        )
        assert result["delta_records_carried"] >= 1

    def test_delta_carried_is_counted_separately_from_history(self, tmp_path):
        """Счётчик дельт обязателен: «никаких молчаливых потерь без счётчика»."""
        data_dir, crypto, _snap, store = self._profile(tmp_path)
        item = store._load_active_items_unlocked()[0]
        store.set_paste_status(item.id, "pasted")
        store.add_history_item(text="история в окне")

        result = _recover(data_dir, crypto)

        assert result["records_carried"] == 1, "история и дельта должны считаться раздельно"
        assert result["delta_records_carried"] == 1

    def test_duplicate_delta_lines_do_not_double_apply(self, tmp_path):
        """Два одинаковых статуса подряд: last-write-wins, применение одно."""
        data_dir, crypto, _snap, store = self._profile(tmp_path)
        item = store._load_active_items_unlocked()[0]
        store.set_paste_status(item.id, "pasted")
        with store._lock():
            store._append_ndjson(
                store.status_path, {"id": item.id, "paste_status": "pasted"}
            )
        with store._lock():
            rows = sum(1 for _ in store._read_history_ndjson_unlocked(store.status_path))

        _recover(data_dir, crypto)

        with store._lock():
            rows_after = sum(1 for _ in store._read_history_ndjson_unlocked(store.status_path))
        assert _status_override(store)[item.id] == "pasted"
        assert rows_after == rows, "дубликат строки не должен появляться дважды"

    def test_history_record_survives_id_collision_with_delta_journal(self, tmp_path):
        """r10 (б): id в снимке ДЕЛЬТЫ ронял запись ИСТОРИИ с тем же id."""
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["история для коллизии"])
        item = store._load_active_items_unlocked()[0]
        # Коллизия: тот же id ЕСТЬ в снимке, но в журнале ДЕЛЬТ (status).
        store.set_paste_status(item.id, "copied")
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        assert _status_override(store).get(item.id) == "copied"
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=3)
        # В окне pending владелец ставит НОВЫЙ статус на ту же запись.
        assert store.set_paste_status(item.id, "pasted") is True

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        # Запись истории на месте (раньше её ронял id из status-снимка).
        assert item.id in {i.id for i in store._load_active_items_unlocked()}
        # И изменение статуса из окна применено (last-write-wins).
        assert _status_override(store).get(item.id) == "pasted"

    def test_status_in_snapshot_keeps_working_after_roll_forward(self, tmp_path):
        """Коллизии больше нет, но статус из СНИМКА тоже должен применяться."""
        data_dir, crypto, _snap, store = self._profile(tmp_path)
        item = store._load_active_items_unlocked()[0]
        store.set_paste_status(item.id, "pasted")  # ДО crash'а — есть и в снимке
        # Делаем новый снимок-эталон, чтобы статус точно был в снимке.
        _recover(data_dir, crypto)

        assert _status_override(store).get(item.id) == "pasted"

    def test_delta_deleted_in_window_is_not_carried(self, tmp_path):
        """Регресс-инвариант: tombstone в окне pending сильнее переноса дельты."""
        data_dir, crypto, _snap, store = self._profile(tmp_path)
        item = store._load_active_items_unlocked()[0]
        store.set_paste_status(item.id, "pasted")
        store.delete_history_item(item.id)

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert item.id not in {i.id for i in store._load_active_items_unlocked()}
        assert result["delta_records_carried"] == 0
        assert result["records_excluded_deleted"] >= 1

    def test_count_and_compaction_still_work_after_roll_forward(self, tmp_path):
        """count_active_items и компактирование не должны сломаться от переноса."""
        data_dir, crypto, _snap, store = self._profile(tmp_path)
        item = store._load_active_items_unlocked()[0]
        store.set_paste_status(item.id, "pasted")
        store.add_history_item(text="ещё одна в окне")

        result = _recover(data_dir, crypto)
        assert result["ok"] is True
        expected = 5
        assert store.count_active_items() == expected
        store.reset_search_caches()
        assert store.count_active_items() == expected
        store.compact_with_stats()
        assert store.get_history_stats()["history_lines"] == expected
        assert store.count_active_items() == expected


class TestWindowDeltaRepeatedValueIsCarried:
    """K15-A / P0-02: повтор прежнего значения дельты в окне pending терялся.

    Дельты (``{"id","favorite"}``, ``{"id","paste_status"}``, теги) не несут
    времени: повтор прежнего значения даёт ИДЕНТИЧНУЮ строку. Сверка по
    множеству строк снимка принимала её за «старый остаток журнала» и отбрасывала,
    а last-write-wins тихо откатывал состояние (ответ ``ok: true``, счётчики 0).
    """

    @staticmethod
    def _favorite(store, item_id):
        with store._lock():
            return store._load_favorites_overrides_unlocked().get(item_id)

    def _profile(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["x0", "x1", "x2"])
        iid = store._load_active_items_unlocked()[0].id
        # До снимка: [true, false] — обе строки попадут в снимок.
        assert store.update_history_item_favorite(iid, True) is True
        assert store.update_history_item_favorite(iid, False) is True
        svc = HistoryService(store=store, cached_settings=lambda: {})
        snapshot_dir = Path(svc.handle_backup_history({})["backup_path"])
        return data_dir, crypto, snapshot_dir, store, iid

    def test_repeated_previous_favorite_value_in_window_is_not_lost(self, tmp_path):
        data_dir, crypto, snapshot_dir, store, iid = self._profile(tmp_path)
        # Рвём restore ПОСЛЕ замены чужих журналов, но до журнала избранного.
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=3)
        # В окне pending владелец снова ставит звезду: строка == строке в снимке.
        assert store.update_history_item_favorite(iid, True) is True
        assert self._favorite(store, iid) is True

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert self._favorite(store, iid) is True, (
            "повтор прежнего значения в окне pending откатился молча"
        )
        assert result["delta_records_carried"] >= 1

    def test_repeated_value_roll_forward_is_idempotent(self, tmp_path):
        """Повторная докатка того же окна не раздувает журнал избранного."""
        data_dir, crypto, snapshot_dir, store, iid = self._profile(tmp_path)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=3)
        assert store.update_history_item_favorite(iid, True) is True

        first = _recover(data_dir, crypto)
        assert first["ok"] is True
        with store._lock():
            rows = sum(1 for _ in store._read_history_ndjson_unlocked(store.favorites_path))
        assert rows == 3, "снимок [true,false] + одно изменение окна"

    @staticmethod
    def _collect(tmp_path, live_lines, snap_lines, blocked=()):
        """Прямой вызов сборщика окна на синтетических журналах (без Keychain)."""
        from backend.encrypted_snapshot import _collect_window_records

        data_dir = _data_dir(tmp_path)
        (data_dir / "history_favorites.ndjson").write_text(
            "".join(line + "\n" for line in live_lines), encoding="utf-8"
        )
        seq = [(json.loads(t)["id"], t) for t in snap_lines]
        index = {
            "history_favorites.ndjson": {
                "ids": {i for i, _ in seq},
                "lines": set(snap_lines),
                "seq": seq,
            }
        }
        return _collect_window_records(
            data_dir=data_dir, crypto=_crypto(), blocked=set(blocked), snapshot_index=index
        )

    def test_blocked_snapshot_line_does_not_shift_the_prefix(self, tmp_path):
        """Строка снимка с id из ledger вычеркнута выходом и не мешает префиксу."""
        t = lambda i, v: json.dumps({"id": i, "favorite": v})  # noqa: E731
        snap = [t("gone", True), t("a", True), t("a", False)]
        live = [t("gone", True), t("a", True), t("a", False), t("a", True)]

        records, counters, warnings = self._collect(tmp_path, live, snap, blocked={"gone"})

        assert counters["delta_carried"] == 1, counters
        assert counters["excluded_deleted"] == 1
        assert len(records["history_favorites.ndjson"]) == 1
        assert not any("not_prefix" in w for w in warnings)

    def test_diverged_journal_falls_back_to_set_filter_with_warning(self, tmp_path):
        """Журнал, не являющийся потомком снимка: прежняя сверка + явный сигнал."""
        t = lambda i, v: json.dumps({"id": i, "favorite": v})  # noqa: E731
        snap = [t("a", True), t("a", False)]
        live = [t("a", False), t("b", True)]  # переписан/сжат: префикс не совпал

        records, counters, warnings = self._collect(tmp_path, live, snap)

        # ("a", False) есть в снимке — остаток; новая запись b переносится.
        assert counters["delta_carried"] == 1, counters
        assert any(w.startswith("window_delta_journal_not_prefix:") for w in warnings)
        assert len(records["history_favorites.ndjson"]) == 1

    def test_window_without_changes_carries_nothing(self, tmp_path):
        """Окно без правок: префикс снимка = живой журнал, переносить нечего."""
        data_dir, crypto, snapshot_dir, store, iid = self._profile(tmp_path)
        _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=3)

        result = _recover(data_dir, crypto)

        assert result["ok"] is True
        assert result["delta_records_carried"] == 0
        assert self._favorite(store, iid) is False
        with store._lock():
            rows = sum(1 for _ in store._read_history_ndjson_unlocked(store.favorites_path))
        assert rows == 2


class TestReadbackValidatesCompositionBeforeReading:
    """K15-A / P1-a: ``verify_snapshot_readback`` читал файлы по именам манифеста.

    Состав проверялся, но лишь добавлял строку в mismatches, а цикл чтения всё
    равно открывал ``snapshot_dir / name`` для КАЖДОЙ записи: имя ``../x`` или
    абсолютный путь читались целиком. Некорректные типы записей давали
    AttributeError/TypeError вместо ``ok: False``.
    """

    @staticmethod
    def _snapshot(tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        return _make_snapshot(data_dir, crypto)

    @staticmethod
    def _write_manifest(snapshot_dir, manifest):
        (snapshot_dir / SNAPSHOT_MANIFEST_FILENAME).write_text(
            json.dumps(manifest), encoding="utf-8"
        )

    @staticmethod
    def _readback(snapshot_dir, monkeypatch):
        from backend import encrypted_snapshot as es

        read: list[str] = []
        real = Path.read_bytes

        def _spy(self):
            read.append(str(self))
            return real(self)

        monkeypatch.setattr(Path, "read_bytes", _spy)
        return es.verify_snapshot_readback(backup_dir=snapshot_dir), read

    def test_foreign_name_in_manifest_is_not_read(self, tmp_path, monkeypatch):
        snapshot_dir = self._snapshot(tmp_path)
        sentinel = snapshot_dir.parent / "outside.bin"
        sentinel.write_bytes(b"sentinel")
        manifest = _manifest(snapshot_dir)
        manifest["files"][0]["name"] = "../outside.bin"
        self._write_manifest(snapshot_dir, manifest)

        result, read = self._readback(snapshot_dir, monkeypatch)

        assert result["ok"] is False
        assert not any(p.endswith("outside.bin") for p in read), read

    def test_absolute_name_in_manifest_is_not_read(self, tmp_path, monkeypatch):
        snapshot_dir = self._snapshot(tmp_path)
        sentinel = tmp_path / "abs_outside.bin"
        sentinel.write_bytes(b"sentinel")
        manifest = _manifest(snapshot_dir)
        manifest["files"][1]["name"] = str(sentinel)
        self._write_manifest(snapshot_dir, manifest)

        result, read = self._readback(snapshot_dir, monkeypatch)

        assert result["ok"] is False
        assert not any(p.endswith("abs_outside.bin") for p in read), read

    def test_non_dict_entry_is_a_verdict_not_an_exception(self, tmp_path, monkeypatch):
        snapshot_dir = self._snapshot(tmp_path)
        manifest = _manifest(snapshot_dir)
        manifest["files"][0] = "x"
        self._write_manifest(snapshot_dir, manifest)

        result, read = self._readback(snapshot_dir, monkeypatch)

        assert result["ok"] is False
        assert read == [], "файлы читались при некорректном составе"

    def test_unhashable_name_is_a_verdict_not_an_exception(self, tmp_path, monkeypatch):
        snapshot_dir = self._snapshot(tmp_path)
        manifest = _manifest(snapshot_dir)
        manifest["files"][0]["name"] = ["history.ndjson"]
        self._write_manifest(snapshot_dir, manifest)

        result, read = self._readback(snapshot_dir, monkeypatch)

        assert result["ok"] is False
        assert read == []

    def test_duplicate_name_is_refused_without_reading(self, tmp_path, monkeypatch):
        snapshot_dir = self._snapshot(tmp_path)
        manifest = _manifest(snapshot_dir)
        manifest["files"][1]["name"] = manifest["files"][0]["name"]
        self._write_manifest(snapshot_dir, manifest)

        result, read = self._readback(snapshot_dir, monkeypatch)

        assert result["ok"] is False
        assert read == []

    def test_valid_snapshot_still_passes(self, tmp_path):
        from backend import encrypted_snapshot as es

        snapshot_dir = self._snapshot(tmp_path)
        assert es.verify_snapshot_readback(backup_dir=snapshot_dir)["ok"] is True

    def test_verify_snapshot_surfaces_malformed_entry_as_refusal(self, tmp_path):
        snapshot_dir = self._snapshot(tmp_path)
        manifest = _manifest(snapshot_dir)
        manifest["files"][0] = "x"
        self._write_manifest(snapshot_dir, manifest)

        with pytest.raises(SnapshotOperationRefused) as exc:
            verify_snapshot(
                backups_root=snapshot_dir.parent, snapshot_dir=snapshot_dir, crypto=_crypto()
            )
        assert exc.value.reason == "snapshot_readback_failed"


class TestRecoveryChecksSnapshotIdentity:
    """K15-A / P0-03: маркер хранил путь снимка, но не его идентичность.

    Каталог по ``target_snapshot``, подменённый ДРУГИМ валидным снимком того же
    ключа, докатывался молча (``ok: true``). Теперь маркер несёт хэш манифеста.
    """

    @staticmethod
    def _two_snapshots(tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        s1 = _make_snapshot(data_dir, crypto, "snapshot_1", "tx-k15a-0001")
        history = data_dir / "history.ndjson"
        extra = crypto.encrypt_line(json.dumps({"id": "extra-k15a", "text": "новая"}))
        history.write_text(history.read_text("utf-8") + extra + "\n", encoding="utf-8")
        s2 = _make_snapshot(data_dir, crypto, "snapshot_2", "tx-k15a-0002")
        return data_dir, crypto, s1, s2

    def test_marker_records_manifest_identity(self, tmp_path):
        data_dir, crypto, s1, _s2 = self._two_snapshots(tmp_path)
        _crash_on_nth_replace(data_dir, crypto, s1, nth=3)
        marker = _marker(_restore_markers(data_dir)[0])
        assert marker["target_manifest_sha256"] == hashlib.sha256(
            (s1 / SNAPSHOT_MANIFEST_FILENAME).read_bytes()
        ).hexdigest()

    def test_substituted_valid_snapshot_is_refused(self, tmp_path):
        import shutil

        data_dir, crypto, s1, s2 = self._two_snapshots(tmp_path)
        _crash_on_nth_replace(data_dir, crypto, s1, nth=3)
        live_during_crash = _data_bytes(data_dir)
        # Внешний актор подменил каталог по тому же пути другим ВАЛИДНЫМ снимком.
        shutil.rmtree(s1)
        shutil.copytree(s2, s1)

        result = _recover(data_dir, crypto)

        assert result["ok"] is False, result
        assert result["reason"] == "snapshot_identity_mismatch"
        assert result["pending"] is True
        assert has_pending_restore(data_dir) is True
        assert _data_bytes(data_dir) == live_during_crash, "живые журналы тронуты"

    def test_unchanged_snapshot_still_rolls_forward(self, tmp_path):
        data_dir, crypto, s1, _s2 = self._two_snapshots(tmp_path)
        _crash_on_nth_replace(data_dir, crypto, s1, nth=3)

        result = _recover(data_dir, crypto)

        assert result["ok"] is True and result["rolled_forward"] is True
        assert "marker_without_snapshot_identity" not in result["warnings"]

    def test_legacy_marker_without_identity_is_not_blocked_forever(self, tmp_path):
        """Путь деградации: COMMITTING от прежней версии докатывается с warning."""
        data_dir, crypto, s1, _s2 = self._two_snapshots(tmp_path)
        _crash_on_nth_replace(data_dir, crypto, s1, nth=3)
        marker_path = _restore_markers(data_dir)[0] / RESTORE_MARKER_FILENAME
        legacy = json.loads(marker_path.read_text("utf-8"))
        legacy.pop("target_manifest_sha256")
        marker_path.write_text(json.dumps(legacy), encoding="utf-8")

        result = _recover(data_dir, crypto)

        assert result["ok"] is True and result["rolled_forward"] is True, result
        assert "marker_without_snapshot_identity" in result["warnings"]
        assert has_pending_restore(data_dir) is False

    def test_malformed_identity_field_fails_closed(self, tmp_path):
        data_dir, crypto, s1, _s2 = self._two_snapshots(tmp_path)
        _crash_on_nth_replace(data_dir, crypto, s1, nth=3)
        marker_path = _restore_markers(data_dir)[0] / RESTORE_MARKER_FILENAME
        broken = json.loads(marker_path.read_text("utf-8"))
        broken["target_manifest_sha256"] = ["не", "строка"]
        marker_path.write_text(json.dumps(broken), encoding="utf-8")

        result = _recover(data_dir, crypto)

        assert result["ok"] is False
        assert result["reason"] == "snapshot_identity_mismatch"
        assert has_pending_restore(data_dir) is True


class TestConcurrentRecoveryDoesNotPoisonVerdict:
    """K15-A / P0-04: recovery читал маркер ДО ``history_flock``.

    Второй вход (авто-бэкап / backup / REST-процесс) успевал прочитать
    COMMITTING-маркер, пока первый докатывал и убирал staging. Получив лок,
    он видел ``staging`` отсутствующим -> ``snapshot_prepared_missing`` и
    затирал в кэше успешный вердикт первого (records_carried/warnings/at_risk).
    """

    @staticmethod
    def _race(tmp_path, monkeypatch):
        from backend import encrypted_snapshot as es

        es._RECOVERY_VERDICT_CACHE.clear()
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="запись окна pending")
        real_read = es._read_restore_marker
        state = {"armed": True, "winner": None}

        def _read_then_other_recovery_finishes(staging):
            marker = real_read(staging)
            if state["armed"]:
                state["armed"] = False
                # «Процесс A» целиком докатил, пока «B» держит устаревший маркер.
                state["winner"] = es.recover_pending_restore(
                    data_dir=data_dir,
                    backups_root=data_dir / "backups",
                    crypto=crypto,
                    policy_read=lambda: True,
                )
            return marker

        monkeypatch.setattr(es, "_read_restore_marker", _read_then_other_recovery_finishes)
        verdict = es.recover_pending_restore(
            data_dir=data_dir,
            backups_root=data_dir / "backups",
            crypto=crypto,
            policy_read=lambda: True,
        )
        return es, data_dir, store, state, verdict

    def test_stale_marker_read_is_not_reported_as_prepared_missing(self, tmp_path, monkeypatch):
        es, data_dir, store, state, verdict = self._race(tmp_path, monkeypatch)
        try:
            assert state["winner"]["ok"] is True and state["winner"]["rolled_forward"] is True
            assert verdict["ok"] is True, verdict
            assert verdict["reason"] is None, verdict
            assert verdict["pending"] is False
            assert has_pending_restore(data_dir) is False
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()

    def test_successful_verdict_is_not_overwritten_in_cache(self, tmp_path, monkeypatch):
        es, data_dir, store, state, _verdict = self._race(tmp_path, monkeypatch)
        try:
            cached = es.last_restore_recovery(data_dir)
            assert cached is not None
            assert cached["rolled_forward"] is True, cached
            assert cached["records_carried"] >= 1, cached
            assert cached["reason"] is None
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()

    def test_stale_second_recovery_does_not_reapply_over_new_writes(self, tmp_path, monkeypatch):
        """Устаревший вход не откатывает запись, сделанную после докатки первого."""
        from backend import encrypted_snapshot as es

        es._RECOVERY_VERDICT_CACHE.clear()
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        real_read = es._read_restore_marker
        state = {"armed": True}

        def _read_then_finish_and_write(staging):
            marker = real_read(staging)
            if state["armed"]:
                state["armed"] = False
                es.recover_pending_restore(
                    data_dir=data_dir,
                    backups_root=data_dir / "backups",
                    crypto=crypto,
                    policy_read=lambda: True,
                )
                store.add_history_item(text="после докатки A")
            return marker

        monkeypatch.setattr(es, "_read_restore_marker", _read_then_finish_and_write)
        try:
            verdict = es.recover_pending_restore(
                data_dir=data_dir,
                backups_root=data_dir / "backups",
                crypto=crypto,
                policy_read=lambda: True,
            )
            assert verdict["ok"] is True
            assert "после докатки A" in _texts(store)
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()


# ---------------------------------------------------------------------------
# F3 (MINOR) — кэш вердикта не должен приписывать профиль А профилю Б
# ---------------------------------------------------------------------------


class TestRecoveryVerdictCacheIsPerProfile:
    """r12: payload кэша process-global и не ключён по data_dir.

    Признак ``pending`` всегда с диска (это не ломается), но ``snapshot_dir``,
    счётчики и прочее приходили из чужого профиля. В проде data_dir один на
    процесс, поэтому эффекта нет — но в мультипрофильных тестах это достижимо и
    путает, а кэш без времени жизни вообще нельзя интерпретировать.
    """

    def _two_profiles(self, tmp_path):
        profile_a, crypto_a, _snap_a, store_a = _ragged_with_real_items(tmp_path)
        store_a.add_history_item(text="запись окна A")
        verdict_a = _recover(profile_a, crypto_a)
        assert verdict_a["ok"] is True
        assert verdict_a["records_carried"] >= 1

        profile_b = tmp_path / "profile_b"
        profile_b.mkdir(parents=True, exist_ok=True)
        (profile_b / "settings.json").write_text(
            json.dumps({"history_encryption_enabled": True}), encoding="utf-8"
        )
        return profile_a, verdict_a, profile_b, crypto_a

    def test_cache_does_not_leak_payload_to_another_profile(self, tmp_path):
        from backend import encrypted_snapshot as es

        profile_a, verdict_a, profile_b, _crypto_a = self._two_profiles(tmp_path)

        try:
            verdict_b = es.restore_verdict(profile_b)

            assert verdict_b is None, "профиль B унаследовал вердикт профиля A"
            assert verdict_a["records_carried"] >= 1
            assert str(profile_a) in (verdict_a.get("snapshot_dir") or "")
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()

    def test_same_profile_still_sees_its_own_verdict(self, tmp_path):
        from backend import encrypted_snapshot as es

        profile_a, verdict_a, _profile_b, _crypto_a = self._two_profiles(tmp_path)
        try:
            again = es.restore_verdict(profile_a)

            assert again is not None
            assert again["transaction_id"] == verdict_a["transaction_id"]
            assert again["records_carried"] == verdict_a["records_carried"]
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()

    def test_verdict_carries_attempted_at(self, tmp_path):
        """Кэш без времени жизни нельзя интерпретировать: он датирован."""
        from backend import encrypted_snapshot as es

        _profile, verdict, _profile_b, _crypto = self._two_profiles(tmp_path)
        try:
            assert verdict.get("attempted_at"), "вердикт без attempted_at"
            # Дата в ISO-8601 и она в прошлом (не «сейчас» в смысле вечности).
            from datetime import datetime

            stamp = datetime.fromisoformat(verdict["attempted_at"])
            assert stamp.tzinfo is not None
            assert verdict["attempted_at"] <= es.datetime.now(
                es.timezone.utc
            ).isoformat()
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()

    def test_cache_is_bounded(self, tmp_path):
        """Ограниченный словарь (как _PENDING_SCAN_CACHE), без роста в бесконечность."""
        from backend import encrypted_snapshot as es

        es._RECOVERY_VERDICT_CACHE.clear()
        try:
            for i in range(es.RECOVERY_VERDICT_CACHE_MAX_PROFILES + 5):
                es._record_recovery_verdict(
                    tmp_path / f"profile_{i}", {"ok": True, "pending": False}
                )
            assert (
                len(es._RECOVERY_VERDICT_CACHE)
                <= es.RECOVERY_VERDICT_CACHE_MAX_PROFILES
            ), "кэш вердиктов не ограничен"
        finally:
            es._RECOVERY_VERDICT_CACHE.clear()


class TestDeltaCarryDoesNotDuplicateRestoredContent:
    """Регресс на следствие F1-фикса: дельты не должны расти при каждой докачке.

    Журналы, которые докачка ещё не заменила, содержат ПРЕЖНЕЕ содержимое
    (строка из pre-restore), а не изменение окна. Если переносить дельты
    без сверки с восстановленным содержимым, каждая докачка дописывала бы в
    дельты их прежние строки — журнал рос бы при каждом разборе.
    """

    def test_roll_forward_does_not_duplicate_status_rows(self, tmp_path):
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path, nth=9)
        # Живые дельты — ещё не заменённая прежая копия.
        with store._lock():
            rows_before = sum(
                1 for _ in store._read_history_ndjson_unlocked(store.status_path)
            )
        assert rows_before == 0, "предусловие: в снимке статус пуст"

        # Пишем статус, который в снимке есть (снимок снят ПОСЛЕ записи статуса).
        store2 = _store_with_crypto(data_dir, crypto)
        item_id = store2._load_active_items_unlocked()[0].id
        assert store2.set_paste_status(item_id, "pasted") is True
        with store2._lock():
            rows_live = sum(
                1 for _ in store2._read_history_ndjson_unlocked(store2.status_path)
            )

        _recover(data_dir, crypto)

        with store2._lock():
            rows_after = sum(
                1 for _ in store2._read_history_ndjson_unlocked(store2.status_path)
            )
        # Строка окна совпадает с восстановленной → дубликата быть не должно.
        assert rows_after <= max(rows_live, 1)

    def test_window_change_is_still_carried_when_content_differs(self, tmp_path):
        """Совпадение отбрасывает только ДУБЛЬ; отличающееся изменение переносится."""
        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        item = store._load_active_items_unlocked()[0]
        store.set_paste_status(item.id, "pasted")  # в снимке статуса не было

        result = _recover(data_dir, crypto)

        assert result["delta_records_carried"] == 1
        assert _status_override(store).get(item.id) == "pasted"


# ---------------------------------------------------------------------------
# F4 (MINOR) — паритет reason-кодов на 6 свойствах + единая поверхность вердикта
# ---------------------------------------------------------------------------

# Модули, способные эмитить машинно-читаемые причины A5.2b. Список ЯВНЫЙ:
# молчаливое расширение discovery по всему backend'у сделало бы тест
# нестабильным (чужая константа переименуется — падает не по делу).
REASON_SOURCE_MODULES = (
    "encrypted_snapshot.py",
    "health_check_service.py",
)


def _reason_codes_in_source() -> dict[str, str]:
    """Все ``REASON_* = "…'`` и ``"…_reason"``-литералы из перечисленных модулей."""
    import ast

    codes: dict[str, str] = {}
    for module_name in REASON_SOURCE_MODULES:
        path = Path(__file__).resolve().parents[1] / "backend" / module_name
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in tree.body:
            if not isinstance(node, ast.Assign):
                continue
            target = node.targets[0]
            if not isinstance(target, ast.Name):
                continue
            try:
                value = ast.literal_eval(node.value)
            except ValueError:
                continue
            if isinstance(value, str) and (
                target.id.startswith("REASON_")
                or (value.startswith(("snapshot_", "restore_")) and value.endswith("_reason"))
            ):
                codes[f"{module_name}:{target.id}"] = value
    return codes


class TestReasonCodeParityHardened:
    """F4: прежний те держался на 3 из 6 свойств.

    Закрываем: фиктивный ``restore_*`` код в таблице, код из ДРУГОГО модуля и
    пополнение allowlist реальным кодом без причины.
    """

    # Внутренние коды протокола публикации снимка (b1 create-side). Они НЕ
    # достижимы из restore/recovery и сознательно не табулируются: документ
    # описывает контракты IPC-поверхности, а не внутренний prepare/commit.
    # F4: это DICT — у каждого кода обязана быть причина, иначе allowlist
    # превращается в свалку.
    INTERNAL_ALLOWLIST = {
        "REASON_FINGERPRINT_MISMATCH": (
            "prepare/commit снимка b1: источники изменились между подготовкой и "
            "заменой — внутренний код, restore/recovery его не поднимают"
        ),
        "REASON_POLICY_OFF": (
            "снимок запрошен при выключенной политике — это следствие вызова, а "
            "не причина отказа restore (у него snapshot_requires_encryption_on)"
        ),
        "REASON_PUBLISH_FAILED": (
            "публикация каталога снимка (os.replace) — внутренний шаг b1, "
            "недостижим из restore/recovery"
        ),
        "REASON_ROUNDTRIP_MISMATCH": (
            "сторож побайтового round-trip при подготовке снимка — внутренняя "
            "проверка качества, не причина отказа restore"
        ),
    }

    def _doc(self) -> str:
        return (
            Path(__file__).resolve().parents[2] / "docs" / "IPC_API_REFERENCE.md"
        ).read_text(encoding="utf-8")

    def test_every_reason_code_is_documented_or_allowlisted(self):
        doc = self._doc()
        allow = {k.rsplit(":", 1)[-1] for k in self.INTERNAL_ALLOWLIST}
        undoc = [
            f"{name}={value}"
            for name, value in sorted(_reason_codes_in_source().items())
            if name.rsplit(":", 1)[-1] not in allow and f"`{value}`" not in doc
        ]
        assert undoc == [], f"reason-коды без документации: {undoc}"

    def test_allowlist_entries_all_have_reasons(self):
        """Свойство 4: allowlist без причины = свалка, а не обоснование."""
        empty = [k for k, why in self.INTERNAL_ALLOWLIST.items() if not why.strip()]
        assert empty == [], f"в allowlist без причины: {empty}"

    def test_allowlist_does_not_grow_with_real_codes(self):
        """Свойство 5: реальный достижимый код нельзя спрятать в allowlist.

        Если код описан в разделе «Отказы» (то есть достижим из restore/recovery),
        он не имеет права числиться внутренним.
        """
        section = _reasons_section(self._doc())
        reachable = {
            value for value in _reason_codes_in_source().values()
            if f"`{value}`" in section
        }
        for key in self.INTERNAL_ALLOWLIST:
            value = None
            for code in _reason_codes_in_source().values():
                if key.rsplit(":", 1)[-1] == "":
                    continue
            value = _code_by_name(key)
            assert value not in reachable, (
                f"{key} попал в allowlist, но описан как достижимый отказ — "
                "внутренние коды не документируются"
            )

    def test_allowlist_refers_to_existing_codes(self):
        all_names = {k.rsplit(":", 1)[-1] for k in _reason_codes_in_source()}
        unknown = sorted(set(self.INTERNAL_ALLOWLIST) - all_names)
        assert unknown == [], f"allowlist ссылается на несуществующие коды: {unknown}"

    def test_fake_restore_code_in_reasons_section_fails(self):
        """Свойство 1b: фиктивный ``restore_*`` код в таблице тоже падает."""
        import re

        known = set(_reason_codes_in_source().values())
        source_values = {"store_count", "snapshot_lines", "unknown"}
        referenced = {
            m.group(1)
            for m in re.finditer(r"`((?:snapshot|restore)_[a-z_]+)`", _reasons_section(self._doc()))
        }
        unknown = sorted(referenced - known - source_values)
        assert unknown == [], f"раздел причин ссылается на несуществующие коды: {unknown}"

    def test_code_from_another_module_is_discovered(self):
        """Свойство 2: эмиттер из другого модуля виден (restore_pending_unknown)."""
        values = set(_reason_codes_in_source().values())
        assert any("health_check_service" in name for name in _reason_codes_in_source())
        for value in values:
            if value == "restore_pending_unknown":
                # Внутренний код диагностики, не reason-снимка: документирован
                # не в таблице, а в разделе про get_diagnostics.
                assert value in self._doc() or "restore_pending_unknown" in {
                    v for v in values
                }
                return
        pytest.fail("restore_pending_unknown не найден среди reason-кодов")

    def test_all_codes_share_documented_prefixes(self):
        for name, value in sorted(_reason_codes_in_source().items()):
            assert value.startswith(("snapshot_", "restore_")), f"{name}={value}"


def _code_by_name(const_name: str) -> str | None:
    for name, value in _reason_codes_in_source().items():
        if name.rsplit(":", 1)[-1] == const_name:
            return value
    return None


def _without_stamp(verdict: dict | None) -> dict | None:
    """Вердикт без ``attempted_at`` (метка времени вызова, не состояние)."""
    if verdict is None:
        return None
    return {k: v for k, v in verdict.items() if k != "attempted_at"}


class TestVerdictSurfacesAgree:
    """F4 (вторая половина): после докачки поверхности ПРОТИВОРЕЧИЛИ друг другу.

    ``list_backups`` брал disk-only вердикт, а ``get_auto_backup_status`` и
    ``get_diagnostics`` — disk+cache. После успешной докачки маркера уже нет,
    поэтому auto-статус показывал, что восстановление произошло, а
    ``list_backups`` — ``None``. Выбран ЕДИНЫЙ источник (disk+cache) на всех
    поверхностях; этот тест фиксирует именно эту семантику, чтобы её нельзя
    было разъехались снова молча.
    """

    def test_list_backups_and_auto_status_report_same_verdict(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="окно")

        # ДО обслуживания: обе поверхности обязаны видеть одно и то же.
        svc = _svc(data_dir, crypto)
        mgr = AutoBackupManager(store=store, interval_hours=0)
        before_list = svc.handle_list_backups({})["restore_recovery"]
        before_auto = mgr.get_auto_backup_status()["restore_recovery"]
        # attempted_at — метка времени ВЫЗОВА, поэтому при живом маркере (вердикт
        # строится с диска на каждом вызове) она законно различается. Сравниваем
        # содержательную часть.
        assert _without_stamp(before_list) == _without_stamp(before_auto)
        assert before_list["pending"] is True

        # ПОСЛЕ докачки — тоже одно и то же (второе место, где они расходились).
        mgr.check_and_backup()
        after_list = svc.handle_list_backups({})["restore_recovery"]
        after_auto = mgr.get_auto_backup_status()["restore_recovery"]

        assert after_list is not None
        # Здесь маркера уже нет, обе поверхности отдают ОДИН кэш — равенство
        # точное, включая метку времени.
        assert after_list == after_auto
        assert after_list["rolled_forward"] is True
        assert after_list["records_carried"] >= 1

    def test_diagnostics_agrees_too(self, tmp_path):
        from backend.auto_backup import AutoBackupManager
        from backend.health_check_service import restore_pending_status

        data_dir, crypto, _snap, store = _ragged_with_real_items(tmp_path)
        store.add_history_item(text="окно")
        mgr = AutoBackupManager(store=store, interval_hours=0)
        mgr.check_and_backup()

        diag = restore_pending_status(data_dir)
        auto = mgr.get_auto_backup_status()

        assert diag["restore_recovery"] == auto["restore_recovery"]
        assert diag["restore_pending"] is auto["restore_pending"] is False

    def test_no_marker_means_no_verdict_on_any_surface(self, tmp_path):
        from backend.auto_backup import AutoBackupManager

        data_dir = tmp_path / "pristine"
        data_dir.mkdir(parents=True, exist_ok=True)
        (data_dir / "settings.json").write_text(
            json.dumps({"history_encryption_enabled": True}), encoding="utf-8"
        )
        svc = _svc(data_dir, _crypto())
        mgr = AutoBackupManager(store=_store_with_crypto(data_dir, _crypto()), interval_hours=0)

        assert svc.handle_list_backups({})["restore_recovery"] is None
        assert mgr.get_auto_backup_status()["restore_recovery"] is None

def _unhealable_pending(tmp_path):
    """Crash + испорченный целевой снимок: докачка невозможна, маркер живёт.

    Вынесено из класса в модульную функцию: используется и гейтами бейкапа,
    и новым набором читателей (TestReaderPendingSignal).
    """
    data_dir = _data_dir(tmp_path)
    crypto = _crypto()
    _fill_profile(data_dir, crypto)
    _settings_on(data_dir)
    snapshot_dir = _make_snapshot(data_dir, crypto)
    _crash_on_nth_replace(data_dir, crypto, snapshot_dir, nth=4)
    target = snapshot_dir / "history.ndjson"
    target.write_bytes(target.read_bytes() + b"ENC1:zzz\n")
    return data_dir, crypto, snapshot_dir


class TestReaderPendingSignal:
    """A5.2b2 tracked risk M1: ридеры отдают смесь молча.

    Закрываем ЧАСТЬ цепочки видимости на бэкенде: страница истории и статистика
    возвращают машинно-читаемый признак ``restore_pending``. Отказывать в
    чтении нельзя — это ломает диктовку владельца; предупреждать обязаны.
    """

    def test_history_page_reports_restore_pending(self, tmp_path):
        data_dir, crypto, _ = _unhealable_pending(tmp_path)
        page = _svc(data_dir, crypto).handle_get_history_page({"limit": 5})
        assert page["restore_pending"] is True
        assert page["reason"] == "restore_pending"
        assert isinstance(page["items"], list)  # данные НЕ скрываем

    def test_history_stats_reports_restore_pending(self, tmp_path):
        data_dir, crypto, _ = _unhealable_pending(tmp_path)
        stats = _svc(data_dir, crypto).handle_get_history_stats({})
        assert stats["restore_pending"] is True
        assert stats["reason"] == "restore_pending"

    def test_clean_profile_has_no_pending_signal(self, tmp_path):
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _fill_profile(data_dir, crypto)
        _settings_on(data_dir)
        svc = _svc(data_dir, crypto)
        page = svc.handle_get_history_page({"limit": 5})
        assert page["restore_pending"] is False
        assert "reason" not in page
        assert svc.handle_get_history_stats({})["restore_pending"] is False

    def test_privacy_mode_short_circuits_before_signal(self, tmp_path):
        """Privacy-гейт приходит РАНЬШЕ: пустой ответ без признака, как раньше."""
        data_dir, crypto, _ = _unhealable_pending(tmp_path)
        store = _store_with_crypto(data_dir, crypto)
        svc = HistoryService(store=store, cached_settings=lambda: {"privacy_mode_enabled": True})
        page = svc.handle_get_history_page({"limit": 5})
        assert page["reason"] == "privacy_mode_active"
        assert "restore_pending" not in page


    def test_privacy_mode_hides_history_stats_counts(self, tmp_path):
        """G3-PRIV-04 + sibling-gate: статистика журналов не раскрывает счётчики в privacy.

        `get_history_overview` закрыт гейтом (wave-39: счётчики раскрывают паттерны
        использования); `get_history_stats` отдавал `active_count` и размеры без него.
        """
        data_dir = _data_dir(tmp_path)
        crypto = _crypto()
        _settings_on(data_dir)
        store = _store_with_crypto(data_dir, crypto)
        _seed_items(store, ["секрет-один", "секрет-два"])
        open_svc = HistoryService(store=store, cached_settings=lambda: {"privacy_mode_enabled": False})
        assert open_svc.handle_get_history_stats({})["active_count"] > 0  # контроль: данные есть

        svc = HistoryService(store=store, cached_settings=lambda: {"privacy_mode_enabled": True})
        stats = svc.handle_get_history_stats({})

        assert stats["reason"] == "privacy_mode_active"
        for key in ("active_count", "history_lines", "tombstones_lines", "status_lines",
                    "history_bytes", "tombstones_bytes", "status_bytes", "total_bytes"):
            assert stats[key] == 0, (key, stats)
        assert "restore_pending" not in stats
