# Internal implementation. Customer entrypoints: setup-connector.ps1 (one-step setup) and install-ea.ps1 (EA file only). Windows only.
Set-StrictMode -Version Latest
$script:Assets = @(
  'MT4ConnectorEA.ex4', 'MT5ConnectorEA.ex5',
  'MT4ConnectorEA.mq4', 'MT5ConnectorEA.mq5',
  'MT4ConnectorEA.build.log', 'MT5ConnectorEA.build.log',
  'build-provenance.txt', 'release-notes.md', 'install-ea.ps1', 'installer-core.ps1'
)
# Built when the release carries them (v1.0.7+): the no-DLL builds. Verified like the rest, never required.
$script:OptionalAssets = @('MT4ConnectorEANoDLL.ex4', 'MT5ConnectorEANoDLL.ex5')
$script:Repository = ('https://github.com/' + (-join [char[]](70,105,110,97,116,105,99,79,82,71,47,70,105,110,97,116,105,99,77,84,67,111,110,110,101,99,116,111,114)))
# The release build writes its own tag and commit here (release_stamp.ps1).
$script:StampedTag = '__CONNECTOR_RELEASE_TAG__'
$script:StampedCommit = '__CONNECTOR_RELEASE_COMMIT__'

function Assert-ConnectorTag([string]$Tag) {
  if ($Tag -cnotmatch '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') { throw 'Invalid release tag.' }
  return [version]$Tag.Substring(1)
}

function Assert-ConnectorPlainPath([string]$Path) {
  # Every component must already exist and must not redirect traversal.
  $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  while ($null -ne $item) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Redirected path refused.' }
    $parent = Split-Path -Parent $item.FullName
    if (-not $parent -or $parent -eq $item.FullName) { break }
    $item = Get-Item -LiteralPath $parent -Force -ErrorAction Stop
  }
}

function Assert-ConnectorWindows([string]$Root) {
  if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Windows required.' }
  if ($Root -notmatch '^[A-Za-z]:\\' -or $Root.Contains('..') -or $Root.Contains('/') -or $Root.Substring(2).Contains(':')) { throw 'Local absolute path required.' }
  $drive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($Root))
  if ($drive.DriveType -notin @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -or $drive.DriveFormat -ne 'NTFS') { throw 'Local NTFS required.' }
}

function Assert-ConnectorStopped {
  # Conservative: do not guess which process belongs to which data directory.
  $running = @(Get-Process -ErrorAction Stop | Where-Object { $_.ProcessName -in @('terminal', 'terminal64') })
  if ($running.Count -ne 0) { throw 'Close all MetaTrader terminals first.' }
}

function New-ConnectorPrivateStage {
  $parent = [IO.Path]::GetTempPath()
  Assert-ConnectorPlainPath $parent
  $path = Join-Path $parent ('connector-ea-' + [guid]::NewGuid().ToString('N'))
  # Set owner-only ACL at creation, not after downloading executable bytes.
  $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
  $acl = New-Object Security.AccessControl.DirectorySecurity
  $acl.SetAccessRuleProtection($true, $false)
  $acl.SetOwner($sid)
  $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
  $acl.AddAccessRule($rule)
  $directory = New-Object IO.DirectoryInfo($path)
  if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $directory.Create($acl)
  } else {
    [IO.FileSystemAclExtensions]::Create($directory, $acl)
  }
  Assert-ConnectorPlainPath $path
  return $path
}

function Get-ConnectorHash([string]$Path) {
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
}

