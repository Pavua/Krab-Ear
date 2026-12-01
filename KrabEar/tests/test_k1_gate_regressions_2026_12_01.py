"""Повторный гейт K1: глубокий JSON, приватность логов и production purge копий."""

import logging
from pathlib import Path

import pytest

from backend.config_presets_library import ConfigPresetsLibrary
from backend.ipc_errors import IpcOperationalError
from backend.privacy_audit import PrivacyAuditLogger
from backend.text_snippet_service import TextSnippetService
from core.text_snippet_expander import TextSnippetExpander
from test_purge_all_data_w1730 import _make_svc


@pytest.fixture(autouse=True)
def isolated_storage(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    audit = PrivacyAuditLogger(log_path=tmp_path / "audit.log")
    monkeypatch.setattr("backend.privacy_audit.get_privacy_audit_logger", lambda: audit)
    # Финальный barrier purge не должен обращаться к настоящему Keychain.
    monkeypatch.setattr("backend.crypto_keystore.delete_history_key", lambda: True)


@pytest.mark.parametrize("kind", ["snippets", "presets"])
def test_deep_json_is_quarantined_without_breaking_startup_or_dictation(tmp_path, kind):
    filename = "text_snippets.json" if kind == "snippets" else "config_presets.json"
    path = tmp_path / filename
    raw = b'{"' + kind.encode() + b'":' + b'[' * 20000 + b'0' + b']' * 20000 + b'}'
    path.write_bytes(raw)
    if kind == "presets":
        service = ConfigPresetsLibrary(tmp_path)  # Конструктор не должен бросать RecursionError.
        with pytest.raises(IpcOperationalError):
            service.create_preset("new", "", {"x": 1})
    else:
        service = TextSnippetService(tmp_path)
        assert service.get_snippets() == []  # Повреждение не прерывает диктовку.
        with pytest.raises(IpcOperationalError):
            service.handle_add_text_snippet({"trigger": "new", "expansion": "text"})
    assert path.read_bytes() == raw
    assert path.with_suffix(".json.corrupt").read_bytes() == raw
    # Исправление файла позволяет восстановиться без рестарта сервиса.
    path.write_text('{"' + kind + '":' + ('[]' if kind == "snippets" else '{}') + '}')
    if kind == "presets":
        service.create_preset("new", "", {"x": 1})
        assert service.apply_preset("new") == {"x": 1}
    else:
        service.handle_add_text_snippet({"trigger": "new", "expansion": "text"})
        assert service.get_snippets() == [{"trigger": "new", "expansion": "text"}]


def test_invalid_expansion_warning_does_not_disclose_trigger(tmp_path, caplog):
    marker = "PRIVATE_SYNTHETIC_TRIGGER"
    expander = TextSnippetExpander(
        settings_get=lambda key, default: True,
        snippets_provider=lambda: [{"trigger": marker, "expansion": r"\q"}],
    )
    with caplog.at_level(logging.WARNING, logger="KrabEar.Core.TextSnippetExpander"):
        assert expander.expand(marker) == marker
    assert caplog.records
    assert marker not in caplog.text
    assert marker not in repr([record.args for record in caplog.records])


@pytest.mark.parametrize("filename", ["text_snippets.json", "config_presets.json"])
@pytest.mark.parametrize("mode", ["file", "symlink", "denied"])
def test_production_purge_removes_corrupt_copies_and_reports_failure(tmp_path, monkeypatch, filename, mode):
    data_dir = tmp_path / "data"
    data_dir.mkdir()
    original = data_dir / filename
    original.write_text("ACTIVE_CONFIG")
    backup = original.with_suffix(".json.corrupt")
    external = tmp_path / "external.txt"
    external.write_text("EXTERNAL_DATA")
    if mode == "symlink":
        backup.symlink_to(external)
    else:
        backup.write_text("SYNTHETIC_PRIVATE_BACKUP")
    if mode == "denied":
        real_unlink = Path.unlink

        def guarded_unlink(path, *args, **kwargs):
            if path == backup:
                raise PermissionError("synthetic denial")
            return real_unlink(path, *args, **kwargs)

        monkeypatch.setattr(Path, "unlink", guarded_unlink)
    svc = _make_svc(str(data_dir))
    assert svc.handle_purge_all_data({})["error"] == "confirmation_required"
    assert backup.exists()
    result = svc.handle_purge_all_data({"confirm": True})
    if mode == "denied":
        assert backup.exists()
        assert result["complete"] is False
        assert "stale_copies" in result["errors"]
    else:
        assert not backup.is_symlink() and not backup.exists()
        assert result["complete"] is True, result
        assert result["stale_copies_removed"] == 1
        repeated = svc.handle_purge_all_data({"confirm": True})
        assert repeated["complete"] is True, repeated
        assert repeated["stale_copies_removed"] == 0
    # Активные коллекции намеренно сохранены политикой purge_coverage_allowlist.
    assert original.read_text() == "ACTIVE_CONFIG"
    assert external.read_text() == "EXTERNAL_DATA"
