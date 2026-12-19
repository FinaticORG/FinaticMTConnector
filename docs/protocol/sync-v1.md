# Sync protocol v1 (preview)

Status: source-only preview. `FinaticMT5SyncEA.mq5`, `FinaticMT4SyncEA.mq4` and `FinaticSyncCore.mqh` are not
compiled, not tested on a terminal, and not release assets. The shipped connector is still
`FinaticMT{4,5}ConnectorEA` until Phase 0/1 acceptance. Server side: FinaticBackground `POST .../sync`, behind
`MT_SYNC_ROUTE_ENABLED` (default off). Background-side operator notes: `docs/mt-sync-route.md` there.

## Source layout

`FinaticSyncCore.mqh` exists once, in `src/finatic_mt_connector/ea_reference/shared/`. `mt4/FinaticMT4SyncEA.mq4` and
`mt5/FinaticMT5SyncEA.mq5` include it with `#include "..\shared\FinaticSyncCore.mqh"`. MetaEditor resolves a quoted
include relative to the including file, so compile from a checkout (or copy the whole `ea_reference` tree) and keep
`shared/` as a sibling of `mt4/` / `mt5/`. Copying only `mt4/` into `MQL4\Experts` breaks the include. The SyncEA is
source-only and has no installer or release asset today; if it ships, the build must stage `shared/` next to the
platform directory, or move the file to `MQL{4,5}\Include\Finatic\` and switch to `#include <Finatic\FinaticSyncCore.mqh>`.
`tests/unit/test_mql_sync_ea_contract.py` asserts there is one copy and that both include paths resolve.

## Why

The legacy EA posts one synchronous `WebRequest` per trade event from `OnTradeTransaction` (events lost on
failure, handler blocked up to 12 s), polls commands every 15 s, and the MT4 build relies on `OnTrade()`, which
MQL4 does not have. v1 replaces that with enqueue-only handlers and one serialized loop.

## EA behaviour

- Inputs: `FinaticConnectorId`, `FinaticConnectorSecret`, `FinaticIngestUrl` (the connector's ingest URL; the EA
  appends `/sync`). Everything else is server-driven or a constant.
- `EventSetMillisecondTimer(100)` drives `finaticSyncTick()`. One request in flight. A request is due when
  `GetTickCount()` passes the deadline set from the last response's `next_ms` (or a capped exponential backoff on
  failure).
- MT5 `OnTradeTransaction` only builds the event JSON and appends it to the outbox. No network in the handler.
- MT4 has no trade event. `OnTimer` diffs `OrdersTotal()/OrderSelect` against the previous pool (opened, SL/TP/
  price/lots changed, pending triggered, closed/deleted) and enqueues events. A position that opens and closes
  between two diffs is invisible to the diff; history sync is the backstop. A closed position also schedules a
  reconcile snapshot, at most every 30 s.
- Event shapes reuse the legacy types (`order.upsert`, `order.fill`, `position.upsert`, `history.batch`), so
  server normalizers need no change. MT4 close fills use `deal_id = "<ticket>-close"` and the opposite side.
  Every MT4 `order.fill` carries `time` (open time for an opening fill, `OrderCloseTime()` for a close,
  the last quote time if the terminal has neither), `deal_type` (0 buy, 1 sell, as on MT5) and
  `position_id` (the ticket).
