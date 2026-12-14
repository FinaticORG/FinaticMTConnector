# MT4 scan-aware history pages (2026-12-04)

Implementation-only checkpoint on the existing PR #88. No policy is activated.
The production allowlist in FinaticVerifiedPolicy.mqh remains **empty**. Synthetic
fixtures are not broker evidence, including for demo accounts. No terminal account,
trade, replay, deployment or merge acceptance is claimed here.

## Contract check completed before implementation

Inspected authenticated organization sources at these commits:

- FinaticCore 7b09b562f42f8e04b324de898a3e91b4d6febf1c:
  src/finatic_core/integrations/broker/mt_common/mt_history_pagination.py
  (parse_pagination_from_history_payload, classify_history_page,
  compute_next_pagination_state), and mt_connector_commands.py
  (build_sync_history_command_payload).
- FinaticBackground e64ebb88c89bc555e199b4fe225338661e9c7314:
  src/webhooks/connectors/mt/mt_history_scan.py (open_history_scan,
  accept_history_page, result renewal) and connector_scheduling.py.

No new wire fields are necessary. A history.batch event contains
payload.history, with login, initial, UTC from_timestamp_ms and
earliest_available_ms, deals/orders arrays, and pagination metadata. The nested
pagination object carries the exact server-issued scan_id, scan_generation,
page_seq and page_attempt. The matching command result also carries that echo.
Core advances order_offset by order_page_rows, so this field counts consumed
**raw slots**, including filtered balance/credit/empty-symbol slots, not just
emitted trades. MT4 reports zero deals. Required page fields are tested in the
production-source behavior suite. Background renews deferred/expired attempts
without advancing the cursor; permitted deferral reasons are
utc_policy_unresolved, utc_policy_scope_mismatch and journal_unavailable.

MT4's existing filter is server-local: TimeCurrent minus lookback_days,
compared with raw OrderOpenTime / OrderCloseTime. This is preserved, not replaced
with a UTC comparison across DST transitions. The first verified page freezes
that broker-clock cutoff, initial flag, clamped page size and complete raw
inventory. A supplied UTC from_timestamp_ms does not replace the legacy MT4
local filter. The response serializes the frozen local cutoff through the
verified policy; initial retains its zero sentinel. Server-issued incremental
commands can omit cursor fields; initial commands include them. New scan page 0
can carry a previous inventory's total when resuming a saved cursor; a cursor
past this inventory's end is rejected, never clamped forward or silently reset.

## Freeze and durability

- The inventory is keyed by scoped scan id/generation, checksum-framed and
  atomically rewritten, then reused across pages, attempts and process restarts.
  A second complete observation detects changed slots even when counts match.
- Slots are stably sorted by unique ticket, not terminal history-tab position.
  Duplicate tickets, failed selection, allocation/size bounds, or a changed
  observation refuse publication. The newest eight inventory files are retained.
  A later page whose inventory is absent is deferred, never re-frozen mid-scan.
- The scan records policy version/digest. New pages cannot mix a changed policy
  into that inventory. Already prepared page bytes win over a changed policy,
  changed clock, or changed live terminal inventory.
- Every emitted nonzero row time and cutoff is converted with the matching
  verified policy. Zero row times stay empty strings. The whole-inventory minimum
  is computed over converted close-or-open candidates, not by converting a raw
  wall-clock minimum. Missing both candidate times or unresolved required fields
  withhold the entire page; no partial page or reconciliation is enqueued.
- DurableEnqueue prepares the exact event before the successful command result
  is stored. Recovery finishes a prepared event before checking policy/expiry.
  The seen store returns an answered command's original result byte for byte.
  Expired commands still echo expired; malformed/legacy scan identity retains
  the existing durable hold. Storage uncertainty fail-stops rather than claiming
  an empty page or a successful result.

## Package content binding

Format v1 is printable ASCII with one LF after every line, including the last:

    finatic-mt4-utc-policy/v1
    server=<exact server>
    account=<canonical decimal>
    connector=<exact connector>
    version=<version>
    provenance=<provenance>
    evidence_date=<date>
    period=<start_utc_s>,<end_utc_s>,<offset_s>

