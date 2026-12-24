"""Update mode of the one-step setup (setup-connector.sh --update) against synthetic Wine prefixes.

The update file carries no connector secret and no account data: it replaces only the EA file, keeps each
terminal's build (standard or no-DLL), and leaves charts, inputs and ini files byte for byte as they were.
"""

from __future__ import annotations

import functools
import hashlib
import http.server
import os
import shutil
import subprocess
import sys
import threading
import time
from collections.abc import Iterator
from pathlib import Path

import pytest
from conftest import PingServer
from test_setup_connector import (  # type: ignore[import-not-found]
    SECRET,
    TAG,
    mt4_data,
    mt5_data,
    utf16,
)

ROOT = Path(__file__).parents[2]
SCRIPT = ROOT / "scripts/install/setup-connector.sh"
FILES = (
    "MT5ConnectorEA.ex5",
    "MT5ConnectorEANoDLL.ex5",
    "MT4ConnectorEA.ex4",
    "MT4ConnectorEANoDLL.ex4",
    "build-provenance.txt",
)
PROVENANCE = f"release_tag={TAG}\ncommit_sha={'a' * 40}\n"

pytestmark = pytest.mark.skipif(
    os.name == "nt" or not shutil.which("bash") or not shutil.which("iconv"),
    reason="POSIX setup script",
)


@pytest.fixture
def assets(tmp_path: Path) -> Iterator[tuple[str, Path]]:
    directory = tmp_path / "assets" / TAG
    directory.mkdir(parents=True)
    for name in FILES:
        (directory / name).write_bytes(f"release {name}".encode())
    (directory / "build-provenance.txt").write_text(PROVENANCE)
    # Releases are built on Windows, so the real checksum list has CRLF line endings.
    (directory / "checksums.sha256").write_bytes(
        "".join(
            f"{hashlib.sha256((directory / n).read_bytes()).hexdigest()}  {n}\r\n"
            for n in FILES
        ).encode()
    )
    handler = functools.partial(
        http.server.SimpleHTTPRequestHandler, directory=str(directory.parent)
    )
    handler.log_message = lambda *args: None  # type: ignore[attr-defined]
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}/{TAG}", directory
    finally:
        server.shutdown()


def connector_chart(mode: int = 5) -> bytes:
    return utf16(
        "<chart>\nid=7\nsymbol=EURUSD\nperiod_type=0\nperiod_size=1\n\n"
        f"<expert>\nname=MT5ConnectorEA\npath=Experts\\MT5ConnectorEA.ex5\nexpertmode={mode}\n"
        f"<inputs>\nConnectorSecret={SECRET}\nHeartbeatSeconds=37\n</inputs>\n</expert>\n\n"
        "<window>\nheight=100\n</window>\n</chart>\n"
    )


def with_connector(
    data: Path, *, mode: int | None = 5, old: str = "old"
) -> Path:
    """An installed old EA, attached on a chart in the terminal's profile."""
    (data / "MQL5/Experts/MT5ConnectorEA.ex5").write_bytes(old.encode())
    if mode is not None:
        (data / "MQL5/Profiles/Charts/Default/chart02.chr").write_bytes(
            connector_chart(mode)
        )
    return data


