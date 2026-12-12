"""Offline fixtures; Windows runs the actual entrypoint on NTFS under both shells."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).parents[2]
ASSETS = (
    "FinaticMT4ConnectorEA.ex4",
    "FinaticMT5ConnectorEA.ex5",
    "FinaticMT4ConnectorEA.mq4",
    "FinaticMT5ConnectorEA.mq5",
    "FinaticMT4ConnectorEA.build.log",
    "FinaticMT5ConnectorEA.build.log",
    "build-provenance.txt",
    "release-notes.md",
)


def bundle(root: Path, tag: str = "v1.0.4", fault: str = "") -> Path:
    directory = root / tag
    directory.mkdir(parents=True)
    for name in ASSETS:
        data = f"synthetic {name} {tag}\n"
        if name.endswith((".mq4", ".mq5")):
            data = f'#define FINATIC_CONNECTOR_VERSION "{tag[1:]}"\n'
        if name == "build-provenance.txt":
            data = f"release_tag={tag}\ncommit_sha={'a' * 40}\n"
            if fault == "provenance":
                data = data.replace("a" * 40, "b" * 40)
            if fault == "duplicate-provenance":
                data += f"release_tag={tag}\n"
        (directory / name).write_bytes(data.encode())
    lines = [
        f"{hashlib.sha256((directory / name).read_bytes()).hexdigest()}  {name}"
        for name in ASSETS
    ]
    if fault == "duplicate-manifest":
        lines.append(lines[0])
    if fault == "unsafe-manifest":
        lines[0] = lines[0].replace(ASSETS[0], "../escape.ex4")
    if fault == "missing-manifest":
        lines.pop()
    if fault == "extra-manifest":
        lines.append(f"{'0' * 64}  extra.exe")
    (directory / "checksums.sha256").write_bytes(
        ("\n".join(lines) + "\n").encode()
    )
    if fault == "hash":
        (directory / ASSETS[0]).write_bytes(
            b"x" * (directory / ASSETS[0]).stat().st_size
        )
    assets = [
        {
            "name": name,
            "size": (directory / name).stat().st_size,
            "browser_download_url": (
                "https://github.com/FinaticORG/FinaticMTConnector/"
                f"releases/download/{tag}/{name}"
            ),
        }
        for name in (*ASSETS, "checksums.sha256")
    ]
    if fault == "duplicate-asset":
        assets[-1] = assets[0]
    if fault == "missing-asset":
        assets.pop()
    if fault == "unsafe-asset":
        assets[0]["name"] = "../escape.ex4"
    if fault == "url":
        assets[0]["browser_download_url"] = "https://example.invalid/evil"
    if fault == "empty":
        assets[0]["size"] = 0
    if fault == "truncated":
        assets[0]["size"] = int(assets[0]["size"]) + 1
    (directory / "release.json").write_text(
        json.dumps(
            {
                "tag_name": tag,
                "draft": fault == "draft",
                "prerelease": fault == "prerelease",
                "assets": assets,
            }
        )
    )
    (directory / "ref.json").write_text(
        json.dumps({"object": {"type": "commit", "sha": "a" * 40}})
    )
    return directory


def terminal(root: Path, platform: str) -> tuple[Path, Path]:
    data = root / "terminal"
    experts = data / ("MQL4" if platform == "MT4" else "MQL5") / "Experts"
    experts.mkdir(parents=True)
    for name in (
        "config/settings.ini",
        "profiles/template.tpl",
        "MQL4/Files/journal",
    ):
        # Do not accidentally create the other platform's directory.
        name = name.replace("MQL4", "MQL4" if platform == "MT4" else "MQL5")
        path = data / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"synthetic unchanged state")
    (experts / "OtherEA.ex4").write_bytes(b"unrelated binary")
    return data, experts / f"Finatic{platform}ConnectorEA.ex{platform[-1]}"


def snapshot(data: Path) -> dict[str, bytes]:
    return {
        str(path.relative_to(data)): path.read_bytes()
        for path in data.rglob("*")
        if path.is_file()
    }


def run_installer(
    fixtures: Path,
    data: Path,
    platform: str = "MT4",
    *,
    tag: str = "v1.0.4",
    installed: str = "",
    mode: str = "normal",
    downgrade: bool = False,
    confirm: bool = True,
) -> subprocess.CompletedProcess[str]:
    shell = os.environ.get("FINATIC_TEST_POWERSHELL") or shutil.which("pwsh")
    if not shell:
        assert os.environ.get("CI") != "true", "PowerShell is required in CI"
        pytest.skip("PowerShell not installed")
    command = [
        shell,
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-File",
        str(ROOT / "tests/release/installer_harness.ps1"),
        "-FixtureDirectory",
        str(fixtures),
        "-DataDirectory",
        str(data),
        "-Platform",
        platform,
        "-ReleaseTag",
        tag,
        "-Mode",
        mode,
    ]
    if installed:
        command.extend(["-InstalledReleaseTag", installed])
    if downgrade:
        command.append("-AllowDowngrade")
    if not confirm:
        command.append("-NoConfirmation")
    result = subprocess.run(
        command, capture_output=True, text=True, check=False, timeout=45
    )
    print(
        json.dumps(
            {
                "engine": shell,
                "platform": platform,
                "tag": tag,
                "mode": mode,
                "exit": result.returncode,
                "outcome": json.loads(result.stdout)
                if result.returncode == 0
                else "refused",
            }
        )
    )
    return result


@pytest.mark.parametrize("platform", ["MT4", "MT5"])
def test_install_noop_update_and_explicit_rollback(
    tmp_path: Path, platform: str
) -> None:
    fixtures = tmp_path / "fixtures"
    first = bundle(fixtures)
    newer = bundle(fixtures, "v1.0.5")
    data, target = terminal(tmp_path, platform)
    before = snapshot(data)
    result = run_installer(fixtures, data, platform)
    assert result.returncode == 0, result.stderr
    output = json.loads(result.stdout)
    assert output["action"] == "installed"
    assert output["sha256"] == hashlib.sha256(target.read_bytes()).hexdigest()
    assert target.read_bytes() == (first / target.name).read_bytes()
    unchanged = snapshot(data)
    result = run_installer(fixtures, data, platform)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["action"] == "noop"
    assert snapshot(data) == unchanged
    result = run_installer(
        fixtures, data, platform, tag="v1.0.5", installed="v1.0.4"
    )
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["action"] == "updated"
    assert target.read_bytes() == (newer / target.name).read_bytes()
    backups = list(target.parent.glob(".finatic-backup-*"))
    assert len(backups) == 1
    assert backups[0].read_bytes() == (first / target.name).read_bytes()
    updated = snapshot(data)
    result = run_installer(fixtures, data, platform, installed="v1.0.5")
    assert result.returncode != 0
    assert snapshot(data) == updated
    result = run_installer(
        fixtures, data, platform, installed="v1.0.5", downgrade=True
    )
    assert result.returncode == 0, result.stderr
    assert target.read_bytes() == (first / target.name).read_bytes()
    assert {name: snapshot(data)[name] for name in before} == before
    assert not list(target.parent.glob(".finatic-incoming-*"))
    assert not (target.parent / ".finatic-install.lock").exists()


@pytest.mark.parametrize(
    "fault",
    [
        "hash",
        "provenance",
        "duplicate-provenance",
        "duplicate-manifest",
        "unsafe-manifest",
        "missing-manifest",
        "extra-manifest",
        "duplicate-asset",
        "missing-asset",
        "unsafe-asset",
        "url",
        "empty",
        "truncated",
        "draft",
        "prerelease",
    ],
)
def test_invalid_release_leaves_every_file_unchanged(
    tmp_path: Path, fault: str
) -> None:
    fixtures = tmp_path / "fixtures"
    bundle(fixtures, fault=fault)
    data, target = terminal(tmp_path, "MT4")
    target.write_bytes(b"prior working binary")
    before = snapshot(data)
    result = run_installer(fixtures, data)
    assert result.returncode != 0
    assert snapshot(data) == before, result.stderr


@pytest.mark.parametrize(
    "mode",
    [
        "interrupt",
        "running",
        "late-running",
        "process-error",
        "occupied",
        "postverify",
        "staged-partial",
    ],
)
def test_boundary_failure_preserves_verified_old_binary(
    tmp_path: Path, mode: str
) -> None:
    fixtures = tmp_path / "fixtures"
    bundle(fixtures)
    old = bundle(fixtures, "v1.0.3")
    data, target = terminal(tmp_path, "MT4")
    target.write_bytes((old / target.name).read_bytes())
    before = snapshot(data)
    result = run_installer(fixtures, data, installed="v1.0.3", mode=mode)
    assert f"Synthetic boundary reached: {mode}" in result.stderr, result.stderr
    assert result.returncode != 0, result.stdout
    assert snapshot(data) == before, result.stderr


@pytest.mark.parametrize(
    "fault",
    [
        "unknown",
        "missing-confirmation",
        "ambiguous",
        "mismatch",
        "directory",
        "existing-lock",
        "relative",
        "bad-tag",
    ],
)
def test_target_and_selection_refusals(tmp_path: Path, fault: str) -> None:
    fixtures = tmp_path / "fixtures"
    bundle(fixtures)
    data, target = terminal(tmp_path, "MT4")
    if fault == "unknown":
        target.write_bytes(b"unknown prior binary")
    if fault == "ambiguous":
        (data / "MQL5/Experts").mkdir(parents=True)
    if fault == "directory":
        target.mkdir()
    if fault == "existing-lock":
        (target.parent / ".finatic-install.lock").write_bytes(b"existing owner")
    before = snapshot(data)
    result = run_installer(
        fixtures,
        Path("relative") if fault == "relative" else data,
        "MT5" if fault == "mismatch" else "MT4",
        tag="v1x0x4" if fault == "bad-tag" else "v1.0.4",
        confirm=fault != "missing-confirmation",
    )
    assert result.returncode != 0
    assert snapshot(data) == before, result.stderr


def test_reparse_experts_is_refused(tmp_path: Path) -> None:
    fixtures = tmp_path / "fixtures"
    bundle(fixtures)
    data, target = terminal(tmp_path, "MT4")
    outside = tmp_path / "outside"
    target.parent.rename(outside)
    if os.name == "nt":
        # Junction creation does not require symlink privileges on Windows.
        result = subprocess.run(
            ["cmd", "/c", "mklink", "/J", str(target.parent), str(outside)],
            capture_output=True,
            check=False,
        )
        assert result.returncode == 0
    else:
        target.parent.symlink_to(outside, target_is_directory=True)
    before = snapshot(outside)
    result = run_installer(fixtures, data)
    assert result.returncode != 0
    assert snapshot(outside) == before


def test_non_windows_entrypoint_refuses_before_network(tmp_path: Path) -> None:
    if os.name == "nt":
        pytest.skip("Windows entrypoint exercised by all other fixtures")
    shell = os.environ.get("FINATIC_TEST_POWERSHELL") or shutil.which("pwsh")
    if not shell:
        pytest.skip("PowerShell not installed")
    result = subprocess.run(
        [
            shell,
            "-NoProfile",
            "-File",
            str(ROOT / "scripts/install/install-ea.ps1"),
            "-ReleaseTag",
            "v1.0.4",
            "-Platform",
            "MT4",
            "-TerminalDataDirectory",
            str(tmp_path),
            "-TerminalStopped",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode != 0
    assert "Finatic installer refused or failed" in result.stderr
