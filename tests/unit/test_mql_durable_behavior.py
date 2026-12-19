"""Execute production durable/resolver functions against a synthetic UTF-16 API.

Fresh subprocesses reload a persisted fake filesystem at every write/replace
boundary. This models process loss, NOT power-loss durability, native Windows
locking/rename, MetaEditor compilation, broker behavior, HMAC, or UTC conversion.
Only MQL arrays and UTF-16 string literal syntax are translated. Fill construction
is a synthetic policy stub; the actual production resolver/transport executes.
"""

import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
from test_mql_sync_ea_contract import MT4_CORE, MT4_EA, MT5_CORE, _functions

# Core functions of the sync loop executed with FINATIC_DURABLE_MT4 defined.
SYNC_LOOP_NAMES = (
    "finaticResultFind",
    "finaticResultsLoad",
    "finaticResultAdd",
    "finaticResultsDrop",
    "finaticSeenFind",
    "finaticSeenRewrite",
    "finaticSeenLoad",
    "finaticSeenMark",
    "finaticBuildCommandResult",
    "finaticRecordCommandResult",
    "finaticPostCommandResultDetailed",
    "finaticDirectInteger",
    "finaticServerNowMs",
    "finaticDispatchCommand",
    "finaticRecordIndeterminate",
    "finaticHandleCommand",
    "finaticApplyNextDelay",
    "finaticFailureBackoff",
    "finaticUpdateRunnerRole",
    "finaticProcessSyncResponse",
    "finaticSyncOnce",
)

# Mutation controls: each removes one claimed scope/watermark guard.
SYNC_LOOP_MUTATIONS = {
    "skip-response-scope",
    "skip-dispatch-scope",
    "skip-sent-watermark-save",
}


def _disable_once(text: str, old: str) -> str:
    assert text.count(old) == 1, old
    return text.replace(old, "if(false && " + old[3:])


def _mutate_sync_loop(functions: dict[str, str], mutation: str) -> None:
    guard = "if(!finaticMt4ScopeValid())"
    if mutation == "skip-response-scope":
        name = "finaticProcessSyncResponse"
        functions[name] = _disable_once(functions[name], guard)
    elif mutation == "skip-dispatch-scope":
        name = "finaticHandleCommand"
        fence = 'finaticSeenMark(commandId, "P", "")'
        head, tail = functions[name].split(fence)
        functions[name] = head + fence + _disable_once(tail, guard)
    elif mutation == "skip-sent-watermark-save":
        name = "finaticSyncOnce"
        functions[name] = _disable_once(
            functions[name],
            "if(g_lastSentSeq != g_savedSentSeq && !finaticDurableSave())",
        )


