# Windows EA installer candidate: engineering validation only

**Not yet customer-accepted or published as a supported installer.** Real terminal
load acceptance and independent exact-head safety review remain release gates.
This candidate targets Windows PowerShell 5.1 and PowerShell 7 on local NTFS.
No Wine, macOS or Linux support is claimed. Do not run this on a user terminal
as part of an offline implementation/review task.

## Explicit selection

Use both files from the same reviewed installer revision in scripts/install/.
Do not execute scripts piped from the internet. No admin rights are requested;
do not bypass your execution policy, security controls or signature enforcement.
An enterprise script-signing policy may require your normal signed distribution.

Before a separately authorized installation, use MetaTrader **File > Open Data
Folder** to record the exact data directory of one MT4 or MT5 terminal. Close
**all** MetaTrader terminals, disable any terminal auto-restart outside this script,
and keep them closed until verification is finished. The installer cannot prevent
another application or a user from starting a terminal during a filesystem update.
Use an exclusively controlled, non-shared directory: same-user/admin hostile
filesystem mutation is not a containment boundary this installer can enforce.

The selected root must already contain exactly the selected platform tree:
MQL4/Experts for MT4, or MQL5/Experts for MT5. Both trees, missing directories,
UNC/network drives, reparse points/junctions (including ancestors), and occupied
targets are refused rather than guessed. No discovery or prefix sweep occurs.

Example candidate invocation for a fresh MT4 install (after authorization):

~~~powershell
powershell -NoProfile -File .\scripts\install\install-ea.ps1 -ReleaseTag v1.0.5 -Platform MT4 -TerminalDataDirectory 'C:\YOUR_EXPLICIT_DATA_ROOT' -TerminalStopped
~~~

For MT5 select MT5 and its own data root. The only installed asset is the selected
MT4ConnectorEA.ex4 or MT5ConnectorEA.ex5, never the
source. Sources and evidence are validated in private staging then removed. Existing
sources in Experts are not replaced: do not compile a stale source over the binary.
No credentials, broker accounts, inputs, charts, profiles, WebRequest allowlists,
auto-trading settings, outbox, sequence or journal data are read or edited. No
terminal is launched, stopped, attached, traded or configured by this script.

## One-time move from v1.0.4

The neutral installer accepts v1.0.5 and later bundles only. It does not identify,
remove or update the old-named EA. Stop all terminals, record the old input values,
remove the old EA from every chart, and move its executable and source outside the
terminal data directory. Install the neutral EA as a fresh install (omit
-InstalledReleaseTag), re-enter the same values using input names without the
old vendor prefix, and attach only once per account. Do not run old and new EAs
together. Saved old input presets do not map automatically to the renamed inputs.
The same connector ID retains its existing replay-sequence namespace. For rollback,
stop terminals, detach and move out the new EA, and restore the retained v1.0.4
release and settings manually. Never attach both versions.

## Trader-visible WebRequest host

IngestUrl has no default. Use the exact HTTPS ingress URL supplied by the deployment
administrator, with the existing connector route and signing contract unchanged.
Recommended neutral host: ingest.<client-owned-domain>, provisioned and verified
by the domain owner. A neutral company-controlled domain is the alternative.
DNS, TLS certificate coverage, ingress routing and signed-ingest smoke verification
are deployment work, not provided by this EA change. Do not invent a domain or
claim the endpoint is fully white-label before that work is verified. The installer
does not change the terminal WebRequest allow-list or weaken signature enforcement.

## Updating and intentional rollback (v1.0.5 and later)

Name the release already installed with -InstalledReleaseTag. Both old and new
bundles must be available from the canonical GitHub release, and the old binary
must match the old manifest. An unknown/manual binary is refused. Keep all terminals
stopped, preserve that binary and its existing configuration, and ask Engineering
to identify its origin and plan a separately authorized manual migration. Do not
invent an installed version or use the installer to bypass this refusal.

~~~powershell
.\scripts\install\install-ea.ps1 -ReleaseTag v1.0.6 -InstalledReleaseTag v1.0.5 -Platform MT4 -TerminalDataDirectory 'C:\YOUR_EXPLICIT_DATA_ROOT' -TerminalStopped
~~~

A repeat with the same published binary hash reports noop, with no backup or binary
rewrite. An older release requires **-AllowDowngrade** plus the current installed tag.
To roll back deliberately, install the chosen prior published tag with that switch;
it undergoes the same validation. No offline/local-binary override exists.

Successful updates retain only the previous verified EA binary as a uniquely named
.connector-backup-*.ex4/.ex5 in Experts. These are recovery copies, not automatically
attached EAs. Do not rename or attach a backup. For an intact verified target,
intentional rollback uses the published-tag invocation above; for a missing target
or failed restoration, follow the Engineering recovery routing below.
Backups are never overwritten or deleted by later runs. The new binary is flushed
and hashed in the same directory before atomic File.Replace (update) or File.Move
(first install); no copy-over fallback is used. Post-replacement verification
failure attempts atomic restoration of the verified previous binary.

