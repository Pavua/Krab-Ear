"""K16-07: CustomRewriterProvider не переносит Authorization на другой origin.

Дефект: ``cloud_rewriter._SchemeCheckingRedirectHandler`` проверял только схему
редиректа, а stdlib ``HTTPRedirectHandler`` на 301/302/303 копирует ВСЕ заголовки
запроса (включая ``Authorization: Bearer <cloud_rewriter_api_key>``) на хост из
``Location``. Сиблинг ``lm_studio_lifecycle`` закрыт в KE05B-02, этот остался —
sibling-gate asymmetry.

Тесты поднимают два настоящих loopback-сервера (A отвечает редиректом, B пишет
всё, что дошло) и проверяют реальный провод, а не мок opener-а. Реальных сетей
нет, без sleep.
"""

from __future__ import annotations

import json
import sys
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend import cloud_rewriter  # noqa: E402

_SECRET_KEY = "sk-secret"
_SECRET_TEXT = "секретная расшифровка разговора"


class _Sink(BaseHTTPRequestHandler):
    """Сервер B / целевая страница: записывает любой дошедший запрос и отвечает 200."""

    def _record(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        if length:
            self.rfile.read(length)
        self.server.hits.append(  # type: ignore[attr-defined]
            {
                "method": self.command,
                "path": self.path,
                "authorization": self.headers.get("Authorization"),
            }
        )
        payload = json.dumps({"choices": [{"message": {"content": "ok-text"}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = do_POST = _record  # noqa: N815

    def log_message(self, *args, **kwargs) -> None:  # noqa: D401
        return


def _redirector(code: int, location_getter):
    class _Redirect(BaseHTTPRequestHandler):
        """Сервер A: редирект на адрес из location_getter()."""

        def _go(self) -> None:
            length = int(self.headers.get("Content-Length") or 0)
            if length:
                self.rfile.read(length)
            self.server.hits.append({"method": self.command, "path": self.path})  # type: ignore[attr-defined]
            if self.path.startswith("/target"):
                # Прямое попадание (редирект на тот же origin) — отвечаем как Sink.
                payload = json.dumps({"choices": [{"message": {"content": "same-origin-ok"}}]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            self.send_response(code)
            self.send_header("Location", location_getter())
            self.send_header("Content-Length", "0")
            self.end_headers()

        do_GET = do_POST = _go  # noqa: N815

        def log_message(self, *args, **kwargs) -> None:  # noqa: D401
            return

    return _Redirect


class _Servers:
    def __init__(self, code: int, *, same_origin: bool = False) -> None:
        self.sink = ThreadingHTTPServer(("127.0.0.1", 0), _Sink)
        self.sink.hits = []  # type: ignore[attr-defined]

        def location() -> str:
            if same_origin:
                return f"{self.front_url}/target"
            return f"http://127.0.0.1:{self.sink.server_address[1]}/stolen"

        self.front = ThreadingHTTPServer(("127.0.0.1", 0), _redirector(code, location))
        self.front.hits = []  # type: ignore[attr-defined]
        self._threads = [threading.Thread(target=s.serve_forever, daemon=True) for s in (self.sink, self.front)]

    def __enter__(self) -> "_Servers":
        for t in self._threads:
            t.start()
        return self

    def __exit__(self, *exc) -> None:
        for s in (self.sink, self.front):
            s.shutdown()
            s.server_close()
        for t in self._threads:
            t.join(timeout=5)

    @property
    def front_url(self) -> str:
        return f"http://127.0.0.1:{self.front.server_address[1]}"

    @property
    def sink_hits(self) -> list:
        return self.sink.hits  # type: ignore[attr-defined]

    @property
    def front_hits(self) -> list:
        return self.front.hits  # type: ignore[attr-defined]


class CustomProviderRedirectOriginTests(unittest.TestCase):
    def setUp(self) -> None:
        self._saved_fn = cloud_rewriter._settings_fn

    def tearDown(self) -> None:
        cloud_rewriter._settings_fn = self._saved_fn

    def _rewrite(self, base_url: str) -> dict:
        settings = {
            "cloud_rewriter_provider": "custom",
            "cloud_rewriter_base_url": base_url,
            "cloud_rewriter_custom_model": "m",
            "cloud_rewriter_api_key": _SECRET_KEY,
        }
        cloud_rewriter.adopt_settings_reader(lambda: settings)
        return cloud_rewriter.CustomRewriterProvider().rewrite(_SECRET_TEXT, "ru")

    def _assert_blocked(self, code: int) -> None:
        with _Servers(code) as srv:
            result = self._rewrite(srv.front_url)
            self.assertGreaterEqual(len(srv.front_hits), 1, "запрос до сервера A не дошёл — тест слеп")
            leaked = [h for h in srv.sink_hits if h.get("authorization")]
            self.assertEqual(leaked, [], f"Authorization ушёл на другой origin: {leaked}")
            self.assertEqual(srv.sink_hits, [], f"кросс-origin редирект выполнен: {srv.sink_hits}")
            self.assertIn(result.get("error"), {"api_error", "network_error"}, result)
            self.assertNotIn("text", result)

    def test_cross_origin_302_not_followed(self) -> None:
        self._assert_blocked(302)

    def test_cross_origin_301_not_followed(self) -> None:
        self._assert_blocked(301)

    def test_cross_origin_303_not_followed(self) -> None:
        self._assert_blocked(303)

    def test_same_origin_redirect_still_followed(self) -> None:
        # Контроль: фикс не ломает легитимный редирект в пределах того же origin.
        with _Servers(302, same_origin=True) as srv:
            result = self._rewrite(srv.front_url)
            self.assertEqual(result, {"text": "same-origin-ok"})
            self.assertEqual(srv.sink_hits, [])
            self.assertTrue(any(h["path"].startswith("/target") for h in srv.front_hits))

    def test_redirect_to_disallowed_scheme_still_blocked(self) -> None:
        # Контроль: прежняя защита от 302 -> file:// не регресснула.
        handler = cloud_rewriter._SchemeCheckingRedirectHandler()
        req = urllib.request.Request("http://127.0.0.1:1/x", data=b"{}", method="POST")
        with self.assertRaises(urllib.error.HTTPError):
            handler.redirect_request(req, None, 302, "Found", {}, "file:///etc/passwd")


class RedirectHandlerOriginMatrixTests(unittest.TestCase):
    """Юнит-проверка сравнения origin без сети: обходы userinfo/суффиксов/портов/схемы."""

    def _blocked(self, origin: str, target: str) -> bool:
        handler = cloud_rewriter._SchemeCheckingRedirectHandler()
        req = urllib.request.Request(origin, data=b"{}", headers={"Authorization": "Bearer x"}, method="POST")
        try:
            handler.redirect_request(req, None, 302, "Found", {}, target)
        except urllib.error.HTTPError:
            return True
        return False

    def test_blocked_variants(self) -> None:
        origin = "http://llm.example:11434/v1/chat/completions"
        for target in (
            "http://evil.example:11434/x",           # другой хост
            "http://llm.example:9999/x",             # другой порт
            "https://llm.example:11434/x",           # другая схема
            "http://llm.example.evil.example:11434/x",  # суффикс домена
            "http://llm.example:11434@evil.example/x",  # userinfo-обход
            "http://evil.example/x",
        ):
            with self.subTest(target=target):
                self.assertTrue(self._blocked(origin, target))

    def test_same_origin_allowed(self) -> None:
        origin = "http://llm.example:11434/v1/chat/completions"
        self.assertFalse(self._blocked(origin, "http://llm.example:11434/other"))
        self.assertFalse(self._blocked(origin, "http://LLM.example:11434/other"))


if __name__ == "__main__":
    unittest.main()
