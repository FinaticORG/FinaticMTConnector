"""Live ticks in both EAs: server-driven, coalesced, light, and silent for an older server.

The real MQL functions are compiled as C++ over mocked terminal calls (mql_extract). The terminal's own
clock, quotes, positions and timers are mocks; the EA logic under test is the production text.
"""

from pathlib import Path

import pytest
from mql_extract import REF, between, build_and_run

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"
PLATFORMS = ["mt5", "mt4"]

COMMON_MOCK = r"""
#include <algorithm>
#include <map>
#include <set>
int MathMin(int a, int b) { return std::min(a, b); }
int MathMax(int a, int b) { return std::max(a, b); }
#define CONNECTOR_STANDBY_HEARTBEAT_SECONDS 60
double MathRound(double v) { return std::round(v); }
bool SendTicks = true;
int HeartbeatSeconds = 15;
bool g_runnerStandby = false;
long g_local = 1000;
long TimeLocal() { return g_local; }
std::string g_timer = "heartbeat";
int g_timerMs = 0;
void EventKillTimer() { g_timer = "none"; }
void EventSetTimer(int) { g_timer = "heartbeat"; g_timerMs = 0; }
void EventSetMillisecondTimer(int ms) { g_timer = "ms"; g_timerMs = ms; }
std::set<std::string> g_known = {"EURUSD", "XAUUSD", "BTCUSD", "GBPUSD"};
std::vector<std::string> g_accountSymbols;   // symbols of open positions/orders
struct Quote { double bid, ask, last; long msc; };
std::map<std::string, Quote> g_quotes;
bool SymbolSelect(string s, bool) { return g_known.count(s) > 0 || s.rfind("S", 0) == 0; }
int g_reads = 0;
"""

MOCK = {
    "mt5": COMMON_MOCK
    + r"""
#define SYMBOL_DIGITS 1
#define TERMINAL_CONNECTED 1
#define ORDER_SYMBOL 1
int g_connected = 1;
long TerminalInfoInteger(int) { return g_connected; }
long TimeTradeServer() { return g_nowGmt + 7200; }
long SymbolInfoInteger(string, int) { return 5; }
struct MqlTick { double bid, ask, last; long time_msc; };
bool SymbolInfoTick(string s, MqlTick &t) { g_reads++; auto it = g_quotes.find(s); if (it == g_quotes.end()) return false;
  t.bid = it->second.bid; t.ask = it->second.ask; t.last = it->second.last; t.time_msc = it->second.msc; return true; }
int PositionsTotal() { return (int)g_accountSymbols.size(); }
string PositionGetSymbol(int i) { return g_accountSymbols[i]; }
int OrdersTotal() { return 0; }
unsigned long OrderGetTicket(int) { return 0; }
string OrderGetString(int) { return ""; }
""",
    "mt4": COMMON_MOCK
    + r"""
long StrToInteger(string s) { return atol(s.c_str()); }
#define MODE_DIGITS 1
#define MODE_BID 2
#define MODE_ASK 3
#define MODE_TIME 4
#define SELECT_BY_POS 0
#define MODE_TRADES 0
long g_tradeServerNow = 1000000 + 7200;
long TimeCurrentMock() { return g_tradeServerNow; }
double MarketInfo(string s, int what) {
  if (what == MODE_DIGITS) return 5;
  g_reads++;
  auto it = g_quotes.find(s);
  if (it == g_quotes.end()) return 0;
  return what == MODE_BID ? it->second.bid : what == MODE_ASK ? it->second.ask : (double)(it->second.msc / 1000);
}
int OrdersTotal() { return (int)g_accountSymbols.size(); }
int g_selected = -1;
bool OrderSelect(int i, int, int) { g_selected = i; return true; }
string OrderSymbol() { return g_accountSymbols[g_selected]; }
""",
}

# MT4 reads TimeCurrent() - TimeGMT() for its offset: the shim's TimeCurrent is the same clock as TimeGMT,
# so the MT4 mock redefines it through a macro to the trade-server clock.
MT4_CLOCK = "#define TimeCurrent TimeCurrentMock\n"


