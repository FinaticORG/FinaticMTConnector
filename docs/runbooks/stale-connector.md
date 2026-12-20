# Runbook: Stale Connector

- Trigger: connector heartbeat missing beyond expected interval.
- Triage: verify connector state, last heartbeat, and sequence progression.
- After signature validation, compare the optional `connector_version`
  telemetry with the immutable release and checksum expected for that terminal.
  Absence identifies a legacy envelope; a value identifies the signed release
  claim, but neither condition grants authorization or proves artifact integrity
  by itself.
- Mitigation: request snapshot bootstrap and confirm heartbeat recovery.
- Sequence recovery: confirm a single redacted `sequence recovery` diagnostic
  is followed by 2xx progression. Repeated recovery warnings can indicate that
  the same connector configuration is active in another terminal.
- A `sequence exhausted` diagnostic means the EA stopped before sending rather
  than wrapping or reusing a sequence. Reprovision the connector; do not clear
  persisted state to force traffic through.
- Keep diagnostics to the validated semantic version and bounded operational
  fields. Do not log the signed body, connector secret, signature, or customer
  payload while investigating stale traffic.

## Sync-preview journal fail-stop

A structured journal_append_blocked event (unverified_tail, write_count, or
startup_tail) stops subsequent sync ticks, appends, and journal rewrites for the
EA lifetime. No automatic truncation, epoch reset, or sequence reset occurs.
Open/append-seek failures also latch the stop: no later command in the same
response may run after a persistence failure. Tail/read/open/size failures fail
closed as well. journal_rewrite_blocked means a temporary write or replacement
failed; preserve the .tmp evidence alongside the original journals.

Recovery: stop the EA and ensure there is only one writer. Preserve private copies
of .outbox, .results, and .seen; reconcile complete records, the uncertain tail,
and server acknowledgments with the connector owner before any repair. Retain
complete records and the existing epoch/sequence identity. Do not simply delete
the journals, append a newline, or truncate an uncertain event to resume traffic.
Restore a reviewed consistent journal (UTF-16 even byte length, final |# plus
CRLF) or resolve the read/access failure, then restart the EA. The in-memory latch
is never cleared while running; startup revalidates all three tails before loaders
can discard partial records. A zero-byte failed append may leave a valid old prefix;
restart can load that prefix, but recovery of the refused event remains its caller's
responsibility. An empty/missing journal retains the existing fresh-state behavior.

Both OnInit entrypoints now return INIT_FAILED before enabling timers when
initialization cannot verify/load/initialize storage. P markers must append
successfully before command dispatch; S and result memory publication follows
successful append. A failed S retains P; a failed result append retains durable S
for re-reporting after recovery, without re-executing the broker command. Result
and outbox acknowledgments and seen-store compaction publish memory changes only
after the replacement succeeds. All rewrite records use checked UTF-16 byte
counts, and failed temporary writes never replace the original journal.

FileFlush still has no return receipt. An already-executed broker command is not
rolled back by later storage failure; durable P permits indeterminate reconciliation.
Durable MT4 fill obligations and atomic obligation/outbox completion remain pending.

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

## Expired order commands (EA 1.0.14+)

A terminal that was offline longer than a command's 90-second deadline answers it `command expired`
(`accepted:false`) instead of trading at the then-current price. This is expected after an outage;
the caller already received a failure. Do not requeue such an order. EAs before 1.0.14 do not check
the deadline; Core and Background also drop expired commands before delivery.
