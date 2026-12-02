"""K16-09 (п.4-5): честная диагностика warmup и ретраев LLMRewriter.

п.4: HTTP 200 с телом `{"error": ...}` (LM Studio любит отвечать 200 на
     неизвестный endpoint/ошибку модели) не считается успешным warmup и не
     сбрасывает circuit breaker.
п.5: таймаут/обрыв на ретрае (Stream(gpu) / mlx-token) не прячется за старым
     HTTP 500 — fallback_reason отражает реальный исход ретрая.

Без сети. Имя файла с префиксом `test_llm_rewriter_`.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock

import requests

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.llm_rewriter import LLMRewriter  # noqa: E402

_TEXT = "это достаточно длинный текст для правки рерайтером"


def _make() -> LLMRewriter:
    rw = LLMRewriter(
        base_url="http://127.0.0.1:1/v1",
        api_key="",
        model="test-model",
        circuit_fail_threshold=1,
        circuit_initial_reset_sec=60,
    )
    rw._shutdown_event = MagicMock()
    rw._shutdown_event.wait.return_value = False
    return rw


def _resp(code: int, text: str = "", body=None) -> MagicMock:
    resp = MagicMock()
    resp.status_code = code
    resp.text = text
    resp.json.return_value = body
    return resp


class WarmupErrorBodyTest(unittest.TestCase):
    def test_200_with_error_json_is_not_ok_and_keeps_breaker_open(self):
        rw = _make()
        rw._circuit.record_failure()  # OPEN
        rw._session.post = MagicMock(
            return_value=_resp(200, body={"error": "model not loaded"})
        )
        result = rw.warmup_probe()
        self.assertFalse(result["ok"])
        self.assertEqual(rw._circuit.state, "open")

    def test_control_200_with_choices_is_ok_and_resets_breaker(self):
        rw = _make()
        rw._circuit.record_failure()  # OPEN
        rw._session.post = MagicMock(
            return_value=_resp(200, body={"choices": [{"message": {"content": "."}}]})
        )
        result = rw.warmup_probe()
        self.assertTrue(result["ok"])
        self.assertEqual(rw._circuit.state, "closed")

    def test_control_200_with_unparseable_body_stays_ok(self):
        rw = _make()
        resp = _resp(200)
        resp.json.side_effect = ValueError("not json")
        rw._session.post = MagicMock(return_value=resp)
        self.assertTrue(rw.warmup_probe()["ok"])


class RetryOutcomeIsHonestTest(unittest.TestCase):
    def test_stream_gpu_retry_timeout_reports_timeout(self):
        rw = _make()
        rw._session.post = MagicMock(
            side_effect=[
                _resp(500, "There is no Stream(gpu, 1) in current thread"),
                requests.Timeout("slow"),
            ]
        )
        result = rw.rewrite(_TEXT)
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "timeout")
        self.assertEqual(rw._last_error, "timeout")

    def test_mlx_token_retry_connection_error_reports_connection_error(self):
        rw = _make()
        rw._session.post = MagicMock(
            side_effect=[
                _resp(500, "cannot access local variable 'token' where it is not associated"),
                requests.ConnectionError("reset"),
            ]
        )
        result = rw.rewrite(_TEXT)
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "connection_error")

    def test_retry_failure_records_exactly_one_breaker_failure(self):
        rw = LLMRewriter(
            base_url="http://127.0.0.1:1/v1", api_key="", model="m",
            circuit_fail_threshold=5, circuit_initial_reset_sec=60,
        )
        rw._shutdown_event = MagicMock()
        rw._shutdown_event.wait.return_value = False
        rw._session.post = MagicMock(
            side_effect=[_resp(500, "Stream(gpu, 1) lost"), requests.Timeout("slow")]
        )
        rw.rewrite(_TEXT)
        self.assertEqual(rw._circuit._consecutive_failures, 1)

    def test_control_retry_success_still_succeeds(self):
        rw = _make()
        good = _resp(200, body={"choices": [{"message": {"content": "Это достаточно длинный текст для правки рерайтером."}}]})
        rw._session.post = MagicMock(side_effect=[_resp(500, "Stream(gpu, 1) lost"), good])
        result = rw.rewrite(_TEXT)
        self.assertTrue(result.ok)


if __name__ == "__main__":
    unittest.main()
