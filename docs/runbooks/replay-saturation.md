# Runbook: Replay Saturation

- Trigger: replay requests exceed policy window or high replay frequency.
- Triage: inspect sequence gap metrics and connector offline duration.
- Correlate replay pressure with the optional `connector_version` only after
  signature validation. The authenticated semantic version can distinguish
  release cohorts, but it must not authorize replay, relax sequence policy, or
  cause legacy envelopes without the field to be rejected.
- Mitigation: enforce snapshot bootstrap and clear replay backlog.
- Recovery boundary: only an exact `MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER` 409
  with direct, correctly typed `error.code` and
  `error.details.expected_sequence` members may reseed the client. The expected
  value must leave a reloadable persisted successor, and the original payload
  is retried once. A second 409 remains a failure and must not create an
  in-call retry loop.
- Record only bounded version/sequence diagnostics. Never log secrets,
  signatures, or the full customer payload during replay triage.

- Sync-preview failed appends do not advance next sequence or publish an in-memory
  outbox event. Short/zero writes latch the journal fail-stop; later appends and
  rewrites cannot concatenate onto or erase the uncertain tail. Subsequent sync
  ticks stop until operator reconciliation and restart (see stale-connector).
  Do not clear this backlog by deleting journals. Capacity refusal behavior is
  unchanged. This is not exactly-once fill delivery or a durable obligation queue.

- Checked temporary rewrite/replacement now precedes acknowledgment or compaction
  publication. A failed rewrite retains the old in-memory and on-disk records.
  The current response stops before further commands. P must persist before
  dispatch; failed S/results writes must be reconciled, not retraded.

The [verified UTC primitive checkpoint](../mt4-utc-policy.md) has synthetic arithmetic tests
but is not wired into the EA yet. No broker offset coverage is asserted; do not
change secrets, replay events, or relax signature checks to supply missing time evidence.
