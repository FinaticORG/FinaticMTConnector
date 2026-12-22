# MT5 EA runtime contract

Source: `MT5ConnectorEA.mq5`.

v1.0.5 uses neutral file and input names. For the one-time v1.0.4 swap, follow
`docs/runbooks/windows-ea-installer.md`; old saved input presets need manual mapping.

## Inputs

- `ConnectorId` — UUID from portal `agent_configuration.connector_id`
- `ConnectorSecret` — one-time secret from connect response
- `IngestUrl` — Background base + path prefix from `agent_configuration.ingest_url`
- `RunnerToken` — empty on a customer terminal; set by the provisioner on a Finatic-hosted terminal and sent as `X-Finatic-Runner-Token`

## Loop

1. POST heartbeat to ingest URL on timer.
2. POST full snapshot when `snapshot_required` or supervisor requests reconcile.
3. POST incremental `events` when trade activity occurs (OnTradeTransaction in production builds).
4. Load the connector-scoped next sequence from an MT5 terminal global
   variable at startup and persist the next value after every accepted request.
5. For an exact sequence-out-of-order 409, validate the server-provided
   expected sequence, rebuild and re-sign the payload with a fresh timestamp,
   and retry once.

Malformed/unrelated 409s and failed retries do not advance persisted state.
Repeated recovery events emit a redacted duplicate-installation warning; no
connector secret or full connector ID is logged.

Recovery accepts at most `9007199254740990`, so a successful retry can persist
and reload `9007199254740991` as the next exactly represented terminal-global
value. That terminal value is an exhausted sentinel and is never sent or
incremented.

## Live ticks

Opt-in, server-driven (input `SendTicks`, default true, only lets the server's request through). While the heartbeat answer
carries `market_data.ticks: true` the timer runs every `interval_ms` (250 to 5000 ms) instead of every `HeartbeatSeconds`;
the heartbeat keeps its cadence, and each timer tick posts one `ticks` batch of the quotes that changed for the account's
position and order symbols plus the server's `watch` list (at most 24). Details, rate, row shape and cost:
[EA charter](../ea-charter.md#live-ticks-the-ea-release-after-1022). A standby EA sends none.

## Standby (single runner)

Every ingest response may carry `runner: "active" | "standby"` (missing = active). On standby the EA executes no
commands, posts no `events`, `snapshot` or `ticks`, heartbeats every 60 s and shows "This account is running on a hosted
cloud terminal; this EA is on standby." on the chart. It resumes by itself (fresh snapshot first) when the server
answers `runner: "active"`. The server enforces the same rules for EAs that predate the field. The hosted terminal sends `X-Finatic-Runner-Token` (EA input `RunnerToken`, empty on a customer terminal, then no header). While standby the server answers `pending_commands: []`, `should_send_snapshot: false`, records no heartbeat, and still processes `command-result`.

## Security

Production stacks should enable signed envelopes (`FINATIC_PUSH_REQUIRE_INGEST_SIGNATURE`).

Sequence recovery never bypasses HMAC, timestamp, replay, or rate-limit checks.

## Hosted build

`MT5ConnectorEAHosted` compiles this source with `CONNECTOR_HOSTED_BUILD`: WinINet instead of WebRequest, a required
`RunnerToken`, and an empty Market Watch. See `docs/runbooks/hosted-ea-build.md`.
