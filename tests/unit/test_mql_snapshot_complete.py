"""A snapshot claims completeness only when it can be trusted (MT-04, EA half)."""

from pathlib import Path

import pytest
from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

MOCK = {
    "mt5": "#define TERMINAL_CONNECTED 1\nint g_connected = 1;\n"
    "long TerminalInfoInteger(int) { return g_connected; }\n",
    "mt4": "int g_connected = 1;\nbool IsConnected() { return g_connected != 0; }\n",
}

HARNESS = r"""
int main()
  {
   std::cout << "ok:" << connectorSnapshotCompleteJson(true) << "\n";
   std::cout << "partial:" << connectorSnapshotCompleteJson(false) << "\n";
   g_connected = 0;
   std::cout << "offline:" << connectorSnapshotCompleteJson(true) << "\n";
   g_connected = 1;
   g_accountLogin = 0;
   std::cout << "nologin:" << connectorSnapshotCompleteJson(true) << "\n";
   return 0;
  }
"""


@pytest.mark.parametrize("platform", ["mt5", "mt4"])
def test_complete_only_when_connected_logged_in_and_lists_whole(
    platform: str, tmp_path: Path
) -> None:
    source = (MT5 if platform == "mt5" else MT4).read_text()
    out = dict(
        line.split(":", 1)
        for line in build_and_run(
            tmp_path,
            source=source,
            roots=["connectorSnapshotCompleteJson"],
            stub=set(),
            extra_globals=MOCK[platform],
            harness=HARNESS,
        ).splitlines()
    )
    assert out["ok"] == ',"snapshot_complete":true'
    assert out["partial"] == ""
    assert out["offline"] == ""
    assert out["nologin"] == ""


@pytest.mark.parametrize("path", [MT5, MT4])
def test_builder_marks_skipped_rows_and_changed_sets_incomplete(
    path: Path,
) -> None:
    text = path.read_text()
    body = text[text.index("string connectorBuildSnapshotInnerPayload()") :]
    body = body[: body.index("\n  }\n")]
    assert "ordersRead == orderCount" in body
    assert "connectorSnapshotCompleteJson(listsComplete)" in body
    assert "OrdersTotal() == orderCount" in body
