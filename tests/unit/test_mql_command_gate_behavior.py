"""Run the real EA command-gate functions (expiry, and later replay/account) as C++."""

from pathlib import Path

import pytest
from mql_extract import REF, between, build_and_run

EAS = {
    "mt5": REF / "mt5/MT5ConnectorEA.mq5",
    "mt4": REF / "mt4/MT4ConnectorEA.mq4",
}


def memory_globals(source: str) -> str:
    return between(
        source,
        "#define CONNECTOR_COMMAND_MEMORY_SLOTS",
        "int g_commandMemoryNext = 0;",
    )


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
        extra_globals=PRELUDE + memory_globals(EAS[platform].read_text()),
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


REPLAY_PRELUDE = r"""
std::vector<string> wire;
void connectorPostMinimalRoute(string route, string body) { wire.push_back(body); }
int failures = 0;
void check(bool ok, const char *what) { if (!ok) { failures++; std::cout << "FAIL " << what << "\n"; } }
"""

REPLAY_HARNESS = r"""
int main()
  {
   // a first outcome is remembered when it is posted
   connectorPostCommandResultDetailed("cmd-1", true, 77, 10009, "done", ",\"fill_price\":1.5");
   check(wire.size() == 1, "first post goes out");
   check(connectorFindCommandMemory("cmd-1") >= 0, "outcome remembered");
   // the same command id again: the stored outcome is re-posted, identical content, no new slot
   wire.clear();
   check(connectorReplayCommandResult("cmd-1"), "repeat is replayed");
   check(wire.size() == 1 && wire[0].find("\"accepted\":true") != string::npos
         && wire[0].find("\"ticket\":77") != string::npos
         && wire[0].find("\"fill_price\":1.5") != string::npos, "replay carries the original outcome");
   check(g_commandMemoryNext == 1, "replay does not take a second slot");
   // a failed outcome is replayed as failed, never re-executed
   connectorPostCommandResultDetailed("cmd-2", false, 0, 0, "invalid place payload");
   wire.clear();
   check(connectorReplayCommandResult("cmd-2") && wire[0].find("\"accepted\":false") != string::npos, "failure replayed");
   // an unseen id is not replayed
   wire.clear();
   check(!connectorReplayCommandResult("cmd-3") && wire.empty(), "unseen id executes");
   check(!connectorReplayCommandResult(""), "empty id never replays");
   // the gate replays before it does anything else, even for an expired repeat
   g_nowGmt = 5000;
   wire.clear();
   check(connectorOrderCommandRefused("place_order",
         "{\"command_id\":\"cmd-1\",\"expires_at_ms\":1,\"kind\":\"place_order\",\"payload\":{}}"), "gate handles repeat");
   check(wire.size() == 1 && wire[0].find("\"ticket\":77") != string::npos, "gate replays original, not 'expired'");
   // oldest entries are evicted after the ring wraps
   for (int i = 0; i < 205; i++) connectorPostCommandResultDetailed("w" + std::to_string(i), true, i + 1, 0, "ok");
   check(connectorFindCommandMemory("cmd-1") < 0, "old entry evicted");
   check(connectorFindCommandMemory("w204") >= 0, "newest kept");
   std::cout << (failures ? "FAILED" : "OK") << "\n";
   return failures ? 1 : 0;
  }
"""


@pytest.mark.parametrize("platform", sorted(EAS))
def test_repeated_command_id_is_replayed_not_reexecuted(
    platform: str, tmp_path: Path
) -> None:
    source = EAS[platform].read_text()
    out = build_and_run(
        tmp_path,
        source=source,
        roots=[
            "connectorOrderCommandRefused",
            "connectorPostCommandResultDetailed",
        ],
        stub={"connectorPostMinimalRoute"},
        extra_globals=REPLAY_PRELUDE
        + between(
            source,
            "#define CONNECTOR_COMMAND_MEMORY_SLOTS",
            "int g_commandMemoryNext = 0;",
        ),
        harness=REPLAY_HARNESS,
    )
    assert out.strip().endswith("OK"), out


