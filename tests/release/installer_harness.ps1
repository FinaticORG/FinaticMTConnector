param([string]$FixtureDirectory, [string]$DataDirectory, [string]$Platform,
  [string]$ReleaseTag = 'v1.0.4', [string]$InstalledReleaseTag = '',
  [string]$Mode = 'normal', [switch]$AllowDowngrade, [switch]$NoConfirmation)
$ErrorActionPreference = 'Stop'
# Load cmdlets before boundary overrides; Windows PowerShell autoload must not
# replace the synthetic Get-FileHash function on its first qualified call.
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
$global:FixtureDirectory = $FixtureDirectory
$global:Mode = $Mode
$global:ProcessCalls = 0
$global:Corrupted = $false
$global:Held = $null
$global:DataDirectory = $DataDirectory
$global:Platform = $Platform
$global:ExpectedStage = $null
$global:FaultReached = $false
$global:FaultHits = 0
$global:Downloads = 0
$global:HashCalls = 0
$global:FailureRecord = $null
$global:PostReplace = $null
function Hit-Fault { $global:FaultReached = $true; $global:FaultHits++ }
function Save-Failure($Record) {
  # Native .NET errors can report the outer invocation in InvocationInfo.
  # The innermost script stack frame identifies the actual failing guard.
  $frame = [regex]::Match($Record.ScriptStackTrace, '(?m)^at [^,]+, (.+): line ([0-9]+)')
  if (-not $frame.Success) { throw 'Synthetic failure has no script frame.' }
  $global:FailureRecord = @{
    script = Split-Path -Leaf $frame.Groups[1].Value
    line = [int]$frame.Groups[2].Value
    message = $Record.Exception.Message
  }
}
function global:Invoke-RestMethod {
  param($Uri, $Headers, $TimeoutSec, $ErrorAction)
  if ($Uri -cmatch '^https://api.github.com/repos/FinaticORG/FinaticMTConnector/releases/tags/(v[0-9.]+)$') {
    return Get-Content -LiteralPath (Join-Path $global:FixtureDirectory ($Matches[1] + '/release.json')) -Raw | ConvertFrom-Json
  }
  if ($Uri -cmatch '^https://api.github.com/repos/FinaticORG/FinaticMTConnector/git/ref/tags/(v[0-9.]+)$') {
    return Get-Content -LiteralPath (Join-Path $global:FixtureDirectory ($Matches[1] + '/ref.json')) -Raw | ConvertFrom-Json
  }
  if ($Uri -cmatch '^https://api.github.com/repos/FinaticORG/FinaticMTConnector/git/tags/[a-f0-9]{40}$') {
    return @{ object = @{ type = 'commit'; sha = ('a' * 40) } }
  }
  throw 'Unexpected network operation in offline fixture.'
}
function global:Invoke-WebRequest {
  param($Uri, $OutFile, $TimeoutSec, [switch]$UseBasicParsing, $ErrorAction)
  if ($Uri -cnotmatch '^https://github.com/FinaticORG/FinaticMTConnector/releases/download/(v[0-9.]+)/([A-Za-z0-9.-]+)$') {
    throw 'Unexpected asset request in offline fixture.'
  }
  $global:Downloads++
  $file = Join-Path (Join-Path $global:FixtureDirectory $Matches[1]) $Matches[2]
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    $stage = Split-Path -Parent (Split-Path -Parent $OutFile)
    # Use the host runtime's ACL API, not a module from an inherited shell path.
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
      $acl = [IO.Directory]::GetAccessControl($stage)
    } else {
      $acl = [IO.FileSystemAclExtensions]::GetAccessControl([IO.DirectoryInfo]::new($stage))
    }
    if (-not $acl.AreAccessRulesProtected) { throw 'Stage ACL was not protected.' }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
      if ($rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -ne $sid) { throw 'Stage grants another identity access.' }
    }
  }
  if ($global:Mode -eq 'interrupt' -and $file.EndsWith('.ex5')) {
    Hit-Fault
    [IO.File]::WriteAllText($OutFile, 'partial')
    throw 'Synthetic interrupted download.'
  }
  [IO.File]::Copy($file, $OutFile)
}
function global:Get-Process {
  param($ErrorAction)
  $global:ProcessCalls++
  if ($global:Mode -eq 'process-error') { Hit-Fault; throw 'Synthetic process enumeration failure.' }
  if ($global:Mode -eq 'running' -or ($global:Mode -eq 'late-running' -and $global:ProcessCalls -gt 1)) {
    Hit-Fault
    return @{ ProcessName = 'terminal64' }
  }
  if ($global:Mode -eq 'occupied' -and $global:ProcessCalls -gt 1) {
    $n = if ($global:Platform -eq 'MT4') { 'MQL4/Experts/FinaticMT4ConnectorEA.ex4' } else { 'MQL5/Experts/FinaticMT5ConnectorEA.ex5' }
    Hit-Fault
    $global:Held = [IO.File]::Open((Join-Path $global:DataDirectory $n), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
  }
  return @()
}
function global:Get-FileHash {
  param($LiteralPath, $Algorithm, $ErrorAction)
  $global:HashCalls++
  if ($global:Mode -eq 'staged-partial' -and (Split-Path -Leaf $LiteralPath) -like '.finatic-incoming-*') {
    Hit-Fault
    [IO.File]::WriteAllText($LiteralPath, 'synthetic partial write')
  }
  $value = Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
  if ($global:Mode -eq 'postverify' -and -not $global:Corrupted -and $LiteralPath -match 'ConnectorEA\.ex[45]$' -and $LiteralPath.StartsWith($global:DataDirectory)) {
    $backups = @(Get-ChildItem -LiteralPath (Split-Path -Parent $LiteralPath) -Force -Filter '.finatic-backup-*')
    if ($backups.Count -gt 0) {
      $global:PostReplace = @{
        targetHash = $value.Hash.ToLowerInvariant()
        backupHash = (Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $backups[0].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        backupCount = $backups.Count
      }
      Hit-Fault; $global:Corrupted = $true; return @{ Hash = ('0' * 64) }
    }
  }
  return $value
}
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$params = @{ ReleaseTag = $ReleaseTag; Platform = $Platform; TerminalDataDirectory = $DataDirectory; InstalledReleaseTag = $InstalledReleaseTag; AllowDowngrade = $AllowDowngrade; TerminalStopped = (-not $NoConfirmation) }
try {
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    # Real customer entrypoint, with only network/process/hash boundaries mocked.
    $global:LASTEXITCODE = 0
    & (Join-Path $repo 'scripts/install/install-ea.ps1') @params
    if ($LASTEXITCODE -ne 0) {
      # Fixture data is synthetic; expose the boundary reason only in this harness.
      if ($Error.Count -gt 0) { Save-Failure $Error[0]; [Console]::Error.WriteLine($Error[0].Exception.Message) }
      exit $LASTEXITCODE
    }
  } else {
    # Supplemental core coverage, NOT Windows/entrypoint acceptance evidence.
    . (Join-Path $repo 'scripts/install/installer-core.ps1')
    function Assert-FinaticWindows([string]$Root) {
      if (-not [IO.Path]::IsPathRooted($Root) -or $Root.Contains('..')) { throw 'Absolute path required.' }
    }
    function New-FinaticPrivateStage {
      $p = Join-Path $global:FixtureDirectory ([guid]::NewGuid().ToString('N'))
      $null = [IO.Directory]::CreateDirectory($p)
      return $p
    }
    Invoke-FinaticInstaller @params | ConvertTo-Json -Compress
  }
} catch {
  Save-Failure $_
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
} finally {
  if ($null -ne $global:Held) { $global:Held.Dispose() }
  $receipt = @{
    mode = $Mode; faultHits = $global:FaultHits; processCalls = $global:ProcessCalls
    downloads = $global:Downloads; hashCalls = $global:HashCalls
    failure = $global:FailureRecord; postReplace = $global:PostReplace
  }
  [Console]::Error.WriteLine('Synthetic receipt: ' + ($receipt | ConvertTo-Json -Compress -Depth 5))
  if ($global:FaultReached) { [Console]::Error.WriteLine('Synthetic boundary reached: ' + $global:Mode) }
}
