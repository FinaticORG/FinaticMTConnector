# One-step connector setup (Windows, macOS, Linux)

The connect page generates one setup file in the browser for the trader's computer. It holds the
connector settings (IngestUrl, ConnectorId, ConnectorSecret, SecretVersion) and the release tag,
never puts them in a URL, and deletes itself after a successful run.

| OS | File | How the trader runs it |
| --- | --- | --- |
| Windows | `metatrader-connector-setup.cmd` | Open the downloaded file |
| macOS (MetaTrader app) | `metatrader-connector-setup.sh` | `bash ~/Downloads/metatrader-connector-setup.sh` in Terminal |
| Linux (Wine) | `metatrader-connector-setup.sh` | same command |

The file downloads `checksums.sha256` and the setup script of that release (`setup-connector.ps1`
with `installer-core.ps1` on Windows, `setup-connector.sh` elsewhere), checks their SHA-256 and runs it.

## What the setup script does

0. If no MetaTrader of the right platform is found and the setup runs in a console, it asks
   "MetaTrader 5 (or 4) isn't installed on this computer. Download and install it now? [Y/n]", after
   telling the trader that a broker-branded MetaTrader is installed by answering n, installing the
   broker's build and running the setup file again. Without a console (or with `--yes`) it stops with
   the "No MetaTrader found" message as before. On yes it downloads the **official MetaQuotes
   installer from MetaQuotes' own URLs** (`https://download.mql5.com/cdn/web/metaquotes.software.corp/...`;
   never re-hosted by us) and checks it before it runs:
   - Windows: `mt5setup.exe` / `mt4setup.exe`; size, PE header and a valid Authenticode signature
     whose subject is `O=MetaQuotes...`. The installer runs with its own wizard (the trader accepts the
     MetaQuotes licence there).
   - macOS: `MetaTrader5.pkg.zip` / `MetaTrader4.pkg.zip`; zip type, size, and `pkgutil
     --check-signature` must report an Apple-issued `Developer ID Installer: MetaQuotes` certificate.
     The package opens in Apple's Installer.
   - Linux with Wine already installed: `mt5setup.exe` / `mt4setup.exe` (size and PE header) runs in
     `~/.mt5` / `~/.mt4`, which is what MetaQuotes' script does after installing Wine. Linux without
     Wine: MT5 runs MetaQuotes' official `mt5linux.sh` (checked to be the MetaQuotes script that
     installs from the same URL; it asks for the sudo password to install Wine). MetaQuotes publishes
     no MT4 Linux script, so MT4 without Wine asks the trader to install Wine first.
   It then starts the terminal, asks the trader to log in to the broker account and press Enter,
   waits for the terminal's data folder, and continues below.
1. Finds the terminal data folder of the right platform. Windows: `%APPDATA%\MetaQuotes\Terminal\<id>`
   and portable installs under Program Files. macOS: the MetaTrader app's Wine prefix
   (`~/Library/Application Support/net.metaquotes.wine.metatrader5` or `...metatrader4`) and CrossOver
   bottles. Linux: `$WINEPREFIX`, `~/.mt5`, `~/.mt4`, `~/.wine`, `~/.local/share/wineprefixes/*`,
   PlayOnLinux and Bottles prefixes. With several, the setup lists them (path, the account server each
   last used, when it was last used) and asks which one the trader trades in (Enter = the most recently
   used). Without a keyboard (`--yes` / `-Yes`, or redirected input) it uses the most recent and says how
   to pick another. `--data-dir` / `-DataDirectory` picks one explicitly.
2. Closes that terminal gracefully (Windows: CloseMainWindow; macOS: AppleScript quit; Linux:
   `wine taskkill` without /F, only processes of that Wine prefix). It asks the trader to close it if it
   does not exit within 45 seconds. The terminal rewrites its chart profile on exit, so the chart must
   be written while it is closed.
3. Downloads the EA of the pinned release, verifies it against the release checksums (Windows: the
   full `installer-core.ps1` release verification), and puts it in `MQL5/Experts` or `MQL4/Experts`.
   A different existing EA file is kept as a `.connector-backup-*` file.