TIF_HARNESS = {
    "mt5": r"""
int failures = 0;
void check(bool ok, const char *what) { if (!ok) { failures++; std::cout << "FAIL " << what << "\n"; } }
int main()
  {
   long both = SYMBOL_FILLING_FOK | SYMBOL_FILLING_IOC, iocOnly = SYMBOL_FILLING_IOC;
   double now = 1000;
   // honoured as asked
   check(connectorTifRefusal("", false, 0, now, both) == "", "empty is gtc");
   check(connectorTifRefusal("gtc", false, 0, now, both) == "", "gtc pending");
   check(connectorTifRefusal("day", false, 0, now, both) == "", "day pending (ORDER_TIME_DAY)");
   check(connectorTifRefusal("gtd", false, 2000, now, both) == "", "gtd future");
   // GTD must carry a future expiry; never rests without one
   check(connectorTifRefusal("gtd", false, 0, now, both) != "", "gtd without expiry refused");
   check(connectorTifRefusal("gtd", false, 999, now, both) != "", "gtd in the past refused");
   // IOC/FOK only for market orders on a symbol that allows the fill mode
   check(connectorTifRefusal("ioc", true, 0, now, iocOnly) == "", "ioc market allowed");
   check(connectorTifRefusal("fok", true, 0, now, iocOnly) != "", "fok market refused when symbol lacks it");
   check(connectorTifRefusal("fok", true, 0, now, both) == "", "fok market allowed");
   check(connectorTifRefusal("ioc", false, 0, now, both) != "", "ioc pending refused");
   check(connectorTifRefusal("fok", false, 0, now, both) != "", "fok pending refused");
   // anything unknown is refused, not coerced
   check(connectorTifRefusal("good_till_cancel", false, 0, now, both) == "unsupported time_in_force", "unknown refused");
   std::cout << (failures ? "FAILED" : "OK") << "\n";
   return failures ? 1 : 0;
  }
""",
    "mt4": r"""
int failures = 0;
void check(bool ok, const char *what) { if (!ok) { failures++; std::cout << "FAIL " << what << "\n"; } }
int main()
  {
   check(connectorTifRefusal("", false) == "", "empty is gtc");
   check(connectorTifRefusal("gtc", false) == "", "gtc pending");
   // MT4 pending cannot carry DAY/GTD here: refused, never rested as GTC
   check(connectorTifRefusal("day", false) != "", "day pending refused");
   check(connectorTifRefusal("gtd", false) != "", "gtd pending refused");
   check(connectorTifRefusal("day", true) == "", "day market fills now");
   check(connectorTifRefusal("ioc", true) != "" && connectorTifRefusal("fok", true) != "", "ioc/fok refused");
   check(connectorTifRefusal("good_till_cancel", false) == "unsupported time_in_force", "unknown refused");
   std::cout << (failures ? "FAILED" : "OK") << "\n";
   return failures ? 1 : 0;
  }
""",
}


@pytest.mark.parametrize("platform", sorted(EAS))
def test_time_in_force_is_honoured_or_refused_never_coerced(
    platform: str, tmp_path: Path
) -> None:
    out = build_and_run(
        tmp_path,
        source=EAS[platform].read_text(),
        roots=["connectorTifRefusal"],
        stub=set(),
        harness=TIF_HARNESS[platform],
    )
    assert out.strip().endswith("OK"), out


@pytest.mark.parametrize("platform", sorted(EAS))
def test_place_executor_applies_tif_and_client_order_id(platform: str) -> None:
    source = EAS[platform].read_text()
    place = source[source.index("void connectorExecutePlaceOrderCommand(") :]
    place = place[: place.index("\n  }\n")]
    assert '"time_in_force"' in place
    assert '"client_order_id"' in place
    refusal = place.index("connectorTifRefusal(")
    assert refusal < place.index("OrderSend(")
    assert '"applied_tif' in place
    if platform == "mt5":
        assert (
            "tradeRequest.type_time = connectorMt5TypeTime(tifValue)" in place
        )
        assert "ORDER_TIME_SPECIFIED" in source
        assert "tradeRequest.expiration" in place
        assert (
            "tradeRequest.comment = StringSubstr(clientOrderId, 0, 31)" in place
        )
    else:
        assert "StringSubstr(clientOrderId, 0, 27)" in place


ACCOUNT_HARNESS = r"""
string place(string id, string payload)
  { return "{\"command_id\":\"" + id + "\",\"kind\":\"place_order\",\"payload\":" + payload + "}"; }

int main()
  {
   g_accountLogin = 4242;
   // the logged-in account: runs
   check(!connectorOrderCommandRefused("place_order", place("a", "{\"account_number\":\"4242\",\"symbol\":\"EURUSD\"}")), "same account runs");
   check(wire.empty(), "nothing posted when running");
   // another account: refused with the login named, before any trade call
   check(connectorOrderCommandRefused("place_order", place("b", "{\"account_number\":\"9999\"}")), "other account refused");
   check(wire.size() == 1 && wire[0].find("\"accepted\":false") != string::npos
         && wire[0].find("account mismatch: terminal is logged in to 4242") != string::npos, "mismatch result");
   // every order kind is guarded
   for (string kind : {"close_position", "cancel_order", "modify_order"})
     {
      wire.clear();
      string body = "{\"command_id\":\"k" + kind + "\",\"kind\":\"" + kind + "\",\"payload\":{\"account_number\":\"1\"}}";
      check(connectorOrderCommandRefused(kind, body), "kind guarded");
     }
   // a bare number works the same
   wire.clear();
   check(!connectorOrderCommandRefused("place_order", place("n1", "{\"account_number\":4242}")), "numeric same account runs");
   check(connectorOrderCommandRefused("place_order", place("n2", "{\"account_number\":7}")), "numeric other account refused");
   // no account named (older Core): run as before
   wire.clear();
   check(!connectorOrderCommandRefused("place_order", place("c", "{\"symbol\":\"EURUSD\"}")), "no account runs");
   // the terminal switched login: the old account's order is refused
   g_accountLogin = 5555;
   check(connectorOrderCommandRefused("place_order", place("d", "{\"account_number\":\"4242\"}")), "login switched, refused");
   std::cout << (failures ? "FAILED" : "OK") << "\n";
   return failures ? 1 : 0;
  }
"""


@pytest.mark.parametrize("platform", sorted(EAS))
def test_order_for_another_account_is_refused(
    platform: str, tmp_path: Path
) -> None:
    source = EAS[platform].read_text()
    out = build_and_run(
        tmp_path,
        source=source,
        roots=[
            "connectorOrderCommandRefused",
            "connectorPostCommandResultDetailed",
        ],
        stub={"connectorPostMinimalRoute"},
        extra_globals=REPLAY_PRELUDE + memory_globals(source),
        harness=ACCOUNT_HARNESS,
    )
    assert out.strip().endswith("OK"), out
