# Architecture overview: FinaticMTConnector

Last verified against `develop` on 2026-12-20.

## Role in Finatic

Finatic is a multi-service broker aggregation platform:

| Service | Where it runs | Role |
|---|---|---|
| FinaticWeb | Vercel | Dashboards, Connect (`/connect`), docs |
| FinaticAPI | ECS | Public REST API (`/v1/...`), sessions, trading commands |
| FinaticBackground | ECS workers | Polling, streams, webhooks, MT ingest, hosted MT provisioning |
| FinaticCore | Python library | Broker adapters, normalization, persistence |
| Database | Supabase (Postgres) | Schema, migrations, contracts |

This repo is the **MetaTrader 4/5 Expert Advisor (EA)** plus the protocol contract it speaks. MetaTrader has no
public broker API, so an EA running inside the terminal pushes data to Finatic and executes commands Finatic sends back.
Finatic operates the receiving side (FinaticBackground ingest, FinaticCore projection) in other repos.

## What is in this repo

| Path | Contents |
|---|---|
| `ea/mt4/`, `ea/mt5/` | EA source (MQL, top level; not part of the Python package): `MT4ConnectorEA.mq4`, `MT5ConnectorEA.mq5` (standard), `*NoDLL.*` (WebRequest build), `*Hosted.*` (cloud-terminal wrapper). |
| `src/finatic_mt_connector/ea_reference/` | Python reference connector (`mt4/connector.py`, `mt5/connector.py`, `reference_connector_base.py`) that mirrors the EA behavior for parity tests |
| `src/finatic_mt_connector/security/signing.py` | HMAC signing helpers and the four `X-Finatic-*` signing headers (scheme version, signature, sequence, timestamp) |
| `src/finatic_mt_connector/contracts/envelope.py` | Envelope shape (`connector_version`, `payload`, `platform`, `secret_version`, `sequence`) |
| `src/finatic_mt_connector/ea_reference/payload_contract.py` | Payload contract used by tests |
| `tests/` | Protocol and signing parity tests (EA vs Python) |
| `scripts/install/`, `scripts/release/` | One-step setup, one-click update, local Windows release scripts |
| `docs/` | Charter, runtime specs, runbooks (see Links) |

There is one EA generation (`MT?ConnectorEA` with its `NoDLL` and `Hosted` variants); the earlier `Finatic*SyncEA` line and its duplicated `FinaticSyncCore.mqh` are gone, and no compiled `.ex4/.ex5` is tracked (releases are built by `ea-build.yml`). MQL logic is tested through C++ harnesses in `tests/`. The empty `adapters/` and `streaming/` placeholder packages were removed; the EA is the product.

## How data flows

1. The user creates an MT connection in Finatic Connect. The API (`mt_connector_service`) issues a connector id,
   a connector secret (shown once, stored encrypted) and an `IngestUrl`.
2. The EA is configured with inputs `ConnectorId`, `ConnectorSecret`, `IngestUrl`, `SecretVersion`,
   `SigningSchemeVersion`, `HeartbeatSeconds` and (hosted only) `RunnerToken`.
3. The EA POSTs signed envelopes to `{origin}/v1/mt/connectors/{connector_id}` (a `/v1/ingress/connectors/...` alias
   also exists): heartbeats (15 s default), a full snapshot, events, replay requests and command results.
4. FinaticBackground verifies the signature, timestamp skew (300 s default) and sequence (replay protection),
   then projects accounts, positions, orders and fills through FinaticCore. A sequence mismatch returns
   `MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER` with an `expected_sequence`; the EA re-signs and retries once.
5. The ingest response carries queued **commands** (place/modify/cancel order, close position, history sync, bars).
   Order commands carry `expires_at_ms`; the EA refuses an expired one so "caller was told it failed" means "it did not run".
6. Setup visibility: the one-click installer and the EA's first diagnostic post signed reports to `setup-ping`
   (see `docs/runbooks/one-step-setup.md`), so a connector that never heartbeats still shows how far setup got.