def _source(platform: str) -> str:
    return (MT5 if platform == "mt5" else MT4).read_text()


def _globals(platform: str) -> str:
    text = _source(platform)
    return (
        between(
            text,
            "#define CONNECTOR_TICK_SLOTS",
            "g_tickTimeMsc[CONNECTOR_TICK_SLOTS];",
        )
        + "\n"
    )


def _run(
    platform: str,
    tmp_path: Path,
    harness: str,
    roots: list[str],
    stub: set[str],
    extra: str = "",
) -> dict:
    out = build_and_run(
        tmp_path,
        source=_source(platform),
        roots=roots,
        stub=stub,
        extra_globals=MOCK[platform] + _globals(platform) + extra,
        harness=harness,
    )
    return dict(line.split(":", 1) for line in out.splitlines() if ":" in line)


# ------------------------------------------------------------------------------------------- directive

DIRECTIVE_HARNESS = r"""
void show(const char *name) { std::cout << name << ":" << (g_ticksOn ? "on" : "off") << "/" << g_timer << "/" << g_timerMs << "/" << g_tickWatch << "\n"; }
int main()
  {
   connectorTickApplyDirective("{\"runner\":\"active\",\"pending_commands\":[]}");
   show("none");
   connectorTickApplyDirective("{\"runner\":\"active\",\"market_data\":{\"ticks\":true,\"interval_ms\":1000,\"watch\":[\"EURUSD\",\"XAUUSD\",\"EURUSD\"]}}");
   show("on");
   connectorTickApplyDirective("{\"market_data\":{\"ticks\":true,\"interval_ms\":10,\"watch\":[]}}");
   show("fast");
   connectorTickApplyDirective("{\"market_data\":{\"ticks\":true,\"interval_ms\":999999}}");
   show("slow");
   connectorTickApplyDirective("{\"market_data\":{\"ticks\":false}}");
   show("withdrawn");
   connectorTickApplyDirective("{\"market_data\":{\"ticks\":true,\"watch\":[\"A|B\",\"C\\\\D\",\"GOOD\"]}}");
   show("badnames");
   connectorTickApplyDirective("{\"runner\":\"active\"}");
   show("gone");
   SendTicks = false;
   connectorTickApplyDirective("{\"market_data\":{\"ticks\":true}}");
   show("optout");
   SendTicks = true;
   g_runnerStandby = true;
   connectorTickApplyDirective("{\"market_data\":{\"ticks\":true}}");
   show("standby");
   return 0;
  }
"""


@pytest.mark.parametrize("platform", PLATFORMS)
def test_ticks_start_only_when_the_server_asks_and_stop_when_it_stops(
    platform: str, tmp_path: Path
) -> None:
    out = _run(
        platform,
        tmp_path,
        DIRECTIVE_HARNESS,
        ["connectorTickApplyDirective"],
        set(),
    )
    assert (
        out["none"] == "off/heartbeat/0/|"
    )  # an older server says nothing: nothing changes
    assert out["on"] == "on/ms/1000/|EURUSD|XAUUSD|"
    assert out["fast"] == "on/ms/250/|"  # never faster than 250 ms
    assert out["slow"] == "on/ms/5000/|"
    assert out["withdrawn"] == "off/heartbeat/0/|"
    assert (
        out["badnames"] == "on/ms/1000/|GOOD|"
    )  # names with | or \ are refused
    assert out["gone"] == "off/heartbeat/0/|"
    assert (
        out["optout"] == "off/heartbeat/0/|"
    )  # SendTicks=false wins over the server
    assert out["standby"] == "off/heartbeat/0/|"  # a standby EA never sends


# ---------------------------------------------------------------------------------------------- batches

