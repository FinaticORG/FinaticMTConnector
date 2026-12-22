"""Canonical MT connector payload field names for EAs and integration tests.

These shapes align with FinaticCore stream adapters and
``mt_stream_integration_persistence``. Deployed Background webhooks expect
``event_type`` and MT fields at the top level of ``payload`` (not nested under
``events[]``). Reference signed envelopes may batch records; flatten before
POSTing to ``/events`` or rely on Background expansion via
``expand_ingress_event_payloads``.

**Connection vs account:** one broker login maps to one ``user_broker_connection``.
The snapshot ``accounts[]`` array may contain **multiple trading accounts** (each
``login`` becomes one ``integration.accounts`` row under that connection).

**Paper vs live:** each account row carries ``trade_mode`` (``demo``, ``contest``
or ``real``, from ``ACCOUNT_TRADE_MODE``) and ``server`` (``ACCOUNT_SERVER``).
Core stores ``demo`` and ``contest`` accounts as paper (EA v1.0.4+).

**Read-only logins:** each account row may carry ``trade_allowed`` (``true`` or ``false``), the terminal's own answer
(``ACCOUNT_TRADE_ALLOWED``; false for an investor password). Core stores it as ``integration.accounts.trading_allowed``
and refuses orders on ``false``. A missing field means unknown (a disconnected terminal, or an older EA), never read-only.
"""

from __future__ import annotations

from typing import Any

# Single runner (hosted MT coverage v2). A Finatic-hosted terminal sends its runner
# token in this header; the customer's own EA sends no token. Every ingest and
# /sync response carries ``runner``: ``active`` or ``standby``. A standby EA
# executes no commands, sends no events or snapshots, and keeps a slow heartbeat
# so it resumes by itself when the server answers ``active`` again. A response
# without the field (older server) means active.
RUNNER_TOKEN_HEADER = "X-Finatic-Runner-Token"
RUNNER_FIELD = "runner"
RUNNER_ACTIVE = "active"
RUNNER_STANDBY = "standby"
STANDBY_HEARTBEAT_INTERVAL_SECONDS = 60
STANDBY_SKIPPED_ROUTES = frozenset({"events", "snapshot", "ticks"})


def runner_role_from_response(response_body: Any) -> str:
    """Return ``standby`` only when the server says so; anything else is active."""
    if (
        isinstance(response_body, dict)
        and response_body.get(RUNNER_FIELD) == RUNNER_STANDBY
    ):
        return RUNNER_STANDBY
    return RUNNER_ACTIVE


# Live ticks (the EA release with tick support). The server asks for them in the heartbeat answer's ``market_data``
# block; an EA never sends ticks unasked, and an older EA ignores the block. A batch goes to the ``ticks`` route.
MARKET_DATA_FIELD = "market_data"
TICKS_ROUTE = "ticks"
TICK_INTERVAL_MIN_MS = 250
TICK_INTERVAL_MAX_MS = 5000
TICK_MAX_SYMBOLS = 24


def tick_row(
    symbol: str,
    *,
    bid: float | None = None,
    ask: float | None = None,
    last: float | None = None,
    time_msc: int | None = None,
) -> dict[str, Any]:
    """One tick row. A price that is not known (or not positive) is left out, never sent as 0."""
    row: dict[str, Any] = {"symbol": symbol}
    for name, value in (("bid", bid), ("ask", ask), ("last", last)):
        if value is not None and value > 0:
            row[name] = str(value)
    if time_msc is not None and time_msc > 0:
        row["time_msc"] = time_msc
    return row


def tick_batch(
    rows: list[dict[str, Any]], *, server_offset_s: int | None = None
) -> dict[str, Any]:
    """The ``ticks`` route payload: at most one row per symbol, ``TICK_MAX_SYMBOLS`` rows."""
    latest = {row["symbol"]: row for row in rows}
    batch: dict[str, Any] = {"ticks": list(latest.values())[:TICK_MAX_SYMBOLS]}
    if server_offset_s is not None:
        # Trade-server time minus UTC; without it the server cannot tell the tick's UTC time.
        batch["server_offset_s"] = server_offset_s
    return batch


def tick_request_from_response(response_body: Any) -> dict[str, Any] | None:
    """The ``market_data`` ask of an ingest answer, or ``None`` (no ticks: the default)."""
    block = (
        response_body.get(MARKET_DATA_FIELD)
        if isinstance(response_body, dict)
        else None
    )
    if not isinstance(block, dict) or block.get("ticks") is not True:
        return None
    interval = block.get("interval_ms")
    if isinstance(interval, bool) or not isinstance(interval, int):
        interval = 1000
    watch = block.get("watch")
    names = (
        [w for w in watch if isinstance(w, str)]
        if isinstance(watch, list)
        else []
    )
    return {
        "interval_ms": min(
            max(interval, TICK_INTERVAL_MIN_MS), TICK_INTERVAL_MAX_MS
        ),
        "watch": list(dict.fromkeys(names))[:TICK_MAX_SYMBOLS],
    }


def _default_account_row(
    *,
    login: str,
    currency: str,
    balance: float,
    server: str = "Finatic-Demo",
    trade_mode: str = "demo",
    trade_allowed: bool | None = None,
) -> dict[str, Any]:
    row: dict[str, Any] = {
        "login": login,
        "server": server,
        "trade_mode": trade_mode,
        "currency": currency,
        "balance": balance,
        "equity": balance,
        "free_margin": balance,
        "margin": 0.0,
    }
    if trade_allowed is not None:
        # Unknown is left out, never sent as false.
        row["trade_allowed"] = trade_allowed
    return row


def default_snapshot_payload() -> dict[str, Any]:
    """Minimal snapshot bootstrap shape including accounts for persistence."""
    return {
        "accounts": [
            _default_account_row(login="1001", currency="USD", balance=10_000.0)
        ],
        "positions": [],
        "orders": [],
        "balances": [],
    }


def multi_account_snapshot_payload() -> dict[str, Any]:
    """Snapshot with two trading accounts under one broker connection."""
    return {
        "accounts": [
            _default_account_row(
                login="1001", currency="USD", balance=10_000.0
            ),
            _default_account_row(login="2002", currency="EUR", balance=5_000.0),
        ],
        "positions": [],
        "orders": [],
        "balances": [],
    }


def flatten_event_record_for_webhook(
    event_record: dict[str, Any],
) -> dict[str, Any]:
    """Merge nested event record into flat webhook ``payload`` for ``/events``."""
    event_type = event_record.get("event_type")
    nested = event_record.get("payload")
    flat: dict[str, Any] = {}
    if isinstance(nested, dict):
        flat.update(nested)
    if event_type is not None:
        flat["event_type"] = str(event_type)
    for key in ("event_id", "source_timestamp"):
        if key in event_record and key not in flat:
            flat[key] = event_record[key]
    return flat