- All times go out as UTC ISO-8601 (`2026-12-03T16:52:42Z`). MQL datetimes are trade-server wall clock. MT5
  converts with `TimeTradeServer() - TimeGMT()`; MQL4 has no `TimeTradeServer()`, so the MT4 sync EA takes
  `TimeCurrent() - TimeGMT()` (the last quote's server time) when a new quote arrives, rounds it to 15 minutes and
  keeps it while the market is quiet. If it starts with the market closed it accepts the stale quote only when it
  lands within 2 minutes of a quarter-hour offset; otherwise it uses the rounded value until the first quote.

### Files (terminal `MQL{4,5}\Files`, prefix `finatic_<first 8 of connector id>`)

| file | content | rewrite |
|---|---|---|
| `.outbox` | `H|<epoch>|<next_seq>|#` then `E|<seq>|<event json>|#` | appended per event; rewritten on ack |
| `.results` | `R|<command_id>|<result json>|#` pending results | appended; rewritten when acked |
| `.seen` | `S|<command_id>|<P or S>|<result json>|#` last 500 commands | appended; trimmed |

Text, UTF-16, `%`/CR/LF escaped, every line ends `|#` so a line cut by a crash is ignored. Rewrites go through a
temp file and `FileMove(... FILE_REWRITE)`. The outbox is bounded (5000 events / 8 MB): beyond that the newest
event is refused (the sequence stays gap-free), a counter is sent as `outbox_dropped`, and a reconcile snapshot is
scheduled. A new `epoch` (random, generated when no outbox header exists) tells the server to reset its ack
baseline.

## Request

`POST <IngestUrl>/sync`, `Content-Type: application/json`, signed exactly like the legacy routes:
`X-Finatic-Signature` = hex HMAC-SHA256(secret, raw body), `X-Finatic-Timestamp` = unix seconds (GMT),
`X-Finatic-Connector-Id`, `X-Finatic-Scheme-Version: 1`. WebRequest timeout = `hold_ms + 5000`.

```json
{
  "proto": 1,
  "connector_version": "2.0.0-alpha.1",
  "build": 5200,
  "platform": "mt5",
  "epoch": "1764331200-123456-4242",
  "caps": ["sync_history", "place_order", "modify_order", "cancel_order"],
  "hold_ms": 1000,
  "outbox_dropped": 0,
  "events": [{"seq": 41, "event_type": "order.upsert", "payload": {"...": "..."}}],
  "results": [{"command_id": "...", "accepted": true, "executed": true, "status": "ok",
               "retcode": 10009, "ea_result": {"retcode": 10009, "comment": "...", "ticket": 123}}],
  "snapshot": {"accounts": [], "positions": [], "orders": [], "balances": []}
}
```

- `events[].seq` is the outbox sequence (per connector and `epoch`), not the legacy HMAC sequence. Sync polls never
  consume the legacy sequence.
- `hold_ms` is `0` whenever the EA has an outbox, pending results or a due snapshot, so acks are not delayed.
- `snapshot` is sent at start, when the server asks (`should_send_snapshot`), and after outbox overflow or an MT4
  close; a refused snapshot is retried at most every 30 s.
- `retcode` is the raw broker result: MT5 trade-server retcode, MT4 `GetLastError()` code. Policy and
  normalization stay server-side.

## Response (200)

```json
{
  "server_proto": 1, "min_ea_proto": 1, "update_required": false,
  "acked_seq": 41,
  "commands": [{"command_id": "...", "id": "...", "kind": "place_order", "op": "place_order",
                "payload": {}, "args": {}, "expires_at_ms": 1764331800000}],
  "result_acks": ["..."], "rejected_results": [],
  "snapshot_accepted": null, "should_send_snapshot": false,
  "busy": false, "next_ms": 100, "hold_ms": 1000, "server_time_ms": 1764331200123
}
```

- `acked_seq`: every event with `seq <= acked_seq` is durable on the server; the EA drops them from the outbox. It
  never decreases the EA's own acked mark. A lower value than the EA's last event means "resend from
  `acked_seq + 1`".
- `result_acks`: command ids whose result the server has recorded (including duplicates); the EA drops them.
- `next_ms`, `hold_ms`: server-driven pacing. `busy: true` means the server is still processing an earlier request
  from this connector; the EA waits at least 500 ms.
- `server_time_ms`: the EA keeps an offset and judges `expires_at_ms` on the server clock.
- Non-200: 401 signature, 409 secret rotation, 404 route not enabled (EA polls every 30 s), 429 rate limited
  (`Retry-After`), 503 capacity. The EA backs off 0.5 s doubling to 30 s.

## Single runner: standby (hosted MT coverage v2)

One connector can be run by the customer's own EA or by a Finatic-hosted terminal. Both sign with the same
connector id and secret, so the server decides which one is the **active** runner.

- The hosted terminal sends `X-Finatic-Runner-Token: <token>`. The EA input is `FinaticRunnerToken` (sync EA) or
  `RunnerToken` (white-label legacy EA). The provisioner fills it on hosted terminals; it stays empty on a customer
  terminal, and then the header is not sent.
- Every `/sync` and legacy ingest response carries `runner`: `"active"` or `"standby"`. A response without the field
  (older server) means active.
- **`/sync` standby:** the server acks `events` (`acked_seq` = highest seq sent) and the snapshot
  (`snapshot_accepted: true`) without persisting them. It still records `results`, returns `commands: []`, never
  holds, writes no heartbeat and answers `next_ms: 30000`. The EA drops its local outbox, stops queueing events and
  snapshots, executes no commands and polls at the server's slow pace.
- **Legacy standby:** `pending_commands: []` (commands stay queued for the active runner), no accepted ids,
  `should_send_snapshot: false`, no heartbeat recorded. `command-result` from a standby EA is still processed. The EA
  stops posting `events` and `snapshot`, executes no commands and heartbeats every 60 s.
- On standby the EA logs and shows on the chart: "Finatic is running this account in the cloud; this EA is on
  standby." The white-label legacy EA says "This account is running on a hosted cloud terminal". When the server
  answers `runner: "active"` again, the EA clears the chart comment, sends a fresh snapshot and resumes.
- The server enforces all of this even for EAs that predate the field, so an old EA is safe without updating.

## Commands: idempotency and expiry

1. The command id is generated by the server (the EA never invents one).
2. On receipt the EA looks the id up in `.seen`. `S` = already executed: re-queue the stored result, do not
   execute. `P` = started but no stored result (terminal stopped mid-command): do not execute, report
   `status: "indeterminate"` so the server reconciles.
3. `expires_at_ms` is required. Missing/unreadable: reject. Past the server-clock time: `status: "expired"`, not
   executed.
4. The EA writes `P` to `.seen` **before** the trade call and `S` + the result to `.results` right after it, before
   the next network call. Execution is at most once per id; delivery is at least once (the server re-sends until it
   sees the result).
5. The server never delivers an expired command, and records `expired` first-writer-wins so a later report cannot
   overwrite it as executed.

Command ops (`kind`, legacy names): `sync_history`, `place_order`, `modify_order`, `cancel_order`. Executors and
JSON helpers are byte-identical to the legacy EA (enforced by `tests/unit/test_mql_sync_ea_contract.py`); only
the transport changed (`sync_history` queues its page into the outbox; results are recorded, not POSTed).

## History scan identity (server implemented, EA pending)

A delayed `sync_history` page from one scan can carry byte-identical phase, offsets and totals to a page from a newer
scan, so the cursor fields alone cannot say which scan a page belongs to. Scan identity v1 fixes that. It is additive
within proto 1 and needs no new cap: the server signals support by sending the fields, and both sides ignore fields
they do not know. FinaticCore and FinaticBackground implement the server side; the EA side (echo, generation
persistence, deferral) is not in the reference EAs yet.

**Fields.** Server-generated, in the `sync_history` payload. The EA never invents them.

| field | meaning |
|---|---|
| `scan_id` | uuid per scan (initial backfill, forced restart or incremental run) |
| `scan_generation` | int, monotonic per connection; a new scan is +1 and supersedes every older scan |
| `page_seq` | int, 0-based logical page within the scan |
| `page_attempt` | int from 1; each renewal of the same page is +1 |

Phase, offsets, totals, `command_id` and `expires_at_ms` are unchanged. `command_id` is still fresh per attempt,
so the idempotency rules above are untouched.

**Echo (EA).** The `history.batch` pagination block and every deferred or expired result carry `scan_id`,
`scan_generation`, `page_seq`, `page_attempt` and `command_id`.

**Accept rule (server).** The cursor advances only when the echoed `scan_id`, `scan_generation` and `page_seq` match
the active scan, checked inside a locked compare-and-set on the connection. Otherwise:

- `page_seq` already accepted: duplicate, no-op (covers outbox replay after an ingest outage).
- Older generation: superseded. Other scan, newer generation, malformed echo, out-of-order page or a scan that is no
  longer open: stale (`STATUS:MT_HISTORY_PAGE_STALE`). Neither writes cursor, progress or completion, and neither
  enqueues anything.
- No scan fields echoed (legacy EA): the pre-v1 path, unchanged.

**Deferral (EA).** If a page cannot be serialized safely, the EA withholds the whole page, keeps a local obligation
keyed by (`scan_id`, `scan_generation`, `page_seq`) and records a terminal result for that `command_id`:
`status: "deferred"`, `executed: false`, a `reason_code` from the closed set `utc_policy_unresolved`,
`utc_policy_scope_mismatch`, `journal_unavailable`, plus the echo fields. The command is never re-executed and the
EA does not move its own cursor.

**Renewal and expiry (server only).** A deferred or expired result (EA-reported, or `expired_before_delivery`) is
acted on only when it matches the current scan, page and attempt; results for an older attempt or generation are
ignored. The cursor stays where it is and deferral diagnostics are recorded. After a backoff (5 min, doubling, capped
at 60 min) the server issues a renewal: new `command_id`, same `scan_id`, `scan_generation` and `page_seq`,
`page_attempt` + 1, fresh `expires_at_ms`. After `FINATIC_MT_HISTORY_MAX_PAGE_ATTEMPTS` attempts (default 12)
the scan is `stalled`, `WARN:MT_HISTORY_SCAN_STALLED` is logged and the `history_incomplete` health code is set.
The EA never resurrects an expired command; a renewal is always a new, server-stamped command.

**Supersession (EA).** A command whose generation is below the highest generation the EA has persisted gets
`status: "superseded"` and is not executed. On a higher generation the EA drops older obligations (with a
diagnostic) and never emits them.

**Scheduling (server).** No second page is issued while the active scan has an outstanding attempt; a forced initial
sync opens generation + 1.

**Compatibility.** A legacy EA never echoes, so the server keeps the legacy path for it and keeps writing the legacy
pagination state. A scan-aware EA that receives `sync_history` without scan fields must not defer: it fails closed
with a terminal error and no page. Rollout is server first, then EA.

## Versioning

`proto` is the wire version (1). Additive fields only within a major; unknown fields are ignored by both sides.
New behaviour is gated by `caps`. `min_ea_proto` lets the server say when an update is actually required.

## Folding in Phase 0 findings

Everything the Phase 0 terminal runs may change is a constant or server setting, not wire format:
`FINATIC_TIMER_MS` (timer resolution/jitter), `hold_ms`/`next_ms` (server env), batch limits in
`FinaticSyncCore.mqh`, and `FileMove` / `FILE_UNICODE` behaviour under Wine/macOS. Open points to confirm there:
MQL4 `OnTrade` really absent, MT4 `CryptEncode`/`FileMove`/`EventSetMillisecondTimer` availability on old builds,
WebRequest TLS/keep-alive behaviour, outbox file semantics under the macOS and Wine sandboxes.

## Known issue in the legacy MT5 EA

`FinaticMT5ConnectorEA.mq5` v1.0.2 builds the `order.fill` event as `..."side":"<side>,"login":...` (the closing
quote after the side value is missing), which is invalid JSON. The sync EA fixes it; the legacy file is
fixed in v1.0.3; FinaticBackground repairs the v1.0.2 pattern at ingress.

v1.0.3 also fixes, in both the legacy and the sync MT5 EA:
- `order.fill` side came from `trans.order_type`, which MT5 leaves unset for `DEAL_ADD`, so every sell deal
  (including position closes) was reported as `buy`. The side now comes from `trans.deal_type`.
- `ORDER_DELETE` was always sent as `cancelled`, but it also fires when an order fills. The status now comes from
  `trans.order_state` (filled / partially_filled / expired / rejected / cancelled).
- Every MQL datetime was sent as trade-server wall clock (for example GMT+2), and ingest stored it as UTC, hours off.
  Times are now converted to UTC ISO-8601 using the current `TimeTradeServer() - TimeGMT()` offset, rounded to 15
  minutes. History rows from before a server DST change are still off by that DST hour.
- Live `order.fill` had no time, so Core rejected it (`FDX_ORDER_EXECUTION_EVIDENCE_MISSING`) even after the v1.0.2
  JSON repair. It now carries `time`, `deal_type` and `position_id`. Non-trade deals (balance, credit, fees) are no longer
  sent as fills; history sync reports them as transactions.
- Snapshot positions now carry `time_open`.

The MT4 sync EA got the same time fixes after the 2026-12-03 staging demo run, where its `order.fill` events had
no `time` (Core parked them with `FDX_ORDER_EXECUTION_EVIDENCE_MISSING`, so the close fill was never stored) and
the times that did arrive were two hours ahead. The legacy MT4 EA sends no live trade events; its snapshot and
history times are still trade-server wall clock.

MT4 sync EA history (scan identity v1): the EA never emits a `history.batch` page yet. For a `sync_history`
command carrying the server-issued `scan_id`, `scan_generation`, `page_seq` and `page_attempt`, it records one
durable result echoing exactly those fields: `status: "deferred"` with `reason_code` `utc_policy_unresolved` or
`utc_policy_scope_mismatch` while no verified UTC policy covers this server/account/connector, `expired` past
`expires_at_ms`, or `rejected` without one. The server keeps its cursor, renews the page after backoff and marks
the scan stalled after its attempt limit. Commands without a complete echo, and scan commands under a verified
policy (page emission from a per-scan frozen inventory is not implemented), stay durably held with no result.


## Compile status and Phase 0 notes (MetaEditor 4 build 1492 / MetaEditor 5 build 6361, Windows Server 2022)

- All four EAs (`FinaticMT{4,5}ConnectorEA`, `FinaticMT{4,5}SyncEA`) compile with 0 errors, 0 warnings. Before this
  change `FinaticMT4SyncEA` failed with error 125 (`'index' - variable already defined`) twice in `FinaticSyncCore.mqh`:
  MQL4 scopes a `for(int ...)` variable to the whole function.
- MQL4 `StringFormat("%02x", uchar)` sign-extends bytes >= 0x80 (`ffffff8c`), so the HMAC signature produced by both MT4
  EAs was malformed and never verifies. Fixed with `(int)byte & 0xFF` in both MT4 EAs. MT5 is not affected.
- MQL4 `WebRequest` cannot reach a custom port (err 5200); an MT4 ingest URL must be on :80/:443.
- The MT5 WebRequest allowlist is not persisted by a forced terminal kill; add it again through Options.
- Observed on a demo account with the market closed: the sync EA command round trip is ~130 ms (MT5) / ~175 ms (MT4)
  thanks to the server hold; MT4 `ERR_MARKET_CLOSED` surfaces as retcode 132, MT5 as 10018.

## Not verified

Trade-dependent behaviour (fills, modify/close events, run-once across a restart with a real order, outbox replay
under a network drop) was not exercised while the FX market was closed; see the Phase 0 findings.

## Checked append prerequisite (review repair)

Shared MT4/MT5 sync journal appends validate FileSeek and require FileWriteString
to return exactly 2 * StringLen(line + CRLF) bytes (FILE_UNICODE). Raw CR/LF in a
record is rejected; existing percent escaping and wire shapes are unchanged.
Outbox next sequence, arrays, count, and byte accounting advance only after a
successful append. Native FileFlush is still called, but its void result cannot
prove durable media persistence.

Before append and before startup loaders, existing nonempty journal tails must
have even byte length and end in the eight UTF-16 bytes for |# plus CRLF. A failed
tail check or short/zero write sets a process-lifetime fail-stop: no subsequent
sync tick, append, or rewrite. Partial tails are not automatically discarded on
startup or concatenated with a retry. Recovery requires stopping the EA, preserving
all journals, owner reconciliation, restoring a consistent journal without
resetting epoch/sequence, and restarting; see the stale-connector runbook.
Empty/missing files retain existing fresh-state behavior. The earlier truncated-line
loader behavior now applies only after this startup tail gate.

All append failures (including open and seek), load read failures, and rewrite
failures now latch the stop. Temporary rewrites validate each record and exact
UTF-16 byte count before FileMove; acknowledgments/compaction publish their
in-memory changes only after replacement succeeds. P append success is required
before dispatch; a failed S leaves P unchanged, while a failed result append
leaves the persisted S available for re-reporting. The current response exits on
storage failure before another command is handled. Both EA OnInit entrypoints
honor initialization failure before enabling timers. No broker operation is
rolled back if storage fails after it executes.

This bounded change does not validate every loaded record's contents, provide
concurrent writer locking, or prove FileFlush/FileMove power-loss guarantees.
It does not solve durable
MT4 fill obligations, atomic obligation completion, or the reviewed broker-clock
and historical UTC defects described above. Those remain release blockers.

### Shared persistence caller audit

| Caller | Failure boundary |
|---|---|
| OutboxEnqueue | append success before next sequence/array/count publication |
| ResultAdd / SeenMark | append success before result/state/counter publication |
| RecordCommandResult | S must persist before attempting result append; durable S survives result failure |
| HandleCommand | successful P and compaction before dispatch; immediate exit after latched executor/result failure |
| OutboxRewrite / OutboxLoad | failed initial-header rewrite stops initialization |
| OutboxAck / ResultsDrop | replacement succeeds before acknowledgment/removal in memory |
| SeenRewrite / SeenLoad | replacement succeeds before trimming memory; startup checks the latch after load |
| ProcessSyncResponse | failed acknowledgment or command persistence stops this response before more commands |
| OnInit (both EAs) / SyncTick | no timer registration on failed init; no subsequent sync while latched |

The void executor result wrapper and terminal branches of HandleCommand return
to the response loop with the storage latch set on failure; they cannot bypass
the next-command gate. Empty journals may be zero bytes or only a UTF-16 BOM.

The [verified UTC primitive checkpoint](../mt4-utc-policy.md) has synthetic arithmetic tests
but is not wired into the EA yet. No broker offset coverage is asserted; do not
change secrets, replay events, or relax signature checks to supply missing time evidence.

## Snapshot account trade mode (v1.0.4)

Up to v1.0.3 the snapshot `accounts[]` rows carried no trade mode or server, so Core stored every MT account as
live, including MetaQuotes-Demo accounts. From v1.0.4 every EA (legacy and sync, MT4 and MT5) adds two fields:

- `trade_mode`: `demo`, `contest` or `real`, from `ACCOUNT_TRADE_MODE`. Core stores `demo` and `contest` as paper
  (`is_paper_account = true`) and `real` as live. This is authoritative.
- `server`: the trade server name from `ACCOUNT_SERVER` (for example `MetaQuotes-Demo`).

Older EAs send neither. Core then falls back to a documented heuristic: a server name (the snapshot `server`, else the
broker server label the user entered at connect) containing the word `demo` marks the account paper. Without a trade
mode and without such a server name the account stays live.