def _build(
    tmp_path_factory: pytest.TempPathFactory, core: Path, label: str
) -> Path:
    compiler = shutil.which("g++")
    assert compiler is not None, "g++ is required for durable behavior tests"
    functions = _functions(core)
    mutation = os.environ.get("FINATIC_DURABLE_MUTATION", "")
    if mutation in SYNC_LOOP_MUTATIONS:
        _mutate_sync_loop(functions, mutation)
    names = (
        "finaticEscapeLine",
        "finaticUnescapeLine",
        "finaticLineComplete",
        "finaticLineBody",
        "finaticSplitFields",
        "finaticFileName",
        "finaticReadLines",
        "finaticJournalTailComplete",
        "finaticVerifyTailRecord",
        "finaticAppendLine",
        "finaticRewriteLines",
        "finaticNewEpoch",
        "finaticOutboxRewrite",
        "finaticOutboxLoad",
        "finaticOutboxAppendRaw",
        "finaticOutboxEnqueue",
        "finaticOutboxAck",
    )
    body = "\n".join(functions[name] for name in names)
    for header in ("FinaticDurableTransport.mqh", "FinaticMt4Obligations.mqh"):
        body += "\n" + (MT4_EA.parent / header).read_text()
    body += "\n" + "\n".join(
        functions[name]
        for name in (
            "finaticSyncCapsJson",
            "finaticSnapshotDue",
            "finaticBuildSyncBody",
            *SYNC_LOOP_NAMES,
        )
    )
    if mutation == "send-unready":
        old = "if(!finaticDurableReady(g_obSeq[index]))"
        assert old in body
        body = body.replace(
            old, "if(false && !finaticDurableReady(g_obSeq[index]))"
        )
    elif mutation == "skip-observation-commit":
        old = "if(!finaticObservationsSave())"
        assert old in body
        body = body.replace(old, "if(false && !finaticObservationsSave())")
    else:
        assert not mutation or mutation in SYNC_LOOP_MUTATIONS, (
            "Unknown mutation control"
        )
    body = re.sub(r"(\w+) &(\w+)\[\]", r"std::vector<\1> &\2", body)
    body = re.sub(r"(\w+) (\w+)\[\];", r"std::vector<\1> \2;", body)
    token = re.compile(r'//[^\n]*|"(?:\\.|[^"\\])*"')
    body = token.sub(
        lambda m: m[0] if m[0].startswith("//") else "u" + m[0], body
    )
    harness = Path(__file__).parents[1] / "mql/durable_harness.cpp"
    generated = harness.read_text().replace(
        "// INSERT_PRODUCTION_FUNCTIONS", body
    )
    directory = tmp_path_factory.mktemp(f"mql-durable-{label}")
    cpp, binary = directory / "durable.cpp", directory / "durable"
    cpp.write_text(generated)
    result = subprocess.run(
        [compiler, "-std=c++17", "-O0", str(cpp), "-o", str(binary)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    return binary


@pytest.fixture(scope="module")
def durable_binary(tmp_path_factory: pytest.TempPathFactory) -> Path:
    return _build(tmp_path_factory, MT4_CORE, "mt4")


@pytest.fixture(scope="module", params=["mt4", "mt5"])
def sync_loop_binary(
    tmp_path_factory: pytest.TempPathFactory, request: pytest.FixtureRequest
) -> Path:
    # Both byte-identical core copies execute the same MT4 durable sync loop.
    core = MT4_CORE if request.param == "mt4" else MT5_CORE
    return _build(tmp_path_factory, core, f"sync-{request.param}")


def _run(binary: Path, *args: object, expected: int = 0) -> str:
    result = subprocess.run(
        [str(binary), *(str(arg) for arg in args)],
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )
    assert result.returncode == expected, result.stdout + result.stderr
    return result.stdout


@pytest.mark.parametrize(
    "case",
    [
        "ready-gate",
        "pending",
        "capacity",
        "byte-capacity",
        "durable-capacity",
        "sequence",
        "disk-open",
        "disk-short",
        "disk-move",
        "disk-read",
        "torn-durable",
        "torn-observed",
        "torn-outbox",
        "isolation",
        "scope-change",
        "single-writer",
        "enumeration-missing",
        "pending-cancel",
        "partial",
        "delayed-history",
        "policy-held",
        "wrong-ticket",
        "wrong-type",
        "wrong-symbol",
        "wrong-qty",
        "zero-price",
        "nan-price",
        "zero-time",
        "selection-missing",
        "partial-comment",
    ],
)
def test_durable_and_obligation_behavior(
    durable_binary: Path, case: str
) -> None:
    _run(durable_binary, case)


@pytest.mark.parametrize("phase", ["flow", "ack"])
def test_every_write_replace_boundary_restarts(
    durable_binary: Path,
    tmp_path: Path,
    phase: str,
) -> None:
    seed = tmp_path / "seed.fs"
    _run(durable_binary, "bootstrap", seed)
    if phase == "ack":
        _run(durable_binary, "flow", seed)
    probe = tmp_path / "probe.fs"
    shutil.copyfile(seed, probe)
    trace = _run(durable_binary, phase, probe)
    boundaries = [
        line for line in trace.splitlines() if re.match(r"\d+:", line)
    ]
    assert boundaries
    if phase == "flow":
        # Three observation replacements: checkpoint, selected evidence, READY.
        assert (
            sum(
                ":after-replace:" in x and x.endswith(".observed")
                for x in boundaries
            )
            == 3
        )
        assert (
            sum(
                ":after-replace:" in x and x.endswith(".durable")
                for x in boundaries
            )
            == 2
        )
    else:
        assert any(
            ":after-replace:" in x and x.endswith(".outbox") for x in boundaries
        )
    prepared_commit = next(
        (
            int(x.split(":", 1)[0])
            for x in boundaries
            if ":after-replace:" in x and x.endswith(".durable")
        ),
        0,
    )
    for line in boundaries:
        cut = int(line.split(":", 1)[0])
        trial = tmp_path / f"cut-{cut}.fs"
        shutil.copyfile(seed, trial)
        _run(durable_binary, phase, trial, cut, expected=77)
        # No globals survive this real process exit/restart.
        resumed = _run(
            durable_binary, "resume" if phase == "flow" else "resume-ack", trial
        )
        if phase == "flow" and cut >= prepared_commit:
            assert 'PAYLOAD={"synthetic":"v1"}' in resumed, line
        # A second independent process confirms retained identity/no rediscovery.
        _run(
            durable_binary, "resume" if phase == "flow" else "resume-ack", trial
        )


def test_torn_append_stays_stopped_after_process_restart(
    durable_binary: Path,
    tmp_path: Path,
) -> None:
    image = tmp_path / "torn.fs"
    _run(durable_binary, "bootstrap", image)
    _run(durable_binary, "torn-append", image)
    original = image.read_bytes()
    _run(durable_binary, "reject-torn-restart", image)
    assert image.read_bytes() == original


@pytest.mark.parametrize(
    "case",
    [
        "response-scope-account",
        "response-scope-server",
        "response-scope-connector",
        "dispatch-scope-account",
        "dispatch-scope-server",
        "dispatch-scope-connector",
    ],
)
def test_sync_loop_rechecks_scope_before_response_and_dispatch(
    sync_loop_binary: Path, tmp_path: Path, case: str
) -> None:
    # response-scope: account/server/connector changes while the request is in
    # flight; no ACK, result drop, clock offset or command may be applied.
    # dispatch-scope: the change lands after the P fence write; no broker call.
    image = tmp_path / "scope.fs"
    _run(sync_loop_binary, "bootstrap", image)
    _run(sync_loop_binary, case, image)
    if case.startswith("dispatch-scope-"):
        # Restart under the original scope: fence reported indeterminate, never run.
        _run(sync_loop_binary, "dispatch-restart", image)


def test_sent_watermark_is_durable_before_http_and_after_crash(
    sync_loop_binary: Path, tmp_path: Path
) -> None:
    image = tmp_path / "watermark.fs"
    _run(sync_loop_binary, "bootstrap", image)
    # The HTTP fixture independently re-reads the durable file, then the process
    # dies after delivery and before any response is handled.
    _run(sync_loop_binary, "send-crash", image, expected=77)
    _run(sync_loop_binary, "send-restart", image)
