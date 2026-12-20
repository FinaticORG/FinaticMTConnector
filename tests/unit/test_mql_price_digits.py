"""Prices keep the symbol's own digits, never fewer than five (MT-20)."""

from pathlib import Path

import pytest
from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

COMMON = "#include <algorithm>\nint MathMax(int a, int b) { return std::max(a, b); }\n"

MOCK = {
    "mt5": COMMON + "#define SYMBOL_DIGITS 1\n"
    'long SymbolInfoInteger(string s, int) { return s == "BTCUSD" ? 8 : s == "US30" ? 1 : 5; }\n',
    "mt4": COMMON + "#define MODE_DIGITS 1\n"
    'double MarketInfo(string s, int) { return s == "BTCUSD" ? 8 : s == "US30" ? 1 : 5; }\n',
}

HARNESS = r"""
int main()
  {
   std::cout << connectorPriceText("EURUSD", 1.08123456) << "\n";
   std::cout << connectorPriceText("BTCUSD", 0.00001234) << "\n";
   std::cout << connectorPriceText("US30", 39000.5) << "\n";
   std::cout << connectorPriceText("", 1.123456789) << "\n";
   return 0;
  }
"""


@pytest.mark.parametrize("platform", ["mt5", "mt4"])
def test_prices_use_symbol_digits_with_a_five_decimal_floor(
    platform: str, tmp_path: Path
) -> None:
    source = (MT5 if platform == "mt5" else MT4).read_text()
    out = build_and_run(
        tmp_path,
        source=source,
        roots=["connectorPriceText"],
        stub=set(),
        extra_globals=MOCK[platform],
        harness=HARNESS,
    ).splitlines()
    assert out == [
        "1.08123",  # 5-digit FX: unchanged from before
        "0.00001234",  # 8-digit crypto: no longer rounded to 0.00000
        "39000.50000",  # 1-digit index keeps the old 5 decimals
        "1.12345679",  # unknown symbol keeps eight decimals
    ]


@pytest.mark.parametrize("path", [MT5, MT4])
def test_no_fixed_five_decimal_price_fields_remain(path: Path) -> None:
    text = path.read_text()
    assert ", 5)" not in "".join(
        line for line in text.split("\n") if "DoubleToString(" in line
    )
