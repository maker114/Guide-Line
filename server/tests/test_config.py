"""配置解析：超时项的默认值、可调范围与非法输入。"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

SERVER_ROOT = Path(__file__).resolve().parents[1]
if str(SERVER_ROOT) not in sys.path:
    sys.path.insert(0, str(SERVER_ROOT))

from guideline_sync.config import (  # noqa: E402
    DEFAULT_REQUEST_TIMEOUT,
    DEFAULT_TLS_HANDSHAKE_TIMEOUT,
    ConfigError,
    Settings,
)

TOKEN_SHA256 = "a" * 64


def env(**overrides: str) -> dict[str, str]:
    base = {
        "GL_BIND": "127.0.0.1:0",
        "GL_DATA": "/tmp/guideline-config-test",
        "GL_TLS": "off",
        "GL_TOKEN_SHA256": TOKEN_SHA256,
    }
    base.update(overrides)
    return base


class TimeoutConfigTest(unittest.TestCase):
    def test_defaults(self) -> None:
        settings = Settings.from_env(env())
        self.assertEqual(settings.tls_handshake_timeout, DEFAULT_TLS_HANDSHAKE_TIMEOUT)
        self.assertEqual(settings.request_timeout, DEFAULT_REQUEST_TIMEOUT)

    def test_configurable(self) -> None:
        settings = Settings.from_env(
            env(GL_TLS_HANDSHAKE_TIMEOUT="2.5", GL_REQUEST_TIMEOUT="60")
        )
        self.assertEqual(settings.tls_handshake_timeout, 2.5)
        self.assertEqual(settings.request_timeout, 60.0)

    def test_rejects_bad_values(self) -> None:
        for name, value in (
            ("GL_TLS_HANDSHAKE_TIMEOUT", "0"),
            ("GL_TLS_HANDSHAKE_TIMEOUT", "61"),
            ("GL_TLS_HANDSHAKE_TIMEOUT", "abc"),
            ("GL_TLS_HANDSHAKE_TIMEOUT", "nan"),
            ("GL_REQUEST_TIMEOUT", "4"),
            ("GL_REQUEST_TIMEOUT", "3601"),
            ("GL_REQUEST_TIMEOUT", "inf"),
            ("GL_REQUEST_TIMEOUT", "abc"),
        ):
            with self.subTest(name=name, value=value):
                with self.assertRaises(ConfigError):
                    Settings.from_env(env(**{name: value}))


if __name__ == "__main__":
    unittest.main()
