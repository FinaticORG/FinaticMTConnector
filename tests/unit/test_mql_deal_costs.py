"""Both EAs send the broker's commission, swap and fee with every deal (MT-06)."""

import json
from pathlib import Path

import pytest
from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

MT5_MOCK = r"""
#define DEAL_COMMISSION 1
#define DEAL_SWAP 2
#define DEAL_FEE 3
#define DEAL_ENTRY 4
#define DEAL_MAGIC 5
#define DEAL_ENTRY_IN 0
#define DEAL_ENTRY_OUT 1
#define DEAL_ENTRY_INOUT 2
#define DEAL_ENTRY_OUT_BY 3
bool dealKnown = true;
long entryKind = 0;
bool HistoryDealSelect(unsigned long) { return dealKnown; }
double HistoryDealGetDouble(unsigned long, int prop)
  { return prop == DEAL_COMMISSION ? -3.5 : prop == DEAL_SWAP ? -0.25 : prop == DEAL_FEE ? -0.07 : 0.0; }
long HistoryDealGetInteger(unsigned long, int prop) { return prop == DEAL_ENTRY ? entryKind : 26071201; }
"""

MT5_HARNESS = r"""
int main()
  {
   for (long kind = 0; kind < 4; kind++)
     { entryKind = kind; std::cout << "{\"deal_id\":\"9\"" << connectorDealCostFieldsJson(9) << "}\n"; }
   dealKnown = false;
   std::cout << "{\"deal_id\":\"9\"" << connectorDealCostFieldsJson(9) << "}\n";
   return 0;
  }
"""

MT4_MOCK = r"""
double OrderCommission() { return -7.0; }
double OrderSwap() { return -1.25; }
double OrderOpenPrice() { return 1.08123; }
"""

MT4_HARNESS = r"""
int main()
  { std::cout << "{\"order_id\":\"9\"" << connectorMt4TradeCostFieldsJson() << "}\n"; return 0; }
"""


def test_mt5_deal_rows_carry_commission_swap_fee_entry_and_magic(
    tmp_path: Path,
) -> None:
    out = build_and_run(
        tmp_path,
        source=MT5.read_text(),
        roots=["connectorDealCostFieldsJson"],
        stub=set(),
        extra_globals=MT5_MOCK,
        harness=MT5_HARNESS,
    ).splitlines()
    rows = [json.loads(line) for line in out]
    assert [r["entry"] for r in rows[:4]] == ["in", "out", "inout", "out_by"]
    first = rows[0]
    assert first["commission"] == -3.5
    assert first["swap"] == -0.25
    assert first["fee"] == -0.07
    assert first["magic"] == 26071201
    # A deal the history cannot read yet sends no charges at all (never a false 0).
    assert rows[4] == {"deal_id": "9"}


def test_mt4_history_rows_carry_commission_swap_and_open_price(
    tmp_path: Path,
) -> None:
    out = build_and_run(
        tmp_path,
        source=MT4.read_text(),
        roots=["connectorMt4TradeCostFieldsJson"],
        stub=set(),
        extra_globals=MT4_MOCK,
        harness=MT4_HARNESS,
    )
    row = json.loads(out)
    assert row["commission"] == -7.0
    assert row["swap"] == -1.25
    assert row["open_price"] == pytest.approx(1.08123)


@pytest.mark.parametrize("path", [MT5, MT4])
def test_every_deal_or_history_row_builder_adds_the_costs(path: Path) -> None:
    source = path.read_text()
    if path == MT5:
        # live fill event + the two history deal builders
        assert source.count("connectorDealCostFieldsJson(") == 4  # def + 3 uses
        assert (
            source.count(
                '",\\"position_id\\":\\"" + IntegerToString((long)Hist'
            )
            == 2
        )
    else:
        assert (
            source.count("connectorMt4TradeCostFieldsJson()") == 3
        )  # def + 2 uses
