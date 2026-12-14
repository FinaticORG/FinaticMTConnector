"""Execute production MQL journal functions as C++ against a UTF-16 fake filesystem.

Only string literals and MQL array syntax are adapted; control flow is unchanged.
Requires g++; this is not a MetaEditor or real-terminal filesystem validation.
"""

import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
from test_mql_sync_ea_contract import MT4_CORE, MT4_EA, MT5_EA, _functions


@pytest.fixture(scope="module")
def journal_binary(tmp_path_factory: pytest.TempPathFactory) -> Path:
    compiler = shutil.which("g++")
    assert compiler is not None, "g++ is required for the MQL behavior gate"
    source = Path(os.environ.get("FINATIC_JOURNAL_SOURCE", str(MT4_CORE)))
    functions = _functions(source)
    names = (
        "finaticLineComplete",
        "finaticFileName",
        "finaticEscapeLine",
        "finaticJournalTailComplete",
        "finaticVerifyTailRecord",
        "finaticAppendLine",
        "finaticLineBody",
        "finaticSplitFields",
        "finaticUnescapeLine",
        "finaticReadLines",
        "finaticRewriteLines",
        "finaticNewEpoch",
        "finaticOutboxRewrite",
        "finaticOutboxLoad",
        "finaticOutboxAppendRaw",
        "finaticOutboxEnqueue",
        "finaticOutboxAck",
        "finaticResultFind",
        "finaticResultAdd",
        "finaticResultsLoad",
        "finaticResultsDrop",
        "finaticSeenFind",
        "finaticSeenRewrite",
        "finaticSeenLoad",
        "finaticSeenMark",
        "finaticBuildCommandResult",
        "finaticRecordCommandResult",
        "finaticRecordIndeterminate",
        "finaticHandleCommand",
        "finaticUpdateRunnerRole",
        "finaticProcessSyncResponse",
        "finaticSyncTick",
        "finaticSyncInit",
    )
    # Optional new helper allows behavioral falsification on the prior source.
    body = "\n".join(functions[n] for n in names if n in functions)
    for platform, path in (("mt4", MT4_EA), ("mt5", MT5_EA)):
        body += "\n" + _functions(path)["OnInit"].replace(
            "int OnInit()", f"int test_{platform}_init()"
        )
    body = re.sub(r"(string|int) &(\w+)\[\]", r"std::vector<\1> &\2", body)
    body = re.sub(r"(string|int) (\w+)\[\];", r"std::vector<\1> \2;", body)
    token = re.compile(r'//[^\n]*|"(?:\\.|[^"\\])*"')
    body = token.sub(
        lambda m: m[0] if m[0].startswith("//") else "u" + m[0], body
    )
    harness = Path(__file__).parents[1] / "mql/journal_harness.cpp"
    generated = harness.read_text().replace(
        "// INSERT_PRODUCTION_FUNCTIONS", body
    )
    directory = tmp_path_factory.mktemp("mql-journal")
    cpp = directory / "journal.cpp"
    binary = directory / "journal"
    cpp.write_text(generated)
    result = subprocess.run(
        [compiler, "-std=c++17", "-O0", str(cpp), "-o", str(binary)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    return binary


@pytest.mark.parametrize(
    "case",
    [
        "open",
        "seek",
        "short",
        "zero",
        "success",
        "restart_tail",
        "missing_newline",
        "odd_tail",
        "results_tail",
        "seen_tail",
        "append_tail",
        "read",
        "size",
        "invalid_line",
        "capacity",
        "command_p_open",
        "command_p_short",
        "command_s_short",
        "command_r_short",
        "command_success",
        "predispatch_compact_failure",
        "rewrite_success",
        "ack_success",
        "startup_success",
        "identity_corrupt",
        "identity_empty",
        "identity_missing",
        "identity_duplicate",
        "identity_gap",
        "sequence_exhausted",
        "bom_only_results",
        "seen_compact_failure",
        "seen_pending_retention",
        "seen_pending_capacity",
        "rewrite_short",
        "rewrite_open",
        "rewrite_move",
        "outbox_ack_failure",
        "results_ack_failure",
        "response_ack_failure",
        "startup_header_failure",
        "startup_read_failure",
        "startup_mt4",
        "startup_mt5",
    ],
)
def test_journal_io_failures(journal_binary: Path, case: str) -> None:
    result = subprocess.run(
        [str(journal_binary), case],
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )
    assert result.returncode == 0, result.stderr


def test_rewrite_commit_loops_are_mql4_function_scope_safe() -> None:
    # Non-strict MQL4 rejects a repeated for-loop declaration in one function,
    # even though the C++ behavioral harness permits block-local shadowing.
    functions = _functions(MT4_CORE)
    for name in (
        "finaticOutboxAck",
        "finaticResultsDrop",
        "finaticSeenRewrite",
    ):
        declarations = re.findall(
            r"for[(]int ([a-zA-Z_][a-zA-Z_0-9]*) =", functions[name]
        )
        assert len(declarations) == len(set(declarations)), name
