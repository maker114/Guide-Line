"""TLS 连接回归测试：静默连接不能把 accept 循环卡死（2026-12-06 事故）。"""

from __future__ import annotations

import hashlib
import http.client
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

SERVER_ROOT = Path(__file__).resolve().parents[1]
if str(SERVER_ROOT) not in sys.path:
    sys.path.insert(0, str(SERVER_ROOT))

from guideline_sync.app import build_server  # noqa: E402
from guideline_sync.config import Settings  # noqa: E402

TOKEN = "tls-test-token-0123456789abcdef"
TOKEN_SHA256 = hashlib.sha256(TOKEN.encode("utf-8")).hexdigest()
HANDSHAKE_TIMEOUT = 1.0


@unittest.skipUnless(shutil.which("openssl"), "需要 openssl 生成测试证书")
class TlsHandshakeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmp = tempfile.TemporaryDirectory(prefix="guideline-tls-")
        base = Path(cls._tmp.name)
        cls.cert = base / "cert.pem"
        cls.key = base / "key.pem"
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-sha256",
                "-nodes",
                "-days",
                "1",
                "-keyout",
                str(cls.key),
                "-out",
                str(cls.cert),
                "-subj",
                "/CN=127.0.0.1",
                "-addext",
                "subjectAltName=IP:127.0.0.1",
            ],
            check=True,
            capture_output=True,
        )

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmp.cleanup()

    def setUp(self) -> None:
        env = {
            "GL_BIND": "127.0.0.1:0",
            "GL_DATA": str(Path(self._tmp.name) / "data"),
            "GL_TLS": "on",
            "GL_TLS_CERT": str(self.cert),
            "GL_TLS_KEY": str(self.key),
            "GL_TOKEN_SHA256": TOKEN_SHA256,
            "GL_TLS_HANDSHAKE_TIMEOUT": str(HANDSHAKE_TIMEOUT),
            "GL_REQUEST_TIMEOUT": "30",
        }
        self.settings = Settings.from_env(env)
        self.server = build_server(self.settings)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(
            target=self.server.serve_forever,
            kwargs={"poll_interval": 0.05},
            daemon=True,
        )
        self.thread.start()

        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        self.context.load_verify_locations(cafile=str(self.cert))

    def tearDown(self) -> None:
        # 万一实现回退成"握手卡在 accept 循环"，这里也不能把测试进程挂死。
        stopper = threading.Thread(target=self.server.shutdown, daemon=True)
        stopper.start()
        stopper.join(timeout=5)
        self.server.server_close()
        self.thread.join(timeout=5)

    def tls_request(self, method: str, path: str) -> tuple[int, bytes]:
        conn = http.client.HTTPSConnection(
            "127.0.0.1", self.port, context=self.context, timeout=5
        )
        try:
            conn.request(method, path)
            response = conn.getresponse()
            return response.status, response.read()
        finally:
            conn.close()

    def test_silent_client_does_not_block_other_connections(self) -> None:
        silent = socket.create_connection(("127.0.0.1", self.port), timeout=5)
        try:
            time.sleep(0.2)  # 让服务端先 accept 这条连接
            started = time.monotonic()
            status, body = self.tls_request("GET", "/healthz")
            elapsed = time.monotonic() - started

            self.assertEqual(status, 200)
            self.assertIn(b'"ok":true', body)
            self.assertLess(
                elapsed,
                HANDSHAKE_TIMEOUT * 2,
                "静默连接不该把后面的请求堵在 accept 队列里",
            )

            # 握手超时之后，服务端应该主动关掉这条连接。
            self.assertEqual(silent.recv(1), b"")
        finally:
            silent.close()


if __name__ == "__main__":
    unittest.main()
