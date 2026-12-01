"""K12-A: честность CallSessionService (триаж K12, находки 17/P1-01…P1-05, P2-d).

Каждый тест воспроизводит дефект на настоящем CallSessionStore в tmp-каталоге и фейковом
провайдере: ни сети, ни живого шлюза, ни телефонии.

 * P1-05: call_intervene / call_resume_bot меняли лишь локальный `_bot_active` и отвечали
   `ok: True`, а агент шлюза продолжал говорить с человеком. Для звонка шлюза — честный отказ;
 * P1-02: `call_session_update_status` пускал failed/completed gateway-сессии мимо hangup;
 * P1-01: ошибка чтения журнала в `_hangup_gateway_call` читалась как «линии нет»;
 * P1-03: результат компенсационного hangup после сбоя записи журнала проверялся только по
   исключению, а клиент шлюза исключений не бросает (отказ приходит `{"ok": False}`);
 * P2-d: `bool("false")` давал True в параметре `failed`.
"""

from __future__ import annotations

import logging
import sys
from pathlib import Path

import pytest

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.call_session_service import CallSessionService  # noqa: E402
from backend.call_session_store import CallSessionStore  # noqa: E402

_GW = "vs_k12_gateway_session"


class _Provider:
    """Двойник провайдера: dial/hangup с подсчётом вызовов, ответы настраиваются."""

    def __init__(self, hangup_result=None, hangup_raises: Exception | None = None) -> None:
        self.dials: list[str] = []
        self.hangups: list[str] = []
        self._hangup_result = hangup_result if hangup_result is not None else {"ok": True}
        self._hangup_raises = hangup_raises

    def dial(self, phone, **kwargs):
        self.dials.append(phone)
        return {"ok": True, "call_control_id": _GW, "call_id": "CA1", "status": "dialing"}

    def hangup(self, call_control_id):
        self.hangups.append(call_control_id)
        if self._hangup_raises is not None:
            raise self._hangup_raises
        return self._hangup_result

    def get_call_status(self, call_control_id):  # pragma: no cover - сверка здесь не нужна
        return {"ok": False, "error": "status_unavailable"}


def _service(tmp_path, provider):
    return CallSessionService(
        CallSessionStore(tmp_path),
        settings_get=lambda key, default: default,
        get_provider_fn=lambda _settings: provider,
    )


def _start(service):
    result = service.handle_call_start({"phone": "+10000000000", "goal_text": "тест"})
    assert result["ok"] is True, result
    return result["session_id"]


# --- P1-05: управление агентом шлюза ------------------------------------------------------

@pytest.mark.parametrize("method", ["handle_call_intervene", "handle_call_resume_bot"])
def test_gateway_call_agent_control_is_an_honest_refusal(tmp_path, method):
    """Для живой линии шлюза управление недоступно: отказ, `_bot_active` не меняется."""
    service = _service(tmp_path, _Provider())
    sid = _start(service)

    result = getattr(service, method)({"session_id": sid})

    assert result["ok"] is False, result
    assert result["error"] == "gateway_agent_control_unavailable"
    assert result["session_id"] == sid
    assert result["message"]
    assert "bot_active" not in result  # ложного состояния в ответе нет
    assert sid not in service._bot_active


@pytest.mark.parametrize("method,expected", [("handle_call_intervene", False),
                                             ("handle_call_resume_bot", True)])
def test_journal_session_without_line_stays_local_only(tmp_path, method, expected):
    """Журнальная сессия без линии: прежнее поведение, но ответ честно помечен local_only."""
    service = _service(tmp_path, _Provider())
    created = service._store.create(phone_number="+10000000000", goal_text="тест")

    result = getattr(service, method)({"session_id": created.id})

    assert result["ok"] is True
    assert result["scope"] == "local_only"
    assert result["bot_active"] is expected
    assert service._bot_active[created.id] is expected


# --- P1-02: update_status не закрывает gateway-звонок в обход hangup ---------------------------

@pytest.mark.parametrize("status", ["failed", "completed"])
def test_update_status_cannot_close_a_gateway_call_around_hangup(tmp_path, status):
    provider = _Provider()
    service = _service(tmp_path, provider)
    sid = _start(service)

    result = service.handle_call_session_update_status({"id": sid, "status": status})

    assert result["ok"] is False, result
    assert result["error"] == "gateway_terminal_via_end_only"
    assert service._store.get(sid).status == "dialing"
    # Штатный путь по-прежнему кладёт линию и закрывает журнал.
    ended = service.handle_call_session_end({"id": sid})
    assert ended["status"] == "completed", ended
    assert provider.hangups == [_GW]


def test_update_status_still_allows_non_terminal_transitions_for_gateway_calls(tmp_path):
    service = _service(tmp_path, _Provider())
    sid = _start(service)

    result = service.handle_call_session_update_status({"id": sid, "status": "connected"})

    assert result == {"session_id": sid, "status": "connected"}


def test_update_status_journal_session_without_line_keeps_legal_transitions(tmp_path):
    service = _service(tmp_path, _Provider())
    created = service._store.create(phone_number="+10000000000", goal_text="тест")
    service.handle_call_session_update_status({"id": created.id, "status": "dialing"})

    result = service.handle_call_session_update_status({"id": created.id, "status": "failed"})

    assert result == {"session_id": created.id, "status": "failed"}


