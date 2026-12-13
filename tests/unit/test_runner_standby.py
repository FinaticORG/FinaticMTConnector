"""Single runner: an EA that is not the active runner stands by (hosted MT v2)."""

import json
import re
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock, patch
from uuid import uuid4

import pytest

from finatic_mt_connector.ea_reference.mt5 import (
    MT5ConnectorConfiguration,
    MT5ReferenceConnector,
)
from finatic_mt_connector.ea_reference.payload_contract import (
    RUNNER_ACTIVE,
    RUNNER_STANDBY,
    RUNNER_TOKEN_HEADER,
    STANDBY_HEARTBEAT_INTERVAL_SECONDS,
    runner_role_from_response,
)

URLOPEN = (
    "finatic_mt_connector.ea_reference.reference_connector_base.request.urlopen"
)
REF = (
    Path(__file__).resolve().parents[2]
    / "src/finatic_mt_connector/ea_reference"
)


def _connector(runner_token: str = "") -> MT5ReferenceConnector:
    return MT5ReferenceConnector(
        MT5ConnectorConfiguration(
            platform="mt5",
            connector_id=uuid4(),
            connection_id=uuid4(),
            connector_secret="secret-value",
            ingest_base_url="https://ingest.finatic.dev",
            runner_token=runner_token,
        )
    )


def _http(body: dict[str, Any]) -> MagicMock:
    response = MagicMock()
    response.status = 200
    response.read.return_value = json.dumps(body).encode()
    context = MagicMock()
    context.__enter__.return_value = response
    context.__exit__.return_value = None
    return context


def _header(posted_request: Any, name: str) -> str | None:
    return posted_request.get_header(name.capitalize())


@pytest.mark.parametrize(
    ("body", "expected"),
    [
        ({"runner": "standby"}, RUNNER_STANDBY),
        ({"runner": "active"}, RUNNER_ACTIVE),
        ({}, RUNNER_ACTIVE),  # older server without the field
        ([], RUNNER_ACTIVE),
        ({"runner": "STANDBY"}, RUNNER_ACTIVE),
    ],
)
def test_runner_role_from_response(body: Any, expected: str) -> None:
    assert runner_role_from_response(body) == expected


def test_runner_token_header_sent_only_when_configured() -> None:
    with patch(URLOPEN, return_value=_http({"runner": "active"})) as urlopen:
        _connector("tok-1").push_minimal_heartbeat()
        _connector().push_minimal_heartbeat()
    hosted_request = urlopen.call_args_list[0][0][0]
    own_request = urlopen.call_args_list[1][0][0]
    assert _header(hosted_request, RUNNER_TOKEN_HEADER) == "tok-1"
    assert _header(own_request, RUNNER_TOKEN_HEADER) is None


def test_standby_stops_events_snapshots_and_commands_then_resumes() -> None:
    connector = _connector()
    standby_body = {
        "runner": "standby",
        "pending_commands": [{"command_id": "c1", "kind": "place_order"}],
    }
    with patch(URLOPEN, return_value=_http(standby_body)):
        heartbeat = connector.push_minimal_heartbeat()
    assert connector.runner_standby is True
    assert connector.executable_commands(heartbeat) == []
    assert connector.heartbeat_interval_seconds(15) == (
        STANDBY_HEARTBEAT_INTERVAL_SECONDS
    )

    sequence_before = connector._minimal_webhook_sequence
    with patch(URLOPEN) as urlopen:
        skipped_event = connector.push_minimal_flat_event(
            {"event_type": "order.upsert", "order_id": "o-1"}
        )
        skipped_snapshot = connector.push_minimal_snapshot({"accounts": []})
    urlopen.assert_not_called()
    assert skipped_event.status_code == 204
    assert skipped_snapshot.status_code == 204
    assert connector._minimal_webhook_sequence == sequence_before

    active_body = {
        "runner": "active",
        "pending_commands": [{"command_id": "c2", "kind": "place_order"}],
    }
    with patch(URLOPEN, return_value=_http(active_body)):
        heartbeat = connector.push_minimal_heartbeat()
    assert connector.runner_standby is False
    assert connector.heartbeat_interval_seconds(15) == 15
    assert [
        c["command_id"] for c in connector.executable_commands(heartbeat)
    ] == ["c2"]


def test_response_without_runner_field_keeps_ea_active() -> None:
    connector = _connector()
    with patch(URLOPEN, return_value=_http({"pending_commands": []})):
        connector.push_minimal_heartbeat()
    assert connector.runner_standby is False


# ---- MQL static contract (no MetaEditor on CI) ------------------------------

LEGACY = {
    "mt4": REF / "mt4/MT4ConnectorEA.mq4",
    "mt5": REF / "mt5/MT5ConnectorEA.mq5",
}
SYNC = {
    "mt4": REF / "mt4/FinaticMT4SyncEA.mq4",
    "mt5": REF / "mt5/FinaticMT5SyncEA.mq5",
}
CORE = REF / "mt5/FinaticSyncCore.mqh"


@pytest.mark.parametrize("platform", ["mt4", "mt5"])
def test_legacy_ea_runner_token_and_standby(platform: str) -> None:
    source = LEGACY[platform].read_text(encoding="utf-8")
    # White-label release source: neutral input name.
    assert 'input string RunnerToken = "";' in source
    assert 'wireHeaderPrefix() + "Runner-Token: " + RunnerToken' in source
    assert (
        'connectorExtractJsonStringField(responseText, "runner") == "standby"'
        in source
    )
    assert (
        source.count("connectorUpdateRunnerRole(") == 3
    )  # def + 2 success paths
    drain = source.split("void connectorDrainPendingCommands(", 1)[1]
    assert drain.split("\n", 3)[2].strip() == "if(g_runnerStandby)"
    post = source.split("string connectorPostMinimalRoute(", 1)[1]
    assert re.search(
        r'if\(g_runnerStandby && \(routeSuffix == "events" \|\| routeSuffix == "snapshot"\)\)',
        post.split("\n", 4)[2],
    )
    assert "CONNECTOR_STANDBY_HEARTBEAT_SECONDS 60" in source
    assert "on standby" in source


def test_sync_core_runner_token_and_standby() -> None:
    core = CORE.read_text(encoding="utf-8")
    assert core == (REF / "mt4/FinaticSyncCore.mqh").read_text(encoding="utf-8")
    assert (
        'httpHeaders += "X-Finatic-Runner-Token: " + FinaticRunnerToken' in core
    )
    assert 'finaticExtractJsonStringField(body, "runner") == "standby"' in core
    assert "!g_runnerStandby && finaticSnapshotDue()" in core
    assert "if(!g_runnerStandby) // standby: never execute commands" in core
    enqueue = core.split("bool finaticOutboxEnqueue(", 1)[1]
    assert enqueue.split("\n", 3)[2].strip() == "if(g_runnerStandby)"
    for path in SYNC.values():
        assert 'input string FinaticRunnerToken = "";' in path.read_text(
            encoding="utf-8"
        )
