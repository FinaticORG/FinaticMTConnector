# Open Source Bill of Materials

## Candidate Components

| Component | Upstream | Commit | License | Notes |
|---|---|---|---|---|
| MT5 bridge base | `mobjoy0/mt5-bridge` | `TBD` | `TBD` | Evaluate EA + HTTP/WS patterns for adaptation only. |
| MT4 bridge base | `bonnevoyager/MetaTrader4-Bridge` | `TBD` | `TBD` | Evaluate transport and command surface. |
| Cross-platform reference | `dizengoff/PyTraderMT4-MT5` | `TBD` | `TBD` | Reference protocol and adapter shape. |

## Wrapping Policy

1. Prefer configuration and adapter wrapping before code forking.
2. If a fork is required, pin upstream commit and keep patch set minimal.
3. Add regression tests for every local behavioral patch.

## Sequence-state implementation

MT4 and MT5 sequence persistence and bounded 409 recovery use only native MQL
terminal global variables, JSON/string helpers, `WebRequest`, and cryptographic
functions already present in the EA sources. No additional third-party
component or license is introduced. The fail-closed direct-member parser and
sequence-ceiling guards are implemented in those native helpers as well.

## Signed release provenance

The `connector_version` ingress field is a constant release marker serialized
inside the existing canonical JSON body and protected by the existing HMAC.
It uses only native MQL string handling and Python standard-library code. This
change adds no component, package, network service, bundled source, or license
obligation. The marker is diagnostic provenance only and contains no secret or
customer identifier.

## Sync-preview journal append verification

No runtime dependency is added. Native MQL FileSeek/FileWriteString/FileReadString
validate journal appends and UTF-16 record boundaries. Official semantics:
[FileWriteString](https://docs.mql4.com/files/filewritestring) returns **bytes**,
twice StringLen for FILE_UNICODE; [FileSeek](https://docs.mql4.com/files/fileseek)
returns bool; [FileFlush](https://docs.mql4.com/files/fileflush) returns void.
[FileReadString](https://docs.mql4.com/files/filereadstring) takes a character count
for BIN files; the four-character tail therefore spans eight bytes.
Tests require a host g++ (C++17), execute extracted production functions against
synthetic UTF-16 filesystem stubs, and add no bundled third-party source. They do
not establish MetaEditor compatibility or real-terminal disk durability.

The behavior harness additionally executes extracted command handling, response
processing, journal loaders/acknowledgment/compaction, and both OnInit functions.
Broker execution and response parsing are synthetic boundaries for these storage
tests; no trade/network calls occur. Native rewrite byte checks use the same APIs.

The [verified UTC primitive checkpoint](mt4-utc-policy.md) has synthetic arithmetic tests
but is not wired into the EA yet. No broker offset coverage is asserted; do not
change secrets, replay events, or relax signature checks to supply missing time evidence.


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
