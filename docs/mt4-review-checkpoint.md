# Sync preview review-repair checkpoint (2026-12-03)

> Historical checkpoint. For the later scan-page implementation, synthetic package
> digest checks and current compile/test proof, see [MT4 history pages](mt4-history-pages.md).
> Production policy activation and actual-terminal acceptance are still separate gates.

This is a partial implementation checkpoint, not overall acceptance or a release.
The existing MT4 timestamp/fill findings remain unresolved until the UTC primitive
is integrated with durable fill obligations and verified policy provisioning.

## Shared transport changes

Checked journal appends/rewrites now propagate failures through the outbox,
results, seen-command state, response loop and startup. A broker call requires
successful P persistence first. Failed S or result writes stop processing before
another command. Acknowledgment/compaction state is published in memory only
after successful replacement. Torn tails stop the stream; they are not silently
truncated. Both core copies remain byte-identical. Both OnInit entrypoints reject
storage failure before starting timers. Legacy release sources are unchanged.

## Validation

- Full local `uv run poe ci-fast`: 182 passed, 5 skipped; lint, typecheck,
  syntax and formatting passed.
- Actual production journal/command functions extracted into a C++ synthetic
  filesystem harness: 36 behavioral cases; reviewed-core falsification reported
  29 assertion failures and 7 positive controls. JSON parsing/broker effects are
  fixture boundaries, not real terminal execution.
- UTC primitive: 29 behavioral cases; removing verified-coverage enforcement
  makes four negative cases fail. Test periods are synthetic, not broker policy.
- Actual MetaEditor 4 and 5 compiled the full candidate Sync EAs: both 0 errors,
  0 warnings. Initial MT4 compile found three duplicate loop-variable declarations;
  renamed memory-publication loop indices and added a source-contract regression.
- The UTC primitive separately compiled as an MQL4 script: 0 errors, 0 warnings.
- Compiler VM outbound networking disabled; no terminal/trade/ingest acceptance
  performed. Compiler output is not a supported release artifact.

Source SHA-256 bindings:

| File | SHA-256 |
|---|---|
| MT4 Sync EA | 2fac88fa36f8372c8c11e9a564a8a723e92fcec98127cd52b129f0d2dd4068bb |
| MT5 Sync EA | 6c7797be69d124a367a9dd3f8f9b3467ed0a214bf5163c3a54d84ae5a1b77667 |
| Both shared core copies | 24b15c923cecccdea0febcd5299ccf9304e7da6a5bc8683f2624e4944e86a4b7 |

Validation-only binary SHA-256:
MT4 `61ff4c71a0b2f6aaea5667519a26a94b653a51e958d7b974398f33c26ed19e51`;
MT5 `545287e2df14ad4a548010d43e3f155922bf32b477c971f1a7dfd5312a8c14ab`.

## Remaining work and limits

Native flush/close provide no success receipt. These tests do not establish
power-loss durability, concurrent-writer exclusion, or full semantic journal
corruption detection. The existing seen-store retention and missing-file identity
behavior need evaluation with the durable-obligation design. No command already
executed before result-storage failure can be rolled back.

The mechanical UTC header is not yet used by EA serialization. No verified broker
offset interval exists in the provider evidence, so no production/demo policy
period is supplied. Do not infer one from current quote time, host timezone or an
isolated GMT+2 observation. See [policy checkpoint](mt4-utc-policy.md).

Remaining implementation: scoped immutable policy provisioning, durable observed /
prepared / committed / ACKed fill obligations, event-date conversion across all
rows and metadata, whole-page/snapshot fail-closed handling and recovery tests.
Remaining acceptance: independent exact-head and financial-data safety review,
MT4/MT5 actual interrupted-command proof, fill/close persistence, result ACKs,
ingest-outage replay and independent QA. A manually injected P marker is not
actual interrupted-command acceptance. The separate Core sparse-ACK metadata
defect is not fixed by this checkpoint.
