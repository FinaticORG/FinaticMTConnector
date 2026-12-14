"""One-step setup (setup-connector.sh) against synthetic Wine prefixes; runs on Linux and macOS."""

from __future__ import annotations

import base64
import functools
import hashlib
import http.server
import json
import os
import shutil
import subprocess
import sys
import threading
from collections.abc import Iterator
from pathlib import Path

import pytest

ROOT = Path(__file__).parents[2]
SCRIPT = ROOT / "scripts/install/setup-connector.sh"
SECRET = "s3cr3t-Value_0123456789abcdefABCDEF"
TAG = "v1.0.7"

pytestmark = pytest.mark.skipif(
    os.name == "nt" or not shutil.which("bash") or not shutil.which("iconv"),
    reason="POSIX setup script",
)


def utf16(text: str) -> bytes:
    return b"\xff\xfe" + text.replace("\n", "\r\n").encode("utf-16-le")


def read_utf16(path: Path) -> str:
    data = path.read_bytes()
    assert data[:2] == b"\xff\xfe", path
    return data[2:].decode("utf-16-le")


@pytest.fixture
def assets(tmp_path: Path) -> Iterator[tuple[str, Path]]:
    directory = tmp_path / "assets" / TAG
    directory.mkdir(parents=True)
    for name in ("MT5ConnectorEA.ex5", "MT4ConnectorEA.ex4"):
        (directory / name).write_bytes(f"synthetic {name}".encode())
    (directory / "checksums.sha256").write_text(
        "".join(
            f"{hashlib.sha256((directory / n).read_bytes()).hexdigest()}  {n}\n"
            for n in ("MT5ConnectorEA.ex5", "MT4ConnectorEA.ex4")
        )
    )
    handler = functools.partial(
        http.server.SimpleHTTPRequestHandler, directory=str(directory.parent)
    )
    handler.log_message = lambda *args: None  # type: ignore[attr-defined]
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}/{TAG}", directory
    finally:
        server.shutdown()


def mt5_data(
    home: Path, name: str = "ABCDEF0123456789ABCDEF0123456789"
) -> Path:
    data = (
        home
        / ".mt5/drive_c/users/trader/AppData/Roaming/MetaQuotes/Terminal"
        / name
    )
    (data / "MQL5/Experts").mkdir(parents=True)
    (data / "config").mkdir()
    (data / "config/common.ini").write_bytes(
        utf16(
            "[Common]\nEnvironment=ABC\n[Charts]\nProfileLast=Default\n"
            "[Experts]\nEnabled=0\nAllowLiveTrading=1\n"
        )
    )
    charts = data / "MQL5/Profiles/Charts/Default"
    charts.mkdir(parents=True)
    (charts / "chart01.chr").write_bytes(
        utf16(
            "<chart>\nid=1\nsymbol=EURUSD.a\nperiod_type=1\nperiod_size=1\n\n"
            "<expert>\nname=Someone\npath=Experts\\Someone.ex5\nexpertmode=0\n"
            "<inputs>\nX=1\n</inputs>\n</expert>\n\n<window>\nheight=100\n"
            "</window>\n</chart>\n"
        )
    )
    return data


def mt4_data(home: Path) -> Path:
    data = (
        home
        / ".wine/drive_c/users/trader/AppData/Roaming/MetaQuotes/Terminal"
        / "0123456789ABCDEF0123456789ABCDEF"
    )
    (data / "MQL4/Experts").mkdir(parents=True)
    profiles = data / "profiles"
    (profiles / "default").mkdir(parents=True)
    # The terminal names the profile "Default" while the folder is "default".
    (profiles / "lastprofile.ini").write_bytes(b"Default\r\n")
    (profiles / "default/chart01.CHR").write_bytes(
        b"<chart>\r\nid=5\r\nsymbol=GBPUSD\r\nperiod=60\r\n<window>\r\n"
        b"height=100\r\n</window>\r\n</chart>\r\n"
    )
    return data


