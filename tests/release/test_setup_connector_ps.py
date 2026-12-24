"""One-step Windows setup (setup-connector.ps1): profile, ini and selection logic, offline."""

from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest
from conftest import PingServer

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
        env={**os.environ, "CONNECTOR_SETUP_PING": "off", **(env or {})},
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
    assert "flags=343" in text.split("\r\n")
    assert "symbol=EURUSD" in text
    # No options file yet: none is invented.
    assert not (data / "config" / "experts.ini").exists()
    assert "turn AutoTrading on" in result.stdout


def test_mt4_autotrading_changes_one_number_of_the_binary_options(
    tmp_path: Path,
) -> None:
    head = [400, 1, 1, 1, 0, 0, 1, 1, 0, 0]
    before = b"".join(n.to_bytes(4, "little") for n in head).ljust(4388, b"\0")
    path = tmp_path / "config" / "experts.ini"
    path.parent.mkdir()
    path.write_bytes(before)
    result = ps(f"Enable-ConnectorAlgoTrading '{tmp_path}' 'mt4'")
    assert result.returncode == 0, result.stderr
    assert path.read_bytes() == before[:36] + b"\x01\0\0\0" + before[40:]


def test_mt4_last_server_start_state_and_refused_dll(tmp_path: Path) -> None:
    server = tmp_path / "history" / "Broker-Demo 2"
    server.mkdir(parents=True)
    (server / "symbols.raw").write_bytes(b"x")
    (tmp_path / "MQL4" / "Logs").mkdir(parents=True)
    (tmp_path / "MQL4" / "Logs" / "20261214.log").write_bytes(
        b"1\t10:50:51.553\tCannot call 'wininet.dll::InternetOpenW', "
        b"DLL is not allowed\r\n"
    )
    (tmp_path / "MQL4" / "Files").mkdir()
    (tmp_path / "MQL4" / "Files" / "connector-start.txt").write_text("running")
    result = ps(
        "$names = Get-ConnectorNames 'mt4'\n"
        f"Get-ConnectorLastServer '{tmp_path}' 'mt4'\n"
        f"Get-ConnectorDllRefusals '{tmp_path}' $names\n"
        f"Test-ConnectorMt4DllRefused '{tmp_path}' 'mt4'\n"
        "function Start-Sleep {}\n"
        f"Wait-ConnectorStarted '{tmp_path}' $names (Get-Date) 1"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == [
        "Broker-Demo 2",
        "1",
        "True",
        "running",
    ]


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


# ---- No MetaTrader yet: the offer to install it -------------------------------------------------

NAMES = "$names = Get-ConnectorNames 'mt5'\n"


def test_metaquotes_download_urls() -> None:
    result = ps(
        "Get-ConnectorMetaQuotesUri 'mt5'; Get-ConnectorMetaQuotesUri 'mt4'"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == [
        "https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe",
        "https://download.mql5.com/cdn/web/metaquotes.software.corp/mt4/mt4setup.exe",
    ]


def test_not_found_without_a_console_keeps_the_message() -> None:
    result = ps(
        NAMES + "function Test-ConnectorInteractive { $false }\n"
        "function Invoke-WebRequest { throw 'must not download' }\n"
        "Install-ConnectorMetaTrader $names 'mt5'"
    )
    assert result.returncode != 0
    assert "No MetaTrader 5 found. Install MetaTrader 5" in result.stderr


def test_not_found_answer_no_keeps_the_message() -> None:
    result = ps(
        NAMES + "function Test-ConnectorInteractive { $true }\n"
        "function Read-Host([string]$Prompt) { [Console]::Out.WriteLine('ASKED ' + $Prompt); 'n' }\n"
        "function Invoke-WebRequest { throw 'must not download' }\n"
        "Install-ConnectorMetaTrader $names 'mt5'"
    )
    assert result.returncode != 0
    assert (
        "ASKED MetaTrader 5 isn't installed on this computer. Download and install it now? [Y/n]"
        in result.stdout
    )
    assert "answer n, install your broker's version" in result.stdout
    assert "No MetaTrader 5 found." in result.stderr
    assert "must not download" not in result.stderr


def test_installer_that_is_not_a_program_is_refused(tmp_path: Path) -> None:
    fake = tmp_path / "mt5setup.exe"
    fake.write_bytes(b"<html>" + b"\0" * 2_000_000)
    result = ps(f"Assert-ConnectorMetaQuotesInstaller '{fake}' 'MetaTrader 5'")
    assert result.returncode != 0
    assert "not a Windows program" in result.stderr


@pytest.mark.skipif(os.name != "nt", reason="Authenticode needs Windows")
def test_unsigned_installer_is_refused(tmp_path: Path) -> None:
    fake = tmp_path / "mt5setup.exe"
    fake.write_bytes(b"MZ" + b"\0" * 2_000_000)
    result = ps(f"Assert-ConnectorMetaQuotesInstaller '{fake}' 'MetaTrader 5'")
    assert result.returncode != 0
    assert "not signed by MetaQuotes" in result.stderr


def test_yes_downloads_verifies_runs_and_waits_for_login(
    tmp_path: Path,
) -> None:
    program_files = tmp_path / "pf"
    program_files.mkdir()
    result = ps(
        NAMES + "function Test-ConnectorInteractive { $true }\n"
        "$script:asked = @()\n"
        # The private stage uses Windows ACLs; off Windows a plain temp folder stands in.
        "if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) { function New-ConnectorPrivateStage {"
        " $d = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $d; $d } }\n"
        "function Read-Host([string]$Prompt) { $script:asked += $Prompt; '' }\n"
        "function Invoke-WebRequest([switch]$UseBasicParsing, [string]$Uri, [string]$OutFile, [int]$TimeoutSec) {"
        " [Console]::Out.WriteLine('GET ' + $Uri); [IO.File]::WriteAllBytes($OutFile, [byte[]](0x4D,0x5A)) }\n"
        "function Assert-ConnectorMetaQuotesInstaller([string]$Path, [string]$App) { [Console]::Out.WriteLine('VERIFIED ' + [IO.Path]::GetFileName($Path)) }\n"
        "function Start-Process([string]$FilePath, [string]$WorkingDirectory, [switch]$PassThru, [switch]$Wait) {"
        " [Console]::Out.WriteLine('RUN ' + [IO.Path]::GetFileName($FilePath));"
        " if ($FilePath -like '*mt5setup.exe') { $d = Join-Path $env:ProgramFiles 'MetaTrader 5'; $null = New-Item -ItemType Directory $d;"
        " [IO.File]::WriteAllText((Join-Path $d 'terminal64.exe'), 'x') }; [pscustomobject]@{ ExitCode = 1 } }\n"
        "Install-ConnectorMetaTrader $names 'mt5'\n"
        "$script:asked | ForEach-Object { [Console]::Out.WriteLine('ASKED ' + $_) }",
        env={"ProgramFiles": str(program_files), "ProgramFiles(x86)": ""},
    )
    assert result.returncode == 0, result.stderr
    lines = result.stdout.splitlines()
    assert (
        "GET https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe"
        in lines
    )
    order = [line for line in lines if line.startswith(("VERIFIED", "RUN"))]
    assert order == [
        "VERIFIED mt5setup.exe",
        "RUN mt5setup.exe",
        "RUN terminal64.exe",
    ]
    assert any(
        line.startswith("ASKED Log in to your broker account in MetaTrader 5")
        for line in lines
    )


def test_stop_terminal_when_none_is_running() -> None:
    # Strict mode: an empty process list must not break the count.
    result = ps(
        "$names = Get-ConnectorNames 'mt5'\n"
        "function Get-Process { }\n"
        "[Console]::Out.WriteLine((Stop-ConnectorTerminal '' $names))"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "False"


@pytest.mark.parametrize("portable", [True, False])
def test_full_setup_restarts_the_terminal(
    tmp_path: Path, portable: bool
) -> None:
    # The whole flow under strict mode, with the release download, the close and the start stubbed.
    data = mt5_data(tmp_path)
    install = data if portable else tmp_path / "MetaTrader 5"
    install.mkdir(exist_ok=True)
    (install / "terminal64.exe").write_bytes(b"MZ")
    if not portable:
        (data / "origin.txt").write_bytes(
            b"\xff\xfe" + str(install).encode("utf-16-le")
        )
    result = ps(
        f"$DataDirectory = '{data}'\n"
        "function Install-ConnectorEa($Tag, $Data, $Names, $BeforeInstall) { $null = & $BeforeInstall; 'installed' }\n"
        "function Stop-ConnectorTerminal { $false }\n"
        "function Wait-ConnectorStarted { 'running' }\n"
        "function Start-Process([string]$FilePath, [string]$WorkingDirectory, [string[]]$ArgumentList) {"
        " [Console]::Out.WriteLine('START ' + [IO.Path]::GetFileName($FilePath) + ' ' + ($ArgumentList -join ' ')) }\n"
        "Invoke-ConnectorSetup",
        env={"CONNECTOR_SETUP": setup_b64(), "CONNECTOR_RELEASE_TAG": "v1.0.7"},
    )
    assert result.returncode == 0, result.stderr
    expected = (
        "START terminal64.exe /portable" if portable else "START terminal64.exe"
    )
    assert expected in [line.strip() for line in result.stdout.splitlines()]
    assert "The connector is running in MetaTrader 5." in result.stdout


def full_setup(
    tmp_path: Path, env: dict[str, str], stubs: str = ""
) -> subprocess.CompletedProcess[str]:
    data = mt5_data(tmp_path)
    install = tmp_path / "MetaTrader 5"
    install.mkdir()
    (install / "terminal64.exe").write_bytes(b"MZ")
    (data / "origin.txt").write_bytes(
        b"\xff\xfe" + str(install).encode("utf-16-le")
    )
    return ps(
        f"$DataDirectory = '{data}'\n"
        "function Install-ConnectorEa($Tag, $Data, $Names, $BeforeInstall) { $null = & $BeforeInstall; 'installed' }\n"
        "function Stop-ConnectorTerminal { $false }\n"
        "function Wait-ConnectorStarted { 'running' }\n"
        "function Start-Process { }\n"
        f"{stubs}\n"
        "Invoke-ConnectorMain\n"
        "[Console]::Out.WriteLine('EXIT=' + $script:ExitCode)",
        env={
            "CONNECTOR_SETUP": setup_b64(),
            "CONNECTOR_RELEASE_TAG": "v1.0.7",
            **env,
        },
    )


def test_setup_posts_a_signed_ping_at_the_start_and_after_each_step(
    tmp_path: Path, pings: PingServer
) -> None:
    result = full_setup(
        tmp_path,
        {"CONNECTOR_SETUP_PING": "on", "CONNECTOR_PING_BASE": pings.base},
    )
    assert "EXIT=0" in result.stdout, result.stderr
    payloads = pings.payloads()
    assert [(p["step"], p["status"]) for p in payloads] == [
        ("started", "ok"),
        ("found_terminal", "ok"),
        ("closed_terminal", "ok"),
        ("installed_ea", "ok"),
        ("attached_chart", "ok"),
        ("enabled_algo", "ok"),
        ("restarted", "ok"),
        ("waiting_login", "ok"),
    ]
    assert {p["os"] for p in payloads} == {"windows"}
    assert {p["installer_version"] for p in payloads} == {"1.0.7"}
    assert payloads[-1]["reason"] == "ea_started"


def test_a_failed_step_is_reported_and_a_dead_ping_server_changes_nothing(
    tmp_path: Path, pings: PingServer
) -> None:
    stubs = "function Install-ConnectorEa { throw 'Checksum mismatch.' }"
    result = full_setup(
        tmp_path,
        {"CONNECTOR_SETUP_PING": "on", "CONNECTOR_PING_BASE": pings.base},
        stubs,
    )
    assert "EXIT=1" in result.stdout
    assert result.stderr.startswith("Setup stopped: Checksum mismatch.")
    last = pings.payloads()[-1]
    assert (last["step"], last["status"], last["reason"]) == (
        "installed_ea",
        "fail",
        "checksum_mismatch",
    )
    dead = full_setup(
        tmp_path / "dead",
        {
            "CONNECTOR_SETUP_PING": "on",
            "CONNECTOR_PING_BASE": "http://127.0.0.1:1",
        },
    )
    assert "EXIT=0" in dead.stdout, dead.stderr
    assert "The connector is running in MetaTrader 5." in dead.stdout


@pytest.mark.parametrize("secret", [SECRET, "Ab1_" * 40])
def test_ping_signature_matches_the_ea_hmac(secret: str) -> None:
    import hashlib
    import hmac

    body = '{"payload":{"step":"started"},"sequence":0}'
    result = ps(
        f"[Console]::Out.WriteLine((Get-ConnectorBodySignature '{secret}' "
        f"([Text.Encoding]::UTF8.GetBytes('{body}'))))"
    )
    assert result.returncode == 0, result.stderr
    assert (
        result.stdout.strip()
        == hmac.new(secret.encode(), body.encode(), hashlib.sha256).hexdigest()
    )


@pytest.mark.parametrize(
    ("step", "message", "reason"),
    [
        (
            "found_terminal",
            "No MetaTrader 5 found. Install it.",
            "terminal_not_found",
        ),
        (
            "found_terminal",
            "MetaTrader 5 is installed, but its data folder was not found. Start it.",
            "data_folder_not_found",
        ),
        (
            "found_terminal",
            "Not a MetaTrader 5 data folder.",
            "data_dir_invalid",
        ),
        (
            "found_terminal",
            "The MetaTrader 5 installer is not signed by MetaQuotes. Nothing was installed.",
            "metatrader_install_failed",
        ),
        (
            "closed_terminal",
            "MetaTrader 5 is still running. Close it.",
            "terminal_still_running",
        ),
        ("installed_ea", "Checksum mismatch.", "checksum_mismatch"),
        ("installed_ea", "Release provenance mismatch.", "provenance_failed"),
        (
            "installed_ea",
            "Unable to connect to the remote server",
            "download_failed",
        ),
        ("installed_ea", "Occupied target.", "ea_install_failed"),
        ("attached_chart", "anything", "chart_write_failed"),
        ("enabled_algo", "anything", "algo_flag_failed"),
        ("restarted", "anything", "terminal_start_failed"),
        ("started", "anything", "setup_failed"),
    ],
)
def test_failure_reasons_are_short_codes(
    step: str, message: str, reason: str
) -> None:
    result = ps(
        f"[Console]::Out.WriteLine((Get-ConnectorFailReason '{step}' '{message}'))"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == reason


def test_start_detects_blocked_dll_imports_after_the_restart(
    tmp_path: Path,
) -> None:
    data = mt5_data(tmp_path)
    (data / "Logs").mkdir()
    journal = data / "Logs" / "20261214.log"
    journal.write_bytes(
        utf16(
            "GM\t2\t08:00:00.000\tMT5ConnectorEA\tDLL loading is not allowed\n"
        )
    )
    names = "$names = Get-ConnectorNames 'mt5'\n"
    before = ps(
        names
        + "[Console]::Out.WriteLine((Get-ConnectorDllRefusals '"
        + str(data)
        + "' $names))"
    )
    assert before.returncode == 0, before.stderr
    assert before.stdout.strip() == "1"
    # A new refusal after the start is reported; the old one alone is not.
    journal.write_bytes(
        utf16(
            "GM\t2\t08:00:00.000\tMT5ConnectorEA\tDLL loading is not allowed\n"
            "GM\t2\t09:18:47.547\tMT5ConnectorEA\tDLL loading is not allowed\n"
        )
    )
    result = ps(
        names
        + "function Start-Sleep {}\n"
        + "[Console]::Out.WriteLine((Wait-ConnectorStarted '"
        + str(data)
        + "' $names (Get-Date) 1))"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "dll-blocked"


# ---- Update mode: keep each terminal's build, replace only the EA file ----------------------------


def connector_chart(mode: int) -> bytes:
    return utf16(
        "<chart>\nid=7\nsymbol=EURUSD\n\n<expert>\nname=MT5ConnectorEA\n"
        f"path=Experts\\MT5ConnectorEA.ex5\nexpertmode={mode}\n"
        f"<inputs>\nConnectorSecret={SECRET}\nHeartbeatSeconds=37\n</inputs>\n"
        "</expert>\n\n<window>\nheight=100\n</window>\n</chart>\n"
    )


HASHES = "@{ 'MT5ConnectorEA.ex5' = ('a' * 64); 'MT5ConnectorEANoDLL.ex5' = ('b' * 64) }"


def plan_assets(data: Path) -> list[str]:
    result = ps(
        f"$p = @(Get-ConnectorUpdatePlan 'mt5' '{data}' {HASHES})\n"
        '$p | ForEach-Object { "$($_.File)|$($_.Asset)|$($_.Build)|$($_.Status)" }'
    )
    assert result.returncode == 0, result.stderr
    return result.stdout.split()


def test_update_plan_keeps_the_standard_build_where_dlls_are_allowed(
    tmp_path: Path,
) -> None:
    data = mt5_data(tmp_path)
    (data / "MQL5" / "Experts" / "MT5ConnectorEA.ex5").write_bytes(b"old")
    charts = data / "MQL5" / "Profiles" / "Charts" / "Default"
    (charts / "chart02.chr").write_bytes(connector_chart(5))
    assert plan_assets(data) == [
        "MT5ConnectorEA.ex5|MT5ConnectorEA.ex5|standard|update"
    ]


def test_update_plan_keeps_an_old_dll_free_terminal_dll_free(
    tmp_path: Path,
) -> None:
    data = mt5_data(tmp_path)
    (data / "MQL5" / "Experts" / "MT5ConnectorEA.ex5").write_bytes(b"old")
    charts = data / "MQL5" / "Profiles" / "Charts" / "Default"
    (charts / "chart02.chr").write_bytes(connector_chart(1))
    assert plan_assets(data) == [
        "MT5ConnectorEA.ex5|MT5ConnectorEANoDLL.ex5|no-DLL|update"
    ]


def test_update_plan_no_dll_file_and_current_file(tmp_path: Path) -> None:
    data = mt5_data(tmp_path)
    experts = data / "MQL5" / "Experts"
    (experts / "MT5ConnectorEANoDLL.ex5").write_bytes(b"old")
    assert plan_assets(data) == [
        "MT5ConnectorEANoDLL.ex5|MT5ConnectorEANoDLL.ex5|no-DLL|update"
    ]
    result = ps(
        f"$h = @{{ 'MT5ConnectorEANoDLL.ex5' = (Get-ConnectorHash '{experts / 'MT5ConnectorEANoDLL.ex5'}') }}\n"
        f"@(Get-ConnectorUpdatePlan 'mt5' '{data}' $h)[0].Status"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "current"


def test_update_replaces_only_the_ea_file(tmp_path: Path) -> None:
    data = mt5_data(tmp_path)
    experts = data / "MQL5" / "Experts"
    (experts / "MT5ConnectorEA.ex5").write_bytes(b"old")
    chart = data / "MQL5" / "Profiles" / "Charts" / "Default" / "chart02.chr"
    chart.write_bytes(connector_chart(5))
    before = chart.read_bytes()
    stage = tmp_path / "stage"
    stage.mkdir()
    (stage / "MT5ConnectorEA.ex5").write_bytes(b"new release")
    body = (
        f"$h = @{{ 'MT5ConnectorEA.ex5' = (Get-ConnectorHash '{stage / 'MT5ConnectorEA.ex5'}') }}\n"
        f"Install-ConnectorEaFile '{stage}' $h '{experts}' 'MT5ConnectorEA.ex5' 'MT5ConnectorEA.ex5'\n"
        f"Install-ConnectorEaFile '{stage}' $h '{experts}' 'MT5ConnectorEA.ex5' 'MT5ConnectorEA.ex5'"
    )
    result = ps(body)
    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == ["installed", "current"]
    assert (experts / "MT5ConnectorEA.ex5").read_bytes() == b"new release"
    assert (
        chart.read_bytes() == before
    )  # inputs and the secret are never touched
    backups = list(experts.glob(".connector-backup-*"))
    assert [b.read_bytes() for b in backups] == [b"old"]
    assert not list(experts.glob(".connector-incoming-*"))


def test_update_entrypoint_without_a_connector_stops_cleanly(
    tmp_path: Path,
) -> None:
    (tmp_path / "MetaQuotes" / "Terminal").mkdir(parents=True)
    data = tmp_path / "MetaQuotes" / "Terminal" / ("B" * 32)
    (data / "MQL5" / "Experts").mkdir(parents=True)
    result = subprocess.run(
        [
            shell(),
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-File",
            str(SCRIPT),
            "-Update",
        ],
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
        env={
            **os.environ,
            "APPDATA": str(tmp_path),
            "ProgramFiles": str(tmp_path / "none"),
            "ProgramFiles(x86)": str(tmp_path / "none"),
            "CONNECTOR_RELEASE_TAG": "v1.0.7",
            "CONNECTOR_SETUP": "",
        },
    )
    assert result.returncode == 1
    assert result.stderr.startswith(
        "Update stopped: No MetaTrader with the connector was found."
    )
    assert not list((data / "MQL5" / "Experts").iterdir())


def test_write_text_replaces_in_one_step(tmp_path: Path) -> None:
    """COV20-169: the target is replaced, never removed first; no temp or old file is left behind."""
    target = tmp_path / "common.ini"
    target.write_bytes(utf16("[Common]\nA=1\n"))
    result = ps(
        f"Write-ConnectorText '{target}' \"[Common]`nA=2`n\" $true\n"
        f"Write-ConnectorText '{tmp_path / 'new.ini'}' \"[Common]`nB=1`n\" $true"
    )
    assert result.returncode == 0, result.stderr
    assert read_utf16(target)[1] == "A=2"
    assert sorted(p.name for p in tmp_path.iterdir()) == [
        "common.ini",
        "new.ini",
    ]


def test_release_scripts_checksum_the_update_files_and_hide_local_paths() -> (
    None
):
    """COV20-170: local_release.ps1 lists the update files its own publish check requires."""
    text = (ROOT / "scripts/release/local_release.ps1").read_text()
    tail = text.split("$checksumAssetNames = @(", 1)[1]
    names = tail.split(")", 1)[0]
    for name in ("update-connector.cmd", "update-connector.sh"):
        assert f'"{name}"' in names
    assert "compiler_path=" not in text


def test_chart_symbol_comes_from_the_brokers_history_when_no_chart_exists(
    tmp_path: Path,
) -> None:
    data = mt5_data(tmp_path)
    for chart in (data / "MQL5" / "Profiles" / "Charts" / "Default").iterdir():
        chart.unlink()
    (data / "config" / "common.ini").write_bytes(
        utf16("[Common]\nServer=Prop-Live\n[Charts]\nProfileLast=Default\n")
    )
    (data / "bases" / "Prop-Live" / "history" / "XAUUSD.r").mkdir(parents=True)
    (data / "bases" / "Prop-Live" / "history" / "EURUSD.r").mkdir(parents=True)
    result = ps(
        f"$s = Read-ConnectorSetup '{setup_b64()}'\n"
        f"$null = Write-ConnectorChart '{data}' $s"
    )
    assert result.returncode == 0, result.stderr
    charts = data / "MQL5" / "Profiles" / "Charts" / "Default"
    (chart,) = list(charts.iterdir())
    assert "symbol=EURUSD.r" in read_utf16(chart)


def test_several_terminals_are_listed_and_the_latest_used_without_a_keyboard(
    tmp_path: Path,
) -> None:
    first = mt5_data(tmp_path)
    other = tmp_path / "Terminal" / ("B" * 32)
    (other / "MQL5" / "Experts").mkdir(parents=True)
    os.utime(first / "config", (1_000_000, 1_000_000))
    (other / "logs").mkdir()
    result = ps(
        f"$d = Select-ConnectorDataDirectory 'mt5' @('{tmp_path / 'Terminal'}') @() $true\n"
        "Write-Output $d"
    )
    assert result.returncode == 0, result.stderr
    assert "Found 2 MetaTrader 5 terminals" in result.stdout
    assert "-DataDirectory" in result.stdout
    assert result.stdout.strip().splitlines()[-1] == str(other)


@pytest.mark.parametrize(
    ("common_ini", "expected"),
    [
        ("[Common]\n", "ACTION NEEDED: log in"),
        ("[Common]\nLogin=0\nServer=Prop-Live\n", "ACTION NEEDED: log in"),
        (
            "[Common]\nLogin=5550321\nServer=Prop-Live\n",
            "last logged in to server Prop-Live and should sign in by itself",
        ),
    ],
)
def test_login_hint_says_whether_the_terminal_will_log_in_by_itself(
    tmp_path: Path, common_ini: str, expected: str
) -> None:
    data = mt5_data(tmp_path)
    (data / "config" / "common.ini").write_bytes(utf16(common_ini))
    result = ps(
        "$n = Get-ConnectorNames 'mt5'\n"
        f"Write-Output (Get-ConnectorLoginHint '{data}' $n)"
    )
    assert result.returncode == 0, result.stderr
    assert expected in result.stdout
    assert "5550321" not in result.stdout


def test_fresh_mt4_returns_a_startup_file_instead_of_inventing_options(
    tmp_path: Path,
) -> None:
    (tmp_path / "config").mkdir()
    result = ps(f"Enable-ConnectorAlgoTrading '{tmp_path}' 'mt4' $true")
    assert result.returncode == 0, result.stderr
    startup = tmp_path / "config" / "connector-start.ini"
    assert result.stdout.strip() == str(startup)
    assert startup.read_bytes() == b"ExpertsTrades=true\r\n"
    assert not (tmp_path / "config" / "experts.ini").exists()


def test_mt5_start_only_counts_lines_written_after_the_baseline(
    tmp_path: Path,
) -> None:
    logs = tmp_path / "MQL5" / "Logs"
    logs.mkdir(parents=True)
    line = "MT5 Connector v1.0.7: timer=15s signed=true transport=direct"
    (logs / "20261214.log").write_bytes(utf16(line + "\n"))
    result = ps(
        "$names = Get-ConnectorNames 'mt5'\n"
        f"$before = Get-ConnectorStartLines '{tmp_path}' $names\n"
        "$before.Count\n"
        "$script:polls = 0\n"
        "function Start-Sleep { $script:polls++ ; if ($script:polls -eq 3) { "
        f"[IO.File]::AppendAllText('{logs / '20261214.log'}', \"{line}`r`n\", "
        "[Text.Encoding]::Unicode) } }\n"
        f"Wait-ConnectorStarted '{tmp_path}' $names ([datetime]::MinValue) 0 $before\n"
        "$script:polls"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.split() == ["1", "running", "3"]


def test_update_ping_is_signed_with_the_charts_settings(
    tmp_path: Path, pings: PingServer
) -> None:
    data = mt5_data(tmp_path)
    setup = f"$s = Read-ConnectorSetup '{setup_b64()}'\n"
    result = ps(
        setup + f"$null = Write-ConnectorChart '{data}' $s\n"
        f"Send-ConnectorUpdatePing '{data}' 'mt5' 'v1.2.3' 'ok' 'updated'",
        env={"CONNECTOR_SETUP_PING": "on", "CONNECTOR_PING_BASE": pings.base},
    )
    assert result.returncode == 0, result.stderr
    [payload] = pings.payloads()
    assert payload["installer_version"] == "1.2.3"
    assert (payload["step"], payload["status"], payload["reason"]) == (
        "waiting_login",
        "ok",
        "updated",
    )


def test_update_plan_marks_a_refused_mt4_install_broken(tmp_path: Path) -> None:
    (tmp_path / "MQL4" / "Experts").mkdir(parents=True)
    (tmp_path / "MQL4" / "Experts" / "MT4ConnectorEA.ex4").write_bytes(b"old")
    (tmp_path / "MQL4" / "Logs").mkdir()
    (tmp_path / "MQL4" / "Logs" / "20261214.log").write_bytes(
        b"1\t10:50:51.553\tCannot call 'wininet.dll::InternetOpenW', "
        b"DLL is not allowed\r\n"
    )
    result = ps(
        "$hashes = @{ 'MT4ConnectorEANoDLL.ex4' = 'abc' }\n"
        f"(Get-ConnectorUpdatePlan 'mt4' '{tmp_path}' $hashes).Status"
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "broken"
