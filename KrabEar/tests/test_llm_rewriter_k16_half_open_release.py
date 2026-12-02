"""K16-01: проба HALF_OPEN circuit breaker освобождается на ВСЕХ выходах.

Раньше `fix_punctuation_only` (оба word-guard return) и `_summarize_studio`
(пустой каталог) брали пробу через allow_request() и выходили без
record_success/record_failure — breaker навсегда оставался в «проба в полёте»
и отвечал `circuit_open`. Тесты без сети: HTTP-слой подменён.

Имя файла начинается с `test_llm_rewriter_`, иначе conftest подменит
summarize()/warmup_probe() заглушками.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.llm_rewriter import CircuitBreaker, LLMRewriter  # noqa: E402


def _ok_response(content: str) -> MagicMock:
    resp = MagicMock()
    resp.status_code = 200
    resp.json.return_value = {"choices": [{"message": {"content": content}}]}
    resp.text = content
    return resp


def _make_rewriter() -> LLMRewriter:
    rw = LLMRewriter(
        base_url="http://127.0.0.1:1/v1",
        api_key="",
        model="test-model",
        circuit_fail_threshold=1,
        circuit_initial_reset_sec=0,
    )
    rw._session.post = MagicMock()
    return rw


def _open_breaker(rw: LLMRewriter) -> None:
    """CLOSED -> OPEN (threshold=1, reset=0 => следующий allow_request = HALF_OPEN-проба)."""
    rw._circuit.record_failure()
    assert rw._circuit.state == "open"


class CircuitBreakerReleaseProbeTest(unittest.TestCase):
    def test_release_probe_clears_flag_and_keeps_half_open(self):
        cb = CircuitBreaker(fail_threshold=1, initial_reset_sec=0)
        cb.record_failure()  # OPEN
        self.assertTrue(cb.allow_request())  # проба взята
        self.assertFalse(cb.allow_request())  # вторая проба не допускается
        cb.release_probe()
        self.assertEqual(cb.state, "half_open")
        self.assertEqual(cb._consecutive_failures, 0)
        self.assertTrue(cb.allow_request())  # новая проба возможна


class FixPunctuationReleasesProbeTest(unittest.TestCase):
    def _assert_probe_free(self, rw: LLMRewriter) -> None:
        # HALF_OPEN сохранён (200 с нарушением word-guard не открывает breaker),
        # но проба свободна — следующий допуск проходит.
        self.assertEqual(rw._circuit.state, "half_open")
        self.assertTrue(rw._circuit.allow_request(), "проба HALF_OPEN зависла")

    def test_word_count_mismatch_releases_probe(self):
        rw = _make_rewriter()
        _open_breaker(rw)
        rw._session.post.return_value = _ok_response("привет мир как дела")
        self.assertIsNone(rw.fix_punctuation_only("привет мир"))
        self._assert_probe_free(rw)

    def test_reordered_words_release_probe(self):
        rw = _make_rewriter()
        _open_breaker(rw)
        rw._session.post.return_value = _ok_response("мир привет")
        self.assertIsNone(rw.fix_punctuation_only("привет мир"))
        self._assert_probe_free(rw)

    def test_control_success_closes_breaker(self):
        rw = _make_rewriter()
        _open_breaker(rw)
        rw._session.post.return_value = _ok_response("Привет, мир.")
        self.assertEqual(rw.fix_punctuation_only("привет мир"), "Привет, мир.")
        self.assertEqual(rw._circuit.state, "closed")

    def test_control_http_failure_reopens_breaker(self):
        rw = _make_rewriter()
        _open_breaker(rw)
        bad = MagicMock()
        bad.status_code = 500
        bad.text = "boom"
        rw._session.post.return_value = bad
        self.assertIsNone(rw.fix_punctuation_only("привет мир"))
        self.assertEqual(rw._circuit.state, "open")


class SummarizeEmptyCatalogReleasesProbeTest(unittest.TestCase):
    def test_empty_catalog_releases_probe(self):
        rw = _make_rewriter()
        _open_breaker(rw)
        with patch(
            "backend.lm_studio_lifecycle.probe_loaded_chat_models", return_value=[]
        ):
            result = rw._summarize_studio("какой-то текст для summary")
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "studio_empty_no_autoload")
        rw._session.post.assert_not_called()
        self.assertEqual(rw._circuit.state, "half_open")
        self.assertTrue(rw._circuit.allow_request(), "проба HALF_OPEN зависла")

    def test_control_summarize_success_closes_breaker(self):
        rw = _make_rewriter()
        _open_breaker(rw)
        rw._session.post.return_value = _ok_response("Краткое summary.")
        with patch(
            "backend.lm_studio_lifecycle.probe_loaded_chat_models", return_value=None
        ):
            result = rw._summarize_studio("какой-то текст для summary")
        self.assertTrue(result.ok)
        self.assertEqual(rw._circuit.state, "closed")


if __name__ == "__main__":
    unittest.main()
