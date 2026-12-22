"""Shared fixture: a loopback server that records the installers' signed setup pings (no network)."""

from __future__ import annotations

import hashlib
import hmac
import http.server
import json
import threading
import time
from collections.abc import Iterator
from dataclasses import dataclass, field

import pytest

SETUP_SECRET = "s3cr3t-Value_0123456789abcdefABCDEF"


@dataclass
class PingServer:
    base: str
    received: list[dict[str, object]] = field(default_factory=list)

    def payloads(
        self,
        secret: str = SETUP_SECRET,
        platform: str = "mt5",
        secret_version: int = 4,
    ) -> list[dict[str, object]]:
        """Checks each recorded request is signed like the EA's and returns the payloads."""
        payloads = []
        for request in self.received:
            assert request["path"] == "/setup-ping"
            body = request["body"]
            assert isinstance(body, bytes)
            assert (
                request["signature"]
                == hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
            )
            assert abs(int(str(request["timestamp"])) - time.time()) < 120
            assert request["content_type"] == "application/json"
            envelope = json.loads(body)
            # Canonical JSON (sorted keys, no spaces), like the EA's envelope.
            assert (
                body
                == json.dumps(
                    envelope, sort_keys=True, separators=(",", ":")
                ).encode()
            )
            assert envelope["platform"] == platform
            assert envelope["secret_version"] == secret_version
            assert envelope["sequence"] == 0
            assert secret not in body.decode()
            payloads.append(envelope["payload"])
        return payloads


@pytest.fixture
def pings() -> Iterator[PingServer]:
    received: list[dict[str, object]] = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            body = self.rfile.read(int(self.headers["Content-Length"]))
            received.append(
                {
                    "path": self.path,
                    "body": body,
                    "signature": self.headers.get("X-Finatic-Signature"),
                    "timestamp": self.headers.get("X-Finatic-Timestamp"),
                    "content_type": self.headers.get("Content-Type"),
                }
            )
            self.send_response(200)
            self.end_headers()

        def log_message(self, *args: object) -> None:
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield PingServer(
            f"http://127.0.0.1:{server.server_address[1]}", received
        )
    finally:
        server.shutdown()
