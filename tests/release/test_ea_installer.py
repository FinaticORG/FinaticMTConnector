"""Offline fixtures; Windows runs the actual entrypoint on NTFS under both shells."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path
from typing import Any

import pytest

ROOT = Path(__file__).parents[2]
ASSETS = (
    "MT4ConnectorEA.ex4",
    "MT5ConnectorEA.ex5",
    "MT4ConnectorEA.mq4",
    "MT5ConnectorEA.mq5",
    "MT4ConnectorEA.build.log",
    "MT5ConnectorEA.build.log",
    "build-provenance.txt",
    "release-notes.md",
    "install-ea.ps1",
    "installer-core.ps1",
)


def bundle(root: Path, tag: str = "v1.0.5", fault: str = "") -> Path:
    directory = root / tag
    directory.mkdir(parents=True, exist_ok=True)
    for name in ASSETS:
        data = f"synthetic {name} {tag}\n"
        if name.endswith((".mq4", ".mq5")):
            data = f'#define CONNECTOR_VERSION "{tag[1:]}"\n'
        if name == "build-provenance.txt":
            data = f"release_tag={tag}\ncommit_sha={'a' * 40}\n"
            if fault == "provenance":
                data = data.replace("a" * 40, "b" * 40)
            if fault == "duplicate-provenance":
                data += f"release_tag={tag}\n"
        (directory / name).write_bytes(data.encode())
    names = ASSETS
    if fault == "extra-asset":
        # Newer releases also carry the one-step setup scripts; they must not break installs.
        names = (*ASSETS, "setup-connector.sh", "setup-connector.ps1")
        for name in names[len(ASSETS) :]:
            (directory / name).write_bytes(f"synthetic {name} {tag}\n".encode())
    lines = [
        f"{hashlib.sha256((directory / name).read_bytes()).hexdigest()}  {name}"
        for name in names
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
        for name in (*names, "checksums.sha256")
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
    return data, experts / f"{platform}ConnectorEA.ex{platform[-1]}"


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
    tag: str = "v1.0.5",
    installed: str = "",
    mode: str = "normal",
    downgrade: bool = False,
    confirm: bool = True,
) -> subprocess.CompletedProcess[str]:
    shell = os.environ.get("CONNECTOR_TEST_POWERSHELL") or shutil.which("pwsh")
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
    selected = (
        data
        / ("MQL4" if platform == "MT4" else "MQL5")
        / "Experts"
        / f"{platform}ConnectorEA.ex{platform[-1]}"
    )
    before_hash = digest(selected) if selected.is_file() else None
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
                "before_sha256": before_hash,
                "after_sha256": digest(selected)
                if selected.is_file()
                else None,
                "evidence": receipt(result),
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
    newer = bundle(fixtures, "v1.0.6")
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
        fixtures, data, platform, tag="v1.0.6", installed="v1.0.5"
    )
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["action"] == "updated"
    assert target.read_bytes() == (newer / target.name).read_bytes()
    backups = list(target.parent.glob(".connector-backup-*"))
    assert len(backups) == 1
    assert backups[0].read_bytes() == (first / target.name).read_bytes()
    updated = snapshot(data)
    result = run_installer(fixtures, data, platform, installed="v1.0.6")
    assert result.returncode != 0
    assert snapshot(data) == updated
    result = run_installer(
        fixtures, data, platform, installed="v1.0.6", downgrade=True
    )
    assert result.returncode == 0, result.stderr
    assert target.read_bytes() == (first / target.name).read_bytes()
    assert {name: snapshot(data)[name] for name in before} == before
    assert not list(target.parent.glob(".connector-incoming-*"))
    assert not (target.parent / ".connector-install.lock").exists()


# Bind refusal proof to the actual throwing guard, not a generic nonzero exit.
# Guard anchors must remain unique; no production hooks or diagnostics are added.
RELEASE_GUARDS = {
    "hash": "throw 'Checksum mismatch.'",
    "provenance": "throw 'Release provenance mismatch.'",
    "duplicate-provenance": "throw 'Release provenance mismatch.'",
    "duplicate-manifest": "throw 'Invalid checksum asset.'",
    "unsafe-manifest": "throw 'Invalid checksum manifest.'",
    "missing-manifest": "throw 'Incomplete checksum manifest.'",
    "extra-manifest": "throw 'Invalid checksum asset.'",
    "duplicate-asset": "throw 'Invalid release asset.'",
    "missing-asset": "throw 'Unexpected release asset set.'",
    "unsafe-asset": "throw 'Invalid release asset.'",
    "url": "throw 'Noncanonical asset URL.'",
    "empty": "throw 'Invalid release asset.'",
    "truncated": "throw 'Incomplete download.'",
    "draft": "throw 'Only published stable releases allowed.'",
    "prerelease": "throw 'Only published stable releases allowed.'",
}
BOUNDARY_GUARDS = {
    "interrupt": "throw 'Synthetic interrupted download.'",
    "running": "throw 'Close all MetaTrader terminals first.'",
    "late-running": "throw 'Close all MetaTrader terminals first.'",
    "process-error": "throw 'Synthetic process enumeration failure.'",
    "occupied": "$probe = [IO.File]::Open($target,",
    "postverify": "throw 'Update failed; prior verified binary restored.'",
    "staged-partial": "throw 'Staged copy mismatch.'",
}
SELECTION_GUARDS = {
    "unknown": "throw 'Existing binary is not the named immutable release.'",
    "missing-confirmation": "throw 'Explicit stopped-terminal confirmation required.'",
    "ambiguous": "throw 'Ambiguous or mismatched terminal.'",
    "mismatch": "throw 'Ambiguous or mismatched terminal.'",
    "directory": "throw 'Occupied target.'",
    "existing-lock": "$lock = [IO.File]::Open($lockPath,",
    "relative": "throw 'Local absolute path required.'",
    "bad-tag": "throw 'Invalid release tag.'",
}


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def receipt(result: subprocess.CompletedProcess[str]) -> dict[str, Any]:
    prefix = "Synthetic receipt: "
    lines = [
        line[len(prefix) :]
        for line in result.stderr.splitlines()
        if line.startswith(prefix)
    ]
    assert len(lines) == 1, result.stderr
    return json.loads(lines[0])  # type: ignore[no-any-return]


def guard_location(anchor: str) -> tuple[str, int]:
    name = "installer-core.ps1"
    directory = ROOT / "scripts/install"
    if "Synthetic" in anchor or (
        anchor == SELECTION_GUARDS["relative"] and os.name != "nt"
    ):
        name = "installer_harness.ps1"
        directory = ROOT / "tests/release"
        if "Local absolute" in anchor:
            anchor = "throw 'Absolute path required.'"
    lines = (directory / name).read_text().splitlines()
    hits = [i for i, line in enumerate(lines, 1) if anchor in line]
    assert len(hits) == 1, (anchor, hits)
    return name, hits[0]


def assert_refusal(
    result: subprocess.CompletedProcess[str], anchor: str, mode: str = "normal"
) -> dict[str, Any]:
    assert result.returncode == 1, result.stdout
    assert not result.stdout.strip(), result.stdout
    evidence = receipt(result)
    failure = evidence["failure"]
    assert isinstance(failure, dict), evidence
    assert (failure["script"], failure["line"]) == guard_location(anchor), (
        evidence
    )
    # Native sharing/lock errors vary by shell/OS. Their exact throwing line,
    # rather than localized message text, identifies those two guards.
    if anchor.startswith("throw '"):
        message = anchor.split("'")[1]
        if anchor == SELECTION_GUARDS["relative"] and os.name != "nt":
            message = "Absolute path required."
        assert message in failure["message"], evidence
    assert evidence["mode"] == mode, evidence
    assert evidence["faultHits"] == (0 if mode == "normal" else 1), evidence
    if mode != "normal":
        assert f"Synthetic boundary reached: {mode}" in result.stderr
    return evidence


def assert_noop_baseline(
    fixtures: Path, data: Path, target: Path, platform: str, tag: str = "v1.0.5"
) -> None:
    before = snapshot(data)
    result = run_installer(fixtures, data, platform, tag=tag)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == {
        "action": "noop",
        "version": tag,
        "platform": platform,
        "sha256": digest(target),
    }
    assert snapshot(data) == before
    evidence = receipt(result)
    assert evidence["failure"] is None, evidence
    assert evidence["faultHits"] == 0, evidence
    assert evidence["downloads"] == 11, evidence
    assert evidence["processCalls"] == 1, evidence


def assert_update_baseline(
    fixtures: Path, data: Path, target: Path, platform: str
) -> None:
    # Clone the exact pre-fault state; the negative tree stays untouched.
    before = snapshot(data)
    control = data.parent / "positive-update"
    shutil.copytree(data, control)
    assert snapshot(control) == before
    selected = control / target.relative_to(data)
    old_hash = digest(selected)
    result = run_installer(fixtures, control, platform, installed="v1.0.3")
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == {
        "action": "updated",
        "version": "v1.0.5",
        "platform": platform,
        "sha256": digest(fixtures / "v1.0.5" / target.name),
    }
    assert digest(selected) == digest(fixtures / "v1.0.5" / target.name)
    backups = list(selected.parent.glob(".connector-backup-*"))
    assert len(backups) == 1
    assert digest(backups[0]) == old_hash
    after = snapshot(control)
    assert {
        name: after[name]
        for name in before
        if name != str(target.relative_to(data))
    } == {
        name: value
        for name, value in before.items()
        if name != str(target.relative_to(data))
    }
    assert not list(selected.parent.glob(".connector-incoming-*"))
    assert not (selected.parent / ".connector-install.lock").exists()
    assert snapshot(data) == before
    evidence = receipt(result)
    assert evidence["failure"] is None, evidence
    assert evidence["faultHits"] == 0, evidence
    assert evidence["downloads"] == 22, evidence
    assert evidence["processCalls"] == 2, evidence


@pytest.mark.parametrize("platform", ["MT4", "MT5"])
@pytest.mark.parametrize("fault", RELEASE_GUARDS)
def test_invalid_release_leaves_every_file_unchanged(
    tmp_path: Path, fault: str, platform: str
) -> None:
    fixtures = tmp_path / "fixtures"
    valid = bundle(fixtures)
    data, target = terminal(tmp_path, platform)
    target.write_bytes((valid / target.name).read_bytes())
    assert_noop_baseline(fixtures, data, target, platform)
    before = snapshot(data)
    bundle(fixtures, fault=fault)  # Change only the selected fixture fault.
    result = run_installer(fixtures, data, platform)
    assert_refusal(result, RELEASE_GUARDS[fault])
    assert snapshot(data) == before, result.stderr


@pytest.mark.parametrize("platform", ["MT4", "MT5"])
@pytest.mark.parametrize("mode", BOUNDARY_GUARDS)
def test_boundary_failure_preserves_verified_old_binary(
    tmp_path: Path, mode: str, platform: str
) -> None:
    fixtures = tmp_path / "fixtures"
    desired = bundle(fixtures)
    old = bundle(fixtures, "v1.0.3")
    data, target = terminal(tmp_path, platform)
    target.write_bytes((old / target.name).read_bytes())
    assert_update_baseline(fixtures, data, target, platform)
    before = snapshot(data)
    old_hash = digest(target)
    result = run_installer(
        fixtures, data, platform, installed="v1.0.3", mode=mode
    )
    evidence = assert_refusal(result, BOUNDARY_GUARDS[mode], mode)
    assert snapshot(data) == before, result.stderr
    assert digest(target) == old_hash
    assert not list(target.parent.glob(".connector-incoming-*"))
    assert not (target.parent / ".connector-install.lock").exists()
    assert evidence["processCalls"] == (
        2 if mode in {"late-running", "occupied", "postverify"} else 1
    ), evidence
    if mode == "postverify":
        assert evidence["postReplace"] == {
            "targetHash": digest(desired / target.name),
            "backupHash": old_hash,
            "backupCount": 1,
        }, evidence
    else:
        assert evidence["postReplace"] is None, evidence


@pytest.mark.parametrize("platform", ["MT4", "MT5"])
@pytest.mark.parametrize("fault", SELECTION_GUARDS)
def test_target_and_selection_refusals(
    tmp_path: Path, fault: str, platform: str
) -> None:
    fixtures = tmp_path / "fixtures"
    valid = bundle(fixtures)
    bundle(fixtures, "v1.0.3")
    data, target = terminal(tmp_path, platform)
    target.write_bytes((valid / target.name).read_bytes())
    assert_noop_baseline(fixtures, data, target, platform)
    if fault == "unknown":
        target.write_bytes(b"unknown prior binary")
    if fault == "ambiguous":
        (data / ("MQL5" if platform == "MT4" else "MQL4") / "Experts").mkdir(
            parents=True
        )
    if fault == "directory":
        target.unlink()
        target.mkdir()
    if fault == "existing-lock":
        (target.parent / ".connector-install.lock").write_bytes(
            b"existing owner"
        )
    before = snapshot(data)
    result = run_installer(
        fixtures,
        Path("relative") if fault == "relative" else data,
        ("MT5" if platform == "MT4" else "MT4")
        if fault == "mismatch"
        else platform,
        tag="v1x0x4" if fault == "bad-tag" else "v1.0.5",
        confirm=fault != "missing-confirmation",
        installed="v1.0.3" if fault == "unknown" else "",
    )
    assert_refusal(result, SELECTION_GUARDS[fault])
    assert snapshot(data) == before, result.stderr
    if fault == "directory":
        assert target.is_dir()


@pytest.mark.parametrize("platform", ["MT4", "MT5"])
@pytest.mark.parametrize(
    ("family", "case"),
    [
        *[("release", name) for name in RELEASE_GUARDS],
        *[("boundary", name) for name in BOUNDARY_GUARDS],
        *[("selection", name) for name in SELECTION_GUARDS],
    ],
)
def test_negative_controls_reject_unrelated_early_failure(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    family: str,
    case: str,
    platform: str,
) -> None:
    """Exercise every real test oracle, not another copy of its assertions.

    Stub only subprocess results here. First supply a valid noop/update receipt
    for the paired baseline, then a refusal with no reached-guard evidence.
    The test must reject it after exactly two calls, not at baseline setup.
    These are oracle sensitivity checks, NOT extra PowerShell executions.
    """
    calls = 0

    def counterfeit(
        fixtures: Path, data: Path, platform: str = "MT4", **kwargs: Any
    ) -> subprocess.CompletedProcess[str]:
        nonlocal calls
        calls += 1
        if calls == 1:
            target = (
                data
                / ("MQL4" if platform == "MT4" else "MQL5")
                / "Experts"
                / f"{platform}ConnectorEA.ex{platform[-1]}"
            )
            updating = bool(kwargs.get("installed"))
            if updating:
                backup = target.parent / ".connector-backup-sensitivity"
                backup.write_bytes(target.read_bytes())
                target.write_bytes(
                    (fixtures / "v1.0.5" / target.name).read_bytes()
                )
            return subprocess.CompletedProcess(
                [],
                0,
                json.dumps(
                    {
                        "action": "updated" if updating else "noop",
                        "version": kwargs.get("tag", "v1.0.5"),
                        "platform": platform,
                        "sha256": digest(target),
                    }
                ),
                "Synthetic receipt: "
                + json.dumps(
                    {
                        "failure": None,
                        "faultHits": 0,
                        "downloads": 22 if updating else 11,
                        "processCalls": 2 if updating else 1,
                    }
                ),
            )
        return subprocess.CompletedProcess([], 1, "", "Unrelated early failure")

    monkeypatch.setitem(globals(), "run_installer", counterfeit)
    oracle = {
        "release": test_invalid_release_leaves_every_file_unchanged,
        "boundary": test_boundary_failure_preserves_verified_old_binary,
        "selection": test_target_and_selection_refusals,
    }[family]
    with pytest.raises(AssertionError, match="Unrelated early failure"):
        oracle(tmp_path, case, platform)
    assert calls == 2


@pytest.mark.parametrize(
    "mutation", ["wrong-line", "wrong-script", "no-hit", "success-output"]
)
def test_refusal_oracle_rejects_counterfeit_stage_receipt(
    mutation: str,
) -> None:
    anchor = BOUNDARY_GUARDS["running"]
    script, line = guard_location(anchor)
    evidence = {
        "mode": "running",
        "faultHits": 1,
        "failure": {
            "script": script,
            "line": line,
            "message": anchor.split("'")[1],
        },
    }
    stdout = ""
    if mutation == "wrong-line":
        evidence["failure"]["line"] = line + 1
    elif mutation == "wrong-script":
        evidence["failure"]["script"] = "unrelated.ps1"
    elif mutation == "no-hit":
        evidence["faultHits"] = 0
    else:
        stdout = '{"action":"updated"}'
    result = subprocess.CompletedProcess(
        [],
        1,
        stdout,
        "Synthetic boundary reached: running\nSynthetic receipt: "
        + json.dumps(evidence),
    )
    with pytest.raises(AssertionError):
        assert_refusal(result, anchor, "running")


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
    shell = os.environ.get("CONNECTOR_TEST_POWERSHELL") or shutil.which("pwsh")
    if not shell:
        pytest.skip("PowerShell not installed")
    result = subprocess.run(
        [
            shell,
            "-NoProfile",
            "-File",
            str(ROOT / "scripts/install/install-ea.ps1"),
            "-ReleaseTag",
            "v1.0.5",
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
    assert "Connector installer refused or failed" in result.stderr


@pytest.mark.parametrize("platform", ["MT4", "MT5"])
def test_extra_release_assets_are_ignored(
    tmp_path: Path, platform: str
) -> None:
    fixtures = tmp_path / "fixtures"
    release = bundle(fixtures, fault="extra-asset")
    data, target = terminal(tmp_path, platform)
    result = run_installer(fixtures, data, platform)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["action"] == "installed"
    assert target.read_bytes() == (release / target.name).read_bytes()
    evidence = receipt(result)
    assert evidence["failure"] is None, evidence
    # Only the assets this installer needs are downloaded.
    assert evidence["downloads"] == 11, evidence
