"""Pending-order rows keep stop_price for stop triggers only; modify keeps expiry (COV20-82, COV20-175)."""

from pathlib import Path

import pytest
from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

COMMON = (
    "#include <algorithm>\nint MathMax(int a, int b) { return std::max(a, b); }\n"
    "inline string ShortToString(ushort c) { return string(1, (char)c); }\n"
    "inline string StringFormat(const char *f, int v) { char b[32]; snprintf(b, sizeof(b), f, v); return b; }\n"
)
MOCK = {
    "mt5": COMMON + "#define SYMBOL_DIGITS 1\n"
    "long SymbolInfoInteger(string, int) { return 5; }\n",
    "mt4": COMMON + "#define MODE_DIGITS 1\n"
    "double MarketInfo(string, int) { return 5; }\n",
}

HARNESS = r"""
int main()
  {
   // buy limit at 1.10 with SL 1.09 / TP 1.12
   std::cout << connectorPendingOrderPricesJson("EURUSD", false, 1.10, 0.0, 1.09, 1.12) << "\n";
   // buy stop at 1.10 with SL 1.09
   std::cout << connectorPendingOrderPricesJson("EURUSD", true, 1.10, 0.0, 1.09, 0.0) << "\n";
   // stop-limit: trigger 1.10, limit 1.095
   std::cout << connectorPendingOrderPricesJson("EURUSD", true, 1.10, 1.095, 0.0, 0.0) << "\n";
   std::cout << connectorJsonEscape("a\nb\t\"c\"\\") << "\n";
   return 0;
  }
"""


@pytest.mark.parametrize("platform", ["mt5", "mt4"])
def test_stop_price_is_the_trigger_never_the_stop_loss(
    platform: str, tmp_path: Path
) -> None:
    source = (MT5 if platform == "mt5" else MT4).read_text()
    out = build_and_run(
        tmp_path,
        source=source,
        roots=["connectorPendingOrderPricesJson", "connectorJsonEscape"],
        stub=set(),
        extra_globals=MOCK[platform],
        harness=HARNESS,
    ).splitlines()
    assert out[0] == (
        '"limit_price":1.10000,"stop_price":0.00000,'
        '"stop_loss":1.09000,"take_profit":1.12000'
    )
    assert out[1] == (
        '"limit_price":0.00000,"stop_price":1.10000,'
        '"stop_loss":1.09000,"take_profit":0.00000'
    )
    assert out[2] == (
        '"limit_price":1.09500,"stop_price":1.10000,'
        '"stop_loss":0.00000,"take_profit":0.00000'
    )
    assert out[3] == 'a\\u000ab\\u0009\\"c\\"\\\\'


@pytest.mark.parametrize("path", [MT5, MT4])
def test_snapshot_rows_never_use_stop_loss_as_stop_price(path: Path) -> None:
    text = path.read_text()
    body = text[text.index("string connectorBuildSnapshotInnerPayload()") :]
    body = body[: body.index("\n  }\n")]
    assert '\\"stop_price\\":' not in body
    assert "connectorPendingOrderPricesJson(" in body


def test_mt4_modify_keeps_expiration_and_refuses_volume_change() -> None:
    text = MT4.read_text()
    body = text[text.index("void connectorExecuteModifyOrderCommand(") :]
    body = body[: body.index("\n  }\n")]
    assert "OrderExpiration(), CLR_NONE" in body
    assert "MT4 cannot change the volume of an order" in body


def test_mt5_pending_modify_keeps_time_in_force_and_expiration() -> None:
    text = MT5.read_text()
    body = text[text.index("void connectorExecuteModifyOrderCommand(") :]
    body = body[: body.index("\n  }\n")]
    assert (
        "tradeRequest.type_time = (ENUM_ORDER_TYPE_TIME)OrderGetInteger(ORDER_TYPE_TIME)"
        in body
    )
    assert (
        "tradeRequest.expiration = (datetime)OrderGetInteger(ORDER_TIME_EXPIRATION)"
        in body
    )