def run(
    home: Path,
    base: str,
    platform: str = "mt5",
    *,
    setup: str | None = None,
    setup_file: Path | None = None,
    extra: tuple[str, ...] = (),
) -> subprocess.CompletedProcess[str]:
    config = {
        "platform": platform,
        "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
        "connector_id": "11111111-2222-3333-4444-555555555555",
        "connector_secret": SECRET,
        "secret_version": 4,
    }
    encoded = (
        setup
        if setup is not None
        else base64.b64encode(json.dumps(config).encode()).decode()
    )
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_SETUP": encoded,
        "CONNECTOR_RELEASE_TAG": TAG,
        "CONNECTOR_ASSET_BASE": base,
        "CONNECTOR_SETUP_FILE": str(setup_file or ""),
    }
    result = subprocess.run(
        [
            "/bin/bash"
            if sys.platform == "darwin"
            else "bash",  # macOS: the stock bash 3.2
            str(SCRIPT),
            "--no-restart",
            "--yes",
            *extra,
        ],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    assert SECRET not in result.stdout + result.stderr
    return result


def charts_with_connector(directory: Path, decode: bool = True) -> list[Path]:
    found = []
    for path in directory.iterdir():
        text = (
            read_utf16(path) if decode else path.read_bytes().decode("latin-1")
        )
        if "name=MT5ConnectorEA" in text or "name=MT4ConnectorEA" in text:
            found.append(path)
    return found


def test_mt5_install_attach_and_rerun(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    setup_file = tmp_path / "metatrader-connector-setup.sh"
    setup_file.write_text("secret inside")
    result = run(home, base, setup_file=setup_file)
    assert result.returncode == 0, result.stderr
    ea = data / "MQL5/Experts/MT5ConnectorEA.ex5"
    assert ea.read_bytes() == (directory / "MT5ConnectorEA.ex5").read_bytes()
    assert not setup_file.exists()
    profile = data / "MQL5/Profiles/Charts/Default"
    [chart] = charts_with_connector(profile)
    text = read_utf16(chart)
    assert "\r\n" in text
    lines = text.replace("\r\n", "\n").split("\n")
    assert "path=Experts\\MT5ConnectorEA.ex5" in lines
    assert "expertmode=5" in lines
    assert f"ConnectorSecret={SECRET}" in lines
    assert "SecretVersion=4" in lines
    assert "symbol=EURUSD.a" in lines  # copied from the trader's own chart
    assert "name=Someone" not in lines  # the template chart's EA is not copied
    assert "id=1" not in lines
    assert lines.index("expertmode=5") < lines.index("<window>")
    # The template chart itself is untouched.
    assert "name=Someone" in read_utf16(profile / "chart01.chr")
    common = read_utf16(data / "config/common.ini")
    assert "Enabled=1" in common.splitlines()
    assert "Environment=ABC" in common.splitlines()
    assert "AllowLiveTrading=1" in common.splitlines()
    assert "AllowDllImport" not in common  # never terminal-wide
    # A rerun replaces the chart instead of adding a second connector.
    result = run(home, base)
    assert result.returncode == 0, result.stderr
    assert "already up to date" in result.stdout
    assert len(charts_with_connector(profile)) == 1


def test_mt4_case_insensitive_profile_and_flags(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    result = run(home, base, "mt4")
    assert result.returncode == 0, result.stderr
    assert (data / "MQL4/Experts/MT4ConnectorEA.ex4").read_bytes() == (
        directory / "MT4ConnectorEA.ex4"
    ).read_bytes()
    assert sorted(p.name for p in (data / "profiles").iterdir()) == [
        "default",
        "lastprofile.ini",
    ]
    [chart] = charts_with_connector(data / "profiles/default", decode=False)
    text = chart.read_bytes().decode("latin-1")
    lines = text.split("\r\n")
    assert "flags=279" in lines
    assert "symbol=GBPUSD" in lines
    assert lines.index("</expert>") < lines.index("</chart>")
    assert (
        data / "config/experts.ini"
    ).read_bytes() == b"[Experts]\r\nEnabled=1\r\n"


def test_most_recently_used_terminal_wins(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    old = mt5_data(home, "1" * 32)
    new = mt5_data(home, "2" * 32)
    (new / "logs").mkdir()
    os.utime(old / "config", (1_000_000, 1_000_000))
    result = run(home, base)
    assert result.returncode == 0, result.stderr
    assert (new / "MQL5/Experts/MT5ConnectorEA.ex5").exists()
    assert not (old / "MQL5/Experts/MT5ConnectorEA.ex5").exists()


def snapshot(root: Path) -> dict[str, bytes]:
    return {
        str(p.relative_to(root)): p.read_bytes()
        for p in root.rglob("*")
        if p.is_file()
    }


def test_checksum_mismatch_changes_nothing(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (directory / "MT5ConnectorEA.ex5").write_bytes(b"tampered")
    before = snapshot(data)
    result = run(home, base)
    assert result.returncode == 1
    assert "checksum" in result.stderr
    assert snapshot(data) == before


@pytest.mark.parametrize(
    "setup",
    [
        "",
        "not base64 !!",
        base64.b64encode(b'{"platform":"mt9"}').decode(),
        base64.b64encode(
            json.dumps(
                {
                    "platform": "mt5",
                    "ingest_url": "http://plain.example/x",
                    "connector_id": "11111111-2222",
                    "connector_secret": SECRET,
                    "secret_version": 1,
                }
            ).encode()
        ).decode(),
    ],
)
def test_bad_settings_refused(
    tmp_path: Path, assets: tuple[str, Path], setup: str
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    before = snapshot(data)
    result = run(home, base, setup=setup)
    assert result.returncode == 1
    assert result.stderr.startswith("Setup stopped:")
    assert snapshot(data) == before


def test_no_terminal_found(tmp_path: Path, assets: tuple[str, Path]) -> None:
    base, _ = assets
    home = tmp_path / "home"
    home.mkdir()
    result = run(home, base)
    assert result.returncode == 1
    assert "no MetaTrader 5 found" in result.stderr
