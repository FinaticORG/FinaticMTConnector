# Internal implementation. Customer entrypoint: install-ea.ps1 (Windows only).
Set-StrictMode -Version Latest
$script:FinaticAssets = @(
  'FinaticMT4ConnectorEA.ex4', 'FinaticMT5ConnectorEA.ex5',
  'FinaticMT4ConnectorEA.mq4', 'FinaticMT5ConnectorEA.mq5',
  'FinaticMT4ConnectorEA.build.log', 'FinaticMT5ConnectorEA.build.log',
  'build-provenance.txt', 'release-notes.md'
)
$script:FinaticRepository = 'https://api.github.com/repos/FinaticORG/FinaticMTConnector'

function Assert-FinaticTag([string]$Tag) {
  if ($Tag -cnotmatch '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') { throw 'Invalid release tag.' }
  return [version]$Tag.Substring(1)
}

function Assert-FinaticPlainPath([string]$Path) {
  # Every component must already exist and must not redirect traversal.
  $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  while ($null -ne $item) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Redirected path refused.' }
    $parent = Split-Path -Parent $item.FullName
    if (-not $parent -or $parent -eq $item.FullName) { break }
    $item = Get-Item -LiteralPath $parent -Force -ErrorAction Stop
  }
}

function Assert-FinaticWindows([string]$Root) {
  if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Windows required.' }
  if ($Root -notmatch '^[A-Za-z]:\\' -or $Root.Contains('..') -or $Root.Contains('/') -or $Root.Substring(2).Contains(':')) { throw 'Local absolute path required.' }
  $drive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($Root))
  if ($drive.DriveType -notin @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -or $drive.DriveFormat -ne 'NTFS') { throw 'Local NTFS required.' }
}

function Assert-FinaticStopped {
  # Conservative: do not guess which process belongs to which data directory.
  $running = @(Get-Process -ErrorAction Stop | Where-Object { $_.ProcessName -in @('terminal', 'terminal64') })
  if ($running.Count -ne 0) { throw 'Close all MetaTrader terminals first.' }
}

function New-FinaticPrivateStage {
  $parent = [IO.Path]::GetTempPath()
  Assert-FinaticPlainPath $parent
  $path = Join-Path $parent ('finatic-ea-' + [guid]::NewGuid().ToString('N'))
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
  Assert-FinaticPlainPath $path
  return $path
}

function Get-FinaticHash([string]$Path) {
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
}

