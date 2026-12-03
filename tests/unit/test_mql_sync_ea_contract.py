"""Static contract checks for the sync-protocol preview EAs (no MetaEditor available).

These do not replace compiling and running the EAs on a real terminal; they pin the
structural properties the design depends on so a refactor cannot silently drop them.
"""

import re
from pathlib import Path

import pytest

REF = (
    Path(__file__).resolve().parents[2]
    / "src/finatic_mt_connector/ea_reference"
)
MT4_EA = REF / "mt4/FinaticMT4SyncEA.mq4"
MT5_EA = REF / "mt5/FinaticMT5SyncEA.mq5"
MT4_CORE = REF / "mt4/FinaticSyncCore.mqh"
MT5_CORE = REF / "mt5/FinaticSyncCore.mqh"
LEGACY_MT4 = REF / "mt4/FinaticMT4ConnectorEA.mq4"
LEGACY_MT5 = REF / "mt5/FinaticMT5ConnectorEA.mq5"

FUNCTION_START = re.compile(r"^[A-Za-z_][\w<>:]*\s+(\w+)\s*\(")

# Copied from the legacy EA and expected to stay byte-identical (executors, JSON, HMAC).
VERBATIM_COMMON = (
    "finaticJsonEscape",
    "finaticExtractBalancedJsonObject",
    "finaticSkipJsonWhitespace",
    "finaticSkipJsonStringToken",
    "finaticSkipJsonNumberToken",
    "finaticSkipJsonValueAtDepth",
    "finaticSkipJsonValue",
    "finaticFindDirectJsonFieldValue",
    "finaticIsExactJsonObject",
    "finaticExtractJsonObjectField",
    "finaticExtractJsonNonnegativeIntegerField",
    "finaticExtractJsonDoubleField",
    "finaticExtractJsonBoolField",
    "finaticExecutePlaceOrderCommand",
    "finaticExecuteCancelOrderCommand",
    "finaticExecuteModifyOrderCommand",
    "finaticExtractJsonStringField",
    "finaticHmacSha256Hex",
    "finaticBuildSnapshotInnerPayload",
)


def _functions(path: Path) -> dict[str, str]:
    lines = path.read_text(encoding="utf-8").split("\n")
    found: dict[str, str] = {}
    index = 0
    while index < len(lines):
        match = FUNCTION_START.match(lines[index])
        if match and not lines[index].rstrip().endswith(";"):
            end = index
            while end < len(lines) and lines[end] != "  }":
                end += 1
            found[match.group(1)] = "\n".join(lines[index : end + 1])
            index = end
        index += 1
    return found


_TOKEN = re.compile(r"""//[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])'""")


def _strip_strings_and_comments(source: str) -> str:
    """Single left-to-right pass so quotes in comments and char literals are safe."""

    def replace(match: re.Match[str]) -> str:
        token = match.group(0)
        return "" if token.startswith("//") else token[0] * 2

    return _TOKEN.sub(replace, source)


EAS = (
    ("mt4", MT4_EA, MT4_CORE, LEGACY_MT4),
    ("mt5", MT5_EA, MT5_CORE, LEGACY_MT5),
)


