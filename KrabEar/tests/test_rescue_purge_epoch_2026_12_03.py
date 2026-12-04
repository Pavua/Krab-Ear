from pathlib import Path
from unittest.mock import patch
import numpy as np
from backend.recording_rescue import run_rescue_scan
from backend.recording_spill import finalize_part_to_wav
from backend.history_service import HistoryService
from test_recording_rescue import _seed_part
from test_transcribe_paths_dedup_W1602 import _make_service


def test_bridge_ack_does_not_remove_new_events_after_inflight_overflow(tmp_path):
    from types import SimpleNamespace
    from backend.event_bridge import EventBridge, QUEUE_MAXLEN

    bridge = None

    def fake_post(url, payload, token, timeout):
        assert payload['events'][0]['data']['id'] == 'old'
        for index in range(QUEUE_MAXLEN):
            bridge.on_event('test', {'id': index})
        return True

    bridge = EventBridge(SimpleNamespace(EVENT_BRIDGE_ENABLED=True), tmp_path,
                         post_fn=fake_post, rest_running_fn=lambda: False)
    bridge.on_event('test', {'id': 'old'})
    bridge._tick()

    assert [event['data']['id'] for event in bridge._queue] == list(range(QUEUE_MAXLEN))


def test_bridge_ack_preserves_equal_new_events_after_partial_overflow(tmp_path):
    from types import SimpleNamespace
    from backend.event_bridge import BATCH_MAX, EventBridge, QUEUE_MAXLEN

    added = []

    def fake_post(url, payload, token, timeout):
        sent = payload['events']
        assert len(sent) == BATCH_MAX
        for event in sent[:10]:
            bridge.on_event(event['type'], dict(event['data']))
            with bridge._lock:
                new_event = bridge._queue[-1]
                new_event['ts'] = event['ts']
                assert new_event == event and new_event is not event
                added.append(new_event)
        return True

    bridge = EventBridge(SimpleNamespace(EVENT_BRIDGE_ENABLED=True), tmp_path,
                         post_fn=fake_post, rest_running_fn=lambda: False)
    for index in range(QUEUE_MAXLEN):
        bridge.on_event('test', {'id': index})
    bridge._tick()

    remaining = list(bridge._queue)
    assert [event['data']['id'] for event in remaining] == (
        list(range(BATCH_MAX, QUEUE_MAXLEN)) + list(range(10))
    )
    assert all(remaining[-10 + index] is event for index, event in enumerate(added))
    assert bridge.get_diagnostics()['dropped'] == 10


def test_characterize_bridge_http_200_with_skipped_events(tmp_path):
    from types import SimpleNamespace
    from backend.event_bridge import EventBridge

    response = SimpleNamespace(status_code=200)
    response.json = lambda: {'ok': True, 'accepted': 0, 'skipped': 1}
    bridge = EventBridge(SimpleNamespace(EVENT_BRIDGE_ENABLED=True), tmp_path,
                         rest_running_fn=lambda: False)
    bridge.on_event('test', {'id': 'synthetic'})
    with patch('requests.post', return_value=response):
        bridge._tick()

    # Нынешнее поведение: 200 считается подтверждением всего пакета.
    assert bridge.get_diagnostics()['sent'] == 1
    assert list(bridge._queue) == []


def test_characterize_event_bridge_queue_after_purge(tmp_path):
    from types import SimpleNamespace
    from backend.event_bridge import EventBridge
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from backend.recording_rescue import _push_rescued_notice

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    events = EventBus()
    delivered = []

    def fake_post(url, payload, token, timeout):
        delivered.extend(payload['events'])
        return True

    bridge = EventBridge(SimpleNamespace(EVENT_BRIDGE_ENABLED=True),
                         core.store.data_dir, post_fn=fake_post,
                         rest_running_fn=lambda: False)
    events.add_listener(bridge.on_event)
    bus = ErrorBus(events, registry={})
    history._error_bus = bus
    try:
        _push_rescued_notice(bus, 'synthetic.rescued.wav', 'meeting')
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            result = history.handle_purge_all_data({'confirm': True})
        assert result.get('ok') and result.get('complete'), result
        assert len(bridge._queue) == 1
        queued = bridge._queue[0]
        assert queued['type'] == 'krab_error'
        assert queued['data']['context']['wav'] == 'synthetic.rescued.wav'
        bridge._tick()
        assert delivered[0]['data']['context']['wav'] == 'synthetic.rescued.wav'
    finally:
        events.remove_listener(bridge.on_event)
        core.close_background_workers()


def test_characterize_subscriber_queue_after_purge(tmp_path):
    from backend.event_bus import EventBus
    from backend.event_replay import EventReplayManager
    from backend.error_bus import ErrorBus
    from backend.recording_rescue import _push_rescued_notice

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    events = EventBus()
    replay_path = Path(core.store.data_dir) / 'event_replay.ndjson'
    replay = EventReplayManager(replay_path, settings_provider=lambda: {})
    events._event_replay = replay
    bus = ErrorBus(events, registry={})
    history._error_bus = bus
    history._event_replay = replay
    subscriber = events.subscribe()
    try:
        _push_rescued_notice(bus, 'synthetic.rescued.wav', 'meeting')
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            result = history.handle_purge_all_data({'confirm': True})
        assert result.get('ok') and result.get('complete'), result
        assert not replay_path.read_text(encoding='utf-8').strip()
        queued = subscriber.get_nowait()
        assert queued['type'] == 'krab_error'
        assert queued['data']['context']['wav'] == 'synthetic.rescued.wav'
    finally:
        events.unsubscribe(subscriber)
        replay.close()
        core.close_background_workers()


def test_purge_racing_import_status_does_not_restore_filename_in_replay(tmp_path):
    import threading
    from backend.event_bus import EventBus
    from backend.event_replay import EventReplayManager
    from test_transcribe_paths_dedup_W1602 import _write_wav

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    history._job_tracker = core._job_tracker
    audio = Path(core.store.data_dir) / 'synthetic-import.wav'
    _write_wav(audio)
    replay_path = Path(core.store.data_dir) / 'event_replay.ndjson'
    replay = EventReplayManager(replay_path, settings_provider=lambda: {})
    events = EventBus()
    events._event_replay = replay
    history._event_replay = replay
    entered, resume = threading.Event(), threading.Event()
    original_emit = events.emit

    def blocked_emit(kind, payload):
        if payload.get('current_file') == audio.name:
            entered.set()
            if not resume.wait(5):
                raise TimeoutError('test did not release import status')
        return original_emit(kind, payload)

    worker = None
    try:
        with patch.object(events, 'emit', side_effect=blocked_emit), \
             patch('backend.recording_core_service.event_bus', events), \
             patch('backend.crypto_keystore.delete_history_key', return_value=True):
            result = core.handle_transcribe_paths_async({'paths': [str(audio)]})
            worker = core._batch_workers[result['job_id']]
            assert entered.wait(5), 'import did not reach filename publication'
            purge = history.handle_purge_all_data({'confirm': True})
            resume.set()
            worker.join(5)
        assert not worker.is_alive(), 'import thread did not finish'
        assert purge.get('ok'), purge
        assert audio.name not in replay_path.read_text(encoding='utf-8')
    finally:
        resume.set()
        if worker is not None:
            worker.join(5)
        replay.close()
        core.close_background_workers()