One period line per period in ascending UTC order. Text fields are nonempty
printable ASCII, at most 256 characters; line injection and non-ASCII fail closed.
The declared digest is lowercase SHA-256 of those exact bytes (not UTF-16 state
journal framing). The synthetic-only installer checks the canonical digest before
trusting a package. There is deliberately no production runtime installer.

tests/fixtures/mt4_utc_policy_synthetic.json includes independent canonical bytes
and declared digest. Python hashlib verifies those bytes against the production
MQL serializer executed with a real SHA-256 native shim. Wrong digest, changed
content, invalid text and native hash failure all reject the package.

## Verification

- Full uv run poe ci-fast: **315 passed, 5 skipped**, plus lint, typecheck,
  Python syntax and formatting. MT5 and shared-helper tests remain green;
  no MT5/shared-core source changed in this delta.
- Production MQL is compiled into the fake-MQL C++ harness with array syntax
  adapted, not replaced with a parallel business-logic model. New cases exercise
  multi-page slot progression, restart, changed live inventory, same-count races,
  DST gap/fold/coverage failures, UTC-vs-wall minima, zero sentinels, changed
  policy, prepared-page/result-write interruption, immutable partition,
  corruption, empty inventory, late missing inventory, and byte-identical
  redelivery after policy/clock/inventory changes.
- Nine mutation controls demonstrate guard sensitivity: emitted-row cursor
  counts, lost sort, missing echo, mixed policy, late re-freeze, partial-page
  emission, unbound package digest, lost durable original-answer paths, and
  mutable page partition. The original deferred-result fence tests also remain.
- MetaEditor 4, compiler file version 5.0.0.2425: **0 errors, 0 warnings**;
  fresh validation-only FinaticMT4SyncEA.ex4, **358696 bytes**. Compilation used
  a disposable VM overlay with both terminal executables disabled offline and
  QEMU outbound networking restricted. The base VM image was not modified.
  The VM clock was ahead of the host; its recorded start was
  2026-12-04T23:45:12.2084334Z. This timestamp is not broker-policy evidence.

SHA-256 bindings (source bytes copied to the compiler were checked against the
checkout after retrieval):

| Artifact | SHA-256 |
|---|---|
| FinaticMT4SyncEA.mq4 | 79a6f9bd69ee6ae2f8fe0e9c70e4ea62a9667438a6b4ed970edbf6cf684d603a |
| FinaticDeferredHistory.mqh | 9537c4ab9d71a2d866eb2fed12710896235c817308be4f98e8eb8e626219e6f5 |
| FinaticVerifiedPolicy.mqh | 77694fb99c2e2570ff33bcd95d6013e6a906b74c233805dbaf7e9a8b9854cbdc |
| FinaticDurableTransport.mqh | 9e64913bc1694fb10a1af2297e6dda2989a2372919367e876474e1555457bf87 |
| FinaticMt4Obligations.mqh | a0030a34461ed857bbb863a297b3fbf7484c0aa4984c57a6d7ab6adf1efbd48a |
| FinaticSyncCore.mqh | 1b2d4e67bb9a11691208f50939ce1b74ebb28662cae9a7c7feb1441e899cead1 |
| FinaticUtcPolicy.mqh | 7554f6a6daed86f295cc6293866a93c9e33a10cb8e92ccf97effbe129ee0b2eb |
| MetaEditor executable | 0594bac3d56116246bf82094b529e925b9c171b011e5f7dcc5d1966aebb4ee11 |
| Validation-only FinaticMT4SyncEA.ex4 | 3146eb1c63637f374bd43ae52acb7a6ea6ead64dbcf8a25e6425017b0dd3b60c |

The validation binary is not a release or an activation artifact. Provider
allowlisting, actual-terminal acceptance and release gates remain with the
parent workstream. Independent exact-head Engineering Lead review is required
before this child can be considered done.
