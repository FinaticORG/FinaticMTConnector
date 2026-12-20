"""Envelope kinds the reference connector posts (the route suffixes Background accepts)."""

from enum import StrEnum


class EnvelopeKind(StrEnum):
    EVENTS = "events"
    SNAPSHOT = "snapshot"
    HEARTBEAT = "heartbeat"
    COMMAND_RESULT = "command_result"
    REPLAY_REQUEST = "replay_request"
    SNAPSHOT_REQUEST = "snapshot_request"
    COMMAND = "command"
    WS_HANDSHAKE = "ws_handshake"
    WS_HANDSHAKE_ACK = "ws_handshake_ack"