def test_async_admission_before_purge_cannot_create_job_after_purge(tmp_path):
    from test_transcribe_paths_dedup_W1602 import _write_wav

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    history._job_tracker = core._job_tracker
    audio = Path(core.store.data_dir) / 'synthetic.wav'
    _write_wav(audio)
    original_collect = core._collect_audio_paths
    purge_results = []

    def collect_then_purge(*args, **kwargs):
        paths = original_collect(*args, **kwargs)
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return paths

    try:
        with patch.object(core, '_collect_audio_paths', side_effect=collect_then_purge):
            result = core.handle_transcribe_paths_async({'paths': [str(audio)]})
        assert purge_results and purge_results[0].get('ok'), purge_results
        assert result.get('skipped') == 'purged'
        assert not core._job_tracker._jobs
    finally:
        core.close_background_workers()


def test_async_admission_races_real_purge_in_another_thread(tmp_path):
    import threading
    from test_transcribe_paths_dedup_W1602 import _write_wav

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    history._job_tracker = core._job_tracker
    audio = Path(core.store.data_dir) / 'synthetic.wav'
    _write_wav(audio)
    entered, resume = threading.Event(), threading.Event()
    result, errors = [], []
    original_collect = core._collect_audio_paths

    def blocked_collect(*args, **kwargs):
        paths = original_collect(*args, **kwargs)
        entered.set()
        if not resume.wait(5):
            raise TimeoutError('test did not release import')
        return paths

    def start_import():
        try:
            result.append(core.handle_transcribe_paths_async({'paths': [str(audio)]}))
        except BaseException as exc:
            errors.append(exc)

    worker = threading.Thread(target=start_import, daemon=True)
    try:
        with patch.object(core, '_collect_audio_paths', side_effect=blocked_collect), \
             patch('backend.crypto_keystore.delete_history_key', return_value=True):
            worker.start()
            assert entered.wait(5), 'import did not reach admission boundary'
            purge = history.handle_purge_all_data({'confirm': True})
            resume.set()
            worker.join(5)
        assert not worker.is_alive(), 'import thread did not finish'
        assert purge.get('ok'), purge
        assert not errors, errors
        assert result == [{'skipped': 'purged'}]
        assert not core._job_tracker._jobs
        fresh = core.handle_transcribe_paths_async({'paths': []})
        assert fresh.get('job_id')
        fresh_worker = core._batch_workers[fresh['job_id']]
        fresh_worker.join(5)
        assert not fresh_worker.is_alive(), 'new import thread did not finish'
        assert core._job_tracker.get(fresh['job_id'])['status'] == 'done'
    finally:
        resume.set()
        worker.join(5)
        core.close_background_workers()


