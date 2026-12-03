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
from test_mql_sync_ea_contract import MT4_CORE, _functions


@pytest.fixture(scope="module")
def durable_binary(tmp_path_factory: pytest.TempPathFactory) -> Path:
    compiler = shutil.which("g++")
    assert compiler is not None, "g++ is required for durable behavior tests"
    functions = _functions(MT4_CORE)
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
        body += "\n" + (MT4_CORE.parent / header).read_text()
    body += "\n" + "\n".join(
        functions[name]
        for name in (
            "finaticSyncCapsJson",
            "finaticSnapshotDue",
            "finaticBuildSyncBody",
        )
    )
    mutation = os.environ.get("FINATIC_DURABLE_MUTATION", "")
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
        assert not mutation, "Unknown mutation control"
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
    directory = tmp_path_factory.mktemp("mql-durable")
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