function Get-FinaticRelease([string]$Tag, [string]$Directory) {
  $null = Assert-FinaticTag $Tag
  $headers = @{ 'User-Agent' = 'Finatic-EA-Installer'; 'Accept' = 'application/vnd.github+json' }
  $release = Invoke-RestMethod -Uri "$script:FinaticRepository/releases/tags/$Tag" -Headers $headers -TimeoutSec 60 -ErrorAction Stop
  if ($release.tag_name -cne $Tag -or $release.draft -ne $false -or $release.prerelease -ne $false) { throw 'Only published stable releases allowed.' }
  $ref = Invoke-RestMethod -Uri "$script:FinaticRepository/git/ref/tags/$Tag" -Headers $headers -TimeoutSec 60 -ErrorAction Stop
  $obj = $ref.object
  # Resolve lightweight and bounded annotated tag chains to an exact commit.
  for ($depth = 0; $obj.type -eq 'tag' -and $depth -lt 5; $depth++) {
    if ($obj.sha -cnotmatch '^[0-9a-f]{40}$') { throw 'Invalid tag object.' }
    $tagObject = Invoke-RestMethod -Uri "$script:FinaticRepository/git/tags/$($obj.sha)" -Headers $headers -TimeoutSec 60 -ErrorAction Stop
    $obj = $tagObject.object
  }
  if ($obj.type -cne 'commit' -or $obj.sha -cnotmatch '^[0-9a-f]{40}$') { throw 'Unresolved release commit.' }
  $commit = $obj.sha
  $names = @($script:FinaticAssets) + @('checksums.sha256')
  $seen = @{}
  if (@($release.assets).Count -ne $names.Count) { throw 'Unexpected release asset set.' }
  foreach ($asset in $release.assets) {
    $name = [string]$asset.name
    if ($name -cnotin $names -or $seen.ContainsKey($name) -or $asset.size -le 0 -or $asset.size -gt 20971520) { throw 'Invalid release asset.' }
    $seen[$name] = $true
    $expectedUrl = "https://github.com/FinaticORG/FinaticMTConnector/releases/download/$Tag/$name"
    if ($asset.browser_download_url -cne $expectedUrl) { throw 'Noncanonical asset URL.' }
    $out = Join-Path $Directory $name
    # GitHub redirects to its asset CDN. Never execute a downloaded file here.
    Invoke-WebRequest -UseBasicParsing -Uri $expectedUrl -OutFile $out -TimeoutSec 120 -ErrorAction Stop | Out-Null
    Assert-FinaticPlainPath $out
    $file = Get-Item -LiteralPath $out
    if ($file.PSIsContainer -or $file.Length -ne $asset.size) { throw 'Incomplete download.' }
  }
  $hashes = @{}
  foreach ($line in [IO.File]::ReadAllLines((Join-Path $Directory 'checksums.sha256'))) {
    if ($line -cnotmatch '^([0-9a-f]{64})  ([A-Za-z0-9.-]+)$') { throw 'Invalid checksum manifest.' }
    $hash = $Matches[1]; $name = $Matches[2]
    if ($name -cnotin $script:FinaticAssets -or $hashes.ContainsKey($name)) { throw 'Invalid checksum asset.' }
    $hashes[$name] = $hash
  }
  if ($hashes.Count -ne $script:FinaticAssets.Count) { throw 'Incomplete checksum manifest.' }
  foreach ($name in $script:FinaticAssets) {
    if ((Get-FinaticHash (Join-Path $Directory $name)) -cne $hashes[$name]) { throw 'Checksum mismatch.' }
  }
  $provenance = [IO.File]::ReadAllLines((Join-Path $Directory 'build-provenance.txt'))
  $tags = @($provenance | Where-Object { $_ -cmatch '^release_tag=' })
  $commits = @($provenance | Where-Object { $_ -cmatch '^commit_sha=' })
  if ($tags.Count -ne 1 -or $tags[0] -cne "release_tag=$Tag" -or $commits.Count -ne 1 -or $commits[0] -cne "commit_sha=$commit") { throw 'Release provenance mismatch.' }
  # Sources must declare the requested semantic version; never install Sync previews.
  foreach ($ext in @('4', '5')) {
    $source = [IO.File]::ReadAllText((Join-Path $Directory "FinaticMT$($ext)ConnectorEA.mq$ext"))
    $marker = '#define FINATIC_CONNECTOR_VERSION "' + $Tag.Substring(1) + '"'
    if (@($source -split '\r?\n' | Where-Object { $_.Trim() -ceq $marker }).Count -ne 1) { throw 'Source version mismatch.' }
  }
  return $hashes
}

function Invoke-FinaticReplace([string]$Staged, [string]$Target, [string]$Backup) {
  [IO.File]::Replace($Staged, $Target, $Backup)
}

