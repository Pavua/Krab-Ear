import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from backend.template_manager import TemplateManager
from backend.ipc_errors import IpcOperationalError


@pytest.mark.parametrize('data,incomplete', [
    (None, False), ('[]', False),
    ('[{"name":"sample","text":"fixture"}]', False),
    ('{broken', True),
    ('[{"name":"sample","text":"fixture"},42]', True),
])
def test_get_templates_reports_incomplete_without_mutation(tmp_path, data, incomplete):
    manager = TemplateManager(tmp_path)
    source = tmp_path / 'templates.json'
    if data is not None:
        source.write_text(data, encoding='utf-8')
    response = manager.handle_get_templates({})
    assert isinstance(response['templates'], list)
    assert any(item.get('builtin') is True for item in response['templates'])
    if data and 'sample' in data:
        assert any(item['name'] == 'sample' for item in response['templates'])
    if incomplete:
        assert response['templates_incomplete'] is True
    else:
        assert 'templates_incomplete' not in response
    if data is None:
        assert not source.exists()
    else:
        assert source.read_bytes() == data.encode('utf-8')


def test_get_templates_reports_read_error_without_mutation(tmp_path):
    manager = TemplateManager(tmp_path)
    source = tmp_path / 'templates.json'
    source.write_text('[{"name":"sample","text":"fixture"}]', encoding='utf-8')
    before = source.read_bytes()
    original_read = Path.read_text

    def fail_read(path, *args, **kwargs):
        if path == source:
            raise OSError('synthetic read failure')
        return original_read(path, *args, **kwargs)

    with patch.object(Path, 'read_text', fail_read):
        response = manager.handle_get_templates({})
    assert response['templates_incomplete'] is True
    assert any(item.get('builtin') is True for item in response['templates'])
    assert source.read_bytes() == before


def test_read_status_follows_each_snapshot_and_normal_save(tmp_path):
    manager = TemplateManager(tmp_path)
    source = tmp_path / 'templates.json'
    source.write_text('{broken', encoding='utf-8')
    assert manager.handle_get_templates({})['templates_incomplete'] is True
    source.write_text('[]', encoding='utf-8')
    assert 'templates_incomplete' not in manager.handle_get_templates({})
    manager.add_template('fresh', 'synthetic')
    result = manager.handle_get_templates({})
    assert 'templates_incomplete' not in result
    assert any(item.get('name') == 'fresh' for item in result['templates'])
    source.write_text('{broken', encoding='utf-8')
    assert manager.handle_get_templates({})['templates_incomplete'] is True


def test_parallel_reads_do_not_share_status(tmp_path):
    healthy_dir = tmp_path / 'healthy'
    degraded_dir = tmp_path / 'degraded'
    healthy_dir.mkdir()
    degraded_dir.mkdir()
    (healthy_dir / 'templates.json').write_text('[]', encoding='utf-8')
    (degraded_dir / 'templates.json').write_text('{broken', encoding='utf-8')
    healthy = TemplateManager(healthy_dir)
    degraded = TemplateManager(degraded_dir)
    managers = [healthy, degraded] * 20
    with ThreadPoolExecutor(max_workers=4) as executor:
        results = list(executor.map(lambda manager: manager.handle_get_templates({}), managers))
    for manager, result in zip(managers, results):
        assert result.get('templates_incomplete', False) is (manager is degraded)


@pytest.mark.parametrize('bad_name', [[], {'bad': 'name'}, None, 42])
def test_invalid_name_is_skipped_without_losing_valid_templates(tmp_path, bad_name):
    source = tmp_path / 'templates.json'
    source.write_text(json.dumps([
        {'name': bad_name, 'text': 'invalid'},
        {'name': 'valid', 'text': 'synthetic'},
    ]), encoding='utf-8')
    before = source.read_bytes()
    result = TemplateManager(tmp_path).handle_get_templates({})
    assert result['templates_incomplete'] is True
    assert any(item.get('name') == 'valid' for item in result['templates'])
    assert any(item.get('builtin') is True for item in result['templates'])
    assert all(isinstance(item.get('name'), str) for item in result['templates'])
    assert source.read_bytes() == before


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
