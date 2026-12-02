"""K16-04: privacy-гейт ПОВТОРНО проверяется под `_post_lock` перед каждым POST.

Гейты в rewrite()/fix_punctuation_only()/_summarize_studio() срабатывают ДО
захвата `_post_lock`. Если privacy включили, пока поток ждал лок за чужим POST
(десятки секунд) или между первой попыткой и ретраем (503 / Stream(gpu) /
mlx-token), транскрипт всё равно уходил в LLM. Теперь единственная точка
отправки `_post_chat` читает privacy заново внутри лока, fail-closed.

Детерминированно: без sleep, гонка — через threading.Event и удержание лока.
Имя файла с префиксом `test_llm_rewriter_`.
"""

from __future__ import annotations

import sys
import threading
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.llm_rewriter import LLMRewriter  # noqa: E402

_TEXT = "это достаточно длинный текст для правки рерайтером"
_PROBE = "backend.lm_studio_lifecycle.probe_loaded_chat_models"


class _Gate:
    """settings-getter: privacy переключается снаружи, первый вызов сигналит."""

    def __init__(self) -> None:
        self.privacy = False
        self.raise_on_call_n: int | None = None
        self.calls = 0
        self.entered = threading.Event()

    def __call__(self, key, default=None):
        if key != "privacy_mode_enabled":
            return default
        self.calls += 1
        self.entered.set()
        if self.raise_on_call_n is not None and self.calls >= self.raise_on_call_n:
            raise RuntimeError("settings corrupted")
        return self.privacy


def _ok(content: str = "Это достаточно длинный текст для правки рерайтером.") -> MagicMock:
    resp = MagicMock()
    resp.status_code = 200
    resp.json.return_value = {"choices": [{"message": {"content": content}}]}
    resp.text = content
    return resp


def _status(code: int, text: str) -> MagicMock:
    resp = MagicMock()
    resp.status_code = code
    resp.text = text
    return resp


def _make(gate: _Gate) -> LLMRewriter:
    rw = LLMRewriter(
        base_url="http://127.0.0.1:1/v1",
        api_key="",
        model="test-model",
        circuit_fail_threshold=1,
        circuit_initial_reset_sec=0,
    )
    rw._settings_getter = gate
    rw._session.post = MagicMock(return_value=_ok())
    return rw


def _call_while_lock_held(rw: LLMRewriter, gate: _Gate, fn):
    """Рабочий поток доходит до ожидания `_post_lock`; privacy включают под локом."""
    out: dict = {}

    def worker():
        out["result"] = fn()

    rw._post_lock.acquire()
    t = threading.Thread(target=worker, daemon=True)
    try:
        t.start()
        assert gate.entered.wait(5), "метод не дошёл до privacy-проверки"
        gate.privacy = True  # переключение, пока поток ждёт лок
    finally:
        rw._post_lock.release()
    t.join(5)
    assert not t.is_alive(), "рабочий поток завис"
    return out["result"]


class PrivacyAfterLockTest(unittest.TestCase):
    def test_rewrite_blocked_when_privacy_flips_while_waiting_for_lock(self):
        gate = _Gate()
        rw = _make(gate)
        result = _call_while_lock_held(rw, gate, lambda: rw.rewrite(_TEXT))
        rw._session.post.assert_not_called()
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "privacy_mode")

    def test_fix_punctuation_only_blocked_when_privacy_flips_while_waiting(self):
        gate = _Gate()
        rw = _make(gate)
        result = _call_while_lock_held(rw, gate, lambda: rw.fix_punctuation_only(_TEXT))
        rw._session.post.assert_not_called()
        self.assertIsNone(result)

    def test_summarize_blocked_when_privacy_flips_while_waiting(self):
        gate = _Gate()
        rw = _make(gate)
        with patch(_PROBE, return_value=None):
            result = _call_while_lock_held(rw, gate, lambda: rw._summarize_studio(_TEXT))
        rw._session.post.assert_not_called()
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "privacy_mode")

    def test_recheck_getter_error_fails_closed(self):
        gate = _Gate()
        gate.raise_on_call_n = 2  # метод-гейт проходит, повторная проверка под локом падает
        rw = _make(gate)
        result = rw.rewrite(_TEXT)
        rw._session.post.assert_not_called()
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "privacy_guard_error")

    def test_blocked_request_releases_half_open_probe(self):
        gate = _Gate()
        rw = _make(gate)
        rw._circuit.record_failure()  # OPEN; reset=0 => следующий допуск = проба
        result = _call_while_lock_held(rw, gate, lambda: rw.fix_punctuation_only(_TEXT))
        self.assertIsNone(result)
        self.assertEqual(rw._circuit.state, "half_open")
        self.assertTrue(rw._circuit.allow_request(), "проба HALF_OPEN зависла")

    def test_control_privacy_off_posts_exactly_once(self):
        gate = _Gate()
        rw = _make(gate)
        result = rw.rewrite(_TEXT)
        self.assertTrue(result.ok)
        self.assertEqual(rw._session.post.call_count, 1)


class PrivacyBeforeRetryTest(unittest.TestCase):
    """Privacy включается между первой попыткой и ретраем — второй POST запрещён."""

    def _first_post_flips_privacy(self, gate: _Gate, first_response: MagicMock):
        def _post(*_a, **_kw):
            gate.privacy = True
            return first_response

        return MagicMock(side_effect=_post)

    def test_503_retry_not_sent_after_privacy_on(self):
        gate = _Gate()
        rw = _make(gate)
        rw._session.post = self._first_post_flips_privacy(gate, _status(503, "loading"))
        rw._shutdown_event = MagicMock()
        rw._shutdown_event.wait.return_value = False  # без реального ожидания 10 с
        result = rw.rewrite(_TEXT)
        self.assertEqual(rw._session.post.call_count, 1)
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "privacy_mode")

    def test_stream_gpu_retry_not_sent_after_privacy_on(self):
        gate = _Gate()
        rw = _make(gate)
        rw._session.post = self._first_post_flips_privacy(
            gate, _status(500, "RuntimeError: There is no Stream(gpu, 1) in current thread")
        )
        rw._shutdown_event = MagicMock()
        rw._shutdown_event.wait.return_value = False
        result = rw.rewrite(_TEXT)
        self.assertEqual(rw._session.post.call_count, 1)
        self.assertEqual(result.fallback_reason, "privacy_mode")

    def test_mlx_token_retry_not_sent_after_privacy_on(self):
        gate = _Gate()
        rw = _make(gate)
        rw._session.post = self._first_post_flips_privacy(
            gate, _status(500, "cannot access local variable 'token' where it is not associated")
        )
        result = rw.rewrite(_TEXT)
        self.assertEqual(rw._session.post.call_count, 1)
        self.assertEqual(result.fallback_reason, "privacy_mode")


if __name__ == "__main__":
    unittest.main()
