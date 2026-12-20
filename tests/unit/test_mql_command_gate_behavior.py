"""Run the real EA command-gate functions (expiry, and later replay/account) as C++."""

from pathlib import Path

import pytest

from tests.unit.mql_extract import REF, build_and_run

EAS = {
    "mt5": REF / "mt5/MT5ConnectorEA.mq5",
    "mt4": REF / "mt4/MT4ConnectorEA.mq4",
}

PRELUDE = (
    r"""
struct Post { string id; bool accepted; string comment; };
std::vector<Post> posts;
void connectorPostCommandResultDetailed(string id, bool accepted, long ticket, long retcode,
                                        string comment, string extra = "")
  { posts.push_back({id, accepted, comment}); }

int failures = 0;
void check(bool ok, const char *what) { if (!ok) { failures++; std::cout << "FAIL " << what << "\n"; } }
"""
    + "\n"
)
HARNESS = r"""
string cmd(string kind, string id, string expires, string payload = "{}")
  {
   string e = expires.empty() ? "" : "\"expires_at_ms\":" + expires + ",";
   return "{\"command_id\":\"" + id + "\"," + e + "\"kind\":\"" + kind + "\",\"payload\":" + payload + "}";
  }

int main()
  {
   g_nowGmt = 1000;  // 1,000,000 ms
   // not expired: runs
   check(!connectorOrderCommandRefused("place_order", cmd("place_order", "a", "1000500")), "future deadline runs");
   check(posts.empty(), "no post when running");
   // expired: refused for every order kind, no trade call, failed result
   for (string kind : {"place_order", "close_position", "cancel_order", "modify_order"})
     {
      posts.clear();
      check(connectorOrderCommandRefused(kind, cmd(kind, "b", "999999")), "expired refused");
      check(posts.size() == 1 && !posts[0].accepted && posts[0].comment == "command expired" && posts[0].id == "b", "expired result");
     }
   // exactly at the deadline is still valid; one ms later is not
   posts.clear();
   check(!connectorOrderCommandRefused("place_order", cmd("place_order", "c", "1000000")), "at deadline runs");
   check(connectorOrderCommandRefused("place_order", cmd("place_order", "d", "999999")), "1ms late refused");
   // no deadline (older Core): runs as before
   posts.clear();
   check(!connectorOrderCommandRefused("place_order", cmd("place_order", "e", "")), "no deadline runs");
   // non-order kinds are never gated
   check(!connectorOrderCommandRefused("sync_history", cmd("sync_history", "f", "1")), "sync_history not gated");
   check(!connectorOrderCommandRefused("get_bars", cmd("get_bars", "g", "1")), "get_bars not gated");
   // the deadline inside the payload text must not be mistaken for the envelope's
   posts.clear();
   check(!connectorOrderCommandRefused("place_order",
         "{\"command_id\":\"h\",\"expires_at_ms\":1000500,\"kind\":\"place_order\",\"payload\":{\"x\":1}}"), "envelope deadline");
   std::cout << (failures ? "FAILED" : "OK") << "\n";
   return failures ? 1 : 0;
  }
"""


@pytest.mark.parametrize("platform", sorted(EAS))
def test_expired_commands_are_refused_before_any_trade_call(
    platform: str, tmp_path: Path
) -> None:
    out = build_and_run(
        tmp_path,
        source=EAS[platform].read_text(),
        roots=["connectorOrderCommandRefused"],
        stub={"connectorPostCommandResultDetailed"},
        harness=HARNESS,
        extra_globals=PRELUDE,
    )
    assert out.strip().endswith("OK"), out


@pytest.mark.parametrize("platform", sorted(EAS))
def test_dispatcher_gates_before_every_order_executor(platform: str) -> None:
    source = EAS[platform].read_text()
    drain = source[source.index("void connectorDrainPendingCommands(") :]
    gate = drain.index(
        "connectorOrderCommandRefused(commandKind, commandObject)"
    )
    for executor in (
        "connectorExecutePlaceOrderCommand(commandObject)",
        "connectorExecuteCancelOrderCommand(commandObject)",
        "connectorExecuteModifyOrderCommand(commandObject)",
    ):
        assert gate < drain.index(executor), executor
    if platform == "mt5":
        assert gate < drain.index(
            "connectorExecuteClosePositionCommand(commandObject)"
        )
