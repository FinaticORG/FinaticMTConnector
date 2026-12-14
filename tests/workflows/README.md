# Dependency workflow offline regressions

Run from the repository root (Python standard library only):

    python3 -m unittest discover -s tests/workflows -p 'test_*.py' -v

The workflow keeps the existing workflow name, Dependabot job identity, trigger
and concurrency group, but has only contents:read. The Dependabot job has no
actions, checkout, token environment, verdict parser, or merge command. It emits
a literal notice. A separate read-only job runs these tests on every PR; checkout
does not persist credentials. Existing product required checks are unchanged.

The harness reads the actual workflow, admits only its exact reviewed YAML
skeleton and literal printf statements, and executes that extracted bash body
with a fresh environment. This is intentionally NOT a general YAML/Actions
interpreter: new keys, permissions, actions, env, expressions or executable
statements fail closed. Any workflow restructuring requires contract review.

Six synthetic event fixtures cover queued synchronize/rebase after an explicit
auto-merge disable, missing review, old-head review, red checks, pending checks,
and current-head ACCEPT with green checks. Each exercises the same real script,
asserts no external command and no PR-state mutation, and preserves the owner
merge notice. Review/check fields are deliberately NOT parsed by the workflow:
removing its entire merge capability makes its behavior invariant to those
states. They are not evidence of a new eligibility algorithm.

The accepted-green case still does not auto-merge. The existing release owner
uses independent exact-head ACCEPT/PASS, live required checks and a SHA-pinned
merge outside this workflow, followed by actual merged-head verification. A
read-only workflow token does not reduce that owner's separate authority or
change repository rules, required approvals (0), or required checks. These
offline tests do not claim to execute or prove a live owner merge.

The exact original workflow is retained only as a non-executable fixture outside
.github/workflows. Source validation must reject it. Its original merge command
is also run against a synthetic example.invalid URL with an offline gh sentinel,
proving the negative control reaches the command boundary. No inherited token,
GitHub request, dependency PR rebase, or live race reproduction is involved.

To demonstrate the suite fails against pre-fix source:

    WORKFLOW_UNDER_TEST=tests/workflows/fixtures/dependabot-auto-merge.before.yml python3 -m unittest discover -s tests/workflows -p 'test_*.py' -v

Expect a nonzero result from the read-only source and execution contracts.

Already queued runs using old workflow bytes are not repaired retroactively.
Before releasing dependency rebases, the release owner must confirm repaired
source is effective and inspect old queued/running workflow exposure. Cancel
specific live pre-fix runs if necessary through normal authorized operations;
do not weaken rulesets, change broad repository settings, or merge backlog PRs
as part of this repair. A one-time auto-merge disable is not durable containment.

## Required product CI

The quality job in ci.yml always performs checkout, tool setup, dependency sync
and ci-fast, including Dependabot and same-repository chore(release) PRs. Its
required check name is still "Lint, typecheck, tests". It uses pull_request with
contents:read, no secrets, and checkout credentials are not persisted.

The standard-library product CI tests evaluate the actual historical step
conditions for dependency, ordinary, release-title, fork and dispatch contexts.
The original ci.before.yml fixture reproduces the dependency/release skips; the
current source selects all five product steps. An exact source-shape contract
also rejects job-level skips or new execution/permission surfaces, while
injected false conditions prove every step's skip is detected. This is offline
selection proof, not execution of Actions or product checks. Hosted job steps
and their logs must independently show setup, sync and ci-fast actually ran.
Previously skipped historical runs remain skipped; these tests do not repair them.
