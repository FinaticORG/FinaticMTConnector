"""cancel_order reports whether the order is really gone, so no replacement follows an unconfirmed cancel."""

from pathlib import Path

import pytest
from mql_extract import REF, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

POST = r"""
int g_sleeps = 0;
void connectorPostCommandResultDetailed(string id, bool accepted, long ticket, long retcode, string comment, string extra = "")
  {
   std::cout << "POST accepted=" << accepted << " ticket=" << ticket << " retcode=" << retcode
             << " comment=" << comment << " extra=" << extra << "\n";
  }
string connectorExtractJsonStringField(string json, string field)
  {
   if(field == "command_id") return "cmd-1";
   if(field == "order_id") return g_orderIdText;
   return "";
  }
string connectorExtractJsonObjectField(string json, string field) { return "{}"; }
void Sleep(int ms) { g_sleeps++; }
"""

MT5_GLOBALS = (
    'string g_orderIdText = "501";\n'
    "int g_stillListedPolls = 0; bool g_removeOk = true; unsigned g_retcode = 10009;\n"
    "double g_initial = 1.0, g_current = 1.0;\n"
    "#define TRADE_ACTION_REMOVE 8\n#define TRADE_RETCODE_DONE 10009\n#define TRADE_RETCODE_PLACED 10008\n"
    "#define ORDER_VOLUME_INITIAL 1\n#define ORDER_VOLUME_CURRENT 2\n#define CONNECTOR_EA_MAGIC 7\n"
    "struct MqlTradeRequest { int action; ulong order; long magic; };\n"
    "struct MqlTradeResult { unsigned retcode; ulong order; string comment; };\n"
    "void ZeroMemory(MqlTradeRequest &r) { r = MqlTradeRequest(); }\n"
    "void ZeroMemory(MqlTradeResult &r) { r = MqlTradeResult(); }\n"
    "void ResetLastError() {}\nunsigned GetLastError() { return 4; }\n"
    'bool OrderSend(MqlTradeRequest &q, MqlTradeResult &r) { r.retcode = g_retcode; r.comment = "Done"; return g_removeOk; }\n'
    "bool OrderSelect(ulong ticket) { if(g_stillListedPolls > 0) { g_stillListedPolls--; return true; } return false; }\n"
    "double OrderGetDouble(int p) { return p == ORDER_VOLUME_INITIAL ? g_initial : g_current; }\n"
    + POST
)

HARNESS5 = r"""
int main()
  {
   g_initial = 2.0; g_current = 0.5; g_stillListedPolls = 1;   // listed before the remove, gone after
   connectorExecuteCancelOrderCommand("{}");
   g_initial = 1.0; g_current = 1.0; g_stillListedPolls = 1000; // never leaves the list
   connectorExecuteCancelOrderCommand("{}");
   std::cout << "sleeps=" << g_sleeps << "\n";
   g_removeOk = false; g_retcode = 10013;                        // server refuses
   connectorExecuteCancelOrderCommand("{}");
   g_orderIdText = "";
   connectorExecuteCancelOrderCommand("{}");
   return 0;
  }
"""


def test_mt5_cancel_reports_confirmation_fill_and_unknown(
    tmp_path: Path,
) -> None:
    out = build_and_run(
        tmp_path,
        source=MT5.read_text(),
        roots=["connectorExecuteCancelOrderCommand"],
        stub={
            "connectorPostCommandResultDetailed",
            "connectorExtractJsonStringField",
            "connectorExtractJsonObjectField",
        },
        extra_globals=MT5_GLOBALS,
        harness=HARNESS5,
    ).splitlines()
    assert out[0] == (
        "POST accepted=1 ticket=501 retcode=10009 comment=Done "
        'extra=,"cancel_confirmed":true,"filled_quantity":1.50000000'
    )
    assert out[1] == (
        "POST accepted=0 ticket=501 retcode=10009 "
        "comment=cancel sent but the order is still listed: outcome unknown "
        'extra=,"indeterminate":true,"cancel_confirmed":false,"filled_quantity":0.00000000'
    )
    assert out[2] == "sleeps=10"
    # A refusal by the trade server stays a plain rejection (no confirmation field).
    assert out[3].startswith("POST accepted=0 ticket=501 retcode=10013")
    assert "cancel_confirmed" not in out[3]
    assert out[4].startswith("POST accepted=0 ticket=0")
    assert "order_id required" in out[4]


MT4_GLOBALS = (
    'string g_orderIdText = "77";\n'
    "int g_stillPendingPolls = 0; bool g_deleteOk = true; bool g_selectable = true;\n"
    "#define SELECT_BY_TICKET 1\n"
    "bool OrderSelect(int t, int mode) { return g_selectable; }\n"
    "long OrderCloseTime() { if(g_stillPendingPolls > 0) { g_stillPendingPolls--; return 0; } return 5; }\n"
    "bool OrderDelete(int t) { return g_deleteOk; }\n"
    "void ResetLastError() {}\nint GetLastError() { return 4; }\n" + POST
)

HARNESS4 = r"""
int main()
  {
   connectorExecuteCancelOrderCommand("{}");                    // history copy with a close time
   g_stillPendingPolls = 1000;
   connectorExecuteCancelOrderCommand("{}");                    // still a live pending order
   g_stillPendingPolls = 0; g_deleteOk = false;
   connectorExecuteCancelOrderCommand("{}");                    // OrderDelete refused
   return 0;
  }
"""


def test_mt4_cancel_reports_confirmation_or_unknown(tmp_path: Path) -> None:
    out = build_and_run(
        tmp_path,
        source=MT4.read_text(),
        roots=["connectorExecuteCancelOrderCommand"],
        stub={
            "connectorPostCommandResultDetailed",
            "connectorExtractJsonStringField",
            "connectorExtractJsonObjectField",
        },
        extra_globals=MT4_GLOBALS,
        harness=HARNESS4,
    ).splitlines()
    assert (
        out[0]
        == 'POST accepted=1 ticket=77 retcode=0 comment=ok extra=,"cancel_confirmed":true'
    )
    assert out[1] == (
        "POST accepted=0 ticket=77 retcode=0 "
        "comment=cancel sent but the order is still listed: outcome unknown "
        'extra=,"indeterminate":true,"cancel_confirmed":false'
    )
    assert out[2].startswith(
        "POST accepted=0 ticket=77 retcode=4 comment=OrderDelete failed"
    )
    assert "cancel_confirmed" not in out[2]


@pytest.mark.parametrize("path", [MT4, MT5])
def test_cancel_never_posts_plain_success_without_confirmation(
    path: Path,
) -> None:
    text = path.read_text()
    body = text[text.index("void connectorExecuteCancelOrderCommand") :]
    body = body[: body.index("\n  }\n")]
    assert "CancelConfirmed(" in body
    assert body.count('"cancel_confirmed\\":true') == 1
