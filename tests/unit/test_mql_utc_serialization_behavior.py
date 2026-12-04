"""Execute actual policy, UTC wrapper, snapshot and deferred-history MQL as C++."""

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


@pytest.fixture(scope="module")
def serialization_binary(tmp_path_factory: pytest.TempPathFactory) -> Path:
    compiler = shutil.which("g++")
    assert compiler
    ea = (MT4 / "FinaticMT4SyncEA.mq4").read_text()
    core = (MT4 / "FinaticSyncCore.mqh").read_text()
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
        (MT4 / "FinaticDurableTransport.mqh").read_text(),
        "string finaticCheckedFrame(",
        "bool finaticMt4ScopeValid(",
    )
    source += (MT4 / "FinaticDeferredHistory.mqh").read_text()
    source = re.sub(
        r"(FinaticUtcPeriod|string|int|datetime) &(\w+)\[\]",
        r"std::vector<\1> &\2",
        source,
    )
    source = re.sub(
        r"(FinaticUtcPeriod|string|int|datetime) (\w+)\[\];",
        r"std::vector<\1> \2;",
        source,
    )
    harness = (ROOT / "tests/mql/utc_serialization_harness.cpp").read_text()
    directory = tmp_path_factory.mktemp("mql-serialization")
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


@pytest.mark.parametrize(
    "mode", ["scan-partial", "scan-token", "scan-verified"]
)
def test_unanswerable_scan_command_keeps_durable_hold(
    serialization_binary: Path, mode: str
) -> None:
    # Partial/malformed echo cannot renew a scan; a verified policy has no page
    # emitter yet. Both keep the durable original obligation, with no result.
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
