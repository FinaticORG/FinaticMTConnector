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
import time
from collections.abc import Callable, Iterator
from pathlib import Path

import pytest
from conftest import PingServer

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
    (directory / "build-provenance.txt").write_text(
        f"release_tag={TAG}\ncommit_sha={'a' * 40}\n"
    )
    (directory / "checksums.sha256").write_text(
        "".join(
            f"{hashlib.sha256((directory / n).read_bytes()).hexdigest()}  {n}\n"
            for n in (
                "MT5ConnectorEA.ex5",
                "MT4ConnectorEA.ex4",
                "build-provenance.txt",
            )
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
    ping_base: str | None = None,
    script: Path = SCRIPT,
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
        **(
            {"CONNECTOR_SETUP_PING": "off"}
            if ping_base is None
            else {"CONNECTOR_PING_BASE": ping_base}
        ),
    }
    result = subprocess.run(
        [
            "/bin/bash"
            if sys.platform == "darwin"
            else "bash",  # macOS: the stock bash 3.2
            str(script),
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
    assert (
        "flags=343" in lines
    )  # 64 = DLL imports; 279 (without it) never started
    assert "symbol=GBPUSD" in lines
    assert lines.index("</expert>") < lines.index("</chart>")
    # A terminal that never exited has no options file: none is invented.
    assert not (data / "config/experts.ini").exists()
    assert "turn AutoTrading on" in result.stdout


def mt4_options(autotrading: int = 0) -> bytes:
    """MT4's binary config/experts.ini as far as the setup reads it."""
    head = [400, 1, 1, 1, 0, 0, 1, 1, 0, autotrading]
    data = b"".join(n.to_bytes(4, "little") for n in head)
    data += "https://example.test".encode("utf-16-le")
    return data.ljust(4388, b"\0")


def test_mt4_autotrading_changes_one_number_of_the_binary_options(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    (data / "config").mkdir()
    (data / "config/experts.ini").write_bytes(mt4_options())
    result = run(home, base, "mt4")
    assert result.returncode == 0, result.stderr
    assert (data / "config/experts.ini").read_bytes() == mt4_options(1)
    assert "AutoTrading" not in result.stdout


def test_mt4_new_chart_uses_a_symbol_of_the_server_it_has_used(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    (data / "profiles/default/chart01.CHR").unlink()
    server = data / "history/Broker-Demo 2"
    server.mkdir(parents=True)
    (server / "symbols.raw").write_bytes(b"x")
    (server / "EURUSD.r60.hst").write_bytes(b"x")
    result = run(home, base, "mt4")
    assert result.returncode == 0, result.stderr
    [chart] = charts_with_connector(data / "profiles/default", decode=False)
    assert b"symbol=EURUSD.r\r\n" in chart.read_bytes()
    # MT4 has no common.ini: the server folder says it has logged in.
    assert "last logged in to server Broker-Demo 2" in result.stdout
    assert "ACTION NEEDED" not in result.stdout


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


@pytest.mark.skipif(sys.platform != "linux", reason="reads /proc")
def test_failed_download_leaves_the_running_terminal_alone(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    mt5_data(home)
    (directory / "MT5ConnectorEA.ex5").write_bytes(b"tampered")
    terminal = subprocess.Popen(
        ["terminal64.exe", "60"],
        executable=shutil.which("sleep"),
        env={"WINEPREFIX": str(home / ".mt5")},
    )
    try:
        result = run(home, base)
        assert result.returncode == 1
        assert "checksum" in result.stderr
        assert "Closing" not in result.stdout
        assert terminal.poll() is None
    finally:
        terminal.kill()
        terminal.wait()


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


# ---- No MetaTrader yet: the offer to install it -------------------------------------------------

FAKE_CURL = r"""#!/bin/bash
# MetaQuotes downloads come from fixtures; everything else goes to the real curl.
ORIGINAL_ARGS=("$@"); out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; https://download.mql5.com/*) url="$1"; shift ;; *) shift ;; esac
done
if [ -z "$url" ]; then exec "$REAL_CURL" "${ORIGINAL_ARGS[@]}"; fi
echo "$url" >> "$HOME/mq-downloads.log"
cp "$FIXTURES/$(basename "$url")" "$out"
"""

FAKE_WINE = r"""#!/bin/bash
# Stands in for Wine: the MetaQuotes installer creates the terminal, the terminal its data folder.
echo "wine $*" >> "$HOME/wine.log"
case "$1" in
  ./mt5setup.exe)
    # Like the real installer under Wine: a non-zero exit code even when it worked.
    [ -n "${FAKE_INSTALL_NOTHING:-}" ] && exit 3
    install="$WINEPREFIX/drive_c/Program Files/MetaTrader 5"
    mkdir -p "$install"; : > "$install/terminal64.exe"; exit 3 ;;
  terminal64.exe)
    data="$WINEPREFIX/drive_c/users/trader/AppData/Roaming/MetaQuotes/Terminal/D0E8209F77C8CF37AD8BF550E51FF075"
    mkdir -p "$data/MQL5/Experts" "$data/config"
    { printf '\377\376'; printf 'C:\\Program Files\\MetaTrader 5' | iconv -f UTF-8 -t UTF-16LE; } > "$data/origin.txt" ;;
esac
exit 0
"""


def interactive(
    home: Path,
    base: str,
    answers: bytes,
    path: str,
    before_enter: Callable[[], None] | None = None,
    timeout: float = 30,
    extra_env: dict[str, str] | None = None,
) -> tuple[int, str]:
    """Runs the setup on a terminal (pty) so it may ask questions; returns exit code and output."""
    import pty
    import select

    config = {
        "platform": "mt5",
        "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
        "connector_id": "11111111-2222-3333-4444-555555555555",
        "connector_secret": SECRET,
        "secret_version": 4,
    }
    env = {
        "PATH": path,
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_SETUP": base64.b64encode(
            json.dumps(config).encode()
        ).decode(),
        "CONNECTOR_RELEASE_TAG": TAG,
        "CONNECTOR_ASSET_BASE": base,
        "CONNECTOR_SETUP_PING": "off",
        "REAL_CURL": shutil.which("curl") or "curl",
        "FIXTURES": str(home.parent / "mq"),
        **(extra_env or {}),
    }
    primary, secondary = pty.openpty()
    process = subprocess.Popen(
        ["bash", str(SCRIPT), "--no-restart"],
        stdin=secondary,
        stdout=secondary,
        stderr=secondary,
        env=env,
        close_fds=True,
    )
    os.close(secondary)
    output = b""
    pending = answers
    while True:
        ready, _, _ = select.select([primary], [], [], timeout)
        if not ready:
            process.kill()
            break
        try:
            chunk = os.read(primary, 4096)
        except OSError:
            break
        if not chunk:
            break
        output += chunk
        # Answer each question once it is on screen.
        if pending and (
            output.rstrip().endswith(b"[Y/n]")
            or output.rstrip().endswith(b"press Enter here.")
        ):
            if before_enter and output.rstrip().endswith(b"press Enter here."):
                before_enter()  # the trader logs in before pressing Enter
            line, _, pending = pending.partition(b"\n")
            os.write(primary, line + b"\n")
    code = process.wait(timeout=timeout)
    os.close(primary)
    text = output.decode(errors="replace")
    assert SECRET not in text
    return code, text


@pytest.fixture
def fake_tools(tmp_path: Path) -> str:
    tools = tmp_path / "tools"
    tools.mkdir()
    curl = tools / "curl"
    curl.write_text(FAKE_CURL)
    (tools / "wine").write_text(FAKE_WINE)
    (tools / "wineboot").write_text("#!/bin/bash\nexit 0\n")
    for tool in tools.iterdir():
        tool.chmod(0o755)
    fixtures = tmp_path / "mq"
    fixtures.mkdir()
    (fixtures / "mt5setup.exe").write_bytes(b"MZ" + b"\0" * 2_000_000)
    return f"{tools}:{os.environ['PATH']}"


@pytest.mark.skipif(sys.platform == "darwin", reason="Linux install path")
def test_not_found_offers_install_and_continues(
    tmp_path: Path, assets: tuple[str, Path], fake_tools: str
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    home.mkdir()
    code, out = interactive(home, base, b"\n\n", fake_tools)
    assert code == 0, out
    assert (
        "MetaTrader 5 isn't installed on this computer. Download and install it now? [Y/n]"
        in out
    )
    assert "answer n, install your broker's version" in out
    assert (home / "mq-downloads.log").read_text().splitlines() == [
        "https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe"
    ]
    wine = (home / "wine.log").read_text().splitlines()
    assert wine == ["wine ./mt5setup.exe", "wine terminal64.exe"]
    data = next((home / ".mt5").rglob("MQL5/Experts")).parent.parent
    assert (data / "MQL5/Experts/MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEA.ex5"
    ).read_bytes()
    [chart] = charts_with_connector(data / "MQL5/Profiles/Charts/Default")
    assert f"ConnectorSecret={SECRET}" in read_utf16(chart)


def test_not_found_answer_no_keeps_message(
    tmp_path: Path, assets: tuple[str, Path], fake_tools: str
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    home.mkdir()
    code, out = interactive(home, base, b"n\n", fake_tools)
    assert code == 1
    assert "no MetaTrader 5 found" in out
    assert not (home / "mq-downloads.log").exists()


@pytest.mark.skipif(sys.platform == "darwin", reason="Linux install path")
def test_not_found_refuses_a_download_that_is_not_an_installer(
    tmp_path: Path, assets: tuple[str, Path], fake_tools: str
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    home.mkdir()
    (tmp_path / "mq/mt5setup.exe").write_bytes(b"<html>" + b"\0" * 2_000_000)
    code, out = interactive(home, base, b"y\n", fake_tools)
    assert code == 1
    assert "not a Windows program" in out
    assert not (home / "wine.log").exists()
    assert not list(home.glob("metatrader-install.*"))


@pytest.mark.skipif(
    sys.platform != "darwin"
    or os.environ.get("CONNECTOR_REAL_METAQUOTES") != "1",
    reason="downloads and installs the real MetaTrader 5 for macOS (CI runner only)",
)
def test_macos_installs_real_metatrader(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    """The real MetaQuotes package: download, signature check, install, first start, attach.

    Only Apple's Installer window is replaced: `open -W <pkg>` runs `sudo installer` the way a trader
    clicks through it. The app itself starts through the real `open`.
    """
    base, directory = assets
    home = Path.home()  # apps started by `open` use the real home
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "open").write_text(
        "#!/bin/bash\n"
        'if [ "$1" = -W ]; then echo "installer $2" >> "$OPEN_LOG"; '
        'exec sudo installer -pkg "$2" -target /; fi\n'
        'echo "open $*" >> "$OPEN_LOG"; exec /usr/bin/open "$@"\n'
    )
    (tools / "open").chmod(0o755)
    open_log = tmp_path / "open.log"
    prefix = (
        home / "Library/Application Support/net.metaquotes.wine.metatrader5"
    )

    def wait_for_data_folder() -> None:
        deadline = time.time() + 600
        while time.time() < deadline:
            if list(prefix.glob("drive_c/Program Files/*/MQL5/Experts")):
                return
            time.sleep(5)
        raise AssertionError("MetaTrader 5 did not create its data folder")

    code, out = interactive(
        home,
        base,
        b"y\n\n",
        f"{tools}:{os.environ['PATH']}",
        before_enter=wait_for_data_folder,
        timeout=1200,
        extra_env={"OPEN_LOG": str(open_log)},
    )
    print(out)
    print(open_log.read_text())
    assert code == 0, out
    assert "Downloading MetaTrader5.pkg.zip from MetaQuotes" in out
    assert "installer " in open_log.read_text()
    assert "open -a MetaTrader 5" in open_log.read_text()
    [experts] = prefix.glob("drive_c/Program Files/*/MQL5/Experts")
    assert (experts / "MT5ConnectorEA.ex5").read_bytes() == (
        directory / "MT5ConnectorEA.ex5"
    ).read_bytes()


@pytest.mark.skipif(sys.platform == "darwin", reason="Linux install path")
def test_not_found_installer_that_installs_nothing(
    tmp_path: Path, assets: tuple[str, Path], fake_tools: str
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    home.mkdir()
    code, out = interactive(
        home, base, b"y\n", fake_tools, extra_env={"FAKE_INSTALL_NOTHING": "1"}
    )
    assert code == 1
    assert "MetaTrader 5 was not installed" in out


FAKE_TERMINAL = r"""#!/bin/bash
# Stands in for MetaTrader starting: writes the log line the real terminal writes.
[ "$1" = terminal64.exe ] || exit 0
data="$(find "$WINEPREFIX/drive_c/users" -type d -name MQL5 | head -n1)/.."
case "$FAKE_START" in
  dll) dir="$data/Logs"; line="GM	2	09:18:47.547	MT5ConnectorEA	DLL loading is not allowed" ;;
  *) dir="$data/MQL5/Logs"; line="GP	0	09:15:44.170	MT5ConnectorEA (EURUSD,H1)	MT5 Connector v1.0.7: timer=15s signed=true transport=$FAKE_START" ;;
esac
mkdir -p "$dir"
{ printf '\377\376'; printf '%s\r\n' "$line" | iconv -f UTF-8 -t UTF-16LE; } >> "$dir/20261214.log"
"""


@pytest.mark.skipif(sys.platform == "darwin", reason="Wine start path")
@pytest.mark.parametrize(
    ("start", "expected"),
    [
        ("direct", "The connector is running in MetaTrader 5."),
        ("webrequest", "The connector is running in MetaTrader 5."),
        ("dll", 'tick "Allow DLL imports"'),
    ],
)
def test_start_reports_running_or_blocked_dll_imports(
    tmp_path: Path, assets: tuple[str, Path], start: str, expected: str
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (data / "origin.txt").write_bytes(utf16("C:\\Program Files\\MetaTrader 5"))
    install = home / ".mt5/drive_c/Program Files/MetaTrader 5"
    install.mkdir(parents=True)
    (install / "terminal64.exe").write_bytes(b"MZ")
    # An old refusal from earlier today must not count.
    (data / "Logs").mkdir()
    (data / "Logs/20261214.log").write_bytes(
        utf16(
            "GM\t2\t08:00:00.000\tMT5ConnectorEA\tDLL loading is not allowed\n"
        )
    )
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "wine").write_text(FAKE_TERMINAL)
    (tools / "wine").chmod(0o755)
    env = {
        "PATH": f"{tools}:{os.environ['PATH']}",
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_SETUP": base64.b64encode(
            json.dumps(
                {
                    "platform": "mt5",
                    "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
                    "connector_id": "11111111-2222-3333-4444-555555555555",
                    "connector_secret": SECRET,
                    "secret_version": 4,
                }
            ).encode()
        ).decode(),
        "CONNECTOR_RELEASE_TAG": TAG,
        "CONNECTOR_ASSET_BASE": base,
        "CONNECTOR_SETUP_PING": "off",
        "FAKE_START": start,
    }
    result = subprocess.run(
        ["bash", str(SCRIPT), "--yes"],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    if start == "dll":
        assert result.returncode == 1, result.stdout
        assert expected in result.stderr, result.stderr
        assert "no-DLL build" in result.stderr
    else:
        assert result.returncode == 0, result.stderr
        assert expected in result.stdout, result.stdout


FAKE_MT4 = r"""#!/bin/bash
# MetaTrader 4 starting: the EA writes how it started; a refused DLL call is logged without the EA's name.
[ "$1" = terminal.exe ] || exit 0
data="$(find "$WINEPREFIX/drive_c/users" -type d -name MQL4 | head -n1)/.."
mkdir -p "$data/MQL4/Files" "$data/MQL4/Logs"
case "$FAKE_START" in
  log) printf '1\t10:50:51.553\tCannot call %s, DLL is not allowed\r\n' "'wininet.dll::InternetOpenW'" >> "$data/MQL4/Logs/20261214.log" ;;
  *) printf '%s' "$FAKE_START" > "$data/MQL4/Files/connector-start.txt" ;;
esac
"""


@pytest.mark.skipif(sys.platform == "darwin", reason="Wine start path")
@pytest.mark.parametrize(
    ("start", "code", "expected"),
    [
        ("running", 0, "The connector is running in MetaTrader 4."),
        ("dll-blocked", 1, "DLL imports are blocked"),
        ("log", 1, "DLL imports are blocked"),
    ],
)
def test_mt4_start_reports_running_or_blocked_dll_imports(
    tmp_path: Path,
    assets: tuple[str, Path],
    start: str,
    code: int,
    expected: str,
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    (data / "origin.txt").write_bytes(utf16("C:\\Program Files\\MetaTrader 4"))
    install = home / ".wine/drive_c/Program Files/MetaTrader 4"
    install.mkdir(parents=True)
    (install / "terminal.exe").write_bytes(b"MZ")
    # A state left by an earlier start must not count.
    (data / "MQL4/Files").mkdir()
    (data / "MQL4/Files/connector-start.txt").write_text("dll-blocked")
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "wine").write_text(FAKE_MT4)
    (tools / "wine").chmod(0o755)
    config = {
        "platform": "mt4",
        "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
        "connector_id": "11111111-2222-3333-4444-555555555555",
        "connector_secret": SECRET,
        "secret_version": 4,
    }
    env = {
        "PATH": f"{tools}:{os.environ['PATH']}",
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_SETUP": base64.b64encode(
            json.dumps(config).encode()
        ).decode(),
        "CONNECTOR_RELEASE_TAG": TAG,
        "CONNECTOR_ASSET_BASE": base,
        "CONNECTOR_SETUP_PING": "off",
        "FAKE_START": start,
    }
    result = subprocess.run(
        ["bash", str(SCRIPT), "--yes"],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    assert result.returncode == code, result.stdout + result.stderr
    assert expected in result.stdout + result.stderr


FAKE_MT5_SLOW = r"""#!/bin/bash
# MetaTrader 5 that appends to today's log and only then says how this run went.
[ "$1" = terminal64.exe ] || exit 0
data="$(find "$WINEPREFIX/drive_c/users" -type d -name MQL5 | head -n1)/.."
log() { printf '%s\r\n' "$2" | iconv -f UTF-8 -t UTF-16LE >> "$1"; }
log "$data/MQL5/Logs/20261214.log" "network: connecting"
if [ "$FAKE_START" = file ]; then mkdir -p "$data/MQL5/Files"; printf running > "$data/MQL5/Files/connector-start.txt"; exit 0; fi
( sleep 5; log "$data/Logs/20261214.log" "MT5ConnectorEA DLL loading is not allowed" ) >/dev/null 2>&1 &
"""


@pytest.mark.skipif(sys.platform == "darwin", reason="Wine start path")
@pytest.mark.parametrize(
    ("start", "code", "expected"),
    [
        # The start line of an earlier run today must not read as this run starting.
        ("later-refusal", 1, "DLL imports are blocked"),
        ("file", 0, "The connector is running in MetaTrader 5."),
    ],
)
def test_mt5_start_only_counts_this_run(
    tmp_path: Path,
    assets: tuple[str, Path],
    start: str,
    code: int,
    expected: str,
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (data / "origin.txt").write_bytes(utf16("C:\\Program Files\\MetaTrader 5"))
    install = home / ".mt5/drive_c/Program Files/MetaTrader 5"
    install.mkdir(parents=True)
    (install / "terminal64.exe").write_bytes(b"MZ")
    (data / "Logs").mkdir()
    (data / "MQL5/Logs").mkdir()
    (data / "MQL5/Logs/20261214.log").write_bytes(
        utf16("MT5 Connector v1.0.7: timer=15s signed=true transport=direct\n")
    )
    result = run_restarting(tmp_path, home, base, "mt5", FAKE_MT5_SLOW, start)
    assert result.returncode == code, result.stdout + result.stderr
    assert expected in result.stdout + result.stderr


FAKE_MT4_FRESH = r"""#!/bin/bash
# MetaTrader 4 with no experts.ini: given a startup file with ExpertsTrades=true it writes the options itself.
[ "$1" = terminal.exe ] || exit 0
data="$(find "$WINEPREFIX/drive_c/users" -type d -name MQL4 | head -n1)/.."
printf '%s\n' "$@" > "$HOME/terminal-args"
if [ "$FAKE_START" = writes ] && grep -q '^ExpertsTrades=true' "$data/config/connector-start.ini"; then
  { printf '\220\001\000\000'; head -c 32 /dev/zero; printf '\001'; head -c 4351 /dev/zero; } > "$data/config/experts.ini"
fi
mkdir -p "$data/MQL4/Files"; printf running > "$data/MQL4/Files/connector-start.txt"
"""


@pytest.mark.skipif(sys.platform == "darwin", reason="Wine start path")
@pytest.mark.parametrize("start", ["writes", "ignores"])
def test_fresh_mt4_gets_autotrading_from_its_own_startup_file(
    tmp_path: Path, assets: tuple[str, Path], start: str
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt4_data(home)
    (data / "config").mkdir()
    (data / "origin.txt").write_bytes(utf16("C:\\Program Files\\MetaTrader 4"))
    install = home / ".wine/drive_c/Program Files/MetaTrader 4"
    install.mkdir(parents=True)
    (install / "terminal.exe").write_bytes(b"MZ")
    result = run_restarting(tmp_path, home, base, "mt4", FAKE_MT4_FRESH, start)
    assert result.returncode == 0, result.stderr
    args = (home / "terminal-args").read_text().splitlines()
    assert args[-1] == (
        "C:\\users\\trader\\AppData\\Roaming\\MetaQuotes\\Terminal\\"
        "0123456789ABCDEF0123456789ABCDEF\\config\\connector-start.ini"
    )
    assert not (data / "config/connector-start.ini").exists()
    assert ("turn AutoTrading on" in result.stdout) is (start == "ignores")


def run_restarting(
    tmp_path: Path,
    home: Path,
    base: str,
    platform: str,
    fake: str,
    start: str,
) -> subprocess.CompletedProcess[str]:
    """Setup that restarts the terminal, with ``fake`` standing in for Wine."""
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "wine").write_text(fake)
    (tools / "wine").chmod(0o755)
    config = {
        "platform": platform,
        "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
        "connector_id": "11111111-2222-3333-4444-555555555555",
        "connector_secret": SECRET,
        "secret_version": 4,
    }
    env = {
        "PATH": f"{tools}:{os.environ['PATH']}",
        "HOME": str(home),
        "TMPDIR": str(home),
        "CONNECTOR_SETUP": base64.b64encode(
            json.dumps(config).encode()
        ).decode(),
        "CONNECTOR_RELEASE_TAG": TAG,
        "CONNECTOR_ASSET_BASE": base,
        "CONNECTOR_SETUP_PING": "off",
        "FAKE_START": start,
    }
    result = subprocess.run(
        ["bash", str(SCRIPT), "--yes"],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    assert SECRET not in result.stdout + result.stderr
    return result


# ---- Release trust (COV20-70, 168) --------------------------------------------------------------


def test_provenance_for_another_release_changes_nothing(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    provenance = directory / "build-provenance.txt"
    provenance.write_text(f"release_tag=v9.9.9\ncommit_sha={'a' * 40}\n")
    lines = [
        f"{hashlib.sha256(provenance.read_bytes()).hexdigest()}  {provenance.name}\n"
        if line.rstrip().endswith(provenance.name)
        else line
        for line in (directory / "checksums.sha256")
        .read_text()
        .splitlines(keepends=True)
    ]
    (directory / "checksums.sha256").write_text("".join(lines))
    before = snapshot(data)
    result = run(home, base)
    assert result.returncode == 1
    assert "different release" in result.stderr
    assert snapshot(data) == before


def test_unchecksummed_provenance_changes_nothing(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (directory / "build-provenance.txt").write_text("tampered\n")
    before = snapshot(data)
    result = run(home, base)
    assert result.returncode == 1
    assert "provenance" in result.stderr
    assert snapshot(data) == before


@pytest.mark.parametrize(
    ("released_from", "ok"), [("a" * 40, True), ("b" * 40, False)]
)
def test_released_script_checks_its_own_commit_without_the_github_api(
    tmp_path: Path, assets: tuple[str, Path], released_from: str, ok: bool
) -> None:
    """The release build stamps tag and commit: no api.github.com call (anonymous rate limit)."""
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    released = tmp_path / "setup-connector.sh"
    released.write_text(
        SCRIPT.read_text()
        .replace("__CONNECTOR_RELEASE_TAG__", TAG)
        .replace("__CONNECTOR_RELEASE_COMMIT__", released_from)
    )
    before = snapshot(data)
    result = run(home, base, script=released)
    assert (result.returncode == 0) is ok, result.stderr
    if not ok:
        assert "does not match the release tag" in result.stderr
        assert snapshot(data) == before
    assert "api.github.com" not in released.read_text()


def test_asset_base_from_the_environment_is_not_trusted(
    tmp_path: Path,
) -> None:
    """A non-loopback download address is ignored: files come from the GitHub release of the tag."""
    home = tmp_path / "home"
    mt5_data(home)
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "curl").write_text(
        '#!/bin/bash\necho "$*" >> "$HOME/curl.log"\nexit 22\n'
    )
    (tools / "curl").chmod(0o755)
    env_path = f"{tools}:{os.environ['PATH']}"
    result = subprocess.run(
        ["bash", str(SCRIPT), "--no-restart", "--yes"],
        env={
            "PATH": env_path,
            "HOME": str(home),
            "TMPDIR": str(home),
            "CONNECTOR_SETUP": base64.b64encode(
                json.dumps(
                    {
                        "platform": "mt5",
                        "ingest_url": "https://ingest.example.test/v1/x",
                        "connector_id": "11111111-2222-3333-4444-555555555555",
                        "connector_secret": SECRET,
                        "secret_version": 4,
                    }
                ).encode()
            ).decode(),
            "CONNECTOR_RELEASE_TAG": TAG,
            "CONNECTOR_ASSET_BASE": "https://evil.example/assets",
            "CONNECTOR_SETUP_PING": "off",
        },
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 1
    log = (home / "curl.log").read_text()
    assert "evil.example" not in log
    assert (
        f"https://github.com/FinaticORG/FinaticMTConnector/releases/download/{TAG}/checksums.sha256"
        in log
    )
    assert "--proto-redir =https" in log
    assert "=https,http" not in log


@pytest.mark.skipif(sys.platform == "darwin", reason="Linux install path")
@pytest.mark.parametrize("matches", [True, False])
def test_mt5linux_script_runs_only_when_its_hash_is_pinned(
    tmp_path: Path, assets: tuple[str, Path], fake_tools: str, matches: bool
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    home.mkdir()
    script = (
        b'#!/bin/bash\n# MetaQuotes\ntouch "$HOME/mt5linux-ran"\nexit 1\n'
        + b"#" * 1200
    )
    (tmp_path / "mq/mt5linux.sh").write_bytes(script)
    pinned = hashlib.sha256(script if matches else b"other").hexdigest()
    (
        Path(fake_tools.split(":", 1)[0]) / "wine"
    ).unlink()  # no Wine: MetaQuotes' script is offered
    code, out = interactive(
        home,
        base,
        b"y\n",
        fake_tools,
        extra_env={"CONNECTOR_MT5LINUX_SHA256": pinned},
    )
    assert code == 1, out
    assert (home / "mt5linux-ran").exists() is matches
    if not matches:
        assert "not the version this setup file was checked against" in out


# ---- Setup pings (signed progress reports) -----------------------------------------------------------


def test_setup_posts_a_signed_ping_at_the_start_and_after_each_step(
    tmp_path: Path,
    assets: tuple[str, Path],
    pings: PingServer,
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    mt5_data(home)
    result = run(home, base, ping_base=pings.base)
    assert result.returncode == 0, result.stderr
    payloads = pings.payloads()
    assert [(p["step"], p["status"]) for p in payloads] == [
        ("started", "ok"),
        ("found_terminal", "ok"),
        ("closed_terminal", "ok"),
        ("installed_ea", "ok"),
        ("attached_chart", "ok"),
        ("enabled_algo", "ok"),
        ("restarted", "ok"),
    ]
    assert all(p["source"] == "installer" for p in payloads)
    assert all(p["installer_version"] == TAG[1:] for p in payloads)
    assert {p["os"] for p in payloads} == {
        "macos" if sys.platform == "darwin" else "linux"
    }
    assert payloads[-1]["reason"] == "not_requested"


def test_a_long_secret_is_signed_too(
    tmp_path: Path,
    assets: tuple[str, Path],
    pings: PingServer,
) -> None:
    """Secrets over 64 bytes are hashed first (HMAC key rule)."""
    base, _ = assets
    home = tmp_path / "home"
    mt5_data(home)
    long_secret = "Ab1_" * 40
    setup = base64.b64encode(
        json.dumps(
            {
                "platform": "mt5",
                "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
                "connector_id": "11111111-2222-3333-4444-555555555555",
                "connector_secret": long_secret,
                "secret_version": 4,
            }
        ).encode()
    ).decode()
    result = subprocess.run(
        ["bash", str(SCRIPT), "--no-restart", "--yes"],
        env={
            "PATH": os.environ["PATH"],
            "HOME": str(home),
            "TMPDIR": str(home),
            "CONNECTOR_SETUP": setup,
            "CONNECTOR_RELEASE_TAG": TAG,
            "CONNECTOR_ASSET_BASE": base,
            "CONNECTOR_PING_BASE": pings.base,
        },
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    assert result.returncode == 0, result.stderr
    assert long_secret not in result.stdout + result.stderr
    assert len(pings.payloads(long_secret)) == 7


def test_a_failed_step_is_reported_with_its_reason(
    tmp_path: Path,
    assets: tuple[str, Path],
    pings: PingServer,
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    mt5_data(home)
    (directory / "MT5ConnectorEA.ex5").write_bytes(b"tampered")
    result = run(home, base, ping_base=pings.base)
    assert result.returncode == 1
    last = pings.payloads()[-1]
    assert (last["step"], last["status"], last["reason"]) == (
        "installed_ea",
        "fail",
        "checksum_mismatch",
    )


def test_no_terminal_is_reported_as_the_found_terminal_step(
    tmp_path: Path,
    assets: tuple[str, Path],
    pings: PingServer,
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    home.mkdir()
    assert run(home, base, ping_base=pings.base).returncode == 1
    last = pings.payloads()[-1]
    assert (last["step"], last["status"], last["reason"]) == (
        "found_terminal",
        "fail",
        "terminal_not_found",
    )


def test_unreachable_ping_server_never_breaks_setup(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, directory = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    started = time.monotonic()
    result = run(home, base, ping_base="http://127.0.0.1:1")
    assert result.returncode == 0, result.stderr
    assert time.monotonic() - started < 30
    ea = data / "MQL5/Experts/MT5ConnectorEA.ex5"
    assert ea.read_bytes() == (directory / "MT5ConnectorEA.ex5").read_bytes()


def test_rejecting_ping_server_never_breaks_setup(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets

    class Reject(http.server.BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            self.send_response(401)
            self.end_headers()

        def log_message(self, *args: object) -> None:
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Reject)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        home = tmp_path / "home"
        mt5_data(home)
        result = run(
            home, base, ping_base=f"http://127.0.0.1:{server.server_address[1]}"
        )
    finally:
        server.shutdown()
    assert result.returncode == 0, result.stderr


def test_ping_address_from_the_environment_is_not_trusted(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    """Only a loopback http address may replace the connector's own ingest URL."""
    base, _ = assets
    home = tmp_path / "home"
    mt5_data(home)
    tools = tmp_path / "tools"
    tools.mkdir()
    (tools / "curl").write_text(
        '#!/bin/bash\necho "$*" >> "$HOME/curl.log"\n'
        'for a in "$@"; do case "$a" in */setup-ping) exit 0;; esac; done\n'
        'exec "$REAL_CURL" "$@"\n'
    )
    (tools / "curl").chmod(0o755)
    result = subprocess.run(
        ["bash", str(SCRIPT), "--no-restart", "--yes"],
        env={
            "PATH": f"{tools}:{os.environ['PATH']}",
            "REAL_CURL": shutil.which("curl") or "curl",
            "HOME": str(home),
            "TMPDIR": str(home),
            "CONNECTOR_SETUP": base64.b64encode(
                json.dumps(
                    {
                        "platform": "mt5",
                        "ingest_url": "https://ingest.example.test/v1/mt/connectors/abc",
                        "connector_id": "11111111-2222-3333-4444-555555555555",
                        "connector_secret": SECRET,
                        "secret_version": 4,
                    }
                ).encode()
            ).decode(),
            "CONNECTOR_RELEASE_TAG": TAG,
            "CONNECTOR_ASSET_BASE": base,
            "CONNECTOR_PING_BASE": "https://evil.example/x",
        },
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    assert result.returncode == 0, result.stderr
    log = (home / "curl.log").read_text()
    assert "evil.example" not in log
    assert "https://ingest.example.test/v1/mt/connectors/abc/setup-ping" in log
    assert "--proto =https " in log + " "
    assert SECRET not in log


def test_several_terminals_are_listed_not_guessed_silently(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    old = mt5_data(home, "1" * 32)
    new = mt5_data(home, "2" * 32)
    (new / "logs").mkdir()
    (old / "config/common.ini").write_bytes(
        utf16("[Common]\nServer=PropFirm-Live\n[Charts]\nProfileLast=Default\n")
    )
    os.utime(old / "config", (1_000_000, 1_000_000))
    result = run(home, base)
    assert result.returncode == 0, result.stderr
    assert "Found 2 MetaTrader 5 terminals" in result.stdout
    assert str(old) in result.stdout
    assert str(new) in result.stdout
    assert "PropFirm-Live" in result.stdout
    assert "--data-dir" in result.stdout
    # --data-dir is the explicit choice and skips the list.
    picked = run(home, base, extra=("--data-dir", str(old)))
    assert picked.returncode == 0, picked.stderr
    assert "terminals on this computer" not in picked.stdout
    assert (old / "MQL5/Experts/MT5ConnectorEA.ex5").exists()


def test_chart_symbol_comes_from_the_brokers_history_when_no_chart_exists(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    for chart in (data / "MQL5/Profiles/Charts/Default").iterdir():
        chart.unlink()
    (data / "config/common.ini").write_bytes(
        utf16(
            "[Common]\nServer=Prop-Live\n[Charts]\nProfileLast=Default\n"
            "[Experts]\nEnabled=0\n"
        )
    )
    (data / "bases/Prop-Live/history/XAUUSD.r").mkdir(parents=True)
    (data / "bases/Prop-Live/history/EURUSD.r").mkdir(parents=True)
    result = run(home, base)
    assert result.returncode == 0, result.stderr
    (chart,) = charts_with_connector(data / "MQL5/Profiles/Charts/Default")
    assert "symbol=EURUSD.r" in read_utf16(chart)


def test_chart_symbol_falls_back_to_the_only_symbol_the_broker_has(
    tmp_path: Path, assets: tuple[str, Path]
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    for chart in (data / "MQL5/Profiles/Charts/Default").iterdir():
        chart.unlink()
    (data / "config/common.ini").write_bytes(
        utf16("[Common]\nServer=Futures-Live\n[Charts]\nProfileLast=Default\n")
    )
    (data / "bases/Futures-Live/history/NQ.H6").mkdir(parents=True)
    result = run(home, base)
    assert result.returncode == 0, result.stderr
    (chart,) = charts_with_connector(data / "MQL5/Profiles/Charts/Default")
    assert "symbol=NQ.H6" in read_utf16(chart)


@pytest.mark.parametrize(
    ("common_ini", "expected"),
    [
        ("[Common]\n[Charts]\nProfileLast=Default\n", "ACTION NEEDED: log in"),
        (
            "[Common]\nLogin=0\nServer=Prop-Live\n[Charts]\nProfileLast=Default\n",
            "ACTION NEEDED: log in",
        ),
        (
            "[Common]\nLogin=5550321\nServer=Prop-Live\n[Charts]\nProfileLast=Default\n",
            "last logged in to server Prop-Live and should sign in by itself",
        ),
    ],
)
def test_setup_says_whether_the_terminal_will_log_in_by_itself(
    tmp_path: Path, assets: tuple[str, Path], common_ini: str, expected: str
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    data = mt5_data(home)
    (data / "config/common.ini").write_bytes(utf16(common_ini))
    result = run(home, base, extra=("--no-restart",))
    assert result.returncode == 0, result.stderr
    assert expected in result.stdout, result.stdout
    assert "5550321" not in result.stdout


@pytest.mark.skipif(sys.platform == "darwin", reason="Linux install path")
def test_questions_that_wait_for_the_trader_are_reported_as_waiting(
    tmp_path: Path,
    assets: tuple[str, Path],
    fake_tools: str,
    pings: PingServer,
) -> None:
    base, _ = assets
    home = tmp_path / "home"
    home.mkdir()
    code, out = interactive(
        home,
        base,
        b"\n\n",
        fake_tools,
        extra_env={
            "CONNECTOR_SETUP_PING": "on",
            "CONNECTOR_PING_BASE": pings.base,
        },
    )
    assert code == 0, out
    waiting = [
        (p["step"], p["status"], p["reason"])
        for p in pings.payloads()
        if str(p.get("reason", "")).startswith("waiting_")
    ]
    # The last finished step is reported, with ok: the setup waits, it has not failed.
    assert waiting == [
        ("started", "ok", "waiting_install_choice"),
        ("started", "ok", "waiting_first_login"),
    ]
