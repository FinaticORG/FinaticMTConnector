# EA Minimal Responsibility Charter

## Required

- Build and sign envelopes.
- Include the immutable semantic release marker as `connector_version` inside
  every canonical signed ingress body.
- Send heartbeat, snapshot, events, and replay-request payloads.
- Execute command envelopes and emit command-result payloads.
- Persist the connector-scoped next sequence in terminal global state.
- On `MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER`, accept a validated server
  `expected_sequence`, rebuild and re-sign the same payload, and retry once.
- Parse recovery fields only as direct, correctly typed JSON members. Stop
  before sending when the persisted next sequence has reached its platform
  ceiling; never wrap or reuse the exhausted value.

## Forbidden

- No normalization decisions.
- No dedupe decisions.
- No business logic or policy interpretation.
- No use of `connector_version` as authorization, identity, or policy input.
- No secret logging.
- No unbounded retry or relaxation of signature, timestamp, replay, or
  rate-limit enforcement.

## Principle

Keep the EA thin and deterministic. Finatic server-side components own semantics.

## Supported release contract

- MT4 and MT5 source and executable assets must come from the same immutable reviewed tag.
- The package version, EA description, startup log version, source assets, checksums, and provenance record must agree.
- The signed `connector_version` must match those release markers. It is
  authenticated provenance for diagnostics, not proof that a connector is
  authorized or current; servers remain compatible with legacy envelopes that
  omit it.
- A release candidate is not supported until both compiled EAs pass the controlled signed-ingress staging checklist.
- Never weaken signing or log connector credentials to diagnose a release.

## Sync-preview append failure boundary

The shared MT4/MT5 sync core validates seek and exact UTF-16 byte counts before
publishing a new outbox sequence in memory. This is transport bookkeeping, not
normalization or business dedupe. An uncertain append or unverified journal tail
fail-stops further appends, rewrites, and subsequent sync ticks; startup validates
tails before loading state. See the recovery procedure in
[stale-connector](runbooks/stale-connector.md). This does not implement durable
MT4 fill obligations or broker-date UTC policy, and does not change trade executors.

The transport gate also covers P-before-dispatch, S/results append-before-memory,
checked rewrites before acknowledgment/compaction, and failure propagation through
the current response and both OnInit entrypoints. No new broker effect is added.

## Verified timestamp conversion exception

The EA may mechanically convert broker wall-clock timestamps using an explicitly
scoped, versioned, verified offset-period table and may recover its own durable
transport identity. It must reject missing or ambiguous evidence; it must not
infer timezone policy, normalize financial semantics, or deduplicate business
events. Server-side components retain semantic ownership.

The current [UTC primitive checkpoint](mt4-utc-policy.md) is not yet integrated
into EA serialization. No verified broker periods are provisioned. This exception
does not approve guessed offsets, business normalization, or release acceptance.


## Pending-command retention and identity hardening (implementation checkpoint)

Sync-preview compaction retains every unresolved command marker; only completed
commands age out of the 500-record completed replay window. At 500 unresolved
commands, new execution is backpressured before dispatch, without evicting evidence.
An existing empty/malformed outbox, duplicate/noncontiguous event sequences, or a
missing outbox alongside seen/results state now stops startup instead of assigning
a replacement epoch. Sequence exhaustion refuses enqueue. Preserve all files; do
not reset identity, delete unresolved markers, rotate credentials, or relax signing
to recover. Both platform core copies implement the same checks.

This checkpoint does not establish the pending MT4 durable-fill/verified-UTC
integration, native persistence guarantees, or release acceptance.


The in-progress scoped MT4 recovery integration now adds checked OBSERVED /
PREPARED / READY / ACKED transport state, a lifetime single-writer lock, and
whole-snapshot withholding. See [integration boundaries](mt4-durable-recovery.md).
History emission remains held on a concrete scan-identity/expiry-renewal contract
prerequisite. No production UTC periods, native runtime acceptance or release is
asserted. Preserve scoped state and unresolved command fences; never bypass this
hold by deleting journals, resetting epochs, changing credentials or guessing UTC.

## Order command guards (EA 1.0.14+)

