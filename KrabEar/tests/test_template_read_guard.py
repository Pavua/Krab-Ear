import json
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from backend.template_manager import TemplateManager
from backend.ipc_errors import IpcOperationalError


@pytest.mark.parametrize('operation', ['add', 'remove_builtin'])
@pytest.mark.parametrize('failure', ['io', 'invalid_json', 'wrong_type', 'mixed_items', 'invalid_utf8', 'builtin_entry'])
def test_mutation_preserves_unreadable_existing_file(tmp_path, operation, failure):
    manager = TemplateManager(tmp_path)
    manager.add_template('original', 'synthetic original')
    file = tmp_path / 'templates.json'
    if failure == 'invalid_json':
        file.write_text('{broken', encoding='utf-8')
    elif failure == 'wrong_type':
        file.write_text('{"unexpected":true}', encoding='utf-8')
    elif failure == 'mixed_items':
        file.write_text('[{"name":"original","text":"synthetic"},42]', encoding='utf-8')
    elif failure == 'invalid_utf8':
        file.write_bytes(b'\xff')
    elif failure == 'builtin_entry':
        file.write_text('[{"name":"original","text":"synthetic","builtin":true}]', encoding='utf-8')
    before = file.read_bytes()
    original_read = Path.read_text

    def fail_read(path, *args, **kwargs):
        if failure == 'io' and path == file:
            raise OSError('synthetic read failure')
        return original_read(path, *args, **kwargs)

    def mutate():
        if operation == 'add':
            return manager.add_template('new', 'synthetic new')
        return manager.remove_template('greeting_ru')

    try:
        with patch.object(Path, 'read_text', fail_read):
            with pytest.raises(IpcOperationalError):
                mutate()
    finally:
        assert file.read_bytes() == before


def test_first_start_and_normal_mutation(tmp_path):
    manager = TemplateManager(tmp_path)
    manager.add_template('original', 'synthetic original')
    assert manager.remove_template('original') is True
    assert json.loads((tmp_path / 'templates.json').read_text(encoding='utf-8')) == []


def test_read_keeps_supported_entries_in_mixed_list(tmp_path):
    file = tmp_path / 'templates.json'
    file.write_text('[{"name":"original","text":"synthetic"},42]', encoding='utf-8')
    names = {item['name'] for item in TemplateManager(tmp_path).get_templates()}
    assert 'original' in names


def test_dangling_link_is_not_treated_as_first_start(tmp_path):
    file = tmp_path / 'templates.json'
    file.symlink_to('missing-templates.json')
    with pytest.raises(IpcOperationalError):
        TemplateManager(tmp_path).add_template('new', 'synthetic')
    assert file.is_symlink()
    assert file.readlink() == Path('missing-templates.json')


def test_dispatch_reports_storage_failure_without_overwriting(tmp_path):
    from backend.service import BackendService

    file = tmp_path / 'templates.json'
    file.write_text('{broken', encoding='utf-8')
    manager = TemplateManager(tmp_path)
    service = object.__new__(BackendService)
    service._dispatch_table = {'add_template': manager.handle_add_template}
    service._request_signer = None
    service._ipc_throttle = None
    service.store = object()
    service._get_runtime_setting = lambda *args: True
    guard = SimpleNamespace(recovery_pending=lambda: False)
    with patch('backend.service.timeline_guard', return_value=guard), \
         patch('backend.service.add_breadcrumb'):
        response = service.handle_request({
            'id': 'fixture', 'method': 'add_template',
            'params': {'name': 'new', 'text': 'synthetic'},
        })
    assert response['ok'] is False
    assert response['error']['code'] == 'internal_error'
    assert file.read_text(encoding='utf-8') == '{broken'
