"""Snapshot accounts[].trade_allowed: the terminal's own answer, never a guess.

ACCOUNT_TRADE_ALLOWED is false for an investor (read-only) password. A disconnected terminal answers false for
everything, so the field is left out then: Finatic reads a missing field as unknown, not as read-only.
"""

from pathlib import Path

import pytest
from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

# The shim's AccountInfoInteger returns g_accountLogin for any property: here that stands for the
# ACCOUNT_TRADE_ALLOWED answer (non-zero = trading allowed).
MOCK = {
    "mt5": "#define TERMINAL_CONNECTED 1\n#define ACCOUNT_TRADE_ALLOWED 99\nint g_connected = 1;\n"
    "long TerminalInfoInteger(int) { return g_connected; }\n",
    "mt4": "#define ACCOUNT_TRADE_ALLOWED 99\nint g_connected = 1;\nbool IsConnected() { return g_connected != 0; }\n",
}

HARNESS = r"""
int main()
  {
   g_accountLogin = 1;
   std::cout << "allowed:" << connectorAccountTradeAllowedJson() << "\n";
   g_accountLogin = 0;
   std::cout << "investor:" << connectorAccountTradeAllowedJson() << "\n";
   g_connected = 0;
   std::cout << "offline:" << connectorAccountTradeAllowedJson() << "\n";
   return 0;
  }
"""


@pytest.mark.parametrize("platform", ["mt5", "mt4"])
def test_trade_allowed_is_the_terminals_answer_and_absent_when_offline(
    platform: str, tmp_path: Path
) -> None:
    source = (MT5 if platform == "mt5" else MT4).read_text()
    out = dict(
        line.split(":", 1)
        for line in build_and_run(
            tmp_path,
            source=source,
            roots=["connectorAccountTradeAllowedJson"],
            stub=set(),
            extra_globals=MOCK[platform],
            harness=HARNESS,
        ).splitlines()
    )
    assert out["allowed"] == ',"trade_allowed":true'
    assert out["investor"] == ',"trade_allowed":false'
    assert out["offline"] == ""


@pytest.mark.parametrize("path", [MT5, MT4])
def test_snapshot_account_row_carries_the_field(path: Path) -> None:
    text = path.read_text()
    body = text[text.index("string connectorBuildSnapshotInnerPayload()") :]
    body = body[: body.index("\n  }\n")]
    assert "connectorAccountTradeAllowedJson()" in body