4. Attaches the EA to a chart of the terminal's last profile, copied from one of the trader's own
   charts (so the symbol exists at that broker) without that chart's EA. A profile with no chart gets
   a new chart on a symbol the terminal already holds history for (EURUSD* when present), never a
   hard-coded symbol: a chart for a symbol the broker lacks is dropped by the terminal and the EA never
   runs. Inputs are filled in.
   DLL imports and algo trading are allowed **for this EA only** (MT5 `expertmode=5`, MT4 `flags=343`;
   see [MetaTrader 4 differences](#metatrader-4-differences)). A rerun replaces the earlier connector chart
   instead of adding a second one.
5. Switches the Algo Trading (MT4: AutoTrading) button on (see [MetaTrader 4 differences](#metatrader-4-differences)
   for an MT4 with no options file). The terminal-wide "Allow DLL imports" option and the WebRequest allow-list are
   not touched.
6. Starts the terminal again and waits for the EA to start: `MQL5/Files/connector-start.txt` or
   `MQL4/Files/connector-start.txt`, which the EA writes and the setup removes before the start. MT5 also has a
   fallback for when the file is missing: a new `Connector v... transport=` line in the day's MQL log (the lines
   already there from earlier runs are counted before the start and do not count). `direct` means it talks to the ingest URL through WinINet, no
   WebRequest allow-list needed. If DLL imports are refused instead, the setup **fails** (exit code 1,
   `dll_blocked` ping) and tells the trader to run a new setup file or tick "Allow DLL imports" in the
   EA's Common tab, or to use the no-DLL build when the prop firm forbids DLLs.

## MetaTrader 4 differences

Do not carry MT5 values over to MT4. Checked on MT4 build 1492 under Wine:

- Chart `<expert>` `flags` bits: 4 = live trading, **64 = DLL imports**, 256 = import of external experts
  (bit 16 is not DLL imports). Setup files before v1.0.26 wrote `279`, so MT4 refused the first
  `wininet.dll` call and removed the EA.
- There is no `config/common.ini`. The server the terminal used is the newest `history/<server>/symbols.raw`.
- `config/experts.ini` is binary (4388 bytes, first 32-bit number 400); AutoTrading is the 32-bit number at
  byte 36. In an existing file the setup changes only that number, and leaves an unrecognised file alone (it then
  asks the trader to press AutoTrading). Setup files before v1.0.26 rewrote it as text, which lost the Expert
  Advisor options and the WebRequest list.
- A fresh MT4 has no `experts.ini`: the installer does not ship one, and starting and closing the terminal does
  not write one (checked on build 1492 under Wine). MetaQuotes does not document the format, so the setup never
  builds the file itself (a zero-filled one would change the other options in it). Instead it starts MetaTrader
  once with a startup file holding `ExpertsTrades=true` (MetaQuotes,
  [Configuration at startup](https://www.metatrader4.com/en/trading-platform/help/service/start_conf_file);
  settings left out keep the terminal's own values). MetaTrader then writes `experts.ini` with its own defaults
  and AutoTrading on, and it stays on at later starts. The setup removes the startup file, and asks the trader to
  press AutoTrading when the number is still not 1. It also asks when it cannot pass a startup file: the macOS
  MetaTrader app, `--no-restart`, or no installation folder. An existing `experts.ini` never gets a startup file.
  Not checked on real Windows.
- Log files are held in memory for many minutes, so the EA writes `running` or `dll-blocked` to
  `MQL4/Files/connector-start.txt` and the setup reads that. The log lines are a fallback for refusals only:
  MT4 writes "Cannot call 'wininet.dll::...', DLL is not allowed", without the EA's name.

**Repairing an install made before v1.0.26:** download a new setup file from the connect page and run it.
MT4 removed the refused EA from its chart together with its settings, so the update file cannot repair it. The
update says so before it touches MetaTrader, and does not close it for that install.

## Setup ping: seeing where a setup stopped

Nothing server-side used to record whether the setup file ran. The setup script (`setup-connector.ps1`,
`setup-connector.sh`; update mode posts one report, see [Update](#update)) now posts a small signed report to `<ingest URL>/setup-ping` at its start,
after each step and at its end, so the connect page and support can read it:

| Step | Meaning (the ping says ok or fail) |
| --- | --- |
| `started` | the setup file ran and its settings were valid |
| `found_terminal` | the terminal data folder was found (or MetaTrader was installed) |
| `closed_terminal` | the terminal is closed (or was not running) |
| `installed_ea` | the verified EA release is in the Experts folder |
| `attached_chart` | the chart with the connector and its inputs is written |
| `enabled_algo` | the Algo Trading switch is on |
| `restarted` | the terminal was started again (`not_requested` with `--no-restart`) |
| `waiting_login` | the EA started or MetaTrader is up; the trader still has to log in (`dll_blocked` is a fail) |

A question the setup asks and waits on (which terminal, install MetaTrader now, close the terminal, log in after
a fresh install) sends an `ok` ping for the last finished step with a `waiting_*` reason (`waiting_choose_terminal`,
`waiting_install_choice`, `waiting_close_terminal`, `waiting_first_login`), so a setup left at its question reads as
"waiting for the trader" on the connect page instead of looking stuck or failed.

Payload: `step`, `status` (`ok`/`fail`), a short `reason` code (for example `terminal_not_found`,
`download_failed`, `checksum_mismatch`, `provenance_failed`, `terminal_still_running`, `chart_write_failed`,
`dll_blocked`), `installer_version`, `os`. Never the secret, the login or any account data.

Signing is the EA's: the same canonical envelope (`payload`, `platform`, `secret_version`, `sequence` 0; keys
sorted, no spaces), HMAC-SHA256 hex of the exact bytes with the connector secret, sent as the `Signature` and
`Timestamp` headers. The shell script builds the HMAC from `openssl dgst -sha256` so the secret never appears
on a command line; PowerShell uses .NET `HMACSHA256`. A ping has a 5 second timeout, two failures in a row end
the pings, and nothing about a ping can fail the setup. `CONNECTOR_SETUP_PING=off` turns them off (and tests
use it); only a loopback http address in `CONNECTOR_PING_BASE` may replace the ingest URL, for tests.

The EA adds one more report of its own, a diagnostic before its first full heartbeat (see
`docs/ea-charter.md`, "Setup diagnostic").

## No GitHub API calls

The setup and update scripts only download release files (`github.com/.../releases/download/<tag>/...`), never
`api.github.com`, whose anonymous limit (60 an hour per address) stopped traders behind a shared IP. The release
build writes its tag and commit into `setup-connector.sh` and `installer-core.ps1`, and the release's
`build-provenance.txt` must name that commit. A checkout holds placeholders, so only released copies check the commit.
This takes effect from the first release built with it; the release pinned on the connect page must be bumped.

## Update

The update file (`update-connector.cmd` for Windows, `update-connector.sh` for macOS and Linux, release
assets from v1.0.8) lets a trader on an older EA update without the connector secret. Connect and the
dashboard link to it from the "update available" notice (`/downloads/ea/update/windows|unix`, docs as the
fallback). The release build writes the release tag into both files (`scripts/release/update_file_stamp.ps1`);
a checkout names the release in `CONNECTOR_RELEASE_TAG` instead. The file downloads `checksums.sha256` and
the setup script of that release from the release itself, checks the script against the checksums, and runs
it in update mode (`setup-connector.ps1 -Update`, `setup-connector.sh --update`). Only a loopback address
may replace the download address through `CONNECTOR_ASSET_BASE` (tests).

Update mode:

1. Finds every terminal (Windows: `%APPDATA%\MetaQuotes\Terminal\*` and portable installs; macOS/Linux: the same
   Wine prefixes as setup) whose `MQL5/Experts` or `MQL4/Experts` holds `MT5ConnectorEA.ex5`,
   `MT5ConnectorEANoDLL.ex5`, `MT4ConnectorEA.ex4` or `MT4ConnectorEANoDLL.ex4`. `-DataDirectory` / `--data-dir`
   limits it to one terminal.
2. Keeps each terminal's build. The no-DLL file stays the no-DLL build. The standard file stays standard where a
   chart carrying the EA allows DLL imports for it (MT5 `expertmode` bit 4, MT4 `flags` bit 64); a standard
   file without DLL permission, or without any chart, is a release before v1.0.7 (WebRequest, allow-list set), so
   it gets the no-DLL build under the same file name. That build behaves the same way and needs no new setting.
   Exception: an MT4 terminal with no no-DLL file, no chart allowing DLL imports and a refused
   `wininet.dll` call in its logs (or `dll-blocked` in `MQL4/Files/connector-start.txt`) is left unchanged, and
   the update fails telling the trader to download a new setup file from the connection page. This is checked
   before anything else: such a terminal is not listed as "will be updated" and is not closed for it. MT4 writes
   its logs out when it closes, so a running terminal may not show the refusal yet; the update then says up front
   that this can happen, checks again once MetaTrader is closed, leaves the install unchanged and starts
   MetaTrader again.
3. Verifies the release (Windows: full `installer-core.ps1` verification; macOS/Linux: SHA-256 against
   `checksums.sha256`) and compares each EA file with the release file. A terminal that is already current
   is not touched and not restarted.
4. Says that MetaTrader will be closed and started again, to close open manual work first, and that open
   positions and orders are not touched, then waits for Enter (not when run without a terminal or with `--yes`).
5. Per terminal that needs it: closes MetaTrader gracefully (never forced), replaces only the EA file (the old file stays
   as `.connector-backup`), and starts MetaTrader again if it was running. It waits for the EA to start
   and reports it. Charts, inputs, ini files and the account are never written.
6. For each terminal whose EA file it replaced, sends one [setup ping](#setup-ping-seeing-where-a-setup-stopped)
   so the recorded installer version moves with the EA version: step `waiting_login`, reason `updated`,
   `update_start_unconfirmed` or `updated_not_started`, or a `fail` with `dll_blocked`. To sign it, the update reads
   `IngestUrl`, `ConnectorId`, `ConnectorSecret` and `SecretVersion` from the connector's chart in the terminal's
   last profile. They are never printed, and the secret is never sent. Without such a chart no ping is sent.

A release without a no-DLL build leaves a terminal that needs it as it is.

## Connectivity

Each release carries two customer builds from one source:

| | Standard (`MT5ConnectorEA.ex5`, `MT4ConnectorEA.ex4`) | No-DLL (`MT5ConnectorEANoDLL.ex5`, `MT4ConnectorEANoDLL.ex4`) |
|---|---|---|
| Installed by | the setup file, or a manual download | manual download only |
| HTTP | WinINet via `#import "wininet.dll"` | `WebRequest` |
| Terminal setting | "Allow DLL imports" for this EA (the setup file sets it) | ingest URL under Allow WebRequest for listed URL |
| Ports | any | MT4: 80/443 only |

MetaTrader refuses to start an EA that imports a DLL when DLL imports are off for it ("DLL loading is
not allowed", the EA is removed from the chart), so a runtime fallback inside one build cannot work.
Traders whose prop firm forbids DLLs use the no-DLL build (`CONNECTOR_NO_DLL_BUILD`, wrappers
`MT{4,5}ConnectorEANoDLL`). On macOS and Linux the terminal runs under Wine, whose WinINet
implementation carries the same requests. The hosted build always uses WinINet and still requires its
RunnerToken; neither customer build does.

## Remaining manual steps

- Without MetaTrader: the trader answers the install question, clicks through the MetaQuotes
  installer, logs in to the broker account and presses Enter. With a broker-branded MetaTrader the
  trader installs that build first.
- Logging in to the trading account (once; the terminal remembers it when "Save password" is ticked).
- If the terminal does not save the password, the trader logs in again after the restart. The setup reads
  `config/common.ini` (`Login` and `Server`, which MetaTrader writes after a login; MT4: the server under
  `history/`) and says so: either "last
  logged in to server X and should sign in by itself", or "ACTION NEEDED: log in to your account now". It is a
  hint, not proof (the saved password is encrypted); the Connect page tells the trader to log in first as well.
- macOS/Linux: one Terminal command (browsers do not mark downloaded scripts executable).
- Windows may show a SmartScreen or browser "keep file" prompt for the downloaded `.cmd`.

## Tests

- Not-found prompt: `test_not_found_*` (shell script on a pty, MetaQuotes download and Wine stubbed)
  and the matching PowerShell tests; the macOS CI job also downloads the real MetaQuotes package and
  checks its signature.

- Setup pings: `test_setup_posts_a_signed_ping_*`, `test_a_failed_step_is_reported_*`,
  `test_unreachable_ping_server_never_breaks_setup` (shell) and the PowerShell equivalents run against a loopback
  server (`tests/release/conftest.py`) that checks each request's HMAC; no test uses the network.
- `tests/release/test_setup_connector.py`: the shell script against synthetic Wine prefixes; CI runs it
  on Ubuntu and on macOS with the stock bash 3.2 and BSD tools.
- `tests/release/test_setup_connector_ps.py`: profile, ini and selection logic of the PowerShell script
  (Windows PowerShell 5.1 and PowerShell 7 on Windows CI).
- Live check: MT5 build 6411 under Wine with a demo account and staging ingest. With the terminal-wide
  DLL option off and no allow-list entry, the setup script closed the running terminal, attached the
  EA, restarted it, the EA logged `transport=direct` and the connector reached `LIVE_DATA`. MT4 build 1492:
  fresh install, repair of a `flags=279` install and the update all reached `LIVE_DATA` or reported running.
