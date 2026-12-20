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
LEGACY_MT4 = REF / "mt4/MT4ConnectorEA.mq4"
LEGACY_MT5 = REF / "mt5/MT5ConnectorEA.mq5"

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


def _source(path: Path) -> str:
    source = path.read_text(encoding="utf-8")
    if path in (LEGACY_MT4, LEGACY_MT5):
        # Names and the visible order comment changed; executable semantics did not.
        source = re.sub(r"\bconnector(?=[A-Z])", "finatic", source)
        source = source.replace("CONNECTOR_", "FINATIC_")
        source = source.replace('"connector",', '"finatic",')
    return source


def _functions(path: Path) -> dict[str, str]:
    lines = _source(path).split("\n")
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
def test_only_connection_inputs(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    inputs = re.findall(r"^input\s+\w+\s+(\w+)", ea.read_text(), re.M)
    # FinaticRunnerToken stays empty except on Finatic-hosted terminals.
    assert inputs == [
        "FinaticConnectorId",
        "FinaticConnectorSecret",
        "FinaticIngestUrl",
        "FinaticRunnerToken",
    ]


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_every_called_helper_is_defined(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    source = _strip_strings_and_comments(
        ea.read_text() + "\n" + core.read_text()
    )
    defined = set(_functions(ea)) | set(_functions(core))
    if platform == "mt4":
        for header in ea.parent.glob("*.mqh"):
            defined |= set(_functions(header))
    else:
        # Conditional MT4 hooks are not compiled by MT5.
        source = re.sub(
            r"#ifdef FINATIC_DURABLE_MT4.*?#endif", "", source, flags=re.S
        )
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


def _without_fill_evidence_edit(body: str) -> str:
    """Undo the documented market-ACK edit (fill_price/executed_at from the trade result) so the
    rest of the MT5 place executor can still be compared byte for byte with the sync EA."""
    body = re.sub(r"\n[^\n]*string fillEvidence = [^\n]*", "", body)
    return body.replace(
        ", tradeResult.comment, fillEvidence);", ", tradeResult.comment);"
    )


def _without_tif_edits(body: str) -> str:
    """Undo the documented time-in-force / client_order_id edits (lines tagged ``[tif]``, plus the
    MT4 comment argument and ack extra) so the rest of the place executor can still be compared
    byte for byte with the sync EA."""
    body = "\n".join(
        line for line in body.split("\n") if "// [tif]" not in line
    )
    body = body.replace("      orderComment,\n", '      "finatic",\n')
    return body.replace(', "ok", appliedTifJson);', ', "ok");')


def _without_price_digits_edit(body: str) -> str:
    """Undo the documented price-digits edit: ``connectorPriceText(sym, expr)`` back to
    ``DoubleToString(expr, 5)`` (balanced parentheses), and drop the ``[digits]`` lines."""
    body = "\n".join(
        line for line in body.split("\n") if "// [digits]" not in line
    )
    marker = re.compile(r"(?:connector|finatic)PriceText\(")
    while True:
        found = marker.search(body)
        if not found:
            return body
        depth, i, comma = 1, found.end(), None
        while depth:
            ch = body[i]
            depth += ch == "("
            depth -= ch == ")"
            if ch == "," and depth == 1 and comma is None:
                comma = i
            i += 1
        expr = body[comma + 1 : i - 1].strip()
        body = body[: found.start()] + f"DoubleToString({expr}, 5)" + body[i:]


def _without_snapshot_complete_edit(body: str) -> str:
    """Undo the documented snapshot_complete edit (lines tagged ``[snap]`` and the return tail)."""
    body = "\n".join(
        line for line in body.split("\n") if "// [snap]" not in line
    )
    return re.sub(
        r'",\\"balances\\":\[\]" \+ (?:connector|finatic)SnapshotCompleteJson\(listsComplete\) \+ "\}"',
        '",\\"balances\\":[]}"',
        body,
    )


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_executors_and_json_helpers_are_unchanged_from_legacy(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    new, old = _functions(ea), _functions(legacy)
    for name in VERBATIM_COMMON:
        assert name in new, name
        if name == "finaticBuildSnapshotInnerPayload" and platform == "mt4":
            # Whole-snapshot withholding is behavior-tested by the source harness.
            assert "finaticMt4PolicyScopeValid" in new[name]
            assert 'return("")' in new[name]
            continue
        if name == "finaticBuildSnapshotInnerPayload":
            # The MT4 sync EA sends snapshot times as UTC; the shipped legacy MT4 EA
            # still sends trade-server wall clock.
            assert _without_utc_time_edits(
                new[name]
            ) == _without_utc_time_edits(
                _without_price_digits_edit(
                    _without_snapshot_complete_edit(old[name])
                )
            ), name
            continue
        if name == "finaticExecutePlaceOrderCommand" and platform == "mt5":
            assert new[name] == _without_fill_evidence_edit(
                _without_tif_edits(old[name])
            ), name
            continue
        if name == "finaticExecutePlaceOrderCommand":
            assert new[name] == _without_tif_edits(old[name]), name
            continue
        assert new[name] == old[name], name


@pytest.mark.parametrize(("platform", "ea", "core", "legacy"), EAS)
def test_sync_history_only_changes_transport(
    platform: str, ea: Path, core: Path, legacy: Path
) -> None:
    body = _functions(ea)["finaticExecuteSyncHistoryCommand"]
    assert "finaticPostMinimalRoute" not in body
    if platform == "mt4":
        assert "finaticMt4HandleHistoryCommand" in body
        assert "finaticRecordCommandResult" not in body
        assert "finaticOutboxEnqueue" not in body
    else:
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
    source = _source(path)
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
    source = _source(path)
    builder = source[source.index("string finaticBuildTransactionEventJson") :]
    builder = builder[: builder.index("\n  }\n")]
    assert "finaticMt5DealSide((long)trans.deal_type)" in builder
    assert 'status = "cancelled"' not in builder
    assert "finaticMt5TerminalOrderStatus((long)trans.order_state)" in source
    assert '\\"time\\":\\"" + dealTime' in source
    assert '\\"time_open\\":\\"" + finaticUtcIso(openTime)' in source
    assert "TimeToString(" not in source
    assert "TimeTradeServer() - (long)TimeGMT()" in source


def test_mt4_fill_requires_verified_selected_execution_evidence() -> None:
    functions = _functions(MT4_EA)
    fill = functions["finaticMt4FillEvent"]
    assert "fillServerTime <= 0" in fill
    assert "TimeCurrent" not in fill
    assert "finaticUtcIso(fillServerTime)" in fill
    assert 'return("")' in fill
    assert '(side == "sell") ? "1" : "0"' in fill
    assert "finaticObligationsTick" in functions["finaticMt4DiffOrderPool"]
    source = MT4_EA.read_text()
    for forbidden in (
        "finaticRoundedServerUtcOffset",
        "finaticObserveTradeServerClock",
        "finaticServerUtcOffsetSeconds",
    ):
        assert forbidden not in source
    assert "finaticMt4UtcMilliseconds" in functions["finaticUtcIso"]
    history = functions["finaticExecuteSyncHistoryCommand"]
    assert "finaticMt4HandleHistoryCommand" in history
    assert "finaticRecordCommandResult" not in history


def test_new_headers_avoid_duplicate_mql4_local_declarations() -> None:
    # Native MQL4 non-strict locals are function-scoped, unlike C++ fixture locals.
    for header in MT4_EA.parent.glob("*.mqh"):
        for name, body in _functions(header).items():
            declarations = re.findall(
                r"(?:^|[;{}]\s*|for\s*\()\s*(?:bool|int|long|double|string|datetime)\s+(\w+)\s*(?:=|;|\[)",
                body,
                re.M,
            )
            assert len(declarations) == len(set(declarations)), (
                header.name,
                name,
            )


@pytest.mark.parametrize("path", [LEGACY_MT5, MT5_EA, LEGACY_MT4, MT4_EA])
def test_snapshot_accounts_carry_trade_mode_and_server(path: Path) -> None:
    """2026-12-12 staging: a MetaQuotes-Demo MT5 account (EA v1.0.3) was stored as
    live because the snapshot account row had neither trade mode nor server. Every
    EA now sends ``trade_mode`` (demo/contest/real) and ``server``."""
    functions = _functions(path)
    builder = functions["finaticBuildSnapshotInnerPayload"]
    assert '\\"server\\":\\"" + server' in builder
    assert '\\"trade_mode\\":\\"" + tradeMode' in builder
    assert "AccountInfoInteger(ACCOUNT_TRADE_MODE)" in builder
    assert (
        "finaticJsonEscape("
        in builder.split("string server =", 1)[1].split(";")[0]
    )
    mode_names = functions["finaticAccountTradeModeName"]
    for constant, name in (
        ("ACCOUNT_TRADE_MODE_DEMO", '"demo"'),
        ("ACCOUNT_TRADE_MODE_CONTEST", '"contest"'),
        ("ACCOUNT_TRADE_MODE_REAL", '"real"'),
    ):
        branch = mode_names.split(constant, 1)[1].split(";", 1)[0]
        assert name in branch, constant


def test_snapshot_account_contract_documents_trade_mode() -> None:
    from finatic_mt_connector.ea_reference.payload_contract import (
        default_snapshot_payload,
    )

    (account,) = default_snapshot_payload()["accounts"]
    assert account["trade_mode"] in {"demo", "contest", "real"}
    assert account["server"]


def test_mt5_fill_time_survives_a_history_miss() -> None:
    """A just-added deal can be missing from the history cache: retry, then fall back to the
    trade-server clock converted exactly like DEAL_TIME, never an empty time."""
    source = (REF / "mt5/MT5ConnectorEA.mq5").read_text(encoding="utf-8")
    helper = source[source.index("string connectorDealTimeUtcIso") :]
    helper = helper[: helper.index("\n  }\n")]
    assert "for(int attempt = 0; attempt < 5; attempt++)" in helper
    assert "HistorySelect(" in helper
    assert "return(connectorUtcIso(TimeTradeServer()));" in helper
    assert "string dealTime = connectorDealTimeUtcIso(trans.deal);" in source
    assert 'string dealTime = "";' not in source


def test_mt5_market_ack_carries_fill_price_and_time() -> None:
    """MqlTradeResult.price is 0 under market execution at many brokers: the market command
    result falls back to the deal's DEAL_PRICE and sends fill_price + executed_at, and sends
    nothing (never an invented price) when neither is known."""
    source = (REF / "mt5/MT5ConnectorEA.mq5").read_text(encoding="utf-8")
    helper = source[source.index("string connectorMarketFillEvidenceJson") :]
    helper = helper[: helper.index("\n  }\n")]
    assert "double fillPrice = tradeResult.price;" in helper
    assert "HistoryDealGetDouble(tradeResult.deal, DEAL_PRICE)" in helper
    assert 'if(fillPrice <= 0.0)\n      return("");' in helper
    assert '\\"fill_price\\":' in helper
    assert '\\"executed_at\\":' in helper
    assert (
        'string fillEvidence = (orderTypeValue == "market") ? '
        "connectorMarketFillEvidenceJson(tradeResult)" in source
    )


def test_mt5_close_position_command_closes_by_ticket() -> None:
    """close_position reduces one position by ticket (hedging and netting), refuses a gone
    ticket or an oversize volume clearly, and reports the fill like a market order."""
    source = (REF / "mt5/MT5ConnectorEA.mq5").read_text(encoding="utf-8")
    assert 'commandKind == "close_position"' in source
    body = source[source.index("void connectorExecuteClosePositionCommand") :]
    body = body[: body.index("\n  }\n")]
    assert "PositionSelectByTicket((ulong)positionTicket)" in body
    assert "position not found (already closed)" in body
    assert "volume exceeds the position size" in body
    assert "tradeRequest.action = TRADE_ACTION_DEAL;" in body
    assert "tradeRequest.position = (ulong)positionTicket;" in body
    assert "ORDER_TYPE_SELL : ORDER_TYPE_BUY" in body
    assert "connectorMarketFillEvidenceJson(tradeResult)" in body
    # An opposite order without the position field would open a new position.
    assert "TRADE_ACTION_PENDING" not in body


@pytest.mark.parametrize(
    ("path", "cap"),
    [("mt5/MT5ConnectorEA.mq5", "1000"), ("mt4/MT4ConnectorEA.mq4", "200")],
)
def test_get_bars_command_is_read_only_capped_and_dispatched(
    path: str, cap: str
) -> None:
    """get_bars reads terminal history only: no order calls, capped rows, raw server times
    with both clocks so Core converts, and an unknown-kind EA (older) still answers
    'unsupported command kind' (the dispatcher else-branch is untouched)."""
    source = (REF / path).read_text(encoding="utf-8")
    assert 'commandKind == "get_bars"' in source
    body = source[source.index("void connectorExecuteGetBarsCommand") :]
    body = body[: body.index("\n  }\n")]
    assert f"maxBars > {cap}" in body
    for clock in ("server_now_ts", "gmt_now_ts", "server_offset_s"):
        assert clock in body
    assert "truncated" in body
    for forbidden in (
        "OrderSend",
        "OrderClose",
        "OrderModify",
        "OrderDelete",
        "PositionClose",
    ):
        assert forbidden not in body
    assert "unsupported command kind" in source
