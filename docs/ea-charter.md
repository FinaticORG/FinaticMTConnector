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

## Pending-order rows and modify (EA 1.0.20+)

Snapshot pending-order rows report `stop_price` only for stop and stop-limit orders (the trigger); a limit order carries
`limit_price` and `stop_price: 0`, and a stop order carries `limit_price: 0` (a stop-limit order's `limit_price` is its limit).
The attached stop-loss and take-profit are sent as `stop_loss` and `take_profit` on the row. Earlier EAs sent the
stop-loss as `stop_price` on MT4 limit/stop rows and on MT5 limit rows.

`modify_order` keeps a pending order's expiration (MT4 `OrderModify` and MT5 `TRADE_ACTION_MODIFY` used to clear it).
MT4 refuses a modify whose `order_qty` differs from the order's volume (`MT4 cannot change the volume of an order`)
instead of answering ok. JSON strings escape control characters as `\u00XX`.

## Place-order timeouts (EA 1.0.21+)

When `OrderSend` ends in an unknown state (MT4 errors 128, 142, 143; MT5 retcodes 10012 and 10031) the EA looks for the
order in the order pool (our magic, symbol, type, volume, the comment it sent, opened since the send) for about two
seconds. If it finds the order it reports it as accepted with its ticket. If not, it reports `accepted=false` with
`"indeterminate": true` in `ea_result`; the order may still execute, so the caller must not blindly retry. MT4 also signs
and posts text as UTF-8 (as MT5 does), so non-ASCII symbols and comments match what the server verifies.

## Cancel acknowledgement (the EA release after 1.0.22)

`cancel_order` reports whether the order is really gone, so a caller can place a replacement (a size change is a cancel
and a new order) only after a confirmed cancel. After the trade server accepts the removal (MT5 `TRADE_ACTION_REMOVE`,
MT4 `OrderDelete`) the EA checks the terminal's order list for up to about one second and puts in `ea_result`:

- `"cancel_confirmed": true` with `accepted=true`: the order is no longer pending. MT5 also adds `"filled_quantity"`
  (initial volume minus remaining volume, read just before the removal), so a partly filled order's replacement is sized
  from what really executed.
- `"cancel_confirmed": false` with `accepted=false` and `"indeterminate": true`: the removal was accepted but the order
  is still listed. The outcome is unknown; the caller must not place a replacement.

An EA without the field (1.0.22 and older) sends the plain ack it always did. Core keeps handling that ack as before and
flags the size change `ea_update_required` (the safe path needs the newer EA). No EA is cut off for its version.

## Read-only (investor) logins (the EA release after 1.0.22)

The snapshot's `accounts[]` rows carry `trade_allowed`: the terminal's own answer to "can this login trade?" (MT5
`ACCOUNT_TRADE_ALLOWED`; MT4 `AccountInfoInteger(ACCOUNT_TRADE_ALLOWED)`). It is `false` when the login is an investor
(read-only) password, whichever password the owner said they gave, so the terminal decides. Core stores it as
`integration.accounts.trading_allowed` and refuses orders on `false`; positions, orders and history sync as usual.
A disconnected terminal answers `false` for everything, so the EA leaves the field out then; a missing field (a
disconnected terminal, or an EA 1.0.22 and older) is unknown, never read-only.

## Live ticks (the EA release after 1.0.22)

The EA can push live quotes for the market-data price table. It is **server-driven and off by default**: the heartbeat
answer carries a `market_data` block only while something reads quotes from this account,

```json
{"runner": "active", "market_data": {"ticks": true, "interval_ms": 1000, "watch": ["EURUSD", "XAUUSD"]}}
```

and the EA sends ticks only while the block is present. A server that never sends it, an EA that predates the field,
and an EA with the input `SendTicks=false` all send nothing, so either side can be updated first and no EA is cut off.

- **Symbols.** The symbols of the account's open positions and pending orders, plus the `watch` list the server asked for,
  at most 24 in all (the account's own come first). A watch symbol is added to Market Watch if the broker has it; on a
  hosted terminal the periodic Market Watch trim keeps watched symbols.
- **Rate.** One `POST .../ticks` batch per timer tick, `interval_ms` apart (default 1000, never below 250, so at most four
  updates a second per symbol). A batch carries only symbols whose bid, ask, last or time changed since the previous
  batch, one row each (the latest quote; ticks in between are coalesced away). Nothing changed: nothing is sent. The
  heartbeat keeps its own 15 s cadence on the same timer.
- **Row.** `{"symbol", "bid", "ask", "last", "time_msc"}`; prices are strings in the symbol's digits. A price the terminal
  does not know (no quote, MT4's missing last price) is **left out**, never sent as `0`. `time_msc` is trade-server wall
  clock in milliseconds (MT4: whole seconds times 1000); the batch carries `server_offset_s` (server minus UTC) so the
  server can derive UTC. MT4 has no server clock, so it sends the offset only when the last quote is fresh (within a
  minute of a whole quarter hour); otherwise the tick time is unknown and the server uses its receive time. Core marks the
  broker feed's delay as unknown.
- **Failure.** A failed send drops that batch (ticks are a latest-value feed) and backs the ticks off 2 s, doubling to
  60 s. The answer's `market_data` block can switch ticks off at once; a standby EA sends none.
- **Cost.** Per timer tick: at most 24 quote reads (MT4: three `MarketInfo` calls each), one string build, one HMAC over the
  batch and one HTTPS POST. A batch row is about 85 bytes, so the worst case (24 symbols all changing every second) is
  about 2 KB of body a second per terminal plus the envelope and HTTP headers; a typical account with a few open symbols
  is a few hundred bytes a second. This is computed from the test fixtures (`tests/unit/test_mql_live_ticks.py` caps the
  payload per symbol); CPU on a real terminal has not been measured, and is part of proving the feature live.

The server side (route, store and gate) is described in FinaticBackground and FinaticCore `market-data-streaming.md`.

## MT5 stop-limit orders (EA 1.0.22+)

`place_order` accepts `order_type: "stop_limit"` on MT5: `stop_price` is the trigger (`MqlTradeRequest.price`) and
`price` is the limit placed once triggered (`MqlTradeRequest.stoplimit`); both are required, buy and sell map to
`ORDER_TYPE_BUY_STOP_LIMIT` / `ORDER_TYPE_SELL_STOP_LIMIT`. Expiry (`time_in_force`, `expire_time_ts`) works as for other
pending orders. `modify_order` on a stop-limit order edits the limit with `price` and the trigger with `stop_price`.
MT4 has no stop-limit order and still refuses it (`unsupported order_type`). Older EAs refuse it the same way, so Core
refuses a stop-limit before queueing unless the plugin reports 1.0.22 or newer.

## Setup diagnostic (the EA release after 1.0.22)

Before the first full heartbeat the EA posts one small diagnostic to `setup-ping` (a sibling of `heartbeat`,
sequence 0, so the heartbeat sequence is untouched), through the same `connectorPostMinimalRouteAttempt` HTTP and
signing code as every other request. Payload: `build` (terminal build), `connected`, `logged_in`,
`dll_allowed`, `trade_allowed`, `ea_version`, `last_error` (the last WebRequest error, for example 4014/4060 when
the URL is not allowed) and, in the no-DLL build only, `webrequest_allowed`. It exists for the state where the EA
has loaded but the account is not logged in yet, so it repeats once a minute until the account is logged in
(at most 30 tries), and stops at once on a server without the route (404). No account number, balance or
secret is sent.
