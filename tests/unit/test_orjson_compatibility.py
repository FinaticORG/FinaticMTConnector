"""Exercise the declared JSON dependency without changing signing semantics."""

import json
from typing import Any

import orjson
import pytest

from finatic_mt_connector.security.signing import (
    compute_canonical_body,
    sign_payload,
    verify_payload_signature,
)


@pytest.mark.parametrize("platform", ["mt4", "mt5"])
@pytest.mark.parametrize("sequence", [0, 2147483647, 9007199254740991])
def test_connector_payload_roundtrips_through_orjson(
    platform: str, sequence: int
) -> None:
    payload: dict[str, Any] = {
        "connector_version": "1.0.5",
        "platform": platform,
        "sequence": sequence,
        "secret_version": 1,
        "payload": {
            "kind": "snapshot",
            "source_timestamp": "2026-12-13T05:00:00Z",
            "account": {"currency": "EUR", "name": "Zürich 東京 🚀"},
            "positions": [
                {"ticket": "9007199254740991", "volume": 0.01, "price": 1.23456}
            ],
            "equity": -123.456,
            "connected": True,
            "error": None,
        },
    }
    encoded = orjson.dumps(payload)
    assert isinstance(encoded, bytes)
    assert json.loads(encoded) == payload
    assert orjson.loads(encoded) == payload
    assert orjson.loads(compute_canonical_body(payload)) == payload
    signature = sign_payload("fixture-only", payload)
    assert verify_payload_signature(
        "fixture-only", orjson.loads(encoded), signature
    )


def test_signing_keeps_stdlib_ascii_escaping_and_sorted_keys() -> None:
    payload = {"sequence": 7, "payload": {"name": "Zürich 東京 🚀"}}
    assert compute_canonical_body(payload) == (
        b'{"payload":{"name":"Z\\u00fcrich \\u6771\\u4eac \\ud83d\\ude80"},"sequence":7}'
    )
    # orjson emits UTF-8, so replacing the signing serializer is not equivalent.
    assert compute_canonical_body(payload) != orjson.dumps(
        payload, option=orjson.OPT_SORT_KEYS
    )


@pytest.mark.parametrize(
    "invalid_json", [b'{"x":NaN}', b'{"x":Infinity}', b"{}{}"]
)
def test_orjson_rejects_non_json_transport_values(invalid_json: bytes) -> None:
    with pytest.raises(orjson.JSONDecodeError):
        orjson.loads(invalid_json)