function Get-ConnectorRelease([string]$Tag, [string]$Directory) {
  $null = Assert-ConnectorTag $Tag
  # Release files only, never the GitHub API: its anonymous limit (60 an hour per address) stops traders behind a shared IP.
  $base = "$($script:Repository)/releases/download/$Tag"
  # Never execute a downloaded file here. GitHub redirects to its asset CDN.
  $get = {
    param([string]$Name)
    $out = Join-Path $Directory $Name
    Invoke-WebRequest -UseBasicParsing -Uri "$base/$Name" -OutFile $out -TimeoutSec 120 -ErrorAction Stop | Out-Null
    Assert-ConnectorPlainPath $out
  }
  & $get 'checksums.sha256'
  $hashes = @{}
  foreach ($line in [IO.File]::ReadAllLines((Join-Path $Directory 'checksums.sha256'))) {
    if ($line -cnotmatch '^([0-9a-f]{64})  ([A-Za-z0-9][A-Za-z0-9.-]*)$') { throw 'Invalid checksum manifest.' }
    $hash = $Matches[1]; $name = $Matches[2]
    if ($name -ceq 'checksums.sha256' -or $hashes.ContainsKey($name)) { throw 'Invalid checksum asset.' }
    $hashes[$name] = $hash
  }
  $optional = @($script:OptionalAssets | Where-Object { $hashes.ContainsKey($_) })
  if (@($script:Assets | Where-Object { $hashes.ContainsKey($_) }).Count -ne $script:Assets.Count) { throw 'Incomplete checksum manifest.' }
  # Releases may list more files than this installer needs (for example the one-step setup scripts).
  foreach ($name in (@($script:Assets) + $optional)) {
    & $get $name
    if ((Get-ConnectorHash (Join-Path $Directory $name)) -cne $hashes[$name]) { throw 'Checksum mismatch.' }
  }
  $provenance = [IO.File]::ReadAllLines((Join-Path $Directory 'build-provenance.txt'))
  $tags = @($provenance | Where-Object { $_ -cmatch '^release_tag=' })
  $commits = @($provenance | Where-Object { $_ -cmatch '^commit_sha=' })
  if ($tags.Count -ne 1 -or $tags[0] -cne "release_tag=$Tag" -or $commits.Count -ne 1 -or $commits[0] -cnotmatch '^commit_sha=[0-9a-f]{40}$') { throw 'Release provenance mismatch.' }
  if ($Tag -ceq $script:StampedTag -and $commits[0] -cne "commit_sha=$script:StampedCommit") { throw 'Release provenance commit mismatch.' }
  # Sources must declare the requested semantic version.
  foreach ($ext in @('4', '5')) {
    $source = [IO.File]::ReadAllText((Join-Path $Directory "MT$($ext)ConnectorEA.mq$ext"))
    $marker = '#define CONNECTOR_VERSION "' + $Tag.Substring(1) + '"'
    if (@($source -split '\r?\n' | Where-Object { $_.Trim() -ceq $marker }).Count -ne 1) { throw 'Source version mismatch.' }
  }
  return $hashes
}

function Invoke-ConnectorReplace([string]$Staged, [string]$Target, [string]$Backup) {
  [IO.File]::Replace($Staged, $Target, $Backup)
}

