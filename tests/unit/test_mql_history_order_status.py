"""MT5 history orders carry their real terminal state, never a blanket "filled" (COV20-83)."""

from pathlib import Path

from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"

MOCK = (
    "#define ORDER_STATE_CANCELED 1\n#define ORDER_STATE_PARTIAL 2\n"
    "#define ORDER_STATE_FILLED 3\n#define ORDER_STATE_REJECTED 4\n"
    "#define ORDER_STATE_EXPIRED 5\n"
)
HARNESS = r"""
int main()
  {
   for(int s = 1; s <= 5; s++)
      std::cout << connectorMt5TerminalOrderStatus(s) << "\n";
   return 0;
  }
"""


def test_terminal_state_names(tmp_path: Path) -> None:
    out = build_and_run(
        tmp_path,
        source=MT5.read_text(),
        roots=["connectorMt5TerminalOrderStatus"],
        stub=set(),
        extra_globals=MOCK,
        harness=HARNESS,
    ).splitlines()
    assert out == [
        "cancelled",
        "partially_filled",
        "filled",
        "rejected",
        "expired",
    ]


def test_history_pages_never_hardcode_filled() -> None:
    text = MT5.read_text()
    assert '\\"status\\":\\"filled\\"' not in text
    assert (
        text.count("connectorMt5TerminalOrderStatus(HistoryOrderGetInteger")
        == 2
    )