def run_update(
    home: Path,
    base: str,
    *,
    extra: tuple[str, ...] = ("--no-restart",),
    path: str | None = None,
    env_extra: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    env = {
        "PATH": path or os.environ["PATH"],
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_RELEASE_TAG": TAG,
        "CONNECTOR_ASSET_BASE": base,
        **(env_extra or {}),
    }
    result = subprocess.run(
        [
            "/bin/bash" if sys.platform == "darwin" else "bash",
            str(SCRIPT),
            "--update",
            "--yes",
            *extra,
        ],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=180,
    )
    assert SECRET not in result.stdout + result.stderr
    return result


def tree(root: Path) -> dict[str, bytes]:
    return {
        str(p.relative_to(root)): p.read_bytes()
        for p in root.rglob("*")
        if p.is_file()
    }


def untouched(before: dict[str, bytes], after: dict[str, bytes]) -> bool:
    """Everything except the EA files and their backups is byte for byte the same."""
    return {k: v for k, v in before.items() if "/Experts/" not in k} == {
        k: v for k, v in after.items() if "/Experts/" not in k
    }


def test_update_needs_no_secret_and_keeps_the_standard_build(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = with_connector(mt5_data(home))
    before = tree(data)
    result = run_update(home, base)
    assert result.returncode == 0, result.stderr
    assert (data / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEA.ex5"
    ).read_bytes()
    assert not (data / "MQL5/Experts/MT5ConnectorEANoDLL.ex5").exists()
    # Chart, inputs and ini files are not touched; a backup of the old EA stays.
    assert untouched(before, tree(data))
    assert (data / "MQL5/Experts/.connector-backup.ex5").read_bytes() == b"old"
    assert "Updated MT5ConnectorEA.ex5 (standard build)" in result.stdout
    assert "open positions and orders are not touched" in result.stdout
    assert "MetaTrader will be closed and started again" in result.stdout


def test_old_standard_without_dll_permission_stays_dll_free(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    """Releases before v1.0.7 used WebRequest: the update must not move them to a DLL build."""
    base, directory = assets
    home = tmp_path / "home"
    data = with_connector(mt5_data(home), mode=1)
    before = tree(data)
    result = run_update(home, base)
    assert result.returncode == 0, result.stderr
    # The file name stays (the chart points at it); the bytes are the no-DLL build.
    assert (data / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEANoDLL.ex5"
    ).read_bytes()
    assert "(no-DLL build)" in result.stdout
    assert untouched(before, tree(data))
    # A second run finds it up to date instead of flipping between builds.
    again = run_update(home, base)
    assert "Nothing to update" in again.stdout


def test_standard_file_without_a_chart_gets_the_dll_free_build(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = with_connector(mt5_data(home), mode=None)
    assert run_update(home, base).returncode == 0
    assert (data / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEANoDLL.ex5"
    ).read_bytes()


def test_no_dll_file_stays_no_dll(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (data / "MQL5/Experts/MT5ConnectorEANoDLL.ex5").write_bytes(b"old nodll")
    result = run_update(home, base)
    assert result.returncode == 0, result.stderr
    assert (data / "MQL5/Experts/MT5ConnectorEANoDLL.ex5").read_bytes() == (
        directory / "MT5ConnectorEANoDLL.ex5"
    ).read_bytes()
    assert not (data / "MQL5/Experts/MT5ConnectorEA.ex5").exists()


def test_up_to_date_changes_nothing_and_does_not_restart(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (data / "MQL5/Experts/MT5ConnectorEA.ex5").write_bytes(
        (directory / "MT5ConnectorEA.ex5").read_bytes()
    )
    (data / "MQL5/Profiles/Charts/Default/chart02.chr").write_bytes(
        connector_chart(5)
    )
    before = tree(data)
    result = run_update(home, base, extra=())
    assert result.returncode == 0, result.stderr
    assert "Nothing to update" in result.stdout
    assert "closed and started again" not in result.stdout
    assert tree(data) == before


def test_chart_in_the_profiles_folder_of_the_data_root_keeps_the_standard_build(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    """MetaTrader 5 builds that keep charts in <data>/Profiles/Charts (not MQL5/Profiles) are read too."""
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (data / "MQL5/Experts/MT5ConnectorEA.ex5").write_bytes(b"old standard")
    charts = data / "Profiles/Charts/Default"
    charts.mkdir(parents=True)
    (charts / "chart01.chr").write_bytes(connector_chart(5))
    result = run_update(home, base)
    assert result.returncode == 0, result.stderr
    assert (data / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEA.ex5"
    ).read_bytes()


def test_checksum_mismatch_changes_nothing(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = with_connector(mt5_data(home))
    (directory / "MT5ConnectorEA.ex5").write_bytes(b"tampered")
    before = tree(data)
    result = run_update(home, base)
    assert result.returncode == 1
    assert "checksum" in result.stderr
    assert tree(data) == before


def test_no_connector_found(tmp_path: Path, assets: tuple[str, Path]) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)  # a terminal without the connector EA
    before = tree(data)
    result = run_update(home, base)
    assert result.returncode == 1
    assert "no MetaTrader with the connector was found" in result.stderr
    assert tree(data) == before


def test_every_terminal_with_the_connector_is_updated(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    first = with_connector(mt5_data(home, "1" * 32))
    second = with_connector(mt5_data(home, "2" * 32))
    bare = mt5_data(home, "3" * 32)  # no connector here: left alone
    result = run_update(home, base)
    assert result.returncode == 0, result.stderr
    for data in (first, second):
        assert (data / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
            directory / "MT5ConnectorEA.ex5"
        ).read_bytes()
    assert not (bare / "MQL5/Experts/MT5ConnectorEA.ex5").exists()


def test_data_dir_option_limits_the_update(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    first = with_connector(mt5_data(home, "1" * 32))
    second = with_connector(mt5_data(home, "2" * 32))
    result = run_update(
        home, base, extra=("--no-restart", "--data-dir", str(first))
    )
    assert result.returncode == 0, result.stderr
    assert (first / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEA.ex5"
    ).read_bytes()
    assert (second / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == b"old"


@pytest.mark.parametrize(
    ("flags", "asset"),
    [
        (343, "MT4ConnectorEA.ex4"),
        (279, "MT4ConnectorEANoDLL.ex4"),
        (263, "MT4ConnectorEANoDLL.ex4"),
    ],
)
def test_mt4_keeps_its_build(
    tmp_path: Path, assets: tuple[str, Path], flags: int, asset: str
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    (data / "MQL4/Experts/MT4ConnectorEA.ex4").write_bytes(b"old")
    chart = data / "profiles/default/chart02.CHR"
    chart.write_bytes(
        (
            "<chart>\r\nid=9\r\nsymbol=EURUSD\r\nperiod=60\r\n<window>\r\n"
            "height=100\r\n</window>\r\n<expert>\r\nname=MT4ConnectorEA\r\n"
            f"flags={flags}\r\nwindow_num=0\r\n<inputs>\r\nConnectorSecret={SECRET}\r\n"
            "</inputs>\r\n</expert>\r\n</chart>\r\n"
        ).encode()
    )
    before = tree(data)
    result = run_update(home, base)
    assert result.returncode == 0, result.stderr
    assert (data / "MQL4/Experts/MT4ConnectorEA.ex4").read_bytes() == (
        directory / asset
    ).read_bytes()
    assert untouched(before, tree(data))


@pytest.mark.parametrize("flags", [None, 279])
def test_mt4_install_whose_dll_import_was_refused_is_left_for_setup(
    tmp_path: Path, assets: tuple[str, Path], flags: int | None
) -> None:
    """Setup files before v1.0.26 wrote flags=279: MT4 refused the DLL call and removed the EA."""
    base, _ = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    (data / "MQL4/Experts/MT4ConnectorEA.ex4").write_bytes(b"old")
    if flags is not None:
        (data / "profiles/default/chart02.chr").write_bytes(
            (
                "<chart>\r\n<expert>\r\nname=MT4ConnectorEA\r\n"
                f"flags={flags}\r\n</expert>\r\n</chart>\r\n"
            ).encode()
        )
    (data / "MQL4/Logs").mkdir()
    (data / "MQL4/Logs/20261214.log").write_bytes(
        b"1\t10:50:51.553\tCannot call 'wininet.dll::InternetOpenW', "
        b"DLL is not allowed\r\n"
    )
    before = tree(data)
    result = run_update(home, base, extra=())
    assert result.returncode == 1
    # Said up front, and MetaTrader is neither promised an update nor closed.
    assert "can't be repaired by the update" in result.stdout
    assert "download a new setup file" in result.stdout
    assert "will be updated" not in result.stdout
    assert "closed and started again" not in result.stdout
    assert tree(data) == before


def test_mt4_refusal_only_in_the_eas_start_file_is_also_seen_up_front(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    (data / "MQL4/Experts/MT4ConnectorEA.ex4").write_bytes(b"old")
    (data / "MQL4/Files").mkdir()
    (data / "MQL4/Files/connector-start.txt").write_text("dll-blocked")
    before = tree(data)
    result = run_update(home, base, extra=())
    assert result.returncode == 1
    assert "can't be repaired by the update" in result.stdout
    assert tree(data) == before


@pytest.mark.parametrize("platform", ["mt5", "mt4"])
def test_update_reports_its_installer_version(
    tmp_path: Path,
    assets: tuple[str, Path],
    pings: PingServer,
    platform: str,
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    expert = (
        f"<expert>\nname={platform.upper()}ConnectorEA\nexpertmode=5\nflags=343\n"
        "<inputs>\nConnectorId=11111111-2222-3333-4444-555555555555\n"
        f"ConnectorSecret={SECRET}\n"
        "IngestUrl=https://ingest.example.test/v1/mt/connectors/abc\n"
        "SecretVersion=4\n</inputs>\n</expert>\n"
    )
    if platform == "mt5":
        data = mt5_data(home)
        (data / "MQL5/Experts/MT5ConnectorEA.ex5").write_bytes(b"old")
        (data / "MQL5/Profiles/Charts/Default/chart02.chr").write_bytes(
            utf16(f"<chart>\n{expert}</chart>\n")
        )
    else:
        data = mt4_data(home)
        (data / "MQL4/Experts/MT4ConnectorEA.ex4").write_bytes(b"old")
        (data / "profiles/default/chart02.CHR").write_bytes(
            f"<chart>\n{expert}</chart>\n".replace("\n", "\r\n").encode()
        )
    env = {"CONNECTOR_PING_BASE": pings.base}
    result = run_update(home, base, env_extra=env)
    assert result.returncode == 0, result.stderr
    [payload] = pings.payloads(platform=platform)
    assert payload == {
        "installer_version": TAG[1:],
        "os": "macos" if sys.platform == "darwin" else "linux",
        "reason": "updated_not_started",
        "source": "installer",
        "status": "ok",
        "step": "waiting_login",
    }
    # Nothing new to install: nothing to report.
    assert run_update(home, base, env_extra=env).returncode == 0
    assert len(pings.received) == 1


def test_a_release_without_the_no_dll_build_leaves_that_terminal_alone(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = with_connector(mt5_data(home), mode=1)
    (directory / "checksums.sha256").write_text(
        "".join(
            f"{hashlib.sha256((directory / n).read_bytes()).hexdigest()}  {n}\n"
            for n in FILES
            if "NoDLL" not in n
        )
    )
    before = tree(data)
    result = run_update(home, base)
    assert result.returncode == 0, result.stderr
    assert "stays as it is" in result.stdout
    assert tree(data) == before


# A terminal that is running: its command line names terminal64.exe and its environment names the prefix.
FAKE_WINE = r"""#!/bin/bash
# Stands in for Wine. taskkill ends the fake terminal; starting terminal64.exe writes the EA's start line,
# as the real terminal does once it loads the EA file that is on disk now.
case "$1" in
  taskkill) pkill -f "$FAKE_TERMINAL_PATH" || true; exit 0 ;;
  terminal64.exe) ;;
  *) exit 0 ;;
esac
data="$(find "$WINEPREFIX/drive_c/users" -type d -name MQL5 | head -n1)"
version="$(cat "$data/Experts/MT5ConnectorEA.ex5")"
dir="$data/Logs"
mkdir -p "$dir"
line="GP	0	09:15:44.170	MT5ConnectorEA (EURUSD,H1)	MT5 Connector $version: timer=37s signed=true transport=direct"
{ printf '\377\376'; printf '%s\r\n' "$line" | iconv -f UTF-8 -t UTF-16LE; } >> "$dir/20261214.log"
"""


@pytest.mark.skipif(sys.platform == "darwin", reason="Wine start path")
def test_restart_closes_the_terminal_and_starts_the_new_connector(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    (directory / "MT5ConnectorEA.ex5").write_bytes(b"v1.0.7")
    # Releases are built on Windows, so the real checksum list has CRLF line endings.
    (directory / "checksums.sha256").write_bytes(
        "".join(
            f"{hashlib.sha256((directory / n).read_bytes()).hexdigest()}  {n}\r\n"
            for n in FILES
        ).encode()
    )
    home = tmp_path / "home"
    prefix = home / ".mt5"
    data = with_connector(mt5_data(home))
    (data / "origin.txt").write_bytes(utf16("C:\\Program Files\\MetaTrader 5"))
    install = prefix / "drive_c/Program Files/MetaTrader 5"
    install.mkdir(parents=True)
    (install / "terminal64.exe").write_bytes(b"MZ")
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "wine").write_text(FAKE_WINE)
    (tools / "wine").chmod(0o755)
    (tools / "terminal64.exe").write_text("#!/bin/bash\nsleep 600\n")
    (tools / "terminal64.exe").chmod(0o755)
    terminal = subprocess.Popen(
        [str(tools / "terminal64.exe"), "600"],
        env={"WINEPREFIX": str(prefix), "PATH": os.environ["PATH"]},
    )
    try:
        time.sleep(0.5)  # let the stand-in terminal start
        before = tree(data)
        result = run_update(
            home,
            base,
            extra=(),
            path=f"{tools}:{os.environ['PATH']}",
            env_extra={
                "WINEPREFIX": str(prefix),
                "FAKE_TERMINAL_PATH": str(tools / "terminal64.exe"),
            },
        )
    finally:
        terminal.kill()
        terminal.wait()
    assert result.returncode == 0, result.stderr
    assert "Closing MetaTrader 5..." in result.stdout
    assert "Updated MT5ConnectorEA.ex5" in result.stdout
    assert "Starting MetaTrader 5..." in result.stdout
    assert "The connector v1.0.7 is running" in result.stdout, result.stdout
    assert untouched(
        {k: v for k, v in before.items() if "/Logs/" not in k},
        {k: v for k, v in tree(data).items() if "/Logs/" not in k},
    )


# ---- The update file itself (what the trader downloads and opens) ---------------------------------

UPDATE_FILE = ROOT / "scripts/install/update-connector.sh"


def serve_scripts(directory: Path) -> None:
    """The release also carries the setup script the update file downloads and runs."""
    shutil.copy(SCRIPT, directory / "setup-connector.sh")
    lines = "".join(
        f"{hashlib.sha256((directory / n).read_bytes()).hexdigest()}  {n}\r\n"
        for n in (*FILES, "setup-connector.sh")
    )
    (directory / "checksums.sha256").write_bytes(lines.encode())


def run_update_file(
    home: Path, base: str, *, tag: str | None = TAG
) -> subprocess.CompletedProcess[str]:
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_ASSET_BASE": base,
    }
    if tag:
        env["CONNECTOR_RELEASE_TAG"] = tag
    result = subprocess.run(
        ["bash", str(UPDATE_FILE)],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=180,
        stdin=subprocess.DEVNULL,
    )
    assert SECRET not in result.stdout + result.stderr
    return result


def test_update_file_downloads_verifies_and_runs_the_release_script(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    serve_scripts(directory)
    home = tmp_path / "home"
    data = with_connector(mt5_data(home))
    result = run_update_file(home, base)
    assert result.returncode == 0, result.stderr
    assert "Updated MT5ConnectorEA.ex5 (standard build)" in result.stdout
    assert (data / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEA.ex5"
    ).read_bytes()


def test_update_file_refuses_a_script_that_fails_its_checksum(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    serve_scripts(directory)
    (directory / "setup-connector.sh").write_text("echo pwned > $HOME/pwned\n")
    home = tmp_path / "home"
    data = with_connector(mt5_data(home))
    before = tree(data)
    result = run_update_file(home, base)
    assert result.returncode == 1
    assert "does not match the release checksums" in result.stderr
    assert not (home / "pwned").exists()
    assert tree(data) == before


def test_update_file_without_a_release_name_does_nothing(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    serve_scripts(directory)
    home = tmp_path / "home"
    data = with_connector(mt5_data(home))
    before = tree(data)
    result = run_update_file(home, base, tag=None)
    assert result.returncode == 1
    assert "does not name a release" in result.stderr
    assert tree(data) == before


def test_update_file_only_accepts_a_loopback_override(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    """An https override is ignored: the file downloads from the release, not from an address in the environment."""
    home = tmp_path / "home"
    data = with_connector(mt5_data(home))
    before = tree(data)
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_RELEASE_TAG": TAG,
        "CONNECTOR_ASSET_BASE": "https://127.0.0.1:1/elsewhere",
    }
    # A fake curl records where the file tried to download from.
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "curl").write_text(
        '#!/bin/bash\nfor a in "$@"; do case "$a" in http*) echo "$a" >> "$HOME/urls";; esac; done\nexit 22\n'
    )
    (tools / "curl").chmod(0o755)
    env["PATH"] = f"{tools}:{os.environ['PATH']}"
    result = subprocess.run(
        ["bash", str(UPDATE_FILE)],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
        stdin=subprocess.DEVNULL,
    )
    assert result.returncode != 0
    urls = (home / "urls").read_text()
    assert "127.0.0.1" not in urls
    assert urls.startswith("https://github.com/")
    assert f"/releases/download/{TAG}/" in urls
    assert tree(data) == before