BATCH_HARNESS = r"""
int main()
  {
   g_tickWatch = "|XAUUSD|GBPUSD|";
   g_accountSymbols = {"EURUSD", "EURUSD", "NOSUCH"};
   g_quotes["EURUSD"] = {1.08501, 1.08523, 0.0, 1766419200123};
   g_quotes["XAUUSD"] = {2650.1, 0.0, 0.0, 1766419200456};
   std::cout << "first:" << connectorTickBuildBatch() << "\n";
   std::cout << "same:" << connectorTickBuildBatch() << "\n";
   g_quotes["EURUSD"].bid = 1.08502;
   std::cout << "changed:" << connectorTickBuildBatch() << "\n";
   g_accountSymbols = {};
   std::cout << "slots:" << g_tickSlots << "\n";
   std::cout << "dropped:" << connectorTickBuildBatch() << "\n";
   std::cout << "slots_after:" << g_tickSlots << "\n";
   return 0;
  }
"""


@pytest.mark.parametrize("platform", PLATFORMS)
def test_a_batch_holds_changed_quotes_only_and_never_a_zero_price(
    platform: str, tmp_path: Path
) -> None:
    extra = MT4_CLOCK if platform == "mt4" else ""
    # MT4's offset is derived from TimeCurrent()-TimeGMT(); a fresh quote makes it exactly +2 h.
    out = _run(
        platform,
        tmp_path,
        BATCH_HARNESS,
        ["connectorTickBuildBatch"],
        set(),
        extra,
    )
    offset = ',"server_offset_s":7200}'
    eur_ms = "1766419200123"
    eur = (
        '{"symbol":"EURUSD","bid":"1.08501","ask":"1.08523","time_msc":'
        + eur_ms
        + "}"
    )
    xau = '{"symbol":"XAUUSD","bid":"2650.10000","time_msc":1766419200456}'
    if platform == "mt4":
        # MT4 keeps whole seconds and has no last price.
        eur = '{"symbol":"EURUSD","bid":"1.08501","ask":"1.08523","time_msc":1766419200000}'
        xau = '{"symbol":"XAUUSD","bid":"2650.10000","time_msc":1766419200000}'
    assert (
        out["first"] == '{"ticks":[' + eur + "," + xau + "]" + offset
    )  # NOSUCH and the unknown GBPUSD quote are skipped
    assert out["same"] == ""  # nothing changed: nothing sent
    assert '"EURUSD"' in out["changed"]
    assert '"XAUUSD"' not in out["changed"]
    assert '"ask":"0' not in out["first"]
    assert '"last"' not in out["first"]
    # Positions closed: the watch list still holds XAUUSD; EURUSD's state is dropped.
    assert (
        out["slots"] == "3"
    )  # EURUSD, XAUUSD and GBPUSD (no quote yet) hold a slot
    assert out["slots_after"] == "2"


CAP_HARNESS = r"""
int main()
  {
   for(int i = 0; i < 40; i++) { std::string n = "S" + std::to_string(i); g_accountSymbols.push_back(n); g_quotes[n] = {1.5 + i, 1.6 + i, 0.0, 1766419200000 + i}; }
   g_tickWatch = "|EURUSD|";
   g_quotes["EURUSD"] = {1.1, 1.2, 0.0, 1766419200000};
   std::string batch = connectorTickBuildBatch();
   int rows = 0; for(size_t p = 0; (p = batch.find("{\"symbol\"", p)) != std::string::npos; p++) rows++;
   std::cout << "rows:" << rows << "\n";
   std::cout << "has_watch:" << (batch.find("EURUSD") != std::string::npos ? 1 : 0) << "\n";
   std::cout << "bytes:" << batch.size() << "\n";
   std::cout << "reads:" << g_reads << "\n";
   return 0;
  }
"""


