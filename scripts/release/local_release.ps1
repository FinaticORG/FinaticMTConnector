param(
  [string]$MT4MetaEditorPath = "",
  [string]$MT5MetaEditorPath = "",
  [switch]$Publish
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "native_command_guards.ps1")

function Get-ProjectVersion {
  param([string]$PyprojectPath)

  $versionLine = Get-Content $PyprojectPath |
    Where-Object { $_ -match '^version = "([0-9]+\.[0-9]+\.[0-9]+)"$' } |
    Select-Object -First 1
  if (-not $versionLine) {
    throw "Unable to resolve the semantic version from pyproject.toml."
  }
  return [regex]::Match($versionLine, '"([0-9]+\.[0-9]+\.[0-9]+)"').Groups[1].Value
}

function Assert-EaVersionMarkers {
  param([string]$SourcePath, [string]$VersionValue, [string]$Platform)

  $sourceText = Get-Content $SourcePath -Raw
  $versionParts = $VersionValue.Split('.')
  $propertyVersion = ("{0}.{1:D2}" -f $versionParts[0], ([int]$versionParts[1] * 100 + [int]$versionParts[2]))
  if ($sourceText -notmatch [regex]::Escape("#property version   `"$propertyVersion`"")) {
    throw "$Platform #property version does not match $VersionValue."
  }
  $displayMarker = "$Platform Connector v$VersionValue"
  if (($sourceText.Split($displayMarker).Count - 1) -lt 2) {
    throw "$Platform description/startup version does not match $VersionValue."
  }
  $signedBodyMarker = "#define CONNECTOR_VERSION `"$VersionValue`""
  if (($sourceText.Split($signedBodyMarker).Count - 1) -ne 1) {
    throw "$Platform signed connector version does not match $VersionValue."
  }
}

function Assert-MetaEditorCompileLog {
  param([string]$LogPath, [string]$Platform)

  if (-not (Test-Path $LogPath)) {
    throw "$Platform compilation did not produce a build log."
  }
  $logText = Get-Content $LogPath -Raw
  if ($logText -notmatch '(?i)0\s+error(?:s|\(s\))?,\s*0\s+warning(?:s|\(s\))?') {
    Get-Content $LogPath
    throw "$Platform compile log does not report 0 errors and 0 warnings."
  }
}

function Assert-ReleaseBundle {
  param([string]$DistDirectory, [string]$ReleaseTag, [string]$ReleaseCommit)

  . (Join-Path $PSScriptRoot "white_label_guards.ps1")
  Assert-WhiteLabelBundle -Directory $DistDirectory
  $assetNames = @(
    "MT4ConnectorEA.ex4"
    "MT5ConnectorEA.ex5"
    "MT4ConnectorEA.mq4"
    "MT5ConnectorEA.mq5"
    "MT4ConnectorEA.build.log"
    "MT5ConnectorEA.build.log"
    "MT4ConnectorEANoDLL.ex4"
    "MT5ConnectorEANoDLL.ex5"
    "MT4ConnectorEANoDLL.mq4"
    "MT5ConnectorEANoDLL.mq5"
    "MT4ConnectorEANoDLL.build.log"
    "MT5ConnectorEANoDLL.build.log"
    "build-provenance.txt"
    "release-notes.md"
    "install-ea.ps1"
    "installer-core.ps1"
    "setup-connector.ps1"
    "setup-connector.sh"
    "update-connector.cmd"
    "update-connector.sh"
  )
  $checksumPath = Join-Path $DistDirectory "checksums.sha256"
  if (-not (Test-Path $checksumPath)) {
    throw "Validated release bundle is missing checksums.sha256."
  }

  $expectedHashes = @{}
  foreach ($checksumLine in Get-Content $checksumPath) {
    if ($checksumLine -notmatch '^([0-9a-f]{64})  (.+)$') {
      throw "Invalid checksum manifest line: $checksumLine"
    }
    $expectedHashes[$Matches[2]] = $Matches[1]
  }
  foreach ($assetName in $assetNames) {
    $assetPath = Join-Path $DistDirectory $assetName
    if (-not (Test-Path $assetPath) -or (Get-Item $assetPath).Length -le 0) {
      throw "Validated release bundle is missing a non-empty $assetName."
    }
    $actualHash = (Get-FileHash $assetPath -Algorithm SHA256).Hash.ToLower()
    if ($expectedHashes[$assetName] -ne $actualHash) {
      throw "Checksum mismatch for validated release asset $assetName."
    }
  }

  $provenanceText = Get-Content (Join-Path $DistDirectory "build-provenance.txt") -Raw
  if ($provenanceText -notmatch "(?m)^release_tag=$([regex]::Escape($ReleaseTag))\r?$") {
    throw "Release provenance tag does not match $ReleaseTag."
  }
  if ($provenanceText -notmatch "(?m)^commit_sha=$([regex]::Escape($ReleaseCommit))\r?$") {
    throw "Release provenance commit does not match $ReleaseCommit."
  }
}

function Publish-ReleaseBundle {
  param([string]$DistDirectory, [string]$ReleaseTag)

  Assert-GitHubReleaseAbsent `
    -Repository "FinaticORG/FinaticMTConnector" `
    -ReleaseTag $ReleaseTag
  $releaseArguments = @(
    "release"
    "create"
    $ReleaseTag
    "$DistDirectory\MT4ConnectorEA.ex4"
    "$DistDirectory\MT5ConnectorEA.ex5"
    "$DistDirectory\MT4ConnectorEA.mq4"
    "$DistDirectory\MT5ConnectorEA.mq5"
    "$DistDirectory\MT4ConnectorEA.build.log"
    "$DistDirectory\MT5ConnectorEA.build.log"
    "$DistDirectory\MT4ConnectorEANoDLL.ex4"
    "$DistDirectory\MT5ConnectorEANoDLL.ex5"
    "$DistDirectory\MT4ConnectorEANoDLL.mq4"
    "$DistDirectory\MT5ConnectorEANoDLL.mq5"
    "$DistDirectory\MT4ConnectorEANoDLL.build.log"
    "$DistDirectory\MT5ConnectorEANoDLL.build.log"
    "$DistDirectory\build-provenance.txt"
    "$DistDirectory\checksums.sha256"
    "$DistDirectory\release-notes.md"
    "$DistDirectory\install-ea.ps1"
    "$DistDirectory\installer-core.ps1"
    "$DistDirectory\setup-connector.ps1"
    "$DistDirectory\setup-connector.sh"
    "$DistDirectory\update-connector.cmd"
    "$DistDirectory\update-connector.sh"
    "--repo"
    "FinaticORG/FinaticMTConnector"
    "--title"
    "MT Connector $ReleaseTag"
    "--notes-file"
    "$DistDirectory\release-notes.md"
  )
  Invoke-CheckedNativeCommand `
    -Command "gh" `
    -Arguments $releaseArguments `
    -FailureMessage "Unable to publish GitHub Release $ReleaseTag."
}

function Resolve-MetaEditorPath {
  param([string[]]$Candidates, [string]$Label, [string]$OverridePath)

  if ($OverridePath -and (Test-Path $OverridePath)) {
    return $OverridePath
  }

  foreach ($candidatePath in $Candidates) {
    if (Test-Path $candidatePath) {
      return $candidatePath
    }
  }

  $searchRoots = @(
    "C:\Program Files",
    "C:\Program Files (x86)",
    "$env:APPDATA\MetaQuotes",
    "$env:LOCALAPPDATA\Programs"
  ) | Where-Object { Test-Path $_ }

  $searchPattern = if ($Label -eq "MT4") { "metaeditor.exe" } else { "metaeditor64.exe" }

  foreach ($searchRoot in $searchRoots) {
    $discoveredPath = Get-ChildItem -Path $searchRoot -Recurse -Filter $searchPattern -ErrorAction SilentlyContinue |
      Select-Object -First 1 -ExpandProperty FullName
    if ($discoveredPath) {
      return $discoveredPath
    }
  }

  throw "Unable to locate MetaEditor for $Label. Check local MT installation."
}

function Assert-FreshCompiledBinary {
  param(
    [string]$ExpectedPath,
    [string]$Platform,
    [datetime]$CompileStartedAtUtc
  )

  if (-not (Test-Path $ExpectedPath)) {
    throw "$Platform compilation did not recreate its bound output: $ExpectedPath"
  }

  $compiledFile = Get-Item $ExpectedPath
  if ($compiledFile.Length -le 0 -or $compiledFile.LastWriteTimeUtc -lt $CompileStartedAtUtc) {
    throw "$Platform compilation did not produce a fresh non-empty bound output: $ExpectedPath"
  }
}

function Get-TerminalRootFromMetaEditor {
  param([string]$MetaEditorPath)
  return Split-Path -Parent $MetaEditorPath
}

function Resolve-ExpertsDirectoryPath {
  param(
    [string]$PlatformFolderName,
    [string]$TerminalRootPath
  )

  $candidatePaths = @(
    (Join-Path $TerminalRootPath "$PlatformFolderName\Experts"),
    "$env:APPDATA\MetaQuotes\Terminal",
    "$env:LOCALAPPDATA\MetaQuotes\Terminal"
  )

  $directExpertsPath = $candidatePaths[0]
  if (Test-Path $directExpertsPath) {
    return $directExpertsPath
  }

  $terminalDataRoots = $candidatePaths | Select-Object -Skip 1 | Where-Object { Test-Path $_ }
  foreach ($terminalDataRoot in $terminalDataRoots) {
    $resolvedExpertsPath = Get-ChildItem -Path $terminalDataRoot -Directory -ErrorAction SilentlyContinue |
      ForEach-Object { Join-Path $_.FullName "$PlatformFolderName\Experts" } |
      Where-Object { Test-Path $_ } |
      Select-Object -First 1
    if ($resolvedExpertsPath) {
      return $resolvedExpertsPath
    }
  }

  throw "$PlatformFolderName Experts folder not found. Checked terminal root and MetaQuotes data folders."
}

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")
Set-Location $repoRoot

$workingTreeChanges = Invoke-CheckedNativeOutput `
  -Command "git" `
  -Arguments @("status", "--porcelain") `
  -FailureMessage "Unable to inspect the release worktree."
if ($workingTreeChanges) {
  throw "Release builds require a clean immutable-tag worktree."
}

$projectVersion = Get-ProjectVersion -PyprojectPath (Join-Path $repoRoot "pyproject.toml")
$releaseTag = "v$projectVersion"
$releaseCommit = Invoke-CheckedNativeOutput `
  -Command "git" `
  -Arguments @("rev-parse", "HEAD") `
  -FailureMessage "Unable to resolve the release commit."
try {
  $tagCommit = Invoke-CheckedNativeOutput `
    -Command "git" `
    -Arguments @("rev-parse", "$releaseTag^{commit}") `
    -FailureMessage "Unable to resolve release tag $releaseTag."
} catch {
  throw "Release tag $releaseTag must exist and resolve to HEAD ($releaseCommit). $($_.Exception.Message)"
}
if ($tagCommit -ne $releaseCommit) {
  throw "Release tag $releaseTag must exist and resolve to HEAD ($releaseCommit)."
}
$distDirectory = Join-Path $repoRoot "dist\ea"

if ($Publish) {
  Assert-ReleaseBundle -DistDirectory $distDirectory -ReleaseTag $releaseTag -ReleaseCommit $releaseCommit
  Publish-ReleaseBundle -DistDirectory $distDirectory -ReleaseTag $releaseTag
  Write-Host "Validated release bundle published: $releaseTag"
  return
}

Write-Host "Building immutable release $releaseTag at $releaseCommit"
Invoke-CheckedNativeCommand `
  -Command "uv" `
  -Arguments @("run", "poe", "ci-fast") `
  -FailureMessage "Repository CI validation failed; release compilation is blocked."

$mt4EditorPath = Resolve-MetaEditorPath -Candidates @(
  "C:\Program Files\MetaTrader 4\metaeditor.exe",
  "C:\Program Files (x86)\MetaTrader 4\metaeditor.exe"
) -Label "MT4" -OverridePath $MT4MetaEditorPath

$mt5EditorPath = Resolve-MetaEditorPath -Candidates @(
  "C:\Program Files\MetaTrader 5\metaeditor64.exe",
  "C:\Program Files (x86)\MetaTrader 5\metaeditor64.exe"
) -Label "MT5" -OverridePath $MT5MetaEditorPath

New-Item -ItemType Directory -Path $distDirectory -Force | Out-Null

$mt4SourcePath = Join-Path $repoRoot "src\finatic_mt_connector\ea_reference\mt4\MT4ConnectorEA.mq4"
$mt5SourcePath = Join-Path $repoRoot "src\finatic_mt_connector\ea_reference\mt5\MT5ConnectorEA.mq5"
Assert-EaVersionMarkers -SourcePath $mt4SourcePath -VersionValue $projectVersion -Platform "MT4"
Assert-EaVersionMarkers -SourcePath $mt5SourcePath -VersionValue $projectVersion -Platform "MT5"
$pythonReferencePath = Join-Path $repoRoot "src\finatic_mt_connector\ea_reference\reference_connector_base.py"
$pythonReferenceText = Get-Content $pythonReferencePath -Raw
$pythonVersionMarker = "CONNECTOR_VERSION = `"$projectVersion`""
if (($pythonReferenceText.Split($pythonVersionMarker).Count - 1) -ne 1) {
  throw "Python reference connector version does not match $projectVersion."
}
$mt4BuildLogPath = Join-Path $env:TEMP "mt4-build.log"
$mt5BuildLogPath = Join-Path $env:TEMP "mt5-build.log"

$mt4TerminalRootPath = Get-TerminalRootFromMetaEditor -MetaEditorPath $mt4EditorPath
$mt5TerminalRootPath = Get-TerminalRootFromMetaEditor -MetaEditorPath $mt5EditorPath

$mt4ExpertsPath = Resolve-ExpertsDirectoryPath -PlatformFolderName "MQL4" -TerminalRootPath $mt4TerminalRootPath
$mt5ExpertsPath = Resolve-ExpertsDirectoryPath -PlatformFolderName "MQL5" -TerminalRootPath $mt5TerminalRootPath

$mt4CompilePath = Join-Path $mt4ExpertsPath "MT4ConnectorEA.mq4"
$mt5CompilePath = Join-Path $mt5ExpertsPath "MT5ConnectorEA.mq5"
$mt4BinaryPath = [System.IO.Path]::ChangeExtension($mt4CompilePath, ".ex4")
$mt5BinaryPath = [System.IO.Path]::ChangeExtension($mt5CompilePath, ".ex5")

Copy-Item $mt4SourcePath $mt4CompilePath -Force
Copy-Item $mt5SourcePath $mt5CompilePath -Force

Remove-Item -LiteralPath $mt4BinaryPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $mt4BuildLogPath -Force -ErrorAction SilentlyContinue
$mt4CompileStartedAtUtc = [datetime]::UtcNow
# MetaEditor is a GUI binary: piping forces PowerShell to wait for it. Its exit code is
# not an error signal (a clean compile exits 1), so the fresh artifact and the log decide.
& $mt4EditorPath /compile:"$mt4CompilePath" /log:"$mt4BuildLogPath" | Out-Null
Write-Host "MT4 MetaEditor exit code: $LASTEXITCODE"
$global:LASTEXITCODE = 0
Assert-MetaEditorCompileLog -LogPath $mt4BuildLogPath -Platform "MT4"
Assert-FreshCompiledBinary -ExpectedPath $mt4BinaryPath -Platform "MT4" -CompileStartedAtUtc $mt4CompileStartedAtUtc

Remove-Item -LiteralPath $mt5BinaryPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $mt5BuildLogPath -Force -ErrorAction SilentlyContinue
$mt5CompileStartedAtUtc = [datetime]::UtcNow
& $mt5EditorPath /compile:"$mt5CompilePath" /log:"$mt5BuildLogPath" | Out-Null
Write-Host "MT5 MetaEditor exit code: $LASTEXITCODE"
$global:LASTEXITCODE = 0
Assert-MetaEditorCompileLog -LogPath $mt5BuildLogPath -Platform "MT5"
Assert-FreshCompiledBinary -ExpectedPath $mt5BinaryPath -Platform "MT5" -CompileStartedAtUtc $mt5CompileStartedAtUtc

Copy-Item $mt4BinaryPath (Join-Path $distDirectory "MT4ConnectorEA.ex4") -Force
Copy-Item $mt5BinaryPath (Join-Path $distDirectory "MT5ConnectorEA.ex5") -Force
Copy-Item $mt4SourcePath (Join-Path $distDirectory "MT4ConnectorEA.mq4") -Force
Copy-Item $mt5SourcePath (Join-Path $distDirectory "MT5ConnectorEA.mq5") -Force
Copy-Item $mt4BuildLogPath (Join-Path $distDirectory "MT4ConnectorEA.build.log") -Force
Copy-Item $mt5BuildLogPath (Join-Path $distDirectory "MT5ConnectorEA.build.log") -Force

# No-DLL build: the same source compiled through its wrapper (CONNECTOR_NO_DLL_BUILD), WebRequest only.
$noDllBuilds = @(
  @{ Platform = "MT4"; Editor = $mt4EditorPath; Experts = $mt4ExpertsPath; Source = $mt4SourcePath; Wrapper = (Join-Path $repoRoot "src\finatic_mt_connector\ea_reference\mt4\MT4ConnectorEANoDLL.mq4"); Binary = "MT4ConnectorEANoDLL.ex4" },
  @{ Platform = "MT5"; Editor = $mt5EditorPath; Experts = $mt5ExpertsPath; Source = $mt5SourcePath; Wrapper = (Join-Path $repoRoot "src\finatic_mt_connector\ea_reference\mt5\MT5ConnectorEANoDLL.mq5"); Binary = "MT5ConnectorEANoDLL.ex5" }
)
foreach ($build in $noDllBuilds) {
  $wrapperCompilePath = Join-Path $build.Experts (Split-Path $build.Wrapper -Leaf)
  Copy-Item $build.Wrapper $wrapperCompilePath -Force
  $noDllBinaryPath = Join-Path $build.Experts $build.Binary
  $noDllLogPath = Join-Path $env:TEMP "$($build.Platform.ToLower())-nodll-build.log"
  Remove-Item -LiteralPath $noDllBinaryPath, $noDllLogPath -Force -ErrorAction SilentlyContinue
  $noDllStartedAtUtc = [datetime]::UtcNow
  & $build.Editor /compile:"$wrapperCompilePath" /log:"$noDllLogPath" | Out-Null
  Write-Host "$($build.Platform) no-DLL MetaEditor exit code: $LASTEXITCODE"
  $global:LASTEXITCODE = 0
  Assert-MetaEditorCompileLog -LogPath $noDllLogPath -Platform "$($build.Platform) no-DLL"
  Assert-FreshCompiledBinary -ExpectedPath $noDllBinaryPath -Platform "$($build.Platform) no-DLL" -CompileStartedAtUtc $noDllStartedAtUtc
  Copy-Item $noDllBinaryPath (Join-Path $distDirectory $build.Binary) -Force
  Copy-Item $build.Wrapper (Join-Path $distDirectory (Split-Path $build.Wrapper -Leaf)) -Force
  Copy-Item $noDllLogPath (Join-Path $distDirectory ([IO.Path]::ChangeExtension($build.Binary, ".build.log"))) -Force
}

$publishedBinaries = @("MT4ConnectorEA.ex4", "MT5ConnectorEA.ex5", "MT4ConnectorEANoDLL.ex4", "MT5ConnectorEANoDLL.ex5")
foreach ($binaryName in $publishedBinaries) {
  $binaryPath = Join-Path $distDirectory $binaryName
  if ((Get-Item $binaryPath).Length -le 0) {
    throw "Release binary is empty: $binaryName"
  }
}

$mt4EditorVersion = (Get-Item $mt4EditorPath).VersionInfo.FileVersion
$mt5EditorVersion = (Get-Item $mt5EditorPath).VersionInfo.FileVersion
$provenancePath = Join-Path $distDirectory "build-provenance.txt"
$provenanceLines = @(
  "release_tag=$releaseTag"
  "commit_sha=$releaseCommit"
  "build_time_utc=$([datetime]::UtcNow.ToString('o'))"
  "mt4_compiler_path=$mt4EditorPath"
  "mt4_compiler_version=$mt4EditorVersion"
  "mt5_compiler_path=$mt5EditorPath"
  "mt5_compiler_version=$mt5EditorVersion"
  "mt4_source_sha256=$((Get-FileHash $mt4SourcePath -Algorithm SHA256).Hash.ToLower())"
  "mt5_source_sha256=$((Get-FileHash $mt5SourcePath -Algorithm SHA256).Hash.ToLower())"
  "mt4_binary_sha256=$((Get-FileHash (Join-Path $distDirectory 'MT4ConnectorEA.ex4') -Algorithm SHA256).Hash.ToLower())"
  "mt5_binary_sha256=$((Get-FileHash (Join-Path $distDirectory 'MT5ConnectorEA.ex5') -Algorithm SHA256).Hash.ToLower())"
  "mt4_no_dll_binary_sha256=$((Get-FileHash (Join-Path $distDirectory 'MT4ConnectorEANoDLL.ex4') -Algorithm SHA256).Hash.ToLower())"
  "mt5_no_dll_binary_sha256=$((Get-FileHash (Join-Path $distDirectory 'MT5ConnectorEANoDLL.ex5') -Algorithm SHA256).Hash.ToLower())"
)
[System.IO.File]::WriteAllLines($provenancePath, $provenanceLines, [System.Text.UTF8Encoding]::new($false))

$releaseNotesPath = Join-Path $distDirectory "release-notes.md"
$recentChanges = Invoke-CheckedNativeOutput `
  -Command "git" `
  -Arguments @("log", "--oneline", "-n", "15") `
  -FailureMessage "Unable to read release changelog history."
$releaseNotesLines = @(
  "## MT Connector $releaseTag"
  ""
  "### Included artifacts"
  "- MT4ConnectorEA.ex4"
  "- MT5ConnectorEA.ex5"
  "- MT4ConnectorEA.mq4"
  "- MT5ConnectorEA.mq5"
  "- MT4ConnectorEA.build.log"
  "- MT5ConnectorEA.build.log"
  "- MT4ConnectorEANoDLL.ex4"
  "- MT5ConnectorEANoDLL.ex5"
  "- MT4ConnectorEANoDLL.mq4"
  "- MT5ConnectorEANoDLL.mq5"
  "- MT4ConnectorEANoDLL.build.log"
  "- MT5ConnectorEANoDLL.build.log"
  "- build-provenance.txt"
  "- checksums.sha256"
  ""
  "### Verification"
  '```bash'
  'sha256sum -c checksums.sha256'
  '```'
  ""
  "### One-time migration from v1.0.4"
  "Stop all terminals. Record current input values, remove the old EA from every chart, and move the old-named executable and source outside the terminal data directory. Install the neutral-named EA, re-enter the same credentials and settings using input names without the old vendor prefix, then attach once per account. Do not run old and new EAs together. Keep the prior immutable release and settings outside the terminal for rollback. Verify checksums and allowlist only the HTTPS scheme and host supplied by your administrator. Never disable signature enforcement."
  ""
  "### Recent changes"
  "One-step setup for Windows, macOS and Linux installs the standard EA (no WebRequest allow-list; allow DLL imports for it). New no-DLL build (WebRequest only) for terminals that forbid DLL imports. One-click update file (update-connector.cmd for Windows, update-connector.sh for macOS and Linux): no connector secret, keeps each terminal's build and settings, verifies the release checksums, replaces only the EA file and restarts MetaTrader; open positions and orders are never touched."
)
[System.IO.File]::WriteAllLines($releaseNotesPath, $releaseNotesLines, [System.Text.UTF8Encoding]::new($false))

Copy-Item (Join-Path $repoRoot "scripts/install/install-ea.ps1") (Join-Path $distDirectory "install-ea.ps1") -Force
Copy-Item (Join-Path $repoRoot "scripts/install/installer-core.ps1") (Join-Path $distDirectory "installer-core.ps1") -Force
Copy-Item (Join-Path $repoRoot "scripts/install/setup-connector.ps1") (Join-Path $distDirectory "setup-connector.ps1") -Force
Copy-Item (Join-Path $repoRoot "scripts/install/setup-connector.sh") (Join-Path $distDirectory "setup-connector.sh") -Force
Copy-Item (Join-Path $repoRoot "scripts/install/update-connector.cmd") (Join-Path $distDirectory "update-connector.cmd") -Force
Copy-Item (Join-Path $repoRoot "scripts/install/update-connector.sh") (Join-Path $distDirectory "update-connector.sh") -Force
. (Join-Path $repoRoot "scripts/release/update_file_stamp.ps1")
Set-UpdateFileTag -Directory $distDirectory -Tag $releaseTag
. (Join-Path $repoRoot "scripts/release/white_label_guards.ps1")
Assert-WhiteLabelBundle -Directory $distDirectory

$checksumAssetNames = @(
  "MT4ConnectorEA.ex4"
  "MT5ConnectorEA.ex5"
  "MT4ConnectorEA.mq4"
  "MT5ConnectorEA.mq5"
  "MT4ConnectorEA.build.log"
  "MT5ConnectorEA.build.log"
  "MT4ConnectorEANoDLL.ex4"
  "MT5ConnectorEANoDLL.ex5"
  "MT4ConnectorEANoDLL.mq4"
  "MT5ConnectorEANoDLL.mq5"
  "MT4ConnectorEANoDLL.build.log"
  "MT5ConnectorEANoDLL.build.log"
  "build-provenance.txt"
  "release-notes.md"
  "install-ea.ps1"
  "installer-core.ps1"
  "setup-connector.ps1"
  "setup-connector.sh"
)
$checksumLines = $checksumAssetNames | ForEach-Object {
  $publishedPath = Join-Path $distDirectory $_
  $fileHash = Get-FileHash $publishedPath -Algorithm SHA256
  "$($fileHash.Hash.ToLower())  $_"
}
$checksumPath = Join-Path $distDirectory "checksums.sha256"
[System.IO.File]::WriteAllLines($checksumPath, $checksumLines, [System.Text.UTF8Encoding]::new($false))

Write-Host "Local release artifacts prepared from immutable $releaseTag."
Write-Host "After dual-platform staging acceptance, rerun with -Publish to publish this exact checksummed bundle without recompiling."
