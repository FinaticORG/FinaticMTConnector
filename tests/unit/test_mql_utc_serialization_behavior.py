"""Execute actual policy, UTC wrapper, snapshot and deferred-history MQL as C++."""

import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
MT4 = ROOT / "src/finatic_mt_connector/ea_reference/mt4"


def section(source: str, start: str, end: str) -> str:
    return source[source.index(start) : source.index(end, source.index(start))]


FIXTURE = ROOT / "tests/fixtures/mt4_utc_policy_synthetic.json"


def production_source() -> str:
    ea = (MT4 / "FinaticMT4SyncEA.mq4").read_text()
    core = (MT4.parent / "shared/FinaticSyncCore.mqh").read_text()
    source = (MT4 / "FinaticUtcPolicy.mqh").read_text()
    source += (
        (MT4 / "FinaticVerifiedPolicy.mqh")
        .read_text()
        .replace('#include "FinaticUtcPolicy.mqh"', "")
    )
    source += section(ea, "string finaticUtcIso(", "//--- MT4 order-pool diff")
    source += section(
        ea, "string finaticMt4FillEvent(", "string finaticMt4PositionEvent("
    )
    source += section(
        ea,
        "bool finaticIsMarketPositionOrderType(",
        "int finaticExtractJsonIntField",
    )
    source += section(core, "string finaticEscapeLine(", "// Splits")
    source += section(
        core, "int finaticSplitFields(", "string finaticFileName("
    )
    source += section(
        (MT4 / "FinaticDurableTransport.mqh").read_text(),
        "string finaticCheckedFrame(",
        "bool finaticMt4ScopeValid(",
    )
    source += (MT4 / "FinaticDeferredHistory.mqh").read_text()
    return source


def build(
    tmp_path_factory: pytest.TempPathFactory, source: str, label: str
) -> Path:
    compiler = shutil.which("g++")
    assert compiler
    source = re.sub(
        r"(FinaticUtcPeriod|string|int|long|char|datetime) &(\w+)\[\]",
        r"std::vector<\1> &\2",
        source,
    )
    source = re.sub(
        r"(FinaticUtcPeriod|string|int|long|char|datetime) (\w+)\[\];",
        r"std::vector<\1> \2;",
        source,
    )
    harness = (ROOT / "tests/mql/utc_serialization_harness.cpp").read_text()
    directory = tmp_path_factory.mktemp("mql-serialization-" + label)
    cpp = directory / "serialization.cpp"
    cpp.write_text(harness.replace("// PRODUCTION_SOURCE", source))
    binary = directory / "serialization"
    built = subprocess.run(
        [compiler, "-std=c++17", str(cpp), "-o", str(binary)],
        capture_output=True,
        text=True,
    )
    assert built.returncode == 0, built.stderr
    return binary


@pytest.fixture(scope="module")
def serialization_binary(tmp_path_factory: pytest.TempPathFactory) -> Path:
    return build(tmp_path_factory, production_source(), "production")


