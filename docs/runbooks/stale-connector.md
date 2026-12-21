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

## Expired order commands (EA 1.0.14+)

A terminal that was offline longer than a command's 90-second deadline answers it `command expired`
(`accepted:false`) instead of trading at the then-current price. This is expected after an outage;
the caller already received a failure. Do not requeue such an order. EAs before 1.0.14 do not check
the deadline; Core and Background also drop expired commands before delivery.
