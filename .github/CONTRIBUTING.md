# Contributing

## Who this repository is for

**Finatic MT Connector** is a **public reference** for the customer-hosted MetaTrader push protocol, signing rules, and EA source layout. It exists so integrators and auditors can inspect contracts and verify release checksums.

This is **not** an open-contribution application repository. **We do not accept unsolicited pull requests** from the community. Changes land through Finatic engineering workflows.

## If you are a Finatic engineer

Use the same issue hygiene as other Finatic backend repositories:

| Template | Use when |
|----------|----------|
| **Bug** | Regressions, broken protocol behavior, bad release artifacts |
| **Task** | Refactors, CI, docs, runbook updates |
| **Feature** | New protocol fields, EA capabilities (with product sign-off) |

Every issue should include **Problem / Why**, **Scope and Out of Scope**, **Acceptance Criteria**, and a **Verification Plan**.

Run quality checks before opening a PR:

```bash
uv sync
uv run poe ci-fast
```

EA binaries (`.ex4` / `.ex5`) are built on **Finatic-controlled** Windows runners or the documented local release script — not from arbitrary forks.

## If you are a customer or partner

- **Do not deploy** Finatic cloud infrastructure from this repo. You run the **EA on your MetaTrader terminal** and point it at Finatic ingest URLs from Finatic Connect.
- Install EA builds from **[GitHub Releases](https://github.com/FinaticORG/FinaticMTConnector/releases)** and verify `checksums.sha256`.
- Product documentation: Finatic Connect and the MetaTrader integration guide in Finatic Docs.
- Security concerns: see [SECURITY.md](../SECURITY.md).

## Questions and support

Use your Finatic support or partner channel for integration help. GitHub Issues on this repo are for **Finatic-tracked engineering work**, not general trading or terminal support.

## Sources of truth

The EA version has one owner: `version` in `pyproject.toml`. CI checks that the `.mq4` / `.mq5` markers and the Python reference match it (`tests/release/test_ea_release_contract.py`) and that a release tag matches it. Bump the version there and nowhere else.

The signing and envelope rules in this repository are the contract that Finatic's ingest endpoint verifies; change them here first.

## How we work here

- **Where docs live:** `README.md` (customers and engineers), `docs/ARCHITECTURE.md` (overview, data flow, hosted vs customer EA, release), `docs/index.md` (index of charter, runtime specs and runbooks). Cross-repo truths (service ownership, credentials, flags) are in the cross-repo sources-of-truth map (workspace file `knowledgebase/arch-review/SOURCES_OF_TRUTH.md`, not in this repo).
- **Who owns what:** protocol and EA behavior are specified in `docs/ea-charter.md` and `docs/specs/`; the receiving side is FinaticBackground (`src/webhooks/connectors/mt/`) and FinaticAPI (`mt_connector_service`). Change both sides together.
- **Reuse before writing new:** signing and the signable body live in `src/finatic_mt_connector/security/signing.py` and `contracts/envelope.py`; the EA customer, no-DLL and hosted builds share one source (`*Hosted.*` only wraps `MT*ConnectorEA.*`). Do not fork signing logic or add a fourth build.
- **Docs rule:** a PR that changes behavior, config or inputs, endpoints, schemas or service-to-service auth updates the matching doc in the same PR (PR template line: "Docs updated, or not needed because").