@pytest.mark.parametrize("platform", PLATFORMS)
def test_one_batch_is_capped_and_the_accounts_own_symbols_come_first(
    platform: str, tmp_path: Path
) -> None:
    extra = MT4_CLOCK if platform == "mt4" else ""
    out = _run(
        platform,
        tmp_path,
        CAP_HARNESS,
        ["connectorTickBuildBatch"],
        set(),
        extra,
    )
    assert out["rows"] == "24"
    assert (
        out["has_watch"] == "0"
    )  # 40 account symbols fill every slot; the watch list waits
    # Network cost of the worst case at the default 1 s interval: 24 changing symbols.
    assert int(out["bytes"]) <= 24 * 120 + 64, (
        "payload per symbol grew: re-measure the network note in the docs"
    )
    # Terminal calls per timer tick are bounded by the slot count (24, times 2 or 3 reads on MT4's MarketInfo).
    assert int(out["reads"]) <= 24 * 3


# ------------------------------------------------------------------------------------------ MT4 offset

OFFSET_HARNESS = r"""
int main()
  {
   g_tradeServerNow = 1000000 + 7200;
   std::cout << "fresh:" << connectorTickServerOffsetJson() << "\n";
   g_tradeServerNow = 1000000 + 7200 - 3600;   // last quote an hour old: the offset would read 3600
   std::cout << "hour_old:" << connectorTickServerOffsetJson() << "\n";
   g_tradeServerNow = 1000000 + 7200 - 40;     // 40 s old: still fresh enough
   std::cout << "recent:" << connectorTickServerOffsetJson() << "\n";
   g_tradeServerNow = 1000000 + 7200 - 400;    // 400 s old: refused rather than guessed
   std::cout << "stale:" << connectorTickServerOffsetJson() << "\n";
   return 0;
  }
"""


def test_mt4_sends_a_server_offset_only_from_a_fresh_quote(
    tmp_path: Path,
) -> None:
    out = _run(
        "mt4",
        tmp_path,
        OFFSET_HARNESS,
        ["connectorTickServerOffsetJson"],
        set(),
        MT4_CLOCK,
    )
    assert out["fresh"] == ',"server_offset_s":7200'
    assert out["recent"] == ',"server_offset_s":7200'
    assert out["stale"] == ""
    # An hour-old quote reads as exactly +1 h (a whole quarter): that wrong value is the known limit,
    # documented in the runtime spec; a quote that old only exists while the market is shut.
    assert out["hour_old"] == ',"server_offset_s":3600'


def test_mt5_leaves_the_offset_out_while_offline(tmp_path: Path) -> None:
    harness = r"""
int main()
  {
   std::cout << "online:" << connectorTickServerOffsetJson() << "\n";
   g_connected = 0;
   std::cout << "offline:" << connectorTickServerOffsetJson() << "\n";
   return 0;
  }
"""
    out = _run(
        "mt5", tmp_path, harness, ["connectorTickServerOffsetJson"], set()
    )
    assert out["online"] == ',"server_offset_s":7200'
    assert out["offline"] == ""


# ---------------------------------------------------------------------------------- the push and timer

TIMER_PRELUDE = r"""
std::vector<std::string> g_posts;
std::string g_answer_hb = "{\"runner\":\"active\"}";
std::string g_answer_ticks = "{\"runner\":\"active\",\"market_data\":{\"ticks\":true,\"interval_ms\":500,\"watch\":[]}}";
bool g_failTicks = false;
string connectorPostMinimalRoute(string route, string) {
  g_posts.push_back(route);
  if (route == "ticks") return g_failTicks ? "" : g_answer_ticks;
  return g_answer_hb;
}
bool g_ingestConfigurationValid = true;
datetime g_lastStandbyHeartbeat = 0;
bool connectorResponseRequestsSnapshot(string) { return false; }
void connectorPushSnapshot() { g_posts.push_back("snapshot"); }
void connectorDrainPendingCommands(string) {}
void connectorHostedTrimMarketWatch() {}
void connectorSendSetupDiagnostic(bool) {}
std::string joined() { std::string s; for (auto &p : g_posts) s += p + ","; g_posts.clear(); return s; }
"""