def test_rescue_does_not_restore_history_after_purge(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    original = core.transcriber.transcribe
    results = []

    def transcribe_after_purge(path, **kwargs):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            results.append(history.handle_purge_all_data({'confirm': True}))
        return original(path, **kwargs)
    core.transcriber.transcribe = transcribe_after_purge
    try:
        run_rescue_scan(rescue, core, None, lambda key, default=None: False, None)
        assert results and results[0].get('ok'), results
        entries, _ = core.store.get_history_page(None, 100)
        assert entries == [], 'late rescue recreated history after successful purge'
    finally:
        core.close_background_workers()


def test_purge_after_conversion_skips_transcription(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    purge_results = []

    def convert_then_purge(part, **kwargs):
        wav = finalize_part_to_wav(part, **kwargs)
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return wav

    try:
        with patch('backend.recording_rescue.finalize_part_to_wav', side_effect=convert_then_purge), \
             patch.object(core.transcriber, 'transcribe', wraps=core.transcriber.transcribe) as transcribe, \
             patch.object(core, 'handle_transcribe_paths', wraps=core.handle_transcribe_paths) as handle:
            run_rescue_scan(rescue, core, None, lambda key, default=None: False, None)
        assert purge_results and purge_results[0].get('ok'), purge_results
        transcribe.assert_not_called()
        handle.assert_not_called()
        assert core.store.get_history_page(None, 100)[0] == []
        assert list(rescue.glob('*')) == []
    finally:
        core.close_background_workers()


def test_purge_before_rescue_notice_does_not_publish_stale_notice(tmp_path):
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.event_replay import EventReplayManager
    from backend.error_bus import ErrorBus

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    replay_path = Path(core.store.data_dir) / 'event_replay.ndjson'
    replay = EventReplayManager(replay_path, settings_provider=lambda: {})
    events = EventBus()
    events._event_replay = replay
    bus = ErrorBus(events, registry={})
    history._event_replay = replay
    purge_results = []

    def purge_before_publish(*args, **kwargs):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return _push_rescued_notice(*args, **kwargs)

    try:
        with patch('backend.recording_rescue._push_rescued_notice', side_effect=purge_before_publish):
            run_rescue_scan(rescue, core, bus, lambda key, default=None: False, None)
        assert purge_results and purge_results[0].get('ok'), purge_results
        assert not replay_path.read_text(encoding='utf-8').strip()
        assert bus.list_recent() == []
    finally:
        replay.close()
        core.close_background_workers()


def test_purge_racing_rescue_notice_leaves_no_stale_replay(tmp_path):
    import threading
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.event_replay import EventReplayManager
    from backend.error_bus import ErrorBus

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    replay_path = Path(core.store.data_dir) / 'event_replay.ndjson'
    replay = EventReplayManager(replay_path, settings_provider=lambda: {})
    events = EventBus()
    events._event_replay = replay
    bus = ErrorBus(events, registry={})
    history._event_replay = replay
    entered, resume = threading.Event(), threading.Event()
    errors = []

    def blocked_notice(*args, **kwargs):
        entered.set()
        if not resume.wait(5):
            raise TimeoutError('test did not release notification')
        return _push_rescued_notice(*args, **kwargs)

    def run_scan():
        try:
            run_rescue_scan(rescue, core, bus, lambda key, default=None: False, None)
        except BaseException as exc:
            errors.append(exc)

    worker = threading.Thread(target=run_scan, daemon=True)
    try:
        with patch('backend.recording_rescue._push_rescued_notice', side_effect=blocked_notice), \
             patch('backend.crypto_keystore.delete_history_key', return_value=True):
            worker.start()
            assert entered.wait(5), 'rescue did not reach notification boundary'
            purge = history.handle_purge_all_data({'confirm': True})
            resume.set()
            worker.join(5)
        assert not worker.is_alive(), 'rescue thread did not finish'
        assert purge.get('ok'), purge
        assert not errors, errors
        assert not replay_path.read_text(encoding='utf-8').strip()
        assert bus.list_recent() == []
    finally:
        resume.set()
        worker.join(5)
        replay.close()
        core.close_background_workers()


def test_purge_reports_replay_file_replaced_while_open(tmp_path):
    import os
    from backend.event_replay import EventReplayManager

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    replay_path = Path(core.store.data_dir) / 'event_replay.ndjson'
    replay = EventReplayManager(replay_path, settings_provider=lambda: {})
    history._event_replay = replay
    replacement = replay_path.with_name('synthetic-replacement')
    replacement.write_text('{"data":{"text":"synthetic"}}\n', encoding='utf-8')
    os.replace(replacement, replay_path)
    try:
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            result = history.handle_purge_all_data({'confirm': True})
        assert result.get('ok'), result
        assert not result.get('complete'), result
        assert 'event_replay' in result['errors']
        assert 'synthetic' in replay_path.read_text(encoding='utf-8')
        replay.record_event('test', {'text': 'new-synthetic'})
        assert 'new-synthetic' in replay_path.read_text(encoding='utf-8')
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            retry = history.handle_purge_all_data({'confirm': True})
        assert retry.get('complete'), retry
        assert replay_path.read_text(encoding='utf-8') == ''
    finally:
        replay.close()
        core.close_background_workers()


def test_purge_reports_replay_append_after_truncate(tmp_path):
    from backend.event_replay import EventReplayManager

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    replay_path = Path(core.store.data_dir) / 'event_replay.ndjson'
    replay = EventReplayManager(replay_path, settings_provider=lambda: {})
    history._event_replay = replay
    original_handle = replay._file_handle

    class AppendAfterFlush:
        def __getattr__(self, name):
            return getattr(original_handle, name)

        def flush(self):
            original_handle.flush()
            with replay_path.open('a', encoding='utf-8') as writer:
                writer.write('{"data":{"text":"synthetic-late"}}\n')

    replay._file_handle = AppendAfterFlush()
    try:
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            result = history.handle_purge_all_data({'confirm': True})
        assert result.get('ok'), result
        assert not result.get('complete'), result
        assert 'event_replay' in result['errors']
        assert 'synthetic-late' in replay_path.read_text(encoding='utf-8')
        replay.record_event('test', {'text': 'new-synthetic'})
        assert 'new-synthetic' in replay_path.read_text(encoding='utf-8')
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            retry = history.handle_purge_all_data({'confirm': True})
        assert retry.get('complete'), retry
        assert replay_path.read_text(encoding='utf-8') == ''
    finally:
        replay.close()
        core.close_background_workers()


def test_purge_clears_preexisting_rescue_notice_from_error_ring(tmp_path):
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.event_replay import EventReplayManager
    from backend.error_bus import ErrorBus

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    replay_path = Path(core.store.data_dir) / 'event_replay.ndjson'
    replay = EventReplayManager(replay_path, settings_provider=lambda: {})
    events = EventBus()
    events._event_replay = replay
    bus = ErrorBus(events, registry={})
    history._event_replay = replay
    history._error_bus = bus
    try:
        _push_rescued_notice(bus, 'synthetic.rescued.wav', 'meeting')
        assert bus.list_recent()
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge = history.handle_purge_all_data({'confirm': True})
        assert purge.get('ok'), purge
        assert not replay_path.read_text(encoding='utf-8').strip()
        assert bus.list_recent() == []
    finally:
        replay.close()
        core.close_background_workers()


def test_purge_clears_preexisting_rescue_notice_from_warning_batch(tmp_path):
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from unittest.mock import Mock

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    sentry = Mock()
    bus = ErrorBus(EventBus(), registry={}, sentry_client=sentry, warn_batch_size=10)
    history._error_bus = bus
    try:
        _push_rescued_notice(bus, 'synthetic.rescued.wav', 'meeting')
        assert any(bus._warn_batcher._buffer.values())
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge = history.handle_purge_all_data({'confirm': True})
        assert purge.get('ok'), purge
        bus._warn_batcher.flush_all()
        sentry.capture_message.assert_not_called()
    finally:
        core.close_background_workers()


def test_purge_stops_preaccepted_warning_from_entering_batch_late(tmp_path):
    import threading
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from unittest.mock import Mock

    entered = threading.Event()
    release = threading.Event()
    events = EventBus()

    def blocked_listener(_event_type, payload):
        # Блокируем только старое уведомление: собственный отчёт purge о
        # незавершённом шаге тоже идёт через шину и не должен ждать теста.
        if 'synthetic.rescued.wav' not in str(payload):
            return
        entered.set()
        if not release.wait(5):
            raise TimeoutError('synthetic listener was not released')

    events.add_listener(blocked_listener)
    sentry = Mock()
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    bus = ErrorBus(events, registry={}, sentry_client=sentry, warn_batch_size=10)
    history._error_bus = bus
    worker = threading.Thread(target=_push_rescued_notice,
                              args=(bus, 'synthetic.rescued.wav', 'meeting'))
    try:
        worker.start()
        assert entered.wait(5)
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge = history.handle_purge_all_data({'confirm': True})
        assert purge.get('ok'), purge
        # Принятая до purge публикация ещё внутри шины — успех не подтверждаем.
        assert not purge.get('complete'), purge
        assert 'error_bus' in purge['errors'], purge
        release.set()
        worker.join(5)
        assert not worker.is_alive()
        bus.flush_all()
        sent = str(sentry.capture_message.call_args_list)
        assert 'synthetic.rescued.wav' not in sent
        assert 'recording_rescued' not in sent
    finally:
        release.set()
        worker.join(5)
        core.close_background_workers()


def test_error_bus_clear_rejects_late_old_warning_but_keeps_new():
    import threading
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from unittest.mock import Mock

    entered, release = threading.Event(), threading.Event()
    events = EventBus()

    def listener(_event_type, payload):
        if 'old-synthetic.wav' in str(payload):
            entered.set()
            assert release.wait(5)

    events.add_listener(listener)
    sentry = Mock()
    bus = ErrorBus(events, registry={}, sentry_client=sentry, warn_batch_size=10)
    worker = threading.Thread(target=_push_rescued_notice,
                              args=(bus, 'old-synthetic.wav', 'meeting'))
    try:
        worker.start()
        assert entered.wait(5)
        bus.clear()
        _push_rescued_notice(bus, 'new-synthetic.wav', 'meeting')
        release.set()
        worker.join(5)
        assert not worker.is_alive()
        assert bus.flush_all() == 1
        sentry.capture_message.assert_called_once()
        sent = str(sentry.capture_message.call_args)
        assert 'new-synthetic.wav' in sent
        assert 'old-synthetic.wav' not in sent
    finally:
        release.set()
        worker.join(5)


def test_error_bus_clear_reports_pending_batch_without_waiting():
    import threading
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from unittest.mock import Mock

    entered, release = threading.Event(), threading.Event()
    sentry = Mock()

    def blocked_capture(*args, **kwargs):
        entered.set()
        assert release.wait(5)

    sentry.capture_message.side_effect = blocked_capture
    bus = ErrorBus(EventBus(), registry={}, sentry_client=sentry, warn_batch_size=10)
    _push_rescued_notice(bus, 'old-synthetic.wav', 'meeting')
    worker = threading.Thread(target=bus.flush_all)
    try:
        worker.start()
        assert entered.wait(5)
        cleared, pending = bus.clear_with_pending()
        assert cleared == 1 and pending
        _push_rescued_notice(bus, 'new-synthetic.wav', 'meeting')
        assert len(bus.list_recent()) == 1
    finally:
        release.set()
        worker.join(5)
    assert not worker.is_alive()
    cleared, pending = bus.clear_with_pending()
    assert cleared == 1 and not pending


def test_error_bus_clear_retains_ambiguous_failed_batch():
    import pytest
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from unittest.mock import Mock

    sentry = Mock()
    sentry.capture_message.side_effect = RuntimeError('synthetic unknown outcome')
    bus = ErrorBus(EventBus(), registry={}, sentry_client=sentry, warn_batch_size=10)
    _push_rescued_notice(bus, 'old-synthetic.wav', 'meeting')
    with pytest.raises(RuntimeError, match='synthetic unknown outcome'):
        bus.flush_all()
    # Ручная очистка уведомлений (IPC) признак не снимает: его видит purge.
    bus.clear()
    # Первая очистка после сбоя не подтверждает успех; следующая уже не
    # тянет старую неопределённость (payload локально не хранится).
    assert bus.clear_with_pending()[1]
    assert not bus.clear_with_pending()[1]


def test_new_warning_does_not_wait_for_old_batch_receiver():
    import threading
    from datetime import datetime, timezone
    from backend.error_bus import KrabError, WarnBatcher
    from unittest.mock import Mock

    entered = threading.Event()
    release = threading.Event()
    added = threading.Event()
    sentry = Mock()

    def blocked_capture(*args, **kwargs):
        entered.set()
        if not release.wait(5):
            raise TimeoutError('synthetic receiver was not released')

    sentry.capture_message.side_effect = blocked_capture
    batcher = WarnBatcher(sentry, batch_size=10)
    fields = dict(severity='warn', component='system', message_user='synthetic',
                  timestamp=datetime.now(timezone.utc), context={}, actionable=False,
                  action_id=None)
    old = KrabError(code='old', message_debug='old', **fields)
    new = KrabError(code='new', message_debug='new', **fields)
    batcher.add(old)
    sender = threading.Thread(target=batcher.flush_all)
    writer = threading.Thread(target=lambda: (batcher.add(new), added.set()))
    try:
        sender.start()
        assert entered.wait(5)
        writer.start()
        assert added.wait(1), 'new warning blocked behind old receiver'
    finally:
        release.set()
        sender.join(5)
        if writer.ident is not None:
            writer.join(5)
    assert not sender.is_alive() and not writer.is_alive()
    assert batcher._buffer['new'] == [new]


def test_purge_does_not_confirm_unknown_inflight_warning(tmp_path):
    import threading
    from backend.recording_rescue import _push_rescued_notice
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from unittest.mock import Mock

    entered = threading.Event()
    release = threading.Event()
    sentry = Mock()

    def blocked_capture(*args, **kwargs):
        # Держим только пачку старого уведомления; отчёт самого purge о
        # незавершённом шаге уходит сразу и не должен ждать теста.
        if 'recording_rescued' not in str((args, kwargs)):
            return
        entered.set()
        if not release.wait(5):
            raise TimeoutError('synthetic receiver was not released')

    sentry.capture_message.side_effect = blocked_capture
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    bus = ErrorBus(EventBus(), registry={}, sentry_client=sentry, warn_batch_size=10)
    history._error_bus = bus
    worker = None
    try:
        _push_rescued_notice(bus, 'synthetic.rescued.wav', 'meeting')
        worker = threading.Thread(target=bus._warn_batcher.flush_all)
        worker.start()
        assert entered.wait(5)
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge = history.handle_purge_all_data({'confirm': True})
        assert purge.get('ok'), purge
        assert not purge.get('complete'), purge
    finally:
        release.set()
        if worker is not None:
            worker.join(5)
            assert not worker.is_alive()
        core.close_background_workers()


def test_normal_rescue_still_persists(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    try:
        result = run_rescue_scan(rescue, core, None, lambda key, default=None: False, None)
        assert result['transcribed'] == 1
        assert len(core.store.get_history_page(None, 100)[0]) == 1
    finally:
        core.close_background_workers()


def test_purge_during_conversion_does_not_recreate_audio(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    original_clip = np.clip
    purge_results = []

    def purge_after_read(*args, **kwargs):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return original_clip(*args, **kwargs)

    try:
        with patch('backend.recording_spill.np.clip', side_effect=purge_after_read):
            # Privacy ON после E04 (#2461) вообще не конвертирует part, поэтому
            # privacy выключен: проверяем именно конвертацию, прерванную purge.
            run_rescue_scan(rescue, core, None,
                            lambda key, default=None: key != 'privacy_mode_enabled', None)
        assert purge_results and purge_results[0].get('ok'), purge_results
        assert list(rescue.glob('*')) == []
    finally:
        core.close_background_workers()


def test_purge_after_history_write_does_not_restore_markdown_or_return_text(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    purge_results = []
    original_check = core._should_write_plaintext_md

    def purge_before_markdown(settings, privacy_mode, *, require_auto_save):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return original_check(settings, privacy_mode, require_auto_save=require_auto_save)

    try:
        with patch.object(core, '_should_write_plaintext_md', side_effect=purge_before_markdown):
            result = run_rescue_scan(rescue, core, None, lambda key, default=None: False, None)
        assert purge_results and purge_results[0].get('ok'), purge_results
        assert core.store.get_history_page(None, 100)[0] == []
        markdown = list((Path(core.store.data_dir) / 'transcripts').glob('*.md'))
        assert (len(markdown), result['transcribed']) == (0, 0)
    finally:
        core.close_background_workers()


def test_transcribe_without_history_does_not_return_text_after_purge(tmp_path):
    from test_transcribe_paths_dedup_W1602 import _write_wav

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    audio = Path(core.store.data_dir) / 'synthetic.wav'
    _write_wav(audio)
    original = core.transcriber.transcribe
    purge_results = []

    def transcribe_after_purge(path, **kwargs):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return original(path, **kwargs)

    core.transcriber.transcribe = transcribe_after_purge
    try:
        result = core.handle_transcribe_paths({'paths': [str(audio)], 'persist_history': False})
        assert purge_results and purge_results[0].get('ok'), purge_results
        assert (result.get('items'), result.get('processed')) == ([], 0)
        assert result.get('skipped') == 'purged'
    finally:
        core.close_background_workers()


def test_purge_during_metadata_read_skips_stt(tmp_path):
    import soundfile
    from test_transcribe_paths_dedup_W1602 import _write_wav

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    audio = Path(core.store.data_dir) / 'synthetic.wav'
    _write_wav(audio)
    original_info = soundfile.info
    purge_results = []

    def info_after_purge(*args, **kwargs):
        info = original_info(*args, **kwargs)
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return info

    try:
        with patch.object(soundfile, 'info', side_effect=info_after_purge), \
             patch.object(core.transcriber, 'transcribe', wraps=core.transcriber.transcribe) as transcribe:
            result = core.handle_transcribe_paths({'paths': [str(audio)]})
        assert purge_results and purge_results[0].get('ok'), purge_results
        transcribe.assert_not_called()
        assert result.get('skipped') == 'purged'
    finally:
        core.close_background_workers()


def test_purge_before_rescue_transcribe_does_not_read_replaced_path(tmp_path):
    from test_transcribe_paths_dedup_W1602 import _write_wav

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    original = core.handle_transcribe_paths
    purge_results = []

    def replace_before_transcribe(params, **kwargs):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        _write_wav(Path(params['paths'][0]))
        return original(params, **kwargs)

    try:
        with patch.object(core, 'handle_transcribe_paths', side_effect=replace_before_transcribe), \
             patch.object(core.transcriber, 'transcribe', wraps=core.transcriber.transcribe) as transcribe:
            result = run_rescue_scan(rescue, core, None, lambda key, default=None: False, None)
        assert purge_results and purge_results[0].get('ok'), purge_results
        transcribe.assert_not_called()
        assert result['transcribed'] == 0
        assert core.store.get_history_page(None, 100)[0] == []
    finally:
        core.close_background_workers()


def test_frozen_rescue_epoch_precedes_background_delay(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    part = _seed_part(rescue, source='meeting')
    meta = part.with_name(part.name.replace('.f32.part', '.meta.json'))
    part_bytes, meta_bytes = part.read_bytes(), meta.read_bytes()
    epoch = core._terminal_cache_epoch_snapshot()
    try:
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purged = history.handle_purge_all_data({'confirm': True})
        assert purged.get('ok'), purged
        part.write_bytes(part_bytes)
        meta.write_bytes(meta_bytes)
        with patch.object(core.transcriber, 'transcribe', wraps=core.transcriber.transcribe) as transcribe:
            result = run_rescue_scan(rescue, core, None, lambda key, default=None: False,
                                     None, parts=[part], purge_epoch=epoch)
        transcribe.assert_not_called()
        assert result['rescued'] == 0
        assert part.read_bytes() == part_bytes
        assert meta.read_bytes() == meta_bytes
    finally:
        core.close_background_workers()


def test_backend_startup_freezes_epoch_before_delayed_recovery(tmp_path):
    import threading
    from backend.service import BackendService
    from backend.state_store import StateStore
    from test_startup_recovery_thread_gating import FakeRecorder, FakeTranscriber, FakeTranslator

    data_dir = tmp_path / 'data'
    rescue = data_dir / 'rescue'
    part = _seed_part(rescue, source='meeting')
    meta = part.with_name(part.name.replace('.f32.part', '.meta.json'))
    part_bytes, meta_bytes = part.read_bytes(), meta.read_bytes()
    started, release, finished = threading.Event(), threading.Event(), threading.Event()
    calls = []

    def delayed_forensics(**kwargs):
        started.set()
        assert release.wait(10), 'recovery was not released'
        return {'status': 'clean'}

    def observed_scan(**kwargs):
        try:
            calls.append(run_rescue_scan(**kwargs))
        finally:
            finished.set()

    service = None
    try:
        with patch('backend.shutdown_forensics.check_and_collect', side_effect=delayed_forensics), \
             patch('backend.recording_rescue.run_rescue_scan', side_effect=observed_scan), \
             patch.object(BackendService, '_report_unclean_restart'):
            service = BackendService(store=StateStore(data_dir), recorder=FakeRecorder(),
                                     transcriber=FakeTranscriber(), translator=FakeTranslator())
            assert started.wait(10), 'startup recovery did not start'
            history = HistoryService(store=service.store, recording_core=service._recording_core_svc)
            with patch('backend.crypto_keystore.delete_history_key', return_value=True):
                purged = history.handle_purge_all_data({'confirm': True})
            assert purged.get('ok'), purged
            rescue.mkdir(parents=True, exist_ok=True)
            part.write_bytes(part_bytes)
            meta.write_bytes(meta_bytes)
            release.set()
            assert finished.wait(10), 'startup recovery did not finish'
            assert calls[0]['rescued'] == 0
            assert part.read_bytes() == part_bytes
            assert meta.read_bytes() == meta_bytes
            assert service.store.get_history_page(None, 100)[0] == []
    finally:
        release.set()
        if service is not None:
            service.close()


def test_purge_after_transcription_preserves_new_audio_and_collection(tmp_path):
    from test_transcribe_paths_dedup_W1602 import _write_wav
    from test_recording_rescue import FakeCollectionManager

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    collection = FakeCollectionManager()
    original = core.handle_transcribe_paths
    replacements = []

    def purge_after_transcription(params, **kwargs):
        response = original(params, **kwargs)
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purged = history.handle_purge_all_data({'confirm': True})
        assert purged.get('ok'), purged
        path = Path(params['paths'][0])
        _write_wav(path)
        replacements.append((path, path.read_bytes()))
        return response

    try:
        with patch.object(core, 'handle_transcribe_paths', side_effect=purge_after_transcription):
            result = run_rescue_scan(rescue, core, None, lambda key, default=None: False, collection)
        assert result['transcribed'] == 0
        assert not collection.added
        assert replacements and replacements[0][0].read_bytes() == replacements[0][1]
    finally:
        core.close_background_workers()


def test_old_flush_does_not_send_new_batch_with_same_code():
    import threading
    from datetime import datetime, timezone
    from unittest.mock import Mock
    from backend.error_bus import ErrorBus, KrabError
    from backend.event_bus import EventBus

    entered, release = threading.Event(), threading.Event()
    sentry = Mock()

    def capture(*args, **kwargs):
        entered.set()
        assert release.wait(5)
    sentry.capture_message.side_effect = capture
    bus = ErrorBus(EventBus(), registry={}, sentry_client=sentry, warn_batch_size=10)

    def warning(code, text):
        return KrabError(code=code, severity='warn', component='system',
                         message_user=text, message_debug=text,
                         timestamp=datetime.now(timezone.utc), context={},
                         actionable=False, action_id=None)
    batcher = bus._warn_batcher
    batcher.add(warning('first', 'old first'))
    batcher.add(warning('same', 'old second'))
    thread = threading.Thread(target=batcher.flush_all)
    try:
        thread.start()
        assert entered.wait(5)
        bus.clear()
        fresh = warning('same', 'new second')
        batcher.add(fresh)
    finally:
        release.set()
        thread.join(5)
    assert not thread.is_alive()
    assert batcher._buffer.get('same') == [fresh]
    assert sentry.capture_message.call_count == 1


def test_error_bus_clear_reports_preaccepted_blocked_publication():
    import threading
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from backend.recording_rescue import _push_rescued_notice

    entered, release = threading.Event(), threading.Event()
    events = EventBus()

    def listener(_kind, payload):
        if 'old-synthetic.wav' in str(payload):
            entered.set()
            assert release.wait(5)
    events.add_listener(listener)
    bus = ErrorBus(events, registry={}, default_dedupe_window_sec=0)
    worker = threading.Thread(target=_push_rescued_notice,
                              args=(bus, 'old-synthetic.wav', 'meeting'))
    try:
        worker.start()
        assert entered.wait(5)
        cleared, pending = bus.clear_with_pending()
        assert cleared == 1
        assert pending, 'accepted publication is still inside a listener'
        _push_rescued_notice(bus, 'new-synthetic.wav', 'meeting')
        assert 'new-synthetic.wav' in str(bus.list_recent())
    finally:
        release.set()
        worker.join(5)
    assert not worker.is_alive()
    assert bus.clear_with_pending()[1] is False


def test_purge_preserves_new_warning_after_old_history_is_tombstoned(tmp_path):
    import threading
    from unittest.mock import patch
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from backend.recording_rescue import _push_rescued_notice

    tombstoned, resume = threading.Event(), threading.Event()
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    bus = ErrorBus(EventBus(), registry={}, default_dedupe_window_sec=0)
    history._error_bus = bus
    _push_rescued_notice(bus, 'old-synthetic.wav', 'meeting')
    original = history._purge_tombstone_history
    result = []

    def pause_after_tombstone(errors):
        value = original(errors)
        tombstoned.set()
        assert resume.wait(5)
        return value

    def run_purge():
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            result.append(history.handle_purge_all_data({'confirm': True}))
    thread = threading.Thread(target=run_purge)
    try:
        with patch.object(history, '_purge_tombstone_history', side_effect=pause_after_tombstone):
            thread.start()
            assert tombstoned.wait(5)
            _push_rescued_notice(bus, 'new-synthetic.wav', 'meeting')
            resume.set()
            thread.join(5)
        assert not thread.is_alive()
        assert result and result[0].get('ok'), result
        messages = str(bus.list_recent())
        assert 'new-synthetic.wav' in messages
        assert 'old-synthetic.wav' not in messages
    finally:
        resume.set()
        if thread.ident is not None:
            thread.join(5)
        core.close_background_workers()


def test_rescue_commit_guard_blocks_hold_no_publication_or_stt():
    """Под ``_persist_lock`` (guard) — только локальный IO: ни публикаций, ни STT.

    Публикация уведомления идёт через ErrorBus/EventBus с их листенерами и
    Sentry-пачками; STT уходит в пул/подпроцесс. Под guard это нарушило бы
    порядок локов или дало самоблокировку через передачу работы в поток.
    """
    import ast
    import inspect
    from backend import recording_rescue, recording_spill

    forbidden = {'_push_rescued_notice', '_push_unconfirmed_notice', '_bus_push',
                 'handle_transcribe_paths', 'push', 'emit', 'submit', 'join', 'wait'}
    guarded_blocks = 0
    for module in (recording_rescue, recording_spill):
        tree = ast.parse(inspect.getsource(module))
        for node in ast.walk(tree):
            if not isinstance(node, ast.With):
                continue
            for item in node.items:
                expr = item.context_expr
                if isinstance(expr, ast.IfExp):
                    expr = expr.body
                if isinstance(expr, ast.Call) and getattr(expr.func, 'id', None) in {'guard', 'commit_guard'}:
                    guarded_blocks += 1
                    for inner in ast.walk(node):
                        if isinstance(inner, ast.Call):
                            name = getattr(inner.func, 'id', None) or getattr(inner.func, 'attr', None)
                            assert name not in forbidden, (
                                f'{module.__name__}: {name} under commit guard (line {inner.lineno})')
    # rescue: счётчик, маркер попытки, снятие маркера при privacy, финальная
    # фиксация; spill: создание временного WAV (E22-01) и появление WAV.
    assert guarded_blocks == 6, guarded_blocks


# --- Ревью E20/E17 (04.12): найденные внешним ревью окна ---------------------


def test_purge_inside_last_file_callback_does_not_return_items(tmp_path):
    """E20 P1-10: purge после последней проверки цикла не отдаёт текст наружу."""
    from test_transcribe_paths_dedup_W1602 import _write_wav

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    audio = Path(core.store.data_dir) / 'synthetic.wav'
    _write_wav(audio)
    purge_results = []

    def purge_on_done(index, item, err):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))

    try:
        result = core._transcribe_paths_core({'paths': [str(audio)]}, on_file_done=purge_on_done)
        assert purge_results and purge_results[0].get('ok'), purge_results
        assert result.get('skipped') == 'purged', result
        assert (result.get('items'), result.get('processed')) == ([], 0)
    finally:
        core.close_background_workers()


def test_detached_warn_batch_taken_before_clear_is_not_sent():
    """E20 P2-02: пачка, снятая до очистки и ещё не отправленная, не уходит после неё."""
    from unittest.mock import Mock
    from backend.event_bus import EventBus
    from backend.error_bus import ErrorBus
    from backend.recording_rescue import _push_rescued_notice

    sentry = Mock()
    bus = ErrorBus(EventBus(), registry={}, sentry_client=sentry, warn_batch_size=10)
    _push_rescued_notice(bus, 'old-synthetic.wav', 'meeting')
    batcher = bus._warn_batcher
    with batcher._lock:
        generation = batcher._generation
        batch = batcher._take_locked('audio.recording_rescued')
    assert batch
    cleared, pending = bus.clear_with_pending()
    assert cleared == 1 and pending, 'снятая пачка ещё не завершена'
    batcher._send_batch('audio.recording_rescued', batch, generation)
    sentry.capture_message.assert_not_called()
    assert bus.clear_with_pending()[1] is False


def _privacy_switch(core):
    state = {'privacy': False}
    core._privacy_mode_enabled = lambda: state['privacy']

    def settings_get(key, default=None):
        return state['privacy'] if key == 'privacy_mode_enabled' else False

    return state, settings_get


def test_privacy_on_before_rescue_stt_keeps_audio_and_skips_stt(tmp_path):
    """E17 P1-02: privacy включили после проверок rescue, до STT в ядре."""
    import soundfile

    core = _make_service(tmp_path, dedup_enabled=False)
    rescue = Path(core.store.data_dir) / 'rescue'
    part = _seed_part(rescue, source='meeting')
    meta = part.with_name(part.name.replace('.f32.part', '.meta.json'))
    original = (part.read_bytes(), meta.read_bytes())
    state, settings_get = _privacy_switch(core)
    original_info = soundfile.info

    def info_then_privacy(*args, **kwargs):
        info = original_info(*args, **kwargs)
        state['privacy'] = True
        return info

    try:
        with patch.object(soundfile, 'info', side_effect=info_then_privacy), \
             patch.object(core.transcriber, 'transcribe', wraps=core.transcriber.transcribe) as transcribe:
            result = run_rescue_scan(rescue, core, None, settings_get, None)
        transcribe.assert_not_called()
        assert result['transcribed'] == 0
        assert core.store.get_history_page(None, 100)[0] == []
        assert (part.read_bytes(), meta.read_bytes()) == original
        assert list(rescue.glob('*.rescued.wav'))
        # STT не запускался — следующий проход без privacy вправе повторить.
        assert not list(rescue.glob('*.attempt'))
    finally:
        core.close_background_workers()


def test_privacy_on_during_rescue_stt_keeps_audio_and_drops_text(tmp_path):
    """E17 P1-03: privacy включили во время STT — текст не сохраняется, звук не удаляется."""
    core = _make_service(tmp_path, dedup_enabled=False)
    rescue = Path(core.store.data_dir) / 'rescue'
    part = _seed_part(rescue, source='meeting')
    meta = part.with_name(part.name.replace('.f32.part', '.meta.json'))
    original = (part.read_bytes(), meta.read_bytes())
    state, settings_get = _privacy_switch(core)
    transcribe = core.transcriber.transcribe

    def transcribe_then_privacy(path, **kwargs):
        payload = transcribe(path, **kwargs)
        state['privacy'] = True
        return payload

    core.transcriber.transcribe = transcribe_then_privacy
    try:
        result = run_rescue_scan(rescue, core, None, settings_get, None)
        assert result['transcribed'] == 0
        assert core.store.get_history_page(None, 100)[0] == []
        assert (part.read_bytes(), meta.read_bytes()) == original
        assert list(rescue.glob('*.rescued.wav'))
    finally:
        core.close_background_workers()


def test_purge_before_rescue_tmp_write_never_opens_old_wav(tmp_path):
    """E22-01: purge прошёл после чтения .part — временный WAV старого звука не создаётся.

    Раньше .rescued.wav.tmp открывался и заполнялся до commit_guard: старый звук
    снова лежал на диске после purge, а при аварии до finally переживал его.
    """
    import backend.recording_spill as spill

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    original_clip = np.clip
    original_wave_open = spill.wave.open
    purge_results = []
    opened_after_purge = []

    def purge_after_read(*args, **kwargs):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return original_clip(*args, **kwargs)

    def spy_wave_open(target, *args, **kwargs):
        if purge_results:
            opened_after_purge.append(getattr(target, 'name', target))
        return original_wave_open(target, *args, **kwargs)

    try:
        with patch('backend.recording_spill.np.clip', side_effect=purge_after_read), \
             patch('backend.recording_spill.wave.open', side_effect=spy_wave_open):
            run_rescue_scan(rescue, core, None,
                            lambda key, default=None: key != 'privacy_mode_enabled', None)
        assert purge_results and purge_results[0].get('ok'), purge_results
        assert opened_after_purge == [], opened_after_purge
        assert list(rescue.glob('*')) == []
    finally:
        core.close_background_workers()


def test_purge_during_rescue_tmp_write_leaves_no_path_on_disk(tmp_path):
    """E22-01 (контроль окна аварии): purge посреди записи tmp — путь стёрт им же.

    Запись продолжается в уже отвязанный inode: авария после purge не оставит файла.
    """
    import wave as wave_mod

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    original_writeframes = wave_mod.Wave_write.writeframes
    seen_after_purge = []

    def purge_mid_write(self, data):
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            result = history.handle_purge_all_data({'confirm': True})
        assert result.get('ok'), result
        original_writeframes(self, data)
        seen_after_purge.append(sorted(p.name for p in rescue.glob('*')))

    try:
        with patch.object(wave_mod.Wave_write, 'writeframes', purge_mid_write):
            run_rescue_scan(rescue, core, None,
                            lambda key, default=None: key != 'privacy_mode_enabled', None)
        assert seen_after_purge == [[]], seen_after_purge
        assert list(rescue.glob('*')) == []
    finally:
        core.close_background_workers()


def test_privacy_on_during_rescue_translation_keeps_audio_and_drops_text(tmp_path):
    """E22-02: privacy включили после STT, во время перевода — текст не сохраняется."""
    core = _make_service(tmp_path, dedup_enabled=False)
    rescue = Path(core.store.data_dir) / 'rescue'
    part = _seed_part(rescue, source='meeting')
    meta = part.with_name(part.name.replace('.f32.part', '.meta.json'))
    original = (part.read_bytes(), meta.read_bytes())
    state, settings_get = _privacy_switch(core)
    translate = core.translator.translate

    def translate_then_privacy(*args, **kwargs):
        result = translate(*args, **kwargs)
        state['privacy'] = True
        return result

    core.translator.translate = translate_then_privacy
    try:
        result = run_rescue_scan(rescue, core, None, settings_get, None)
        assert result['transcribed'] == 0
        assert core.store.get_history_page(None, 100)[0] == []
        transcripts = Path(core.store.data_dir) / 'transcripts'
        assert not transcripts.exists() or list(transcripts.iterdir()) == []
        assert (part.read_bytes(), meta.read_bytes()) == original
        assert list(rescue.glob('*.rescued.wav'))
        # История не записана: повтор без privacy безопасен, маркер снят.
        assert not list(rescue.glob('*.attempt'))
    finally:
        core.close_background_workers()


def test_privacy_on_after_rescue_history_save_skips_markdown_and_keeps_audio(tmp_path):
    """E22-02: privacy включили сразу после записи истории — Markdown не пишется, звук цел."""
    core = _make_service(tmp_path, dedup_enabled=False)
    rescue = Path(core.store.data_dir) / 'rescue'
    part = _seed_part(rescue, source='meeting')
    meta = part.with_name(part.name.replace('.f32.part', '.meta.json'))
    original = (part.read_bytes(), meta.read_bytes())
    state, settings_get = _privacy_switch(core)
    add_history_item = core.store.add_history_item

    def add_then_privacy(*args, **kwargs):
        item = add_history_item(*args, **kwargs)
        state['privacy'] = True
        return item

    core.store.add_history_item = add_then_privacy
    try:
        result = run_rescue_scan(rescue, core, None, settings_get, None)
        assert result['transcribed'] == 0
        transcripts = Path(core.store.data_dir) / 'transcripts'
        assert not transcripts.exists() or list(transcripts.iterdir()) == []
        assert (part.read_bytes(), meta.read_bytes()) == original
        assert list(rescue.glob('*.rescued.wav'))
        # История уже есть: маркер остаётся, повтора и дубля не будет.
        assert list(rescue.glob('*.attempt'))
    finally:
        core.close_background_workers()


def test_control_rescue_without_privacy_writes_markdown(tmp_path):
    """Контроль к E22-02: без privacy тот же путь пишет Markdown-транскрипт."""
    core = _make_service(tmp_path, dedup_enabled=False)
    rescue = Path(core.store.data_dir) / 'rescue'
    _seed_part(rescue, source='meeting')
    state, settings_get = _privacy_switch(core)
    try:
        result = run_rescue_scan(rescue, core, None, settings_get, None)
        assert result['transcribed'] == 1
        transcripts = Path(core.store.data_dir) / 'transcripts'
        assert transcripts.is_dir() and list(transcripts.iterdir())
    finally:
        core.close_background_workers()


def test_stale_status_paused_after_admission_cannot_follow_complete_purge(tmp_path):
    """E22-05: публикация, принятая до purge и задержанная до доставки.

    Раньше admit сверялся один раз в начале emit: purge успевал вернуть
    complete=True, а старое имя файла затем попадало в очередь SSE и в
    push-листенеры (EventBridge). Теперь доставка после подъёма epoch
    отклоняется, а незавершённая принятая публикация не даёт complete=True.
    """
    import threading
    import backend.event_bus as eb
    from backend.event_bus import EventBus, publication_admission

    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    events = EventBus()
    history._event_bus = events
    subscriber = events.subscribe()
    listener_calls = []
    events.add_listener(lambda kind, payload: listener_calls.append(payload))
    admit = core._purge_generation_admit(core._terminal_cache_epoch_snapshot())
    paused = threading.Event()
    release = threading.Event()
    real_datetime = eb.datetime
    stale_threads = []

    class _PausingDatetime:
        @staticmethod
        def now(tz=None):
            if threading.current_thread() in stale_threads:
                paused.set()
                release.wait(5)
            return real_datetime.now(tz)

    def stale_publish():
        with publication_admission(admit):
            events.emit('app.status', {'current_file': 'synthetic-secret.wav'})

    worker = threading.Thread(target=stale_publish)
    stale_threads.append(worker)
    try:
        with patch.object(eb, 'datetime', _PausingDatetime):
            worker.start()
            assert paused.wait(5)
            with patch('backend.crypto_keystore.delete_history_key', return_value=True):
                result = history.handle_purge_all_data({'confirm': True})
            release.set()
            worker.join(5)
        delivered = []
        while True:
            try:
                delivered.append(subscriber.get_nowait())
            except Exception:
                break
        leaked = [e for e in delivered if e['data'].get('current_file')] + listener_calls
        assert not (result.get('complete') and leaked), (result, leaked)
        assert leaked == [], leaked
    finally:
        release.set()
        events.unsubscribe(subscriber)
        core.close_background_workers()


def _phase_c_purge_harness(tmp_path):
    """Диктовка с падающим STT; purge проходит после phase A, до phase C."""
    from backend.error_bus import ErrorBus
    from backend.event_bus import EventBus
    from test_phase_c_stt_crash_recovery_W1177 import _make_crashing_service

    core, store = _make_crashing_service(tmp_path)
    error_bus = ErrorBus(EventBus(), registry={})
    core._error_bus = error_bus
    history = HistoryService(store=store, recording_core=core)
    purge_results = []

    def load_then_purge():
        with patch('backend.crypto_keystore.delete_history_key', return_value=True):
            purge_results.append(history.handle_purge_all_data({'confirm': True}))
        return []

    def start_then_arm():
        # Фейк W1177 стартует уже «пишущим» (класс-атрибут) — тогда Core не
        # публикует поколение. Настоящая запись всегда идёт с поколением.
        core.recorder.is_recording = False
        started = core.handle_start_recording({})
        assert started.get('generation_token'), started
        # Словарь читается и на старте записи: purge — только внутри stop.
        core.vocabulary.load.side_effect = load_then_purge

    return core, store, error_bus, purge_results, start_then_arm


def test_late_phase_c_after_purge_writes_no_failed_recording(tmp_path):
    """E22-03: хвост stop старого поколения после purge — спасательный WAV не пишется."""
    core, store, error_bus, purge_results, start_then_arm = _phase_c_purge_harness(tmp_path)
    try:
        start_then_arm()
        result = core.handle_stop_recording({})
        assert purge_results and purge_results[0].get('ok'), purge_results
        failed_dir = Path(store.data_dir) / 'failed_recordings'
        assert not failed_dir.exists() or list(failed_dir.iterdir()) == []
        assert result.get('audio_recovery_path') is None, result
    finally:
        core.close_background_workers()


def test_late_phase_c_after_purge_publishes_no_stt_error(tmp_path):
    """E22-03: ошибка STT старого поколения после purge не попадает в ErrorBus."""
    core, store, error_bus, purge_results, start_then_arm = _phase_c_purge_harness(tmp_path)
    try:
        start_then_arm()
        core.handle_stop_recording({})
        assert purge_results and purge_results[0].get('ok'), purge_results
        codes = [err.code for err in error_bus.list_recent()]
        assert 'stt.transcribe_failed' not in codes, codes
    finally:
        core.close_background_workers()