def test_shared_core_is_identical_for_both_platforms() -> None:
    assert MT4_CORE.read_bytes() == MT5_CORE.read_bytes()


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_only_three_inputs(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    inputs = re.findall(r"^input\s+\w+\s+(\w+)", ea.read_text(), re.M)
    assert inputs == [
        "FinaticConnectorId",
        "FinaticConnectorSecret",
        "FinaticIngestUrl",
    ]


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_every_called_helper_is_defined(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    source = _strip_strings_and_comments(
        ea.read_text() + "\n" + core.read_text()
    )
    defined = set(_functions(ea)) | set(_functions(core))
    called = set(re.findall(r"\b(finatic\w+)\s*\(", source))
    assert called - defined == set()


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_brackets_balance_outside_strings(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    for path in (ea, core):
        stripped = _strip_strings_and_comments(path.read_text())
        for opening, closing in ("{}", "()", "[]"):
            assert stripped.count(opening) == stripped.count(closing), (
                path.name,
                opening,
            )


def _without_utc_time_edits(body: str) -> str:
    """Undo the documented UTC edits (time_open, finaticUtcIso) so the rest of a builder
    can still be compared byte for byte with the legacy EA."""
    body = re.sub(r"\n[^\n]*time_open[^\n]*finaticUtcIso[^\n]*", "", body)
    return re.sub(
        r"finaticUtcIso\(([^()]*(?:\(\))?)\)",
        r"TimeToString(\1, TIME_DATE|TIME_SECONDS)",
        body,
    )


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_executors_and_json_helpers_are_unchanged_from_legacy(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    new, old = _functions(ea), _functions(legacy)
    for name in VERBATIM_COMMON:
        assert name in new, name
        if name == "finaticBuildSnapshotInnerPayload":
            # The MT4 sync EA sends snapshot times as UTC; the shipped legacy MT4 EA
            # still sends trade-server wall clock.
            assert _without_utc_time_edits(
                new[name]
            ) == _without_utc_time_edits(old[name]), name
            continue
        assert new[name] == old[name], name


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_sync_history_only_changes_transport(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    body = _functions(ea)["finaticExecuteSyncHistoryCommand"]
    assert "finaticPostMinimalRoute" not in body
    assert "finaticOutboxEnqueue" in body
    assert "finaticRecordCommandResult" in body


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_no_legacy_sequence_or_blocking_post_in_sync_ea(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    source = _strip_strings_and_comments(ea.read_text() + core.read_text())
    for forbidden in (
        "GlobalVariable",
        "finaticPostMinimalRoute",
        "FinaticSecretVersion",
        "FinaticHeartbeatSeconds",
    ):
        assert forbidden not in source, forbidden


def test_mt5_trade_transaction_only_enqueues() -> None:
    handler = _functions(MT5_EA)["OnTradeTransaction"]
    assert "finaticOutboxEnqueue" in handler
    for forbidden in ("WebRequest", "finaticSync", "finaticHttp"):
        assert forbidden not in handler


def test_mt5_fill_event_closes_the_side_string() -> None:
    builder = _functions(MT5_EA)["finaticBuildTransactionEventJson"]
    assert r'"\",\"login\":\"" + login + "\"}}"' in builder, (
        "side value must be followed by a closing quote"
    )


def test_mt4_uses_order_pool_diff_not_ontrade() -> None:
    source = _strip_strings_and_comments(MT4_EA.read_text())
    assert not re.search(r"\bvoid\s+OnTrade\s*\(", source)
    timer = _functions(MT4_EA)["OnTimer"]
    assert timer.index("finaticMt4DiffOrderPool") < timer.index(
        "finaticSyncTick"
    )


def test_mt4_sources_avoid_mql5_only_api() -> None:
    source = _strip_strings_and_comments(
        MT4_EA.read_text() + MT4_CORE.read_text()
    )
    for forbidden in (
        "MqlTradeRequest",
        "PositionSelect",
        "HistoryDealGet",
        "GetTickCount64",
        "OnTradeTransaction",
        "TimeTradeServer",
        "uchar",
    ):
        assert forbidden not in source, forbidden


def test_command_safety_rules_present_in_core() -> None:
    handler = _functions(MT5_CORE)["finaticHandleCommand"]
    # Dedupe lookup, expiry check and the pre-execution marker, in that order.
    positions = [
        handler.index("finaticSeenFind"),
        handler.index("expires_at_ms"),
        handler.index('finaticSeenMark(commandId, "P"'),
        handler.index("finaticDispatchCommand"),
    ]
    assert positions == sorted(positions)
    assert "indeterminate" in handler
    assert "expired" in handler


@pytest.mark.parametrize("path", [LEGACY_MT5, LEGACY_MT4])
def test_legacy_fill_event_closes_the_side_string(path: Path) -> None:
    """v1.0.3: the side value must be followed by a closing quote (v1.0.2 omitted it)."""
    source = path.read_text()
    assert 'side\\":\\"" + finaticMt' in source
    assert not re.search(r'order(?:_type|Type)\) \+\n\s+",\\"login', source)


@pytest.mark.parametrize("path", [LEGACY_MT5, MT5_EA])
def test_mt5_fill_side_status_and_times_follow_the_trade_server(
    path: Path,
) -> None:
    """2026-11-29 VM run: a closing SELL deal was sent as side "buy" (trans.order_type
    is not filled for DEAL_ADD), a filled order's ORDER_DELETE was sent as "cancelled",
    and every MQL datetime went out as trade-server wall clock (GMT+2 on
    MetaQuotes-Demo), stored as UTC two hours in the future."""
    source = path.read_text()
    builder = source[source.index("string finaticBuildTransactionEventJson") :]
    builder = builder[: builder.index("\n  }\n")]
    assert "finaticMt5DealSide((long)trans.deal_type)" in builder
    assert 'status = "cancelled"' not in builder
    assert "finaticMt5TerminalOrderStatus((long)trans.order_state)" in source
    assert '\\"time\\":\\"" + dealTime' in source
    assert '\\"time_open\\":\\"" + finaticUtcIso(openTime)' in source
    assert "TimeToString(" not in source
    assert "TimeTradeServer() - (long)TimeGMT()" in source


def test_mt4_fill_time_side_and_utc_follow_the_trade_server() -> None:
    """2026-12-03 staging demo run: MT4 Sync EA order.fill events had no time, so Core
    raised FDX_ORDER_EXECUTION_EVIDENCE_MISSING and parked them (the "<ticket>-close" fill
    was never stored), and the times that did arrive were trade-server wall clock (GMT+2
    on MetaQuotes-Demo), stored as UTC two hours in the future."""
    source = MT4_EA.read_text()
    functions = _functions(MT4_EA)

    fill = functions["finaticMt4FillEvent"]
    assert "datetime fillServerTime" in fill
    assert '\\"time\\":\\"" + finaticUtcIso(fillServerTime)' in fill
    # Never an empty execution time.
    assert "fillServerTime = TimeCurrent();" in fill
    assert '\\"deal_type\\":" + dealType' in fill
    assert '(side == "sell") ? "1" : "0"' in fill
    assert '\\"position_id\\":\\"" + IntegerToString(ticket)' in fill

    diff = functions["finaticMt4DiffOrderPool"]
    assert "curOpenTime[curCount] = OrderOpenTime();" in diff
    assert "side, curOpenTime[i], login)" in diff
    assert "closeTime = OrderCloseTime();" in diff
    assert '(g_poolType[m] == OP_BUY) ? "sell" : "buy"' in diff
    assert '"-close", g_poolTicket[m]' in diff
    assert "closeSide, closeTime, login)" in diff

    # Every MQL datetime goes out as UTC ISO-8601.
    assert "TimeToString(" not in source
    assert "%04d-%02d-%02dT%02d:%02d:%02dZ" in functions["finaticUtcIso"]
    assert "finaticServerUtcOffsetSeconds()" in functions["finaticUtcIso"]
    assert '\\"time_open\\":\\"" + finaticUtcIso(OrderOpenTime())' in source
    assert '\\"time_setup\\":\\"" + finaticUtcIso(OrderOpenTime())' in source
    history = functions["finaticExecuteSyncHistoryCommand"]
    assert history.count("finaticUtcIso(OrderCloseTime())") == 2
    assert not re.search(r"\(int\)\w+ \* 1000", history)  # 32-bit ms overflow

    # MQL4 has no TimeTradeServer(): the offset comes from the last quote's server time,
    # learned when a fresh quote arrives, rounded to 15 minutes.
    rounded = functions["finaticRoundedServerUtcOffset"]
    assert "(long)TimeCurrent() - (long)TimeGMT()" in rounded
    assert "MathRound((double)rawOffset / 900.0)" in rounded
    observe = functions["finaticObserveTradeServerClock"]
    assert "quoteTime != g_lastQuoteServerTime" in observe
    timer = functions["OnTimer"]
    assert timer.index("finaticObserveTradeServerClock") < timer.index(
        "finaticMt4DiffOrderPool"
    )
