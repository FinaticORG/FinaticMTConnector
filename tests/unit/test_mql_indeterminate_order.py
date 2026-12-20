"""A place-order whose outcome is unknown is looked up, not reported as a failure (COV20-81); MT4 signs UTF-8 (COV20-205)."""

from pathlib import Path

import pytest
from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

MT5_GLOBALS = "#define TRADE_RETCODE_TIMEOUT 10012\n#define TRADE_RETCODE_CONNECTION 10031\n"

HARNESS_MT4 = r"""
int main()
  {
   int codes[] = {0, 4, 128, 129, 136, 141, 142, 143, 146};
   for(int i = 0; i < 9; i++)
      std::cout << codes[i] << "=" << connectorIsIndeterminateOrderError(codes[i]) << "\n";
   return 0;
  }
"""

HARNESS_MT5 = r"""
int main()
  {
   unsigned codes[] = {10004, 10006, 10009, 10012, 10013, 10018, 10031, 10030};
   for(int i = 0; i < 8; i++)
      std::cout << codes[i] << "=" << connectorIsIndeterminateTradeRetcode(codes[i]) << "\n";
   return 0;
  }
"""


def test_mt4_only_timeout_queued_and_accepted_are_indeterminate(
    tmp_path: Path,
) -> None:
    out = build_and_run(
        tmp_path,
        source=MT4.read_text(),
        roots=["connectorIsIndeterminateOrderError"],
        stub=set(),
        harness=HARNESS_MT4,
    ).split()
    assert out == [
        "0=0",
        "4=0",
        "128=1",
        "129=0",
        "136=0",
        "141=0",
        "142=1",
        "143=1",
        "146=0",
    ]


def test_mt5_only_timeout_and_no_connection_are_indeterminate(
    tmp_path: Path,
) -> None:
    out = build_and_run(
        tmp_path,
        source=MT5.read_text(),
        roots=["connectorIsIndeterminateTradeRetcode"],
        stub=set(),
        extra_globals=MT5_GLOBALS,
        harness=HARNESS_MT5,
    ).split()
    assert out == [
        "10004=0",
        "10006=0",
        "10009=0",
        "10012=1",
        "10013=0",
        "10018=0",
        "10031=1",
        "10030=0",
    ]


@pytest.mark.parametrize("path", [MT4, MT5])
def test_place_order_looks_in_the_order_pool_before_reporting_unknown(
    path: Path,
) -> None:
    text = path.read_text()
    place = text[text.index("void connectorExecutePlaceOrderCommand") :]
    place = place[: place.index("\n  }\n")]
    assert "connectorFindSentOrder(" in place
    assert '"indeterminate\\":true' in place
    assert "outcome unknown" in place


def test_mt4_encodes_signed_text_and_replies_as_utf8() -> None:
    text = MT4.read_text()
    calls = [
        line
        for line in text.split("\n")
        if "StringToCharArray(" in line or "CharArrayToString(" in line
    ]
    assert len(calls) == 4
    assert all("CP_UTF8" in line for line in calls), calls
