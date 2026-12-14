# Runbook: Signature Failures

- Trigger: repeated `MT_CONNECTOR_SIGNATURE_INVALID`.
- Triage: verify the installed `.ex4` / `.ex5` checksum against its immutable release, confirm the displayed EA version matches the release source, then verify sigver, exact transmitted body, terminal clock, connector ID, and active secret version.
- `connector_version` is part of the canonical signed body for current
  releases. Compare it only after the server has validated the signature; a
  changed value changes the HMAC input. Missing version telemetry is expected
  from legacy envelopes and is not itself a signature or authorization
  failure.
- Confirm the release used the expected `SignEnvelopes=true` (`FinaticSignEnvelopes` before v1.0.5) default and that the terminal WebRequest allowlist contains the exact ingest scheme and host.
- Mitigation: restore the prior immutable release if the new artifact is suspect. Rotate a secret only after proving a credential mismatch; do not disable signature enforcement or print the secret.
- Sequence note: a sequence 409 retry is rebuilt and signed with a fresh
  timestamp. Never treat `MT_CONNECTOR_SIGNATURE_INVALID` as a sequence error,
  and never log the signature, secret, or full connector ID while diagnosing.
  Do not log the full signed body or customer payload merely to capture the
  version. Wrong-typed or nested lookalike recovery fields are ignored without
  retry.

- Sync-preview journal_append_blocked is a local persistence failure, not a
  signature error. Follow stale-connector recovery; never change keys, signing,
  epoch, or sequence to clear it. Diagnostics contain event/reason only, no
  filenames, payloads, or credentials. HMAC and timestamp rules are unchanged.

- journal_rewrite_blocked and startup INIT_FAILED also indicate storage failure.
  Do not retry broker commands or alter signing to bypass this stop.

The [verified UTC primitive checkpoint](../mt4-utc-policy.md) has synthetic arithmetic tests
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
whole-snapshot withholding. See [integration boundaries](../mt4-durable-recovery.md).
History emission remains held on a concrete scan-identity/expiry-renewal contract
prerequisite. No production UTC periods, native runtime acceptance or release is
asserted. Preserve scoped state and unresolved command fences; never bypass this
hold by deleting journals, resetting epochs, changing credentials or guessing UTC.