def test_update_status_unknown_session_still_raises_keyerror(tmp_path):
    service = _service(tmp_path, _Provider())
    with pytest.raises(KeyError):
        service.handle_call_session_update_status({"id": "cs_missing", "status": "failed"})


# --- P1-01: сбой чтения журнала — не «линии нет» -------------------------------------------

def test_journal_read_failure_is_an_explicit_error_not_a_local_close(tmp_path):
    provider = _Provider()
    service = _service(tmp_path, provider)
    sid = _start(service)
    service._store.update_status(session_id=sid, new_status="connected")
    service._store.update_status(session_id=sid, new_status="ending")

    real_get = service._store.get
    calls = {"n": 0}

    def flaky_get(session_id):
        calls["n"] += 1
        if calls["n"] == 1:
            raise OSError("transient read failure")
        return real_get(session_id)

    service._store.get = flaky_get

    result = service.handle_call_session_end({"id": sid})

    assert result["ok"] is False, result
    assert result["error"] == "journal_unavailable"
    assert result["reason"] == "journal_unavailable"
    assert provider.hangups == []          # линию не трогали и не «закрыли» молча
    assert real_get(sid).status == "ending"  # журнал не закрыт без подтверждённого hangup


# --- P1-03: результат компенсационного hangup проверяется по ответу ------------------------

def _break_journal_write(service):
    def boom(*_a, **_k):
        raise OSError("disk full")
    service._store.update_status = boom


def _assert_unconfirmed_payload(result, service):
    assert result["ok"] is False, result
    assert result["error"] == "gateway_dial_unknown"  # код, который Swift читает как «мог начаться»
    assert result["reason"] == "hangup_unconfirmed"
    assert result["gateway_session_id"] == _GW
    assert result["message"]
    assert "+10000000000" not in repr(result)
    return result


def test_unconfirmed_compensating_hangup_is_reported_not_swallowed(tmp_path, caplog):
    provider = _Provider(hangup_result={"ok": False, "error": "http_502"})
    service = _service(tmp_path, provider)
    _break_journal_write(service)

    with caplog.at_level(logging.ERROR, logger="KrabEar.Backend.CallSession"):
        result = service.handle_call_start({"phone": "+10000000000", "goal_text": "тест"})

    _assert_unconfirmed_payload(result, service)
    # create() прошёл (упал update_status): id журнальной сессии отдаём, чтобы её можно было найти.
    assert result["session_id"].startswith("cs_")
    assert service._store.get(result["session_id"]) is not None
    errors = [r for r in caplog.records if r.levelno >= logging.ERROR]
    assert errors, "неподтверждённый hangup обязан попасть в ERROR-лог"
    assert any("hangup" in r.getMessage() for r in errors)
    assert _GW in caplog.text
    assert "+10000000000" not in caplog.text
    assert provider.hangups == [_GW]
    assert provider.dials == ["+10000000000"]  # без автоповтора набора


def test_unconfirmed_hangup_when_create_failed_has_empty_session_id(tmp_path):
    provider = _Provider(hangup_result={"ok": False, "error": "http_502"})
    service = _service(tmp_path, provider)

    def boom(*_a, **_k):
        raise OSError("disk full")
    service._store.create = boom

    result = service.handle_call_start({"phone": "+10000000000", "goal_text": "тест"})

    _assert_unconfirmed_payload(result, service)
    assert result["session_id"] == ""
    assert len(provider.dials) == 1


def test_compensating_hangup_that_raises_is_also_unconfirmed(tmp_path):
    provider = _Provider(hangup_raises=ConnectionError("gateway down"))
    service = _service(tmp_path, provider)
    _break_journal_write(service)

    result = service.handle_call_start({"phone": "+10000000000", "goal_text": "тест"})

    _assert_unconfirmed_payload(result, service)
    assert result["session_id"].startswith("cs_")
    assert len(provider.dials) == 1


def test_confirmed_compensating_hangup_reraises_the_original_error(tmp_path):
    provider = _Provider(hangup_result={"ok": True})
    service = _service(tmp_path, provider)
    _break_journal_write(service)

    with pytest.raises(OSError, match="disk full"):
        service.handle_call_start({"phone": "+10000000000", "goal_text": "тест"})

    assert provider.hangups == [_GW]
    assert len(provider.dials) == 1


# --- P2-d: строгий разбор `failed` ---------------------------------------------------------

@pytest.mark.parametrize("raw,expected", [(True, "failed"), ("true", "failed"), ("TRUE", "failed"),
                                          (False, "completed"), ("false", "completed"),
                                          ("False", "completed"), (None, "completed")])
def test_failed_flag_is_parsed_strictly(tmp_path, raw, expected):
    service = _service(tmp_path, _Provider())
    sid = _start(service)
    params = {"id": sid}
    if raw is not None:
        params["failed"] = raw

    result = service.handle_call_session_end(params)

    assert result["status"] == expected, result


@pytest.mark.parametrize("raw", ["yes", "0", 1, [], {}])
def test_failed_flag_garbage_is_rejected_before_any_hangup(tmp_path, raw):
    provider = _Provider()
    service = _service(tmp_path, provider)
    sid = _start(service)

    with pytest.raises(ValueError, match="failed"):
        service.handle_call_session_end({"id": sid, "failed": raw})

    assert provider.hangups == []