Order-affecting commands (`place_order`, `close_position`, `cancel_order`, `modify_order`) carry
`expires_at_ms` (server epoch milliseconds) in the command envelope, stamped when Core queues the
command. The deadline is the moment the API stops waiting and tells the caller the order failed.
Before any trade call the EA compares it with `TimeGMT()`; a command past the deadline is answered
with `accepted:false`, comment `command expired`, and never reaches the trade server. A missing or
zero deadline (older Core) runs as before. Non-order commands (`sync_history`, `get_bars`) are not
gated. Never drop this check: it is what makes "the caller was told it failed" and "it did not run"
the same statement when a terminal comes back online late.

## Time in force, client order id and repeated commands (EA 1.0.15+)

`place_order` carries `time_in_force` (`day|gtc|gtd|ioc|fok`, lowercase), `expire_time_ts` (UTC epoch
seconds, GTD only) and `client_order_id`. The EA honours the time in force exactly or refuses the
order before any trade call (`accepted:false` with the reason); it never sends a different one.

- MT5 pending: `gtc` -> `ORDER_TIME_GTC`, `day` -> `ORDER_TIME_DAY`, `gtd` -> `ORDER_TIME_SPECIFIED` with
  `expiration` = `expire_time_ts` converted to trade-server time (refused when missing or past).
  `ioc`/`fok` are refused on pending orders.
- MT5 market: `ioc`/`fok` select that filling mode only when the symbol's `SYMBOL_FILLING_MODE` allows
  it, otherwise refused.
- MT4: pending orders accept `gtc` only (`day`/`gtd` need a reliable UTC to server-time conversion
  MT4 lacks; refused). `ioc`/`fok` are refused. Market orders accept `day|gtc|gtd`.
- Unknown values are refused. Empty means `gtc` (older Core).
- The success result echoes `applied_tif`. `client_order_id` is written to the order comment
  (31 characters on MT5, 27 on MT4, truncated).
- The EA remembers the last 200 command outcomes by `command_id`. A repeated id is answered with the
  stored outcome and is never executed again.

## Account guard (EA 1.0.16+)

`place_order`, `close_position`, `cancel_order` and `modify_order` carry `account_number` (digit string).
A connection can hold several MT logins and the terminal trades whichever is current, so before any
trade call the EA compares it with the logged-in account (`ACCOUNT_LOGIN` / `AccountNumber()`). A
different account is answered `accepted:false`, `account mismatch: terminal is logged in to <login>`.
No `account_number` (older Core) runs as before.

## Deal costs (EA 1.0.17+)

MT5 deal rows (history `deals[]` and the live `order.fill` event) carry `commission`, `swap`, `fee`
(`DEAL_FEE`), `entry` (`in|out|inout|out_by`) and `magic`; history rows also carry `position_id`. Charges are
signed account-currency amounts as the terminal reports them (a charge is negative). A deal the terminal's
history cannot read yet sends none of the charge fields (never a false 0); the history sync fills them in.
MT4 history rows carry `commission`, `swap` and `open_price` (`OrderOpenPrice()`) of the trade.
Core maps `commission` + `fee` to the fill's `commission_fee`.

## Complete snapshots (EA 1.0.18+)

The snapshot payload carries `"snapshot_complete": true` only when it is the complete open set of the
logged-in account: the terminal is connected to its trade server (`TERMINAL_CONNECTED` / `IsConnected()`), a
login is active, no row was skipped while reading positions/orders, and the position/order count did not
change during the read. Otherwise the field is omitted. Core closes positions and orders missing from a
snapshot only when the field is `true`; a disconnected terminal reports empty lists and must never close
anything. EAs before 1.0.18 never send it, so Core leaves their rows untouched.

## Price precision (EA 1.0.19+)

Price fields on the wire (snapshot, history, live events, market-order `fill_price`) use the symbol's own digits
(`SYMBOL_DIGITS` / `MODE_DIGITS`) with a floor of five decimals, so existing output for 5-digit symbols is
unchanged and instruments quoted with more decimals are no longer rounded to `0.00000`. A symbol whose digits
cannot be read keeps eight decimals. Volume keeps four decimals (unchanged).
