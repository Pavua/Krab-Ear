"""K17-2: хвост буфера live-subs при stop() и пустые чанки (L01, L06).

L01: stop() отправлял остаток буфера с sample_rate=16000 и target_lang="off",
хотя Swift шлёт нативные 48 кГц и целевой язык — хвост уходил в STT с неверной
частотой и без перевода. Теперь частота и язык берутся от последнего
непустого чанка сессии.
L06: пустые чанки копились в _buffer без ограничения.

Только fake-коллабораторы, без сети/микрофона/sleep.
"""
from types import SimpleNamespace
from unittest.mock import Mock, patch

import pytest

pytest.importorskip("scipy")

import backend.live_subs_service as module  # noqa: E402

PCM_48K_1S = b"\x01\x00" * 48000  # 1 с при 48 кГц, ниже порога flush (3 с)


def _service():
    transcriber, translator = Mock(), Mock()
    transcriber.transcribe.return_value = {"text": "tail", "language": "ru"}
    translator.translate.return_value = SimpleNamespace(text="хвост")
    return module.LiveSubsService(transcriber, translator), transcriber, translator


def test_stop_tail_uses_session_sample_rate_and_target_lang():
    service, transcriber, translator = _service()
    try:
        with patch.object(module.event_bus, "emit_typed") as emit:
            assert service.ingest(PCM_48K_1S, 48000, "ru", False) is None
            assert service.stop() == {"status": "stopped", "flushed": True}
        audio = transcriber.transcribe.call_args.args[0]
        # 48000 сэмплов @48 кГц = 1 с -> после ресемплинга ~16000, а не 48000.
        assert abs(len(audio) - 16000) <= 2
        translator.translate.assert_called_once()
        assert translator.translate.call_args.kwargs["mode"] == "ru"
        assert emit.call_count == 1
        assert emit.call_args.args[1].translation == "хвост"
    finally:
        service.close()


def test_stop_tail_without_translation_stays_off():
    service, transcriber, translator = _service()
    try:
        with patch.object(module.event_bus, "emit_typed"):
            service.ingest(PCM_48K_1S, 48000, "off", False)
            assert service.stop()["flushed"] is True
        translator.translate.assert_not_called()
        assert abs(len(transcriber.transcribe.call_args.args[0]) - 16000) <= 2
    finally:
        service.close()


def test_new_session_after_stop_does_not_inherit_rate_or_lang():
    service, transcriber, translator = _service()
    try:
        with patch.object(module.event_bus, "emit_typed"):
            service.ingest(PCM_48K_1S, 48000, "ru", False)
            service.stop()
            assert service._buffer_sample_rate is None
            # Новая сессия: 16 кГц, без перевода — старые значения не просачиваются.
            translator.translate.reset_mock()
            transcriber.transcribe.reset_mock()
            service.ingest(b"\x01\x00" * 16000, 16000, "off", False)
            assert service.stop()["flushed"] is True
        assert len(transcriber.transcribe.call_args.args[0]) == 16000
        translator.translate.assert_not_called()
    finally:
        service.close()


def test_empty_chunks_are_not_accumulated():
    service, _, _ = _service()
    try:
        for _ in range(10_000):
            assert service.ingest(b"", 16000, "off", False) is None
        assert len(service._buffer) == 0
        # Контракт финального пустого чанка сохранён.
        assert service.ingest(b"", 16000, "off", True) == {"text": "", "translation": None}
    finally:
        service.close()


def test_empty_chunk_does_not_overwrite_session_rate_and_lang():
    service, transcriber, translator = _service()
    try:
        with patch.object(module.event_bus, "emit_typed"):
            service.ingest(PCM_48K_1S, 48000, "ru", False)
            service.ingest(b"", 16000, "off", False)  # пустой чанк с «чужими» параметрами
            assert service.stop()["flushed"] is True
        assert abs(len(transcriber.transcribe.call_args.args[0]) - 16000) <= 2
        assert translator.translate.call_args.kwargs["mode"] == "ru"
    finally:
        service.close()