7. The ingest response also carries `runner: active | standby`; standby means no commands, no events, 60 s heartbeat.
8. While something reads quotes from the account, the heartbeat answer also carries a `market_data` block that asks the EA for live ticks; the EA then POSTs coalesced quote batches to `/ticks` (symbols with positions or orders, plus a watch list). Off unless asked; see [EA charter](ea-charter.md#live-ticks-the-ea-release-after-1022).

The EA is deliberately thin: it signs, sends and executes. Normalization, dedupe and policy live server-side
(see [EA charter](ea-charter.md)). `connector_version` is signed provenance only, never authorization.

## Customer EA vs hosted MT

| | Customer EA | Hosted MT |
|---|---|---|
| Where it runs | Customer's own terminal | Finatic-run Windows terminals (paid add-on), managed by FinaticBackground `hosted_mt_agent` and provisioner |
| Build | Standard (WinINet, DLL imports allowed) or no-DLL (`WebRequest`, allow-list the ingest host) | Hosted wrapper defining `CONNECTOR_HOSTED_BUILD` |
| `RunnerToken` | empty | required; EA refuses to start without it |
| Distribution | GitHub Release assets | Workflow artifact `connector-ea-hosted-<tag>` only (not a release asset) |

Details: [hosted EA build runbook](runbooks/hosted-ea-build.md).

## Auth and ingest domains (names only)

- Requests are authenticated by HMAC-SHA256 over the exact JSON body with the connector secret; the secret is never logged.
- Hosted runners authenticate commands with the `X-Finatic-Runner-Token` header (token name `RunnerToken` in the EA).
- Shared ingest host: the API ALB domains (`api.finatic.dev` prod, `api-staging.finatic.dev` staging) route `/v1/mt/*` to the
  Background ingest service (port 8001). Origin is set by env `FINATIC_PUSH_INGEST_PUBLIC_ORIGIN` (legacy `FINATIC_MT_INGEST_PUBLIC_ORIGIN`).
- Enterprise companies may switch on a **custom MT ingest hostname** (Infra `mt-custom-hosts.tf`, Background
  `maintenance/mt_custom_hosts`); a connector may only use the active hostname of its own company (raw Host header checked).
- Signature enforcement flag on the server: `FINATIC_PUSH_REQUIRE_INGEST_SIGNATURE`.
- This list is only this connector's own names. The consolidated service-to-service credential table lives in the Infra repo.

## Build and release

- CI: `.github/workflows/ci.yml` (`uv run poe ci-fast`: lint, typecheck, tests); `security.yml`; Dependabot with auto-merge.
- Release: `auto-version-release.yml` (manual dispatch) validates the reviewed version on the current `develop` tip and pushes
  a `vX.Y.Z` tag. `ea-build.yml` (manual dispatch with the tag, Windows runner) installs the official MetaTrader compilers,
  compiles MT4/MT5 standard, no-DLL and hosted builds (0 errors, 0 warnings required), writes provenance and `checksums.sha256`,
  and creates an immutable **draft** release. Publish only after signed staging acceptance on both platforms
  ([release acceptance](runbooks/real-terminal-release-e2e.md)). `ea-installer-tests.yml` and `ea-setup-real-installers.yml` cover the installers.
- Local alternative: `scripts/release/local_release.ps1`.
- Local dev: `uv sync && uv run poe ci-fast`.

## Links

- [Docs index](index.md), [EA charter](ea-charter.md), [MT4 runtime](specs/mt4-ea-runtime.md), [MT5 runtime](specs/mt5-ea-runtime.md)
- Runbooks: [one-step setup](runbooks/one-step-setup.md), [secret rotation](runbooks/secret-rotation.md),
  [signature failures](runbooks/signature-failures.md), [stale connector](runbooks/stale-connector.md)
- Server side: FinaticBackground `src/webhooks/connectors/mt/`, FinaticAPI `core/services/mt_connector_service.py`
