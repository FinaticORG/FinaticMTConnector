"""White-label surface checks and unchanged legacy transport/state namespaces."""

import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).parents[2]
SOURCES = [
    ROOT / f"src/finatic_mt_connector/ea_reference/mt{n}/MT{n}ConnectorEA.mq{n}"
    for n in (4, 5)
]
ASSETS = (
    "MT4ConnectorEA.ex4",
    "MT5ConnectorEA.ex5",
    "MT4ConnectorEA.mq4",
    "MT5ConnectorEA.mq5",
    "install-ea.ps1",
    "installer-core.ps1",
    "setup-connector.ps1",
    "setup-connector.sh",
    "release-notes.md",
    "MT4ConnectorEA.build.log",
    "MT5ConnectorEA.build.log",
    "build-provenance.txt",
    "MT4ConnectorEANoDLL.ex4",
    "MT5ConnectorEANoDLL.ex5",
    "MT4ConnectorEANoDLL.mq4",
    "MT5ConnectorEANoDLL.mq5",
    "MT4ConnectorEANoDLL.build.log",
    "MT5ConnectorEANoDLL.build.log",
)


@pytest.mark.parametrize("source", SOURCES)
def test_released_source_is_neutral_with_compatible_wire_and_state(
    source: Path,
) -> None:
    text = source.read_text()
    assert "finatic" not in text.lower()
    assert "input bool   SignEnvelopes = true;" in text
    assert 'input string IngestUrl = "";' in text
    for function, expected in (
        ("wireHeaderPrefix", "X-Finatic-"),
        ("legacySequencePrefix", "FINATIC_NEXT_SEQUENCE_"),
    ):
        body = text.split(f"string {function}()", 1)[1].split("}", 1)[0]
        values = re.search(r"chars\[\] = \{([0-9,]+)", body)
        assert values
        assert "".join(chr(int(n)) for n in values[1].split(",")) == expected
    assert "g_sequenceStateKey = legacySequencePrefix() + ConnectorId;" in text


@pytest.mark.parametrize("n", [4, 5])
def test_no_dll_wrapper_is_neutral(n: int) -> None:
    wrapper = (
        ROOT
        / f"src/finatic_mt_connector/ea_reference/mt{n}/MT{n}ConnectorEANoDLL.mq{n}"
    )
    assert "finatic" not in wrapper.read_text().lower()


@pytest.mark.parametrize(
    "name",
    [
        "install-ea.ps1",
        "installer-core.ps1",
        "setup-connector.ps1",
        "setup-connector.sh",
    ],
)
def test_installer_bytes_and_created_names_are_neutral(name: str) -> None:
    text = (ROOT / "scripts/install" / name).read_text()
    assert "finatic" not in text.lower()


@pytest.mark.parametrize("encoding", ["utf-8", "utf-16-le", "utf-16-be"])
@pytest.mark.parametrize("offset", [b"", b"\x00"])
def test_gate_rejects_branded_binary_and_missing_artifact(
    tmp_path: Path, encoding: str, offset: bytes
) -> None:
    shell = shutil.which(os.environ.get("CONNECTOR_TEST_POWERSHELL", "pwsh"))
    if not shell:
        pytest.skip("PowerShell required")
    guard = ROOT / "scripts/release/white_label_guards.ps1"
    command = [
        shell,
        "-NoProfile",
        "-Command",
        f". '{guard}'; Assert-WhiteLabelBundle -Directory '{tmp_path}'",
    ]
    for name in ASSETS:
        (tmp_path / name).write_bytes(b"neutral artifact")
    assert subprocess.run(command, capture_output=True).returncode == 0
    binary = tmp_path / ASSETS[0]
    binary.write_bytes(offset + "fInAtIc".encode(encoding))
    failed = subprocess.run(command, capture_output=True, text=True)
    assert failed.returncode != 0
    assert "Branded release artifact refused" in failed.stderr
    binary.unlink()
    failed = subprocess.run(command, capture_output=True, text=True)
    assert failed.returncode != 0
    assert "Missing white-label artifact" in failed.stderr


def test_both_release_paths_gate_and_checksum_installer() -> None:
    for path in (
        ".github/workflows/ea-build.yml",
        "scripts/release/local_release.ps1",
    ):
        text = (ROOT / path).read_text()
        assert "Assert-WhiteLabelBundle -Directory" in text
        for name in (
            "install-ea.ps1",
            "installer-core.ps1",
            "setup-connector.ps1",
            "setup-connector.sh",
        ):
            assert text.count(name) >= 3
        assert "Do not run old and new EAs together" in text


@pytest.mark.parametrize(
    "asset",
    [
        "MT4ConnectorEA.build.log",
        "MT5ConnectorEA.build.log",
        "build-provenance.txt",
    ],
)
def test_gate_rejects_branded_evidence_and_filenames(
    tmp_path: Path, asset: str
) -> None:
    shell = shutil.which(os.environ.get("CONNECTOR_TEST_POWERSHELL", "pwsh"))
    if not shell:
        pytest.skip("PowerShell required")
    guard = ROOT / "scripts/release/white_label_guards.ps1"
    command = [
        shell,
        "-NoProfile",
        "-Command",
        f". '{guard}'; Assert-WhiteLabelBundle -Directory '{tmp_path}'",
    ]
    for name in ASSETS:
        (tmp_path / name).write_bytes(b"neutral artifact")
    (tmp_path / asset).write_text("Finatic branded build path")
    failed = subprocess.run(command, capture_output=True, text=True)
    assert failed.returncode != 0
    assert "Branded release artifact refused" in failed.stderr
    (tmp_path / asset).write_bytes(b"neutral artifact")
    (tmp_path / "Finatic-old.ex4").write_bytes(b"neutral artifact")
    failed = subprocess.run(command, capture_output=True, text=True)
    assert failed.returncode != 0
    assert "Branded release filename refused" in failed.stderr