## Output, trust and failure recovery

Success exits 0 and emits only action (installed/updated/noop), version, platform
and SHA256 in JSON. Failure exits 1 and emits a fixed, non-secret message. Parameter
binding errors are PowerShell's own errors. Keep the terminal stopped after any
failure until hashes are checked. A failure is **not proof that rollback succeeded**
if the filesystem itself prevented recovery; retain every backup for inspection.

The installer downloads only allowlisted files by their release download URLs and checks
all ten manifest entries, source semantic versions, and the provenance tag and commit. It
makes no GitHub API call (the anonymous limit of 60 an hour per address would stop traders
behind a shared IP): the release build writes its own tag and commit into
`installer-core.ps1` and `setup-connector.sh` (`scripts/release/update_file_stamp.ps1`),
and the provenance commit of that tag must equal it. Naming another tag skips only that
commit comparison. Checksums detect corruption; the manifest,
provenance and tag all share GitHub/repository trust. They are **not** an independent
signature, protection from a compromised publisher, or a stronger trust root.
It follows GitHub's HTTPS asset-CDN redirects and does not collect a GitHub token.
Private/unreachable releases fail closed; no alternate download mirror exists.

If a download, validation or pre-replacement write fails, existing EA bytes stay
untouched. After any interrupted/killed/power-loss run, inspect the target hash
and any .connector-backup-* against the original release manifest before retrying or
reattaching. The .connector-install.lock serializes installers and fails closed if
left by a crashed process. Remove a stale lock only after confirming no installer
or terminal is running; never remove another process's live lock. Remove a leftover
.connector-incoming-* only after preserving/validating the target and backup. Do not
remove backup files as part of failure recovery.

If the target is missing, do not retry the installer or rename/attach a backup.
Keep all terminals stopped, preserve the target location and every backup, and ask
Engineering to validate the prior release hash and perform controlled manual
recovery under separate authorization. Do not select a backup by timestamp. The
ordinary downgrade invocation is not missing-target recovery: it expects an
existing target matching the named installed release. Route an unverified backup
or failed restoration to Engineering in the same way; do not retry until the
recovery owner has verified the resulting target and permits the next step.
No transaction claims are made for loss of power, hostile same-user mutation, or
filesystem failure that prevents both replacement and recovery.

After success, independently hash the installed file against the release manifest,
then open the selected terminal and manually reattach/refresh the EA as appropriate.
Preserve existing signing settings. No trade is needed for installer acceptance.

## Acceptance ledger and release gates

Automated fixture CI runs the real entrypoint with mocked network/process/hash
boundaries on Windows NTFS under Windows PowerShell 5.1 and hosted PowerShell 7.
Fixtures cover MT4/MT5 install/noop/update/downgrade, old-binary retention on failure,
manifest/provenance and target refusals, junction rejection, and unrelated-byte
preservation. Supplemental Linux PowerShell tests exercise core logic with host
and private-stage boundaries replaced; **they do not prove Windows or Wine support**.
Tests use synthetic binaries and temporary fake terminal trees, no broker/network.

Each shell runs both platforms: seven injected boundary failures, fifteen malformed
release cases and eight target/selection refusals per platform. Each negative case
has a paired successful baseline: noop for release/selection validation, and a
verified successful update on a byte-identical cloned tree for injected failures.
Test-only stderr receipts identify the actual
throwing script/guard line, selected injection-hit count, process/download/hash
counters, and (for post-replacement recovery) the new target and old backup hashes
observed before the one-time bad verification result. Python asserts exit 1, no
success JSON, exact guard identity, retained bytes and unrelated-file snapshots.
The customer entrypoint and its fixed error output have no diagnostic hooks.

Separate oracle-sensitivity checks deliberately substitute an unrelated early
failure for each negative result and require that the real test rejects it. These
are assertion controls, not additional PowerShell executions. Other controls
reject wrong guard locations, absent injection hits and success output on failure.
A green fixture run is neither whole-host network isolation nor live-terminal,
publisher-compromise, power-loss or filesystem-recovery-failure acceptance.

Before publishing a Windows support claim, Bug Triage/release owner must obtain
separate authorization for a controlled stopped terminal, then record for each
MT4/MT5 and shell: OS/shell versions, installer head, selected published tag and
commit, release/installed SHA256, exit/action outcomes, real terminal load of that
exact binary, repeat no-op, update and rollback outcomes, and unrelated-file hashes.
Use real-terminal-release-e2e.md for existing release controls; do not weaken them.
This implementation task does not supply that installation authorization.

Engineering Lead retains review/release/finalization authority. Independent safety
review must bind ACCEPT/PASS to the exact PR head and required checks must be green.
Windows acceptance precedes any Wine wrapper. Mac/Linux remain on the same canonical
scope, requiring explicit Wine prefix and terminal selection plus real per-OS
install/update/rollback acceptance before any claim. No MQL5 Market distribution.