function Invoke-FinaticInstaller {
  [CmdletBinding()]
  param([string]$ReleaseTag, [ValidateSet('MT4', 'MT5')][string]$Platform,
    [string]$TerminalDataDirectory, [string]$InstalledReleaseTag = '',
    [switch]$AllowDowngrade, [switch]$TerminalStopped)
  $version = Assert-FinaticTag $ReleaseTag
  if (-not $TerminalStopped) { throw 'Explicit stopped-terminal confirmation required.' }
  Assert-FinaticWindows $TerminalDataDirectory
  Assert-FinaticPlainPath $TerminalDataDirectory
  if (-not (Get-Item -LiteralPath $TerminalDataDirectory).PSIsContainer) { throw 'Data directory required.' }
  $root = [IO.Path]::GetFullPath($TerminalDataDirectory)
  $folder = if ($Platform -eq 'MT4') { 'MQL4' } else { 'MQL5' }
  $other = if ($Platform -eq 'MT4') { 'MQL5' } else { 'MQL4' }
  if (Test-Path -LiteralPath (Join-Path $root $other)) { throw 'Ambiguous or mismatched terminal.' }
  $experts = Join-Path (Join-Path $root $folder) 'Experts'
  Assert-FinaticPlainPath $experts
  if (-not (Get-Item -LiteralPath $experts).PSIsContainer) { throw 'Experts directory required.' }
  Assert-FinaticStopped
  $extension = if ($Platform -eq 'MT4') { 'ex4' } else { 'ex5' }
  $name = "Finatic$($Platform)ConnectorEA.$extension"
  $target = Join-Path $experts $name
  $lockPath = Join-Path $experts '.finatic-install.lock'
  $lock = $null; $stage = $null; $incoming = $null
  try {
    # CreateNew refuses an existing lock (including a reparse point).
    $lock = [IO.File]::Open($lockPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $stage = New-FinaticPrivateStage
    $desired = Join-Path $stage 'desired'
    $null = [IO.Directory]::CreateDirectory($desired)
    $hashes = Get-FinaticRelease $ReleaseTag $desired
    $expected = $hashes[$name]
    $oldHash = $null
    if (Test-Path -LiteralPath $target) {
      Assert-FinaticPlainPath $target
      if ((Get-Item -LiteralPath $target).PSIsContainer) { throw 'Occupied target.' }
      $oldHash = Get-FinaticHash $target
      if ($oldHash -ceq $expected) {
        return @{ action = 'noop'; version = $ReleaseTag; platform = $Platform; sha256 = $expected }
      }
      $oldVersion = Assert-FinaticTag $InstalledReleaseTag
      if ($version -lt $oldVersion -and -not $AllowDowngrade) { throw 'Explicit downgrade selection required.' }
      $previous = Join-Path $stage 'previous'
      $null = [IO.Directory]::CreateDirectory($previous)
      $previousHashes = Get-FinaticRelease $InstalledReleaseTag $previous
      if ($oldHash -cne $previousHashes[$name]) { throw 'Existing binary is not the named immutable release.' }
    } elseif ($InstalledReleaseTag) { throw 'Named installed release has no target.' }
    # Same-volume staging is essential for atomic rename/replace.
    $incoming = Join-Path $experts ('.finatic-incoming-' + [guid]::NewGuid().ToString('N'))
    $source = [IO.File]::OpenRead((Join-Path $desired $name))
    try {
      $dest = [IO.File]::Open($incoming, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try { $source.CopyTo($dest); $dest.Flush($true) } finally { $dest.Dispose() }
    } finally { $source.Dispose() }
    if ((Get-FinaticHash $incoming) -cne $expected) { throw 'Staged copy mismatch.' }
    Assert-FinaticStopped
    Assert-FinaticPlainPath $experts
    Assert-FinaticPlainPath $incoming
    $backup = $null
    if ($oldHash) {
      Assert-FinaticPlainPath $target
      # Refuse an occupied file, and detect changes since release validation.
      $probe = [IO.File]::Open($target, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
      $probe.Dispose()
      if ((Get-FinaticHash $target) -cne $oldHash) { throw 'Target changed during validation.' }
      $backup = Join-Path $experts ('.finatic-backup-' + [guid]::NewGuid().ToString('N') + '.' + $extension)
      try {
        Invoke-FinaticReplace $incoming $target $backup
        if ((Get-FinaticHash $target) -cne $expected -or (Get-FinaticHash $backup) -cne $oldHash) { throw 'Replacement verification failed.' }
      } catch {
        # Never fall back to a non-atomic copy over the working EA.
        if ([IO.File]::Exists($target) -and (Get-FinaticHash $target) -ceq $oldHash) {
          throw 'Update failed; prior verified binary retained.'
        }
        if (-not [IO.File]::Exists($backup) -or (Get-FinaticHash $backup) -cne $oldHash) { throw 'Backup recovery required.' }
        if ([IO.File]::Exists($target)) {
          # Use an explicit discard path: PS 5.1 marshals null strings as empty.
          if ([IO.File]::Exists($incoming)) { [IO.File]::Delete($incoming) }
          [IO.File]::Replace($backup, $target, $incoming)
        } else {
          [IO.File]::Move($backup, $target)
        }
        if ((Get-FinaticHash $target) -cne $oldHash) { throw 'Rollback verification failed.' }
        throw 'Update failed; prior verified binary restored.'
      }
    } else {
      [IO.File]::Move($incoming, $target)
      if ((Get-FinaticHash $target) -cne $expected) {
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
