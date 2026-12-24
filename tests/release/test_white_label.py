"""White-label surface checks and unchanged legacy transport/state namespaces."""

import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).parents[2]
SOURCES = [ROOT / f"ea/mt{n}/MT{n}ConnectorEA.mq{n}" for n in (4, 5)]
ASSETS = (
    "MT4ConnectorEA.ex4",
    "MT5ConnectorEA.ex5",
    "MT4ConnectorEA.mq4",
    "MT5ConnectorEA.mq5",
    "install-ea.ps1",
    "installer-core.ps1",
    "setup-connector.ps1",
    "setup-connector.sh",
    "update-connector.cmd",
    "update-connector.sh",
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
    wrapper = ROOT / f"ea/mt{n}/MT{n}ConnectorEANoDLL.mq{n}"
    assert "finatic" not in wrapper.read_text().lower()


@pytest.mark.parametrize(
    "name",
    [
        "install-ea.ps1",
        "installer-core.ps1",
        "setup-connector.ps1",
        "setup-connector.sh",
        "update-connector.cmd",
        "update-connector.sh",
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
            "update-connector.cmd",
            "update-connector.sh",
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


def test_release_stamps_the_tag_into_both_update_files(tmp_path: Path) -> None:
    shell = shutil.which(os.environ.get("CONNECTOR_TEST_POWERSHELL", "pwsh"))
    if not shell:
        pytest.skip("PowerShell required")
    for name in ("update-connector.cmd", "update-connector.sh"):
        shutil.copy(ROOT / "scripts/install" / name, tmp_path / name)
    stamp = ROOT / "scripts/release/update_file_stamp.ps1"
    result = subprocess.run(
        [
            shell,
            "-NoProfile",
            "-Command",
            f". '{stamp}'; Set-UpdateFileTag -Directory '{tmp_path}' -Tag 'v1.2.3'",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    cmd = (tmp_path / "update-connector.cmd").read_bytes()
    sh = (tmp_path / "update-connector.sh").read_bytes()
    assert b"$tag = 'v1.2.3'" in cmd
    assert b"TAG='v1.2.3'" in sh
    assert b"__CONNECTOR_RELEASE_TAG__" not in cmd + sh
    assert cmd.count(b"\r\n") == cmd.count(b"\n")  # the .cmd is CRLF only
    assert b"\r" not in sh
    assert b"finatic" not in (cmd + sh).lower()
    bad = subprocess.run(
        [
            shell,
            "-NoProfile",
            "-Command",
            f". '{stamp}'; Set-UpdateFileTag -Directory '{tmp_path}' -Tag 'v1.2'",
        ],
        capture_output=True,
        check=False,
    )
    assert bad.returncode != 0


def test_release_build_stamps_tag_and_commit_into_the_installers(
    tmp_path: Path,
) -> None:
    shell = os.environ.get("CONNECTOR_TEST_POWERSHELL") or shutil.which("pwsh")
    if not shell:
        assert os.environ.get("CI") != "true", "PowerShell is required in CI"
        pytest.skip("PowerShell not installed")
    for name in ("installer-core.ps1", "setup-connector.sh"):
        shutil.copy(ROOT / "scripts/install" / name, tmp_path / name)
    stamp = ROOT / "scripts/release/update_file_stamp.ps1"
    command = [
        shell,
        "-NoProfile",
        "-Command",
        f". '{stamp}'; Set-InstallerReleaseStamp -Directory '{tmp_path}' -Tag 'v1.2.3' -Commit '{'c' * 40}'",
    ]
    result = subprocess.run(
        command, capture_output=True, text=True, check=False
    )
    assert result.returncode == 0, result.stderr
    for name in ("installer-core.ps1", "setup-connector.sh"):
        text = (tmp_path / name).read_text(encoding="utf-8")
        assert "'v1.2.3'" in text
        assert f"'{'c' * 40}'" in text
        assert "__CONNECTOR_RELEASE_" not in text
    # A second stamp finds no placeholder and refuses.
    again = subprocess.run(command, capture_output=True, text=True, check=False)
    assert again.returncode != 0