def run(binary: Path, mode: str) -> list[str]:
    result = subprocess.run([str(binary), mode], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    return result.stdout.splitlines()


def test_empty_real_allowlist_and_zero_sentinel(
    serialization_binary: Path,
) -> None:
    assert run(serialization_binary, "missing") == [
        "0 0 0 1 0 policy_missing",
        "",
    ]


@pytest.mark.parametrize("mode", ["server", "account", "connector"])
def test_exact_scope_mismatch(serialization_binary: Path, mode: str) -> None:
    assert run(serialization_binary, mode) == ["0 0 policy_wrong_scope", ""]


@pytest.mark.parametrize(
    ("mode", "diagnostic"),
    [
        ("fold", "time_fold"),
        ("gap", "time_gap"),
        ("partial", "policy_incomplete_coverage"),
        ("invalid", "policy_invalid"),
        ("allocation", "policy_invalid"),
    ],
)
def test_unresolved_policy_and_time(
    serialization_binary: Path, mode: str, diagnostic: str
) -> None:
    assert run(serialization_binary, mode) == [f"0 0 {diagnostic}", ""]


def test_frozen_copy_and_reinitialization_rejected(
    serialization_binary: Path,
) -> None:
    assert run(serialization_binary, "frozen") == [
        "0 1 1699992800000 ok",
        "2023-11-14T20:13:20Z",
    ]


def test_snapshot_serializes_verified_event_date(
    serialization_binary: Path,
) -> None:
    snapshot = json.loads(run(serialization_binary, "snapshot")[0])
    assert snapshot["positions"][0]["time_open"] == "2023-11-14T20:13:20Z"
    assert snapshot["orders"][1]["time_setup"] == "2023-11-14T20:13:20Z"


@pytest.mark.parametrize(
    "mode",
    ["snapshot-zero", "snapshot-selection", "snapshot-struct", "snapshot-race"],
)
def test_snapshot_wholly_withheld(
    serialization_binary: Path, mode: str
) -> None:
    assert run(serialization_binary, mode) == [""]


def test_history_obligation_restart_duplicate_and_no_result(
    serialization_binary: Path,
) -> None:
    assert run(serialization_binary, "history") == ["1 1 1 1 0 0", "1 1 1 0"]


@pytest.mark.parametrize(
    "mode",
    [
        "history-append",
        "history-allocation",
        "history-tail",
        "history-conflict",
        "history-scope",
    ],
)
def test_history_failure_latches_without_completion(
    serialization_binary: Path, mode: str
) -> None:
    assert run(serialization_binary, mode)[-1] == "1 0 0"


def test_history_freezes_unfiltered_inventory_across_retry_and_expiry(
    serialization_binary: Path,
) -> None:
    result = run(serialization_binary, "history-freeze")
    assert result[0] == "1 1 1 1 0"
    frozen = json.loads(result[1])
    assert frozen["total"] == 2
    assert frozen["broker_cutoff_wall"] == 1700000010
    assert [row["open_wall"] for row in frozen["rows"]] == [
        1700000000,
        1700000000,
    ]


@pytest.mark.parametrize(
    ("mode", "expected"),
    [
        ("selection", "0 0 1 0 0"),
        ("append", "0 0 1 0 1"),
        ("expiry", "0 0 1 0 0"),
        ("corrupt", "1 0 0 1 1"),
    ],
)
def test_history_freeze_failure_withholds(
    serialization_binary: Path, mode: str, expected: str
) -> None:
    assert run(serialization_binary, "history-freeze-" + mode) == [expected]


def test_history_retry_backoff_and_frozen_no_reread(
    serialization_binary: Path,
) -> None:
    assert run(serialization_binary, "history-cadence") == ["1 1 1 60000"]
    assert run(serialization_binary, "history-backoff") == ["2 4 60000"]


def test_history_metadata_utc_minimum_and_sentinels(
    serialization_binary: Path,
) -> None:
    result = run(serialization_binary, "metadata")
    assert (
        result[0]
        == '1 {"from_timestamp_ms":0,"earliest_available_ms":1699992800000}'
    )
    assert result[1] == '1 {"from_timestamp_ms":0,"earliest_available_ms":0}'
    assert result[2] == "0 "


def test_history_metadata_fold_withholds_whole_object(
    serialization_binary: Path,
) -> None:
    assert run(serialization_binary, "metadata-fold") == ["0 "]


def test_fill_serializer_uses_actual_execution_and_full_precision(
    serialization_binary: Path,
) -> None:
    payload = json.loads(run(serialization_binary, "fill")[0])["payload"]
    assert payload["time"] == "2023-11-14T20:13:20Z"
    assert payload["price"] == 1.23456789
    assert payload["volume"] == 0.12345678
    assert payload["deal_type"] == 1


@pytest.mark.parametrize(
    "mode", ["fill-zero", "fill-missing-policy", "fill-symbol", "fill-price"]
)
def test_fill_serializer_never_invents_missing_evidence(
    serialization_binary: Path, mode: str
) -> None:
    assert run(serialization_binary, mode) == [""]


SCAN_ECHO = {
    "scan_id": "0b6c2f3e-1d2a-4c5b-9e8f-7a6b5c4d3e2f",
    "scan_generation": 2,
    "page_seq": 1,
    "page_attempt": 3,
}


@pytest.mark.parametrize(
    ("mode", "status", "reason_code"),
    [
        ("scan-unresolved", "deferred", "utc_policy_unresolved"),
        ("scan-scope", "deferred", "utc_policy_scope_mismatch"),
        # Verified policy, but page 1 of a scan with no frozen inventory here:
        # never re-frozen mid-scan.
        ("scan-verified", "deferred", "journal_unavailable"),
        ("scan-expired", "expired", None),
        ("scan-missing-expiry", "rejected", None),
    ],
)
def test_scan_aware_history_answers_with_exact_echo_and_no_page(
    serialization_binary: Path, mode: str, status: str, reason_code: str | None
) -> None:
    # Answered once, never held, no event; redelivery after a lost ACK and a
    # restart re-reports the byte-identical stored answer (no second decision).
    counters, raw = run(serialization_binary, mode)
    assert counters == "1 1 1 1 0 0 2 0 0 1"
    result = json.loads(raw)
    assert {key: result[key] for key in SCAN_ECHO} == SCAN_ECHO
    assert result["command_id"] == "c1"
    assert result["op"] == "sync_history"
    assert result["status"] == status
    assert result["executed"] is False
    assert result["accepted"] is False
    assert result.get("reason_code") == reason_code
    # Offsets/totals are not identity and are never echoed back as progress.
    assert not {"deal_offset", "pagination", "events"} & result.keys()


@pytest.mark.parametrize("mode", ["scan-partial", "scan-token"])
def test_unanswerable_scan_command_keeps_durable_hold(
    serialization_binary: Path, mode: str
) -> None:
    # Partial/malformed echo cannot renew a scan: the durable original
    # obligation stays, with no result.
    assert run(serialization_binary, mode) == ["1 1 1 1 1 1 0 0 0 1", ""]


@pytest.mark.parametrize(
    "mode",
    [
        "scan-redeliver-expired",
        "scan-redeliver-verified",
        "scan-redeliver-both",
    ],
)
def test_scan_redelivery_after_state_change_reports_stored_answer(
    serialization_binary: Path, mode: str
) -> None:
    # Answered as deferred, then the clock passes expires_at_ms and/or the
    # policy becomes verified before redelivery. The seen-store fence must
    # re-report the byte-identical stored deferral: no new seen row, no hold
    # obligation, no history-deferred journal line, no event.
    counters, first, redelivery = run(serialization_binary, mode)
    assert counters == "1 1 1 1 0 0 2 0 0 1"
    seen_rows, second = redelivery.split(" ", 1)
    assert seen_rows == "1"
    assert second == first
    result = json.loads(first)
    assert result["status"] == "deferred"
    assert result["reason_code"] == "utc_policy_unresolved"
    assert {key: result[key] for key in SCAN_ECHO} == SCAN_ECHO


def test_scan_answer_journal_failure_latches(
    serialization_binary: Path,
) -> None:
    assert run(serialization_binary, "scan-record-fail") == [
        "1 1 0 1 0 0 0 0 1 1",
        "",
    ]


def history(raw: str) -> dict:
    event = json.loads(raw)
    assert event["event_type"] == "history.batch"
    return event["payload"]["history"]


def assert_page_flow(lines: list[str]) -> None:
    r0, p0, r1, p1, counts = lines
    first, second = history(p0), history(p1)
    assert counts == "1 2 2 0"
    for seq, result, page in [(0, r0, first), (1, r1, second)]:
        answer = json.loads(result)
        assert answer["status"] == "ok"
        assert answer["accepted"] is True
        assert answer["executed"] is True
        echo = {
            **SCAN_ECHO,
            "scan_generation": 4,
            "page_seq": seq,
            "page_attempt": 1,
        }
        assert {k: answer[k] for k in echo} == echo
        assert {k: page["pagination"][k] for k in echo} == echo
        assert page["history_total_orders"] == 4
        assert page["order_page_rows"] == 2  # consumed slots, NOT emitted rows
        assert page["from_timestamp_ms"] == 0
        assert page["earliest_available_ms"] == 1699982800000
        assert page["deals"] == []
    assert first["order_offset"] == 0
    assert first["has_more_orders"] is True
    assert second["order_offset"] == 2
    assert second["has_more_orders"] is False
    assert [r["order_id"] for r in first["orders"]] == [
        "10"
    ]  # balance slot consumed
    assert [r["order_id"] for r in second["orders"]] == ["30", "40"]
    assert first["orders"][0]["open_time"] == "2023-11-14T20:13:20Z"
    # Live terminal changed this close time and added ticket 5 after page 0.
    assert second["orders"][0]["close_time"] == "2023-11-15T10:16:40Z"
    assert second["orders"][1]["close_time"] == ""  # zero sentinel, never epoch


def test_page_flow_uses_frozen_sorted_slots_after_restart(
    serialization_binary: Path,
) -> None:
    assert_page_flow(run(serialization_binary, "page-flow"))


def test_page_redelivery_stays_identical_after_policy_clock_and_inventory_change(
    serialization_binary: Path,
) -> None:
    first, page, counts, replay = run(serialization_binary, "page-redelivery")
    assert first == replay
    assert json.loads(first)["status"] == "ok"
    assert history(page)["orders"][0]["order_id"] == "10"
    assert counts == "1 1 1 0"  # exactly one prepared payload, no new event


def test_prepared_page_crash_recovery_precedes_policy_checks(
    serialization_binary: Path,
) -> None:
    counts, result, final_counts, page = run(serialization_binary, "page-crash")
    assert counts == "1 1 1"  # prepared page; no command result persisted
    assert json.loads(result)["status"] == "ok"
    assert final_counts == "1 1"  # no duplicate prepared event after restart
    assert history(page)["pagination"]["page_seq"] == 0


@pytest.mark.parametrize(
    ("mode", "reason"),
    [
        ("page-unresolved", "utc_policy_unresolved"),
        ("page-unresolved-row", "utc_policy_unresolved"),
        ("page-row-zero", "utc_policy_unresolved"),
        ("page-local", "utc_policy_unresolved"),
        ("page-duplicate", "journal_unavailable"),
        ("page-select-fail", "journal_unavailable"),
        ("page-race", "journal_unavailable"),
    ],
)
def test_page_wholly_withheld(
    serialization_binary: Path, mode: str, reason: str
) -> None:
    result, page, counts = run(serialization_binary, mode)
    assert page == ""
    assert counts == "0 0"
    assert json.loads(result)["reason_code"] == reason
    assert json.loads(result)["status"] == "deferred"


def test_freeze_rejects_row_content_change_between_observations(
    serialization_binary: Path,
) -> None:
    """Review of 65ac557: only the row content (volume) changes between the two
    freeze observations; ticket and times stay the same. Nothing is frozen."""
    result, page, counts, inventories = run(
        serialization_binary, "page-row-content-race"
    )
    assert json.loads(result)["status"] == "deferred"
    assert json.loads(result)["reason_code"] == "journal_unavailable"
    assert page == ""
    assert counts == "0 0"
    assert inventories == "0"  # no inventory file published


def test_scan_page_with_nonzero_deal_total_is_rejected(
    serialization_binary: Path,
) -> None:
    """MT4 has no deals: a cursor carrying deal_total != 0 belongs to another
    inventory and must be rejected without enqueuing a page."""
    result, page, counts, _ = run(serialization_binary, "page-deal-total")
    assert json.loads(result)["status"] == "rejected"
    assert page == ""
    assert counts == "0 0"


def test_missing_inventory_later_page_is_never_refrozen(
    serialization_binary: Path,
) -> None:
    result, counts = run(serialization_binary, "page-late-freeze")
    assert json.loads(result)["reason_code"] == "journal_unavailable"
    assert counts == "0 0"


def test_new_page_cannot_mix_policy_with_existing_scan(
    serialization_binary: Path,
) -> None:
    _, _, result, page, counts = run(serialization_binary, "page-policy-change")
    assert json.loads(result)["reason_code"] == "utc_policy_scope_mismatch"
    assert page == ""
    assert counts == "1 1 1 0"


def test_frozen_page_partition_cannot_change(
    serialization_binary: Path,
) -> None:
    _, _, result, page, counts = run(serialization_binary, "page-window-change")
    assert json.loads(result)["status"] == "rejected"
    assert page == ""
    assert counts == "1 1 1 0"


def test_corrupt_inventory_fail_stops_without_result(
    serialization_binary: Path,
) -> None:
    _, _, result, page, counts = run(serialization_binary, "page-corrupt")
    assert result == page == ""
    assert counts == "1 1 1 1"


def test_empty_inventory_is_valid_but_storage_failure_is_not(
    serialization_binary: Path,
) -> None:
    result, page, counts = run(serialization_binary, "page-empty")
    assert json.loads(result)["status"] == "ok"
    block = history(page)
    assert block["orders"] == []
    assert block["earliest_available_ms"] == 0
    assert block["order_page_rows"] == block["history_total_orders"] == 0
    assert block["has_more_orders"] is False
    assert counts == "1 0"
    assert run(serialization_binary, "page-storage-fail") == ["", "", "0 1"]


def test_utc_minimum_is_not_conversion_of_wall_minimum(
    serialization_binary: Path,
) -> None:
    _, page, _ = run(serialization_binary, "page-minimum")
    assert history(page)["earliest_available_ms"] == 100050000


def test_incremental_keeps_server_local_filter_and_converts_frozen_cutoff(
    serialization_binary: Path,
) -> None:
    _, page, _ = run(serialization_binary, "page-local-filter")
    block = history(page)
    # Incoming UTC from_timestamp_ms is deliberately different. Preserve MT4's
    # local lookback (brokerNow - lookback_days), then serialize it in UTC.
    assert block["from_timestamp_ms"] == 1700001800000
    assert [r["order_id"] for r in block["orders"]] == ["30"]
    assert block["order_page_rows"] == 3
    assert block["has_more_orders"] is False


def test_resumed_cursor_can_carry_previous_inventory_total(
    serialization_binary: Path,
) -> None:
    _, page, _ = run(serialization_binary, "page-legacy-total")
    assert history(page)["history_total_orders"] == 4
    result, page, counts = run(serialization_binary, "page-offset")
    assert json.loads(result)["status"] == "rejected"
    assert page == ""
    assert counts == "0 0"


def test_synthetic_package_canonical_digest_matches_fixture(
    serialization_binary: Path,
) -> None:
    fixture = json.loads(FIXTURE.read_text())
    scope = fixture["scope"]
    canonical = "finatic-mt4-utc-policy/v1\n"
    for key, value in {
        **scope,
        **{k: fixture[k] for k in ("version", "provenance", "evidence_date")},
    }.items():
        canonical += f"{key}={value}\n"
    canonical += "".join(
        "period=" + ",".join(map(str, p)) + "\n" for p in fixture["periods"]
    )
    assert canonical == fixture["canonical_ascii"]
    digest, *lines = run(serialization_binary, "policy-digest")
    assert "\n".join(lines) + "\n" == canonical
    assert (
        digest
        == fixture["sha256"]
        == hashlib.sha256(canonical.encode("ascii")).hexdigest()
    )


@pytest.mark.parametrize("mode", ["wrong", "field", "text", "crypt"])
def test_package_digest_binds_content_and_fails_closed(
    serialization_binary: Path, mode: str
) -> None:
    assert run(serialization_binary, "policy-digest-" + mode) == [
        "0 0 policy_invalid"
    ]


MUTATIONS = {
    "slot-count": (
        "int slots = end - first;",
        "int slots = emitted;",
        "page-flow",
    ),
    "no-sort": ("order[k] = scratch[k];", "order[k] = k;", "page-flow"),
    "drop-echo": ('+ more + "," + echo + "}"', '+ more + "}"', "page-flow"),
    "mix-policy": (
        "else if(g_scanPolicyVersion != g_policyVersion || g_scanPolicyDigest != g_policyDigest)",
        "else if(false)",
        "page-policy-change",
    ),
    "late-refreeze": (
        "pageSeq != 0 || !finaticMt4HistoryScanFreeze",
        "false || !finaticMt4HistoryScanFreeze",
        "page-late-freeze",
    ),
    "partial-page": (
        "if(!finaticMt4HistoryRowTime(g_scanOpen[slot], openIso, openMs) ||\n         !finaticMt4HistoryRowTime(g_scanClose[slot], closeIso, closeMs))\n         return(0);",
        "if(!finaticMt4HistoryRowTime(g_scanOpen[slot], openIso, openMs) ||\n         !finaticMt4HistoryRowTime(g_scanClose[slot], closeIso, closeMs))\n         continue;",
        "page-unresolved-row",
    ),
    "unbound-digest": (
        'canonical == "" || digest != finaticMt4PolicyContentDigest(canonical)',
        'canonical == ""',
        "policy-digest-wrong",
    ),
    "lost-result-fence": (
        "if(seenIndex >= 0)\n     {\n      // Redelivery",
        "if(false)\n     {\n      // Redelivery",
        "page-redelivery",
    ),
    "freeze-row-content": (
        " || finaticMt4HistorySelectedRow() != rows[verifySlot])",
        ")",
        "page-row-content-race",
    ),
    "deal-total": (
        "fromState < 0 || dealTotal != 0 ||",
        "fromState < 0 ||",
        "page-deal-total",
    ),
    "mutable-window": (
        "if(initial != g_scanInitial || maxRows != g_scanMaxRows)",
        "if(false)",
        "page-window-change",
    ),
}


@pytest.mark.parametrize("mutation", MUTATIONS)
def test_mutation_control_detects_new_guard_removal(
    tmp_path_factory: pytest.TempPathFactory, mutation: str
) -> None:
    source = production_source()
    old, new, mode = MUTATIONS[mutation]
    assert source.count(old) == 1
    changed = build(tmp_path_factory, source.replace(old, new), mutation)
    lines = run(changed, mode)
    if mode == "page-flow":
        with pytest.raises((AssertionError, KeyError, ValueError)):
            assert_page_flow(lines)
    elif mode == "page-redelivery":
        # Removing the result fence can be hidden by the prepared-page fence;
        # remove that too for the counterfactual, proving at least one durable
        # original-answer path is necessary across a changed clock/policy.
        source = source.replace(old, new).replace(
            "if(prepared >= 0)", "if(false)"
        )
        changed = build(tmp_path_factory, source, mutation + "-both")
        lines = run(changed, mode)
        assert lines[0] != lines[-1]
    elif mode == "page-policy-change":
        assert lines[3] != ""  # old guard would allow a mixed-policy page
    elif mode == "page-late-freeze":
        assert json.loads(lines[0])["status"] == "ok"
    elif mode == "page-unresolved-row":
        assert json.loads(lines[0])["status"] == "ok"
        assert lines[1] != ""
    elif mode in {"page-row-content-race", "page-deal-total"}:
        assert json.loads(lines[0])["status"] == "ok"
        assert lines[1] != ""  # a page was enqueued without the guard
    elif mode == "page-window-change":
        assert lines[3] != ""
    else:
        assert lines == ["1 1 ok"]
