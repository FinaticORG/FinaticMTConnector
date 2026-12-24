"""The EA's setup diagnostic: payload shape, when it is sent, when it stops, and how it is wired in."""

import json
from pathlib import Path

import pytest
from mql_extract import REF, build_and_run, functions

MT5 = REF / "mt5/MT5ConnectorEA.mq5"
MT4 = REF / "mt4/MT4ConnectorEA.mq4"

COMMON = r"""
#define CONNECTOR_VERSION "1.0.25"
#define CONNECTOR_DIAGNOSTIC_INTERVAL_SECONDS 60
#define CONNECTOR_DIAGNOSTIC_MAX_ATTEMPTS 3
#define TERMINAL_BUILD 1
long g_lastTransportError = 4014;
datetime g_lastDiagnosticAt = 0;
int g_diagnosticAttempts = 0;
bool g_diagnosticDone = false;
bool g_directHttp = true;
string g_ingestBaseUrl = "https://ingest.example/v1/mt/connectors/abc";
long g_now = 1000;
int g_httpCode = 200;
datetime TimeLocal() { return g_now; }
long TerminalInfoInteger(int what) { return 5430; }
int connectorPostMinimalRouteAttempt(string route, string inner, long sequence, string &response)
  {
   std::cout << "POST route=" << route << " sequence=" << sequence << " inner=" << inner << "\n";
   return g_httpCode;
  }
"""
MT5_GLOBALS = (
    COMMON
    + r"""
#define TERMINAL_CONNECTED 2
#define TERMINAL_TRADE_ALLOWED 3
#define MQL_TRADE_ALLOWED 4
#define MQL_DLLS_ALLOWED 5
long MQLInfoInteger(int what) { return 1; }
"""
)
MT4_GLOBALS = (
    COMMON
    + r"""
bool IsConnected() { return true; }
bool IsTradeAllowed() { return true; }
bool IsDllsAllowed() { return true; }
"""
)
STUBS = {"connectorPostMinimalRouteAttempt"}
HARNESS = r"""
int main()
  {
   g_accountLogin = 0;
   connectorSendSetupDiagnostic(true);       // OnInit: not logged in yet
   g_now += 10;  connectorSendSetupDiagnostic(false);   // a timer tick inside the interval: nothing
   g_now += 60;  connectorSendSetupDiagnostic(false);   // a minute later: again
   g_accountLogin = 4242;
   g_now += 60;  connectorSendSetupDiagnostic(false);   // logged in: the last one
   std::cout << "done=" << g_diagnosticDone << "\n";
   g_now += 60;  connectorSendSetupDiagnostic(false);   // never again
   return 0;
  }
"""


@pytest.mark.parametrize(
    ("source", "globals_"),
    [(MT5, MT5_GLOBALS), (MT4, MT4_GLOBALS)],
    ids=["mt5", "mt4"],
)
def test_diagnostic_repeats_until_logged_in_then_stops(
    tmp_path: Path, source: Path, globals_: str
) -> None:
    out = build_and_run(
        tmp_path,
        source=source.read_text(),
        roots=["connectorSendSetupDiagnostic"],
        stub=STUBS,
        extra_globals=globals_,
        harness=HARNESS,
    ).splitlines()
    posts = [line for line in out if line.startswith("POST")]
    assert len(posts) == 3
    assert all("route=setup-ping sequence=0 " in line for line in posts)
    first = json.loads(posts[0].split("inner=", 1)[1])
    assert first == {
        "build": 5430,
        "connected": True,
        "dll_allowed": True,
        "ea_version": "1.0.25",
        "last_error": 4014,
        "logged_in": False,
        "source": "ea",
        "trade_allowed": True,
    }
    last = json.loads(posts[2].split("inner=", 1)[1])
    assert last["logged_in"] is True
    assert "done=1" in out


def test_diagnostic_gives_up_after_the_attempt_limit_and_on_an_old_server(
    tmp_path: Path,
) -> None:
    harness = r"""
int main()
  {
   g_httpCode = 500;
   for(int i = 0; i < 10; i++) { g_now += 60; connectorSendSetupDiagnostic(false); }
   std::cout << "attempts=" << g_diagnosticAttempts << " done=" << g_diagnosticDone << "\n";
   g_diagnosticDone = false; g_diagnosticAttempts = 0; g_httpCode = 404;
   connectorSendSetupDiagnostic(true);
   std::cout << "after404 done=" << g_diagnosticDone << "\n";
   return 0;
  }
"""
    out = build_and_run(
        tmp_path,
        source=MT5.read_text(),
        roots=["connectorSendSetupDiagnostic"],
        stub=STUBS,
        extra_globals=MT5_GLOBALS,
        harness=harness,
    )
    assert "attempts=3 done=1" in out
    assert "after404 done=1" in out


def test_no_dll_build_reports_webrequest_permission(tmp_path: Path) -> None:
    harness = r"""
int main()
  {
   g_directHttp = false;
   connectorSendSetupDiagnostic(true);
   return 0;
  }
"""
    out = build_and_run(
        tmp_path,
        source=MT5.read_text(),
        roots=["connectorSendSetupDiagnostic"],
        stub=STUBS,
        extra_globals=MT5_GLOBALS,
        harness=harness,
    )
    inner = json.loads(out.split("inner=", 1)[1])
    assert inner["webrequest_allowed"] is True


@pytest.mark.parametrize("source", [MT5, MT4], ids=["mt5", "mt4"])
def test_diagnostic_is_wired_in_and_holds_no_secret(source: Path) -> None:
    text = source.read_text()
    body = functions(text)
    # Sent in OnInit before the snapshot, and from the timer before the heartbeat.
    init = body["OnInit"]
    assert init.index("connectorSendSetupDiagnostic(true)") < init.index(
        "connectorPushSnapshot()"
    )
    timer = body["OnTimer"]
    assert timer.index("connectorSendSetupDiagnostic(false)") < timer.index(
        'connectorPostMinimalRoute("heartbeat"'
    )
    # One HTTP/signing path: the existing attempt function with sequence 0, never its own client.
    sender = body["connectorSendSetupDiagnostic"]
    assert 'connectorPostMinimalRouteAttempt("setup-ping", inner, 0,' in sender
    assert "WebRequest(" not in sender
    for name in (
        "connectorSendSetupDiagnostic",
        "connectorBuildDiagnosticJson",
    ):
        assert "ConnectorSecret" not in body[name], name
        assert "ConnectorId" not in body[name], name
    assert "g_lastTransportError = lastErrorCode;" in text


def test_mt4_tells_the_setup_file_how_it_started() -> None:
    """MT4 buffers its logs for minutes, so the setup file reads this instead."""
    source = MT4.read_text()
    body = source[source.index("int OnInit()") : source.index("void OnDeinit")]
    refused = body.index('connectorWriteStartState("dll-blocked")')
    assert body.index("if(g_directHttp && !IsDllsAllowed())") < refused
    assert refused < body.index("return(INIT_FAILED);", refused)
    assert refused < body.index("connectorSendSetupDiagnostic(true)")
    assert body.index('connectorWriteStartState("running")') > body.index(
        "EventSetTimer"
    )
    assert 'FileOpen("connector-start.txt"' in source
