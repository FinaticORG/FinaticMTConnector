# MT4 recovery integration checkpoint

Implementation under the existing sync-preview PR, not a release or acceptance.

## Scoped process-restart recovery

The MT4 preview uses a full server/account/connector digest in FILE_COMMON paths
and an exclusive, lifetime-held lock handle. A changed account/server fails closed.
Old connector-prefix state requires controlled migration; it is never silently
reinitialized. A surviving scope lock with missing outbox also requires recovery.
No downgrade against this schema is permitted. Preserve the complete file set.

The checked observation file commits the prior-pool transition obligations and
new pool checkpoint together. Incomplete pool enumeration cannot create a false
disappearance. Closed tickets remain obligations while history is delayed. Resolver
selection requires exact ticket, scope, market type, symbol, side, positive finite
quantity/price and broker execution time. Partial-close quantity changes and
replacement evidence are retained unresolved, never manufactured as full closes.

A separate checked transport ledger records PREPARED with exact bytes, epoch,
sequence, and original policy version/digest before outbox append. READY follows
validated append. Both reloaded and live sender records require READY; a pending
reservation cannot be overtaken. Recovery joins exact sequence/payload identity:
missing append reuses the reservation; existing equal bytes finish READY; conflicts
or torn state stop the stream. Original prepared bytes survive policy upgrades.
A durable sent watermark precedes HTTP. Validated ACK retirement precedes outbox
compaction. Crash-after-send permits identical retransmission, not network exactly
once; server idempotency and the separate sparse-ACK repair remain external gates.

Retirement identities and prepared bytes are deliberately retained. At 5000 ledger
records or 8 million retained payload characters, emission backpressures rather
than evicting evidence. Observations are also bounded at 5000, with their previous
checkpoint retained on capacity failure. No automatic epoch reset or unverified
ledger compaction is provided. Completed command replay history remains bounded;
unresolved P and indeterminate I fences are never age-evicted. 500 unresolved
commands prevents dispatch of another new command until evidence is resolved.

## Verified UTC and history contract

The real reviewed policy allowlist remains empty. Host/quote clocks cannot choose
broker policy. Mechanical conversion uses the existing complete-possible-window
primitive. The only synthetic installer is test-conditional and not production
code. Missing coverage blocks timestamp-bearing emissions, not observation storage.
Snapshot omission preserves retry ownership and cannot become empty reconciliation.

History commands require their own durable hold, not generic P -> indeterminate
or a terminal error. A per-command frozen raw observation can preserve broker-local
boundaries and inventory, but cannot safely identify another command's scan.
Authenticated source inspection on 2026-12-03 found continuation UUIDs with only
phase/offset/total fields and no stable scan identity in Core:
- mt_history_pagination.py blob 719ae2fdd906ebadc4290df2efc35870a51e9a34
- mt_connector_commands.py blob 90c3346478694efeaa90f6cbb842339f179345ad
Background sync_delivery.py blob aa29ddd69a1adb81a9543bc475382bbd2c1d9ea6 stops
redelivering delivered expired commands; the EA enforces their TTL.

Therefore complete history serialization/continuation acceptance is NOT claimed.
The bounded CTO prerequisite is stable scan identity plus explicit bound renewal
semantics. Until resolved, original commands and frozen evidence are retained,
no successful history page/result is emitted, and no cursor advances. This is a
safe partial implementation, not completion by disabling the entire EA.

## Evidence limits

Source-executing C++ fake-MQL tests are process-model evidence, not native MQL
filesystem, allocator, BOM, sharing, locking or replace guarantees. FileFlush and
FileClose have no success receipt. Byte read-back checks visible bytes but does
not establish host/power-loss durability. Native compile results only establish
compiler compatibility. No terminal account execution, trades, historical command
replay, provider-policy activation, merge, promotion or release is authorized here.

Final exact-head evidence must list the actual tests and compile hashes separately.
Old checkpoint or runtime results must not be represented as validation of this
integration. Parent retains independent financial-data/security review, staging,
interrupted-command, outage-replay, provider coverage and demo acceptance gates.
