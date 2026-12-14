# Hosted EA build (cloud terminals)

One codebase, three builds (standard, no-DLL, hosted; see the one-step setup runbook for the two
customer builds). `MT4ConnectorEAHosted.mq4` and `MT5ConnectorEAHosted.mq5` define
`CONNECTOR_HOSTED_BUILD` and include the customer source (`MT4ConnectorEA.mq4`, `MT5ConnectorEA.mq5`).
Everything outside the `#ifdef CONNECTOR_HOSTED_BUILD` blocks is the same code customers run.

| | Customer builds | Hosted build |
|---|---|---|
| HTTP | standard: WinINet; no-DLL: `WebRequest` (allow-list needed) | WinINet via `#import "wininet.dll"` (no allow-list, any port) |
| Terminal setting | standard: Allow DLL imports for the EA; no-DLL: Allow WebRequest for the ingest host | `[Experts] AllowDllImport=1` |
| `RunnerToken` | empty | required; the EA refuses to start without it (`INIT_PARAMETERS_INCORRECT`) |
| Market Watch | untouched | emptied at start, after every command batch and every 5 min |
| Startup log | `MT5 Connector v1.0.x: ...` | `MT5 Connector v1.0.x (hosted build): ...`, User-Agent `Connector/<version> (hosted)` |

Market Watch: the EA hides every symbol the terminal lets go of. The terminal itself keeps the chart symbol and
symbols with open positions or pending orders. An order command selects its symbol first (and waits up to 3 s for
a quote on market orders); the next trim releases it once nothing is open on it.

Standby (`runner: "standby"`, see `docs/protocol/sync-v1.md`) behaves as in the customer build: no commands, no
events or snapshots, a 60 s heartbeat, and a fresh snapshot on return to `active`.

## Artifacts

`.github/workflows/ea-build.yml` compiles both builds for both platforms (0 errors and 0 warnings required). The hosted
build is **not** a release asset: the customer installer accepts only the exact customer asset set. It is uploaded as
the workflow artifact `connector-ea-hosted-<tag>` (90-day retention) containing:

- `MT4ConnectorEAHosted.ex4`, `MT5ConnectorEAHosted.ex5`
- `MT4ConnectorEAHosted.mq4`, `MT5ConnectorEAHosted.mq5` (wrappers) and `MT*ConnectorEAHosted.build.log`
- `build-provenance.txt` (tag, commit, customer source hashes) and `checksums.sha256`

The customer sources it was built from are the release's `MT*ConnectorEA.mq*` at the same tag and commit.

## Runner contract

1. Pin a release tag. Download `connector-ea-hosted-<tag>` from that tag's `ea-build` run, verify
   `checksums.sha256`, and copy the binaries into the runner's own artifact store (the workflow artifact expires).
2. Copy the binary to `<data dir>/MQL5/Experts/` (MT4: `MQL4/Experts/`).
3. Write the preset (`MQL5/Presets/<name>.set`, UTF-16LE): `ConnectorId`, `ConnectorSecret`, `IngestUrl`,
   `SignEnvelopes=true`, and the `RunnerToken` the provisioner registered (only its sha256 is stored server-side).
4. `start.ini`:

   ```ini
   [Common]
   Login=...
   Password=...
   Server=...
   KeepPrivate=1
   NewsEnable=0
   [Charts]
   MaxBars=500
   PreloadCharts=0
   [StartUp]
   Expert=MT5ConnectorEAHosted
   ExpertParameters=<name>.set
   Symbol=EURUSD
   Period=M1
   [Experts]
   Enabled=1
   AllowLiveTrading=1
   AllowDllImport=1
   WebRequest=0
   ```

   One chart is needed to host the EA; no indicators. Remove `MQL5/Profiles/Charts/Default/*.chr` before a
   relaunch, or every restart adds another chart with the EA.
5. Never install the hosted build on a customer terminal: it needs DLL imports and stops without a runner token.

Rollback: run the previous release's hosted binary (same preset and `start.ini`).
