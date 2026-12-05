"""Защита имени шаблона и повреждённого файла при изменениях."""

import json

import pytest

from backend.ipc_errors import IpcOperationalError
from backend.template_manager import TemplateManager


@pytest.mark.parametrize("bad_name", [None, 42, [], {}, "", "  "])
def test_ipc_rejects_invalid_new_name_without_writing(tmp_path, bad_name):
    manager = TemplateManager(tmp_path)
    with pytest.raises(ValueError):
        manager.handle_add_template({"name": bad_name, "text": "fixture"})
    assert not (tmp_path / "templates.json").exists()


@pytest.mark.parametrize("bad_name", [None, 42, [], {}])
@pytest.mark.parametrize("operation", ["add", "remove"])
def test_corrupt_name_blocks_mutation_preserving_file(tmp_path, bad_name, operation):
    source = tmp_path / "templates.json"
    raw = json.dumps([{"name": "existing", "text": "fixture"},
                      {"name": bad_name, "text": "fixture"}]).encode()
    source.write_bytes(raw)
    manager = TemplateManager(tmp_path)
    with pytest.raises(IpcOperationalError):
        if operation == "add":
            manager.add_template("fresh", "fixture")
        else:
            manager.remove_template("existing")
    assert source.read_bytes() == raw
    assert any(t["name"] == "greeting_ru" for t in manager.get_templates())