function Invoke-ConnectorInstaller {
  [CmdletBinding()]
  param([string]$ReleaseTag, [ValidateSet('MT4', 'MT5')][string]$Platform,
    [string]$TerminalDataDirectory, [string]$InstalledReleaseTag = '',
    [switch]$AllowDowngrade, [switch]$TerminalStopped)
  $version = Assert-ConnectorTag $ReleaseTag
  if ($version -lt [version]'1.0.5') { throw 'Use the prior release installer for versions before v1.0.5.' }
  if (-not $TerminalStopped) { throw 'Explicit stopped-terminal confirmation required.' }
  Assert-ConnectorWindows $TerminalDataDirectory
  Assert-ConnectorPlainPath $TerminalDataDirectory
  if (-not (Get-Item -LiteralPath $TerminalDataDirectory).PSIsContainer) { throw 'Data directory required.' }
  $root = [IO.Path]::GetFullPath($TerminalDataDirectory)
  $folder = if ($Platform -eq 'MT4') { 'MQL4' } else { 'MQL5' }
  $other = if ($Platform -eq 'MT4') { 'MQL5' } else { 'MQL4' }
  if (Test-Path -LiteralPath (Join-Path $root $other)) { throw 'Ambiguous or mismatched terminal.' }
  $experts = Join-Path (Join-Path $root $folder) 'Experts'
  Assert-ConnectorPlainPath $experts
  if (-not (Get-Item -LiteralPath $experts).PSIsContainer) { throw 'Experts directory required.' }
  Assert-ConnectorStopped
  $extension = if ($Platform -eq 'MT4') { 'ex4' } else { 'ex5' }
  $name = "$($Platform)ConnectorEA.$extension"
  $target = Join-Path $experts $name
  $lockPath = Join-Path $experts '.connector-install.lock'
  $lock = $null; $stage = $null; $incoming = $null
  try {
    # CreateNew refuses an existing lock (including a reparse point).
    $lock = [IO.File]::Open($lockPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $stage = New-ConnectorPrivateStage
    $desired = Join-Path $stage 'desired'
    $null = [IO.Directory]::CreateDirectory($desired)
    $hashes = Get-ConnectorRelease $ReleaseTag $desired
    $expected = $hashes[$name]
    $oldHash = $null
    if (Test-Path -LiteralPath $target) {
      Assert-ConnectorPlainPath $target
      if ((Get-Item -LiteralPath $target).PSIsContainer) { throw 'Occupied target.' }
      $oldHash = Get-ConnectorHash $target
      if ($oldHash -ceq $expected) {
        return @{ action = 'noop'; version = $ReleaseTag; platform = $Platform; sha256 = $expected }
      }
      $oldVersion = Assert-ConnectorTag $InstalledReleaseTag
      if ($version -lt $oldVersion -and -not $AllowDowngrade) { throw 'Explicit downgrade selection required.' }
      $previous = Join-Path $stage 'previous'
      $null = [IO.Directory]::CreateDirectory($previous)
      $previousHashes = Get-ConnectorRelease $InstalledReleaseTag $previous
      if ($oldHash -cne $previousHashes[$name]) { throw 'Existing binary is not the named immutable release.' }
    } elseif ($InstalledReleaseTag) { throw 'Named installed release has no target.' }
    # Same-volume staging is essential for atomic rename/replace.
    $incoming = Join-Path $experts ('.connector-incoming-' + [guid]::NewGuid().ToString('N'))
    $source = [IO.File]::OpenRead((Join-Path $desired $name))
    try {
      $dest = [IO.File]::Open($incoming, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try { $source.CopyTo($dest); $dest.Flush($true) } finally { $dest.Dispose() }
    } finally { $source.Dispose() }
    if ((Get-ConnectorHash $incoming) -cne $expected) { throw 'Staged copy mismatch.' }
    Assert-ConnectorStopped
    Assert-ConnectorPlainPath $experts
    Assert-ConnectorPlainPath $incoming
    $backup = $null
    if ($oldHash) {
      Assert-ConnectorPlainPath $target
      # Refuse an occupied file, and detect changes since release validation.
      $probe = [IO.File]::Open($target, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
      $probe.Dispose()
      if ((Get-ConnectorHash $target) -cne $oldHash) { throw 'Target changed during validation.' }
      $backup = Join-Path $experts ('.connector-backup-' + [guid]::NewGuid().ToString('N') + '.' + $extension)
      try {
        Invoke-ConnectorReplace $incoming $target $backup
        if ((Get-ConnectorHash $target) -cne $expected -or (Get-ConnectorHash $backup) -cne $oldHash) { throw 'Replacement verification failed.' }
      } catch {
        # Never fall back to a non-atomic copy over the working EA.
        if ([IO.File]::Exists($target) -and (Get-ConnectorHash $target) -ceq $oldHash) {
          throw 'Update failed; prior verified binary retained.'
        }
        if (-not [IO.File]::Exists($backup) -or (Get-ConnectorHash $backup) -cne $oldHash) { throw 'Backup recovery required.' }
        if ([IO.File]::Exists($target)) {
          # Use an explicit discard path: PS 5.1 marshals null strings as empty.
          if ([IO.File]::Exists($incoming)) { [IO.File]::Delete($incoming) }
          [IO.File]::Replace($backup, $target, $incoming)
        } else {
          [IO.File]::Move($backup, $target)
        }
        if ((Get-ConnectorHash $target) -cne $oldHash) { throw 'Rollback verification failed.' }
        throw 'Update failed; prior verified binary restored.'
      }
    } else {
      [IO.File]::Move($incoming, $target)
      if ((Get-ConnectorHash $target) -cne $expected) {
        # Do not remove an unexpectedly changed target. Recovery must inspect it.
        throw 'Installation verification failed; inspect before attaching.'
      }
    }
    $action = if ($oldHash) { 'updated' } else { 'installed' }
    return @{ action = $action; version = $ReleaseTag; platform = $Platform; sha256 = $expected }
  } finally {
    if ($incoming -and [IO.File]::Exists($incoming)) { [IO.File]::Delete($incoming) }
    if ($stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    if ($lock) { $lock.Dispose(); [IO.File]::Delete($lockPath) }
  }
}
