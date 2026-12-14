"""One-step Windows setup (setup-connector.ps1): profile, ini and selection logic, offline."""

from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).parents[2]
SCRIPT = ROOT / "scripts/install/setup-connector.ps1"
SECRET = "s3cr3t-Value_0123456789abcdefABCDEF"


def shell() -> str:
    found = os.environ.get("CONNECTOR_TEST_POWERSHELL") or shutil.which("pwsh")
    if not found:
        assert os.environ.get("CI") != "true", "PowerShell is required in CI"
        pytest.skip("PowerShell not installed")
    return found


def setup_b64(platform: str = "mt5", **override: object) -> str:
    config: dict[str, object] = {
        "platform": platform,
        "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
        "connector_id": "11111111-2222-3333-4444-555555555555",
        "connector_secret": SECRET,
        "secret_version": 4,
    }
    config.update(override)
    return base64.b64encode(json.dumps(config).encode()).decode()


def ps(
    body: str, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str]:
    command = f". '{SCRIPT}'\n$ErrorActionPreference = 'Stop'\n{body}"
    result = subprocess.run(
        [
            shell(),
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            command,
        ],
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
        env={**os.environ, **(env or {})},
    )
    assert SECRET not in result.stdout + result.stderr
    return result


def utf16(text: str) -> bytes:
    return b"\xff\xfe" + text.replace("\n", "\r\n").encode("utf-16-le")


def read_utf16(path: Path) -> list[str]:
    data = path.read_bytes()
    assert data[:2] == b"\xff\xfe"
    return data[2:].decode("utf-16-le").split("\r\n")


def mt5_data(root: Path) -> Path:
    data = root / "Terminal" / ("A" * 32)
    (data / "MQL5" / "Experts").mkdir(parents=True)
    (data / "config").mkdir()
    (data / "config" / "common.ini").write_bytes(
        utf16(
            "[Common]\nEnvironment=ABC\n[Charts]\nProfileLast=Default\n[Experts]\nEnabled=0\n"
        )
    )
    charts = data / "MQL5" / "Profiles" / "Charts" / "Default"
    charts.mkdir(parents=True)
    (charts / "chart01.chr").write_bytes(
        utf16(
            "<chart>\nid=1\nsymbol=EURUSD.a\n\n<expert>\nname=Other\nexpertmode=0\n"
            "</expert>\n\n<window>\nheight=100\n</window>\n</chart>\n"
        )
    )
    return data


def test_mt5_chart_and_algo_trading(tmp_path: Path) -> None:
    data = mt5_data(tmp_path)
    body = (
        f"$s = Read-ConnectorSetup '{setup_b64()}'\n"
        f"$r = Write-ConnectorChart '{data}' $s\n"
        f"$r = Write-ConnectorChart '{data}' $s\n"
        f"Enable-ConnectorAlgoTrading '{data}' 'mt5'\n"
        "Write-Output $r.Profile"
    )
    result = ps(body)
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "Default"
    charts = data / "MQL5" / "Profiles" / "Charts" / "Default"
    ours = [
        p for p in charts.iterdir() if "name=MT5ConnectorEA" in read_utf16(p)
    ]
    assert len(ours) == 1  # the rerun replaced the first chart
    lines = read_utf16(ours[0])
    assert "path=Experts\\MT5ConnectorEA.ex5" in lines
    assert "expertmode=5" in lines
    assert f"ConnectorSecret={SECRET}" in lines
    assert "symbol=EURUSD.a" in lines
    assert "name=Other" not in lines
    assert "id=1" not in lines
    assert lines.index("expertmode=5") < lines.index("<window>")
    assert "name=Other" in read_utf16(charts / "chart01.chr")
    common = read_utf16(data / "config" / "common.ini")
    assert "Enabled=1" in common
    assert "Environment=ABC" in common
    assert "Enabled=0" not in common


def test_mt4_chart_ansi(tmp_path: Path) -> None:
    data = tmp_path / "mt4"
    (data / "MQL4" / "Experts").mkdir(parents=True)
    (data / "profiles" / "default").mkdir(parents=True)
    (data / "profiles" / "lastprofile.ini").write_bytes(b"default\r\n")
    body = (
        f"$s = Read-ConnectorSetup '{setup_b64('mt4')}'\n"
        f"$null = Write-ConnectorChart '{data}' $s\n"
        f"Enable-ConnectorAlgoTrading '{data}' 'mt4'"
    )
    result = ps(body)
    assert result.returncode == 0, result.stderr
    [chart] = list((data / "profiles" / "default").iterdir())
    text = chart.read_bytes().decode("ascii")
    assert "flags=279" in text.split("\r\n")
    assert "symbol=EURUSD" in text
    assert (
        data / "config" / "experts.ini"
    ).read_bytes() == b"[Experts]\r\nEnabled=1\r\n"


def test_newest_data_directory_wins(tmp_path: Path) -> None:
    old = mt5_data(tmp_path / "a")
    new = mt5_data(tmp_path / "b")
    os.utime(old / "config", (1_000_000, 1_000_000))
    (new / "logs").mkdir()
    roots = (
        f"@('{tmp_path / 'a' / 'Terminal'}', '{tmp_path / 'b' / 'Terminal'}')"
    )
    result = ps(f"Find-ConnectorDataDirectory 'mt5' {roots} @()")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == str(new)


@pytest.mark.parametrize(
    "encoded",
    [
        "",
        "%%%",
        setup_b64(platform="mt9"),
        setup_b64(ingest_url="http://plain.example/x"),
        setup_b64(connector_secret="short"),
        setup_b64(secret_version="1; rm"),
    ],
)
def test_bad_settings_refused(encoded: str) -> None:
    result = ps(f"Read-ConnectorSetup '{encoded}'")
    assert result.returncode != 0


def test_entrypoint_without_settings_stops_cleanly(tmp_path: Path) -> None:
    result = subprocess.run(
        [
            shell(),
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-File",
            str(SCRIPT),
        ],
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
        env={**os.environ, "CONNECTOR_SETUP": ""},
    )
    assert result.returncode == 1
    assert result.stderr.startswith("Setup stopped: No connector settings.")
