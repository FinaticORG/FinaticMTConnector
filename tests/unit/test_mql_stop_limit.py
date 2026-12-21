"""MT5 EA places and modifies stop-limit orders with the MqlTradeRequest fields the docs define."""

from pathlib import Path

EA = (
    Path(__file__).resolve().parents[2]
    / "src/finatic_mt_connector/ea_reference"
)
MT5 = (EA / "mt5/MT5ConnectorEA.mq5").read_text()
MT4 = (EA / "mt4/MT4ConnectorEA.mq4").read_text()


def test_mt5_maps_stop_limit_types() -> None:
    assert (
        "isBuy ? ORDER_TYPE_BUY_STOP_LIMIT : ORDER_TYPE_SELL_STOP_LIMIT" in MT5
    )
    assert 'orderTypeValue == "stop_limit"' in MT5


def test_mt5_stop_limit_uses_price_as_trigger_and_stoplimit_as_limit() -> None:
    assert (
        "tradeRequest.stoplimit = connectorNormalizeMt5Price(symbolValue, limitPrice)"
        in MT5
    )
    assert "tradeRequest.stoplimit = nextStopLimit;" in MT5


def test_mt4_has_no_stop_limit_order_path() -> None:
    assert "ORDER_TYPE_BUY_STOP_LIMIT" not in MT4
    assert 'orderTypeValue == "stop_limit"' not in MT4