TIMER_HARNESS = r"""
void fire(long at) { g_local = at; OnTimer(); }
int main()
  {
   g_quotes["EURUSD"] = {1.1, 1.2, 0.0, 1766419200000};
   g_accountSymbols = {"EURUSD"};
   // A server that never asks: the heartbeat only, as before.
   fire(1000); fire(1015);
   std::cout << "legacy:" << joined() << g_timer << "\n";
   // The server asks: the timer becomes the millisecond timer; the heartbeat keeps its 15 s cadence.
   g_answer_hb = "{\"runner\":\"active\",\"market_data\":{\"ticks\":true,\"interval_ms\":500,\"watch\":[]}}";
   fire(1030);
   std::cout << "asked:" << joined() << g_timer << "/" << g_timerMs << "\n";
   g_quotes["EURUSD"].bid = 1.15; fire(1031);
   g_quotes["EURUSD"].bid = 1.16; fire(1032);
   fire(1033);   // no change: nothing is sent
   std::cout << "ticking:" << joined() << "\n";
   g_quotes["EURUSD"].bid = 1.17; fire(1045);   // 15 s since the last heartbeat
   std::cout << "heartbeat_due:" << joined() << "\n";
   // A failing ingest backs the ticks off: 2 s, then 4 s; the quote that failed is not resent.
   g_failTicks = true;
   g_quotes["EURUSD"].bid = 1.18; fire(1046);
   g_quotes["EURUSD"].bid = 1.19; fire(1047);   // inside the 2 s backoff
   g_quotes["EURUSD"].bid = 1.20; fire(1048);   // second failure: backoff 4 s
   g_quotes["EURUSD"].bid = 1.21; fire(1050);
   std::cout << "backoff:" << joined() << g_ticksBackoffSeconds << "\n";
   // The server stops asking: back to the plain heartbeat timer.
   g_answer_hb = "{\"runner\":\"active\"}";
   fire(1060);
   std::cout << "stopped:" << joined() << g_timer << "\n";
   return 0;
  }
"""


@pytest.mark.parametrize("platform", PLATFORMS)
def test_the_timer_carries_ticks_between_heartbeats_and_backs_off(
    platform: str, tmp_path: Path
) -> None:
    extra = (MT4_CLOCK if platform == "mt4" else "") + TIMER_PRELUDE
    out = _run(
        platform,
        tmp_path,
        TIMER_HARNESS,
        ["OnTimer", "connectorTickPush", "connectorTickApplyDirective"],
        {
            "connectorPostMinimalRoute",
            "connectorPushSnapshot",
            "connectorDrainPendingCommands",
            "connectorResponseRequestsSnapshot",
            "connectorHostedTrimMarketWatch",
            "connectorSendSetupDiagnostic",
        },
        extra,
    )
    assert out["legacy"] == "heartbeat,heartbeat,heartbeat"
    assert out["asked"] == "heartbeat,ticks,ms/500"
    assert (
        out["ticking"] == "ticks,ticks,"
    )  # the unchanged quote at 1033 sent nothing
    assert out["heartbeat_due"] == "heartbeat,ticks,"
    assert out["backoff"] == "ticks,ticks,4"
    assert out["stopped"] == "heartbeat,heartbeat"


# ---------------------------------------------------------------------------------------------- wiring


@pytest.mark.parametrize("path", [MT5, MT4])
def test_ticks_never_change_the_heartbeat_or_the_event_path(path: Path) -> None:
    text = path.read_text()
    timer = text[text.index("void OnTimer()") :]
    timer = timer[: timer.index("\n  }\n")]
    # The server's answer is read right after the heartbeat succeeded, and ticks follow the commands.
    assert timer.index('connectorPostMinimalRoute("heartbeat"') < timer.index(
        "connectorTickApplyDirective(responseBody)"
    )
    assert timer.index(
        "connectorDrainPendingCommands(responseBody)"
    ) < timer.rindex("connectorTickPush()")
    assert 'routeSuffix == "ticks"' in text  # a standby EA sends none
    assert "input bool   SendTicks = true;" in text
    # One new route, no new payload kind in snapshots or events.
    assert text.count('connectorPostMinimalRoute("ticks"') == 1
