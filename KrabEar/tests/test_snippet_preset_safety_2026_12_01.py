"""Регрессии K1: сохранность коллекций, изоляция памяти и приватность."""

import copy
import json
from pathlib import Path

import pytest

from backend.config_presets_library import ConfigPresetsLibrary, _BUILTIN_PRESETS
from backend.text_snippet_service import TextSnippetService


@pytest.fixture(autouse=True)
def isolated_home(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))


BAD_SNIPPETS = [
    b'{"snippets": [', b'\xff', b'[]', b'{}', b'{"snippets": {}}',
    b'{"snippets": [{"trigger": "a", "expansion": "b"}, {"trigger": 5}]}',
]
BAD_PRESETS = [
    b'{"presets": ', b'\xff', b'[]', b'{}', b'{"presets": []}',
    b'{"presets": {"valid": {"name": "valid", "settings_patch": {"x": 1}}, "bad": 5}}',
    b'{"presets": {"bad": {"name": "bad", "settings_patch": []}}}',
]


@pytest.mark.parametrize("raw", BAD_SNIPPETS)
@pytest.mark.parametrize("operation", ["add", "remove", "list"])
def test_snippet_corruption_refuses_ipc_and_preserves_bytes(tmp_path, raw, operation):
    path = tmp_path / "text_snippets.json"
    path.write_bytes(raw)
    svc = TextSnippetService(tmp_path)
    handler = getattr(svc, f"handle_{operation}_text_snippet" + ("s" if operation == "list" else ""))
    with pytest.raises(RuntimeError):
        handler({"trigger": "a", "expansion": "new"})
    assert path.read_bytes() == raw
    assert path.with_suffix(".json.corrupt").read_bytes() == raw
    assert svc.get_snippets() == []  # Ошибка коллекции не ломает диктовку.


@pytest.mark.parametrize("raw", BAD_PRESETS)
@pytest.mark.parametrize("operation", ["create", "delete", "import"])
def test_preset_corruption_refuses_writes_and_preserves_bytes(tmp_path, raw, operation):
    path = tmp_path / "config_presets.json"
    path.write_bytes(raw)
    lib = ConfigPresetsLibrary(tmp_path)
    with pytest.raises(RuntimeError):
        if operation == "create":
            lib.create_preset("new", "", {"x": 1})
        elif operation == "delete":
            lib.delete_preset("valid")
        else:
            lib.import_preset('{"name":"new","settings_patch":{"x":1}}')
    assert path.read_bytes() == raw
    assert path.with_suffix(".json.corrupt").read_bytes() == raw


@pytest.mark.parametrize("kind", ["snippet", "preset"])
def test_transient_read_failure_never_overwrites_and_can_recover(tmp_path, monkeypatch, kind):
    if kind == "snippet":
        svc = TextSnippetService(tmp_path)
        svc.handle_add_text_snippet({"trigger": "old", "expansion": "old text"})
        path = tmp_path / "text_snippets.json"
    else:
        lib = ConfigPresetsLibrary(tmp_path)
        lib.create_preset("old", "", {"x": 1})
        path = tmp_path / "config_presets.json"
    before = path.read_bytes()
    with monkeypatch.context() as patch:
        patch.setattr(Path, "read_bytes", lambda self: (_ for _ in ()).throw(PermissionError("denied")))
        patch.setattr(Path, "read_text", lambda self, **kw: (_ for _ in ()).throw(PermissionError("denied")))
        if kind == "snippet":
            with pytest.raises(RuntimeError):
                svc.handle_add_text_snippet({"trigger": "new", "expansion": "new"})
        else:
            lib = ConfigPresetsLibrary(tmp_path)
            with pytest.raises(RuntimeError):
                lib.create_preset("new", "", {"x": 2})
    assert path.read_bytes() == before
    if kind == "snippet":
        svc.handle_add_text_snippet({"trigger": "new", "expansion": "new"})
        assert len(svc.get_snippets()) == 2
    else:
        lib.create_preset("new", "", {"x": 2})
        assert lib.apply_preset("old") == {"x": 1}
        assert ConfigPresetsLibrary(tmp_path).apply_preset("old") == {"x": 1}


@pytest.mark.parametrize("operation", ["create", "update", "delete", "import"])
def test_failed_preset_save_does_not_publish_or_leak_into_next_save(tmp_path, monkeypatch, operation):
    lib = ConfigPresetsLibrary(tmp_path)
    lib.create_preset("old", "", {"x": 1})
    path = tmp_path / "config_presets.json"
    before = path.read_bytes()
    with monkeypatch.context() as patch:
        def fail(*args, **kwargs):
            raise OSError("disk full")
        patch.setattr("core.atomic_io.atomic_write_text", fail)
        with pytest.raises(OSError):
            if operation == "create":
                lib.create_preset("ghost", "", {"x": 2})
            elif operation == "update":
                lib.create_preset("old", "", {"x": 2})
            elif operation == "delete":
                lib.delete_preset("old")
            else:
                lib.import_preset('{"name":"ghost","settings_patch":{"x":2}}')
    assert path.read_bytes() == before
    assert lib.apply_preset("old") == {"x": 1}
    assert "ghost" not in {p["name"] for p in lib.list_presets()}
    lib.create_preset("other", "", {"x": 3})
    reloaded = ConfigPresetsLibrary(tmp_path)
    assert reloaded.apply_preset("old") == {"x": 1}
    assert "ghost" not in {p["name"] for p in reloaded.list_presets()}


