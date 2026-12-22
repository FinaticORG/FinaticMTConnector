"""Unit tests for MT EA payload contract helpers."""

from __future__ import annotations

from finatic_mt_connector.ea_reference.payload_contract import (
    STANDBY_SKIPPED_ROUTES,
    _default_account_row,
    default_snapshot_payload,
    flatten_event_record_for_webhook,
    tick_batch,
    tick_request_from_response,
    tick_row,
)


def test_default_snapshot_includes_accounts() -> None:
    snap = default_snapshot_payload()
    assert "accounts" in snap
    assert len(snap["accounts"]) >= 1
    assert snap["accounts"][0]["login"] == "1001"


def test_flatten_event_record_for_webhook() -> None:
    flat = flatten_event_record_for_webhook(
        {
            "event_type": "balance.upsert",
            "payload": {"login": "9", "balance": 1.0},
        }
    )
    assert flat["event_type"] == "balance.upsert"
    assert flat["login"] == "9"
    assert flat["balance"] == 1.0


def test_account_row_carries_trade_allowed_only_when_known() -> None:
    unknown = _default_account_row(login="1", currency="USD", balance=1.0)
    assert "trade_allowed" not in unknown
    investor = _default_account_row(
        login="1", currency="USD", balance=1.0, trade_allowed=False
    )
    assert investor["trade_allowed"] is False


def test_tick_row_leaves_unknown_prices_out_never_zero() -> None:
    row = tick_row(
        "EURUSD", bid=1.1, ask=0.0, last=None, time_msc=1766419200123
    )
    assert row == {"symbol": "EURUSD", "bid": "1.1", "time_msc": 1766419200123}
    assert tick_row("EURUSD") == {"symbol": "EURUSD"}


def test_tick_batch_keeps_the_last_row_per_symbol_and_caps_the_symbols() -> (
    None
):
    rows = [tick_row("EURUSD", bid=1.1), tick_row("EURUSD", bid=1.2)]
    assert tick_batch(rows, server_offset_s=7200) == {
        "ticks": [{"symbol": "EURUSD", "bid": "1.2"}],
        "server_offset_s": 7200,
    }
    assert "server_offset_s" not in tick_batch(rows)
    many = [tick_row(f"S{i}", bid=1.0) for i in range(40)]
    assert len(tick_batch(many)["ticks"]) == 24


def test_ticks_are_sent_only_when_the_server_asks() -> None:
    assert tick_request_from_response({"runner": "active"}) is None
    assert tick_request_from_response({"market_data": {"ticks": False}}) is None
    assert tick_request_from_response({"market_data": {"ticks": "yes"}}) is None
    assert tick_request_from_response(None) is None
    asked = tick_request_from_response(
        {
            "market_data": {
                "ticks": True,
                "interval_ms": 10,
                "watch": ["EURUSD", "EURUSD", 5],
            }
        }
    )
    assert asked == {"interval_ms": 250, "watch": ["EURUSD"]}
    assert tick_request_from_response({"market_data": {"ticks": True}}) == {
        "interval_ms": 1000,
        "watch": [],
    }


def test_a_standby_ea_sends_no_ticks() -> None:
    assert "ticks" in STANDBY_SKIPPED_ROUTES
