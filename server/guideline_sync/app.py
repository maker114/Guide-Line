"""组装 ThreadingHTTPServer 与 TLS 上下文。"""

from __future__ import annotations

import logging
import socket
import ssl

from http.server import ThreadingHTTPServer

from .config import Settings
from .handler import GuidelineSyncHandler
from .store import BackupStore

_LOG = logging.getLogger(__name__)


class SyncHTTPServer(ThreadingHTTPServer):
    """带 Settings / BackupStore 引用的线程服务器。"""

    daemon_threads = True
    allow_reuse_address = True

    def __init__(
        self,
        server_address: tuple[str, int],
        settings: Settings,
        store: BackupStore,
    ) -> None:
        self.settings = settings
        self.store = store
        self.ssl_context: ssl.SSLContext | None = None
        if ":" in server_address[0]:
            self.address_family = socket.AF_INET6
        super().__init__(server_address, GuidelineSyncHandler)

    def process_request_thread(self, request, client_address):  # type: ignore[no-untyped-def]
        """在工作线程里做 TLS 握手，再交给请求处理。

        握手**不能**放回 :meth:`get_request`：那个方法跑在 ``serve_forever`` 的
        accept 循环上，一个连上却不发 ClientHello 的客户端会把整个服务卡死 ——
        2026-12-06 的事故就是一条静默连接卡了 7 天，期间所有请求都连不上，
        ``systemctl restart`` 也要等 90 秒被 SIGKILL。握手放到工作线程并加超时后，
        这样的连接最多占住自己那一个线程。
        """
        context = self.ssl_context
        try:
            if context is not None:
                request.settimeout(self.settings.tls_handshake_timeout)
                request = context.wrap_socket(request, server_side=True)
            request.settimeout(self.settings.request_timeout)
        except (ssl.SSLError, OSError) as exc:
            _LOG.info("来自 %s 的连接建立失败：%s", client_address, exc)
            self.shutdown_request(request)
            return
        except Exception:
            self.shutdown_request(request)
            raise

        try:
            self.finish_request(request, client_address)
        except Exception:
            self.handle_error(request, client_address)
        finally:
            self.shutdown_request(request)

    def handle_error(self, request, client_address) -> None:  # type: ignore[no-untyped-def]
        _LOG.exception("处理来自 %s 的连接时出错", client_address)


def build_tls_context(settings: Settings) -> ssl.SSLContext | None:
    """按配置构造 TLS 上下文；``GL_TLS=off`` 返回 ``None``。"""
    if not settings.tls:
        return None
    if settings.tls_cert is None or settings.tls_key is None:
        raise ValueError("启用 TLS 但缺少证书或私钥路径")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(str(settings.tls_cert), str(settings.tls_key))
    return context


def build_server(settings: Settings) -> SyncHTTPServer:
    """创建服务器（已绑定端口、套好 TLS），调用方负责 serve_forever / shutdown。"""
    settings.data_dir.mkdir(parents=True, exist_ok=True)
    store = BackupStore(settings.data_dir, settings.history)
    context = build_tls_context(settings)
    server = SyncHTTPServer(
        (settings.bind_host, settings.bind_port), settings=settings, store=store
    )
    server.ssl_context = context
    return server