def test_snippet_logs_and_missing_error_do_not_contain_trigger(tmp_path, caplog):
    svc = TextSnippetService(tmp_path)
    marker = "секретная-фраза-123"
    with caplog.at_level("INFO", logger="KrabEar.Backend.TextSnippetService"):
        result = svc.handle_add_text_snippet({"trigger": marker, "expansion": "private expansion"})
        assert result == {"ok": True, "trigger": marker, "expansion": "private expansion"}
        svc.handle_add_text_snippet({"trigger": marker, "expansion": "updated"})
        assert svc.handle_remove_text_snippet({"trigger": marker})["trigger"] == marker
        with pytest.raises(RuntimeError) as error:
            svc.handle_remove_text_snippet({"trigger": marker})
    assert marker not in str(error.value)
    assert marker not in caplog.text
    assert "private expansion" not in caplog.text


@pytest.mark.parametrize("operation", ["create", "import", "ipc"])
def test_empty_preset_patch_is_rejected_without_writing(tmp_path, operation):
    lib = ConfigPresetsLibrary(tmp_path)
    with pytest.raises(ValueError):
        if operation == "create":
            lib.create_preset("empty", "", {})
        elif operation == "import":
            lib.import_preset('{"name":"empty","settings_patch":{}}')
        else:
            lib.handle_create_config_preset({"name": "empty", "settings_patch": {}})
    assert not (tmp_path / "config_presets.json").exists()


@pytest.mark.parametrize("name", [None, 7, True, False, 0, [], {}])
@pytest.mark.parametrize("operation", ["create", "apply", "delete", "export", "import"])
def test_non_string_preset_name_cannot_address_string_alias(tmp_path, name, operation):
    lib = ConfigPresetsLibrary(tmp_path)
    lib.create_preset(str(name), "", {"x": 1})
    before = (tmp_path / "config_presets.json").read_bytes()
    with pytest.raises(ValueError):
        if operation == "import":
            lib.import_preset(json.dumps({"name": name, "settings_patch": {"x": 2}}))
        else:
            getattr(lib, f"handle_{operation}_config_preset")({"name": name, "settings_patch": {"x": 2}})
    assert (tmp_path / "config_presets.json").read_bytes() == before


def test_snippet_disk_duplicates_use_first_expansion_and_canonical_trigger(tmp_path):
    path = tmp_path / "text_snippets.json"
    raw = b'{"snippets":[{"trigger":" alpha ","expansion":"first"},{"trigger":"ALPHA","expansion":"second"}]}'
    path.write_bytes(raw)
    svc = TextSnippetService(tmp_path)
    assert svc.get_snippets() == [{"trigger": "alpha", "expansion": "first"}]
    svc.handle_add_text_snippet({"trigger": "alpha", "expansion": "updated"})
    assert svc.get_snippets() == [{"trigger": "alpha", "expansion": "updated"}]
    assert path.with_suffix(".json.corrupt").read_bytes() == raw
    svc.handle_remove_text_snippet({"trigger": "alpha"})
    assert svc.get_snippets() == []
    svc.clear_all()
    assert not path.with_suffix(".json.corrupt").exists()


@pytest.mark.parametrize("boundary", ["input", "create", "list", "apply", "builtin", "builtin_list"])
def test_preset_nested_data_cannot_mutate_library_outside_lock(tmp_path, boundary, monkeypatch):
    # Восстанавливаем globals даже на RED, иначе тест отравит соседние проверки.
    monkeypatch.setattr("backend.config_presets_library._BUILTIN_PRESETS", copy.deepcopy(_BUILTIN_PRESETS))
    lib = ConfigPresetsLibrary(tmp_path)
    patch = {"nested": {"values": [1]}}
    created = lib.create_preset("custom", "", patch)
    if boundary == "input":
        patch["nested"]["values"].append(2)
    elif boundary == "create":
        created["settings_patch"]["nested"]["values"].append(2)
    elif boundary == "list":
        next(p for p in lib.list_presets() if p["name"] == "custom")["settings_patch"]["nested"]["values"].append(2)
    elif boundary == "apply":
        lib.apply_preset("custom")["nested"]["values"].append(2)
    elif boundary == "builtin":
        lib.get_built_in_presets()["interview"]["settings_patch"]["quality_profile"] = "changed"
    else:
        next(p for p in lib.list_presets() if p["name"] == "interview")["settings_patch"]["quality_profile"] = "changed"
    assert lib.apply_preset("custom") == {"nested": {"values": [1]}}
    assert lib.apply_preset("interview")["quality_profile"] == "max"


def test_legacy_empty_preset_cannot_report_applied_success(tmp_path):
    path = tmp_path / "config_presets.json"
    path.write_text('{"presets":{"legacy":{"name":"legacy","settings_patch":{}}}}')
    calls = []

    class Settings:
        def purge_generation(self):
            return b"test-generation"

        def handle_set_settings(self, patch, *, purge_generation=None):
            calls.append(patch)
            return {"ok": True}

    lib = ConfigPresetsLibrary(tmp_path, settings_svc=Settings())
    with pytest.raises(ValueError):
        lib.handle_apply_config_preset({"name": "legacy"})
    assert calls == []
