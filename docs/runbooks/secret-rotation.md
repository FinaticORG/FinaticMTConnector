# Runbook: Secret Rotation

- Trigger: routine rotation or suspected secret leak.
- Triage: confirm connector `secret_version` and overlap window.
- After a request signature validates, record the optional
  `connector_version` alongside the secret-version transition to distinguish
  immutable release cohorts. The connector version is provenance only: it does
  not select a secret, authorize the request, or replace checksum verification,
  and legacy envelopes may omit it.
- Mitigation: issue new secret, reconfigure EA, invalidate stale sessions.
- Sequence state is scoped to connector ID, not secret version. After rotation,
  confirm the same connector resumes from its persisted next sequence. A new
  connector ID starts separate state and can converge only through the bounded
  server-directed 409 recovery.
- If the stored next sequence is at the platform ceiling, rotation alone does
  not reset it; reprovision the connector identity rather than reusing a value.
- Do not log the connector secret, HMAC, full signed body, or customer payload
  when correlating release and rotation telemetry.

- The sync-preview journal fail-stop is independent of secrets. Rotation neither
  repairs an incomplete UTF-16 tail nor clears the running latch. Preserve the
  existing connector epoch/sequence and journals through rotation; use the
  stale-connector reconciliation procedure before restarting. Do not reprovision
  a connector merely to bypass an append failure.

- Both sync EAs now reject initialization before timer registration on storage
  failure. Rotation is not a substitute for verifying the surviving P/S/result
  records and resolving an indeterminate broker outcome.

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
