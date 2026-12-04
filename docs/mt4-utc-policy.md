# MT4 verified UTC conversion: implementation checkpoint

> Historical checkpoint. For the later scan-page implementation, synthetic package
> digest checks and current compile/test proof, see [MT4 history pages](mt4-history-pages.md).
> Production policy activation and actual-terminal acceptance are still separate gates.

The CTO decision of 2026-12-03 permits mechanical conversion of broker wall-clock
values using a verified, versioned, immutable, scoped offset table. It does not
permit the EA to infer broker timezone policy or financial semantics.

## Implemented primitive

The actual source is under `src/finatic_mt_connector/ea_reference/mt4/FinaticUtcPolicy.mqh`.
It accepts explicit half-open UTC periods and integer-second offsets from
-43200 through +50400, without quarter-hour rounding. Tables must be sorted,
nonoverlapping, finite, and arithmetically bounded. Conversion requires exactly
one candidate and complete verified coverage of the inclusive possible-UTC
window [wall_time - 50400, wall_time + 43200]. This prevents a partial table
from hiding a second candidate during a backward clock transition.

Unknown coverage, forward-clock gaps and backward-clock ambiguity fail closed.
The output is reset to zero on failure. Zero is accepted only when explicitly
requested as a metadata sentinel, never as a fill time. Epoch milliseconds are
computed after successful conversion in bounded 64-bit arithmetic. No current
quote, host clock, timezone or DST helper influences conversion.

## Not integrated or accepted yet

This header is a tested arithmetic prerequisite, not an activated EA policy.
Existing MT4 callsites still need replacement together with durable unresolved
fill obligations. The header alone does not resolve the four review findings.

No trusted offset periods have been provisioned. The provider investigation
found only isolated December UTC+02 observations, not a verified validity
interval. Do not extrapolate those observations or use synthetic test periods
as real broker policy.

Before use, the caller must establish exact connector/account/server scope,
version, digest, provenance and evidence coverage through controlled reviewed
configuration/package data; freeze the policy for the EA lifetime; and reject
all scope/version/coverage mismatches. No unsigned runtime file or new user-input
channel is introduced by this checkpoint.

Required remaining integration: durable pool observations and prepared identity,
recoverable append/completion ordering, single writer and scoped state, whole-page
and whole-snapshot withholding on unresolved required fields, history UTC minimum
across clock rollback, stable retry/pagination boundaries, and policy-upgrade
compatibility for previously prepared records. No trade or replay acceptance is
claimed. The released legacy EAs remain unchanged.

## Verification

The Python test compiles the actual MQL header as C++ with only its array-reference
syntax adapted. Synthetic cases cover offset bounds, non-quarter offsets, historic
periods, half-open boundaries, DST gaps/folds, omitted neighboring periods,
malformed tables, unsafe ranges, and zero sentinels. Removing the complete-coverage
guard makes four negative cases fail, including the missing-neighbor DST case.
This tests the primitive, not configuration provenance or terminal persistence.
MetaEditor compilation and controlled dual-platform acceptance are distinct gates.
