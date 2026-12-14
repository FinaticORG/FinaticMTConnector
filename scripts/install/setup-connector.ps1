#requires -Version 5.1
# One-step connector setup for MetaTrader on Windows.
# It finds the MetaTrader data folder, closes that MetaTrader, installs the verified EA release, attaches
# the EA to a chart with your connector settings and DLL imports allowed for this EA only (so no
# WebRequest allow-list is needed), switches Algo Trading on, and starts MetaTrader again.
#
# Normally started by the downloaded setup file, which sets:
#   CONNECTOR_SETUP        base64 of {"platform","ingest_url","connector_id","connector_secret","secret_version"}
#   CONNECTOR_RELEASE_TAG  release to install, for example v1.0.7
#   CONNECTOR_SETUP_FILE   the downloaded setup file; deleted after success (it holds the secret)
# Never prints the connector secret.
[CmdletBinding()]
param(
  [string]$DataDirectory = '',
  [switch]$NoRestart
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'installer-core.ps1')

function Read-ConnectorSetup([string]$Encoded) {
  if (-not $Encoded) { throw 'No connector settings. Download the setup file again from the connect page.' }
  try {
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Encoded))
    $raw = $json | ConvertFrom-Json
  } catch { throw 'The connector settings are damaged. Download the setup file again.' }
  $setup = @{
    platform = [string]$raw.platform; ingest_url = [string]$raw.ingest_url
    connector_id = [string]$raw.connector_id; connector_secret = [string]$raw.connector_secret
    secret_version = [string]$raw.secret_version
  }
  if ($setup.platform -cnotin @('mt4', 'mt5')) { throw 'Unknown platform in the settings.' }
  if ($setup.ingest_url -cnotmatch '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/[A-Za-z0-9._~/%-]*$') { throw 'Invalid ingest URL in the settings.' }
  if ($setup.connector_id -cnotmatch '^[A-Za-z0-9-]{8,64}$') { throw 'Invalid connector id in the settings.' }
  if ($setup.connector_secret -cnotmatch '^[A-Za-z0-9_=+/.-]{16,256}$') { throw 'Invalid connector secret in the settings.' }
  if ($setup.secret_version -cnotmatch '^[0-9]{1,6}$') { throw 'Invalid secret version in the settings.' }
  return $setup
}

function Get-ConnectorNames([string]$Platform) {
  if ($Platform -eq 'mt5') {
    return @{ Ea = 'MT5ConnectorEA'; File = 'MT5ConnectorEA.ex5'; Mql = 'MQL5'; Exe = 'terminal64.exe'; App = 'MetaTrader 5' }
  }
  return @{ Ea = 'MT4ConnectorEA'; File = 'MT4ConnectorEA.ex4'; Mql = 'MQL4'; Exe = 'terminal.exe'; App = 'MetaTrader 4' }
}

# Newest activity wins: the data folder whose logs changed last is the terminal the trader uses.
function Get-ConnectorActivity([string]$Directory, [string]$Mql) {
  $newest = [datetime]::MinValue
  foreach ($name in @('logs', [IO.Path]::Combine($Mql, 'Logs'), 'config')) {
    $path = Join-Path $Directory $name
    if (Test-Path -LiteralPath $path) {
      $time = (Get-Item -LiteralPath $path -Force).LastWriteTimeUtc
      if ($time -gt $newest) { $newest = $time }
    }
  }
  return $newest
}

# Data folders: %APPDATA%\MetaQuotes\Terminal\<id> for normal installs, the installation folder for portable ones.
function Find-ConnectorDataDirectory([string]$Platform, [string[]]$Roots, [string[]]$PortableRoots) {
  $names = Get-ConnectorNames $Platform
  $found = @()
  foreach ($root in $Roots) {
    if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
    foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue) {
      if (Test-Path -LiteralPath ([IO.Path]::Combine($dir.FullName, $names.Mql, 'Experts'))) { $found += $dir.FullName }
    }
  }
  foreach ($root in $PortableRoots) {
    if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
    foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue) {
      if ((Test-Path -LiteralPath ([IO.Path]::Combine($dir.FullName, $names.Mql, 'Experts'))) -and
          (Test-Path -LiteralPath (Join-Path $dir.FullName $names.Exe))) { $found += $dir.FullName }
    }
  }
  if ($found.Count -eq 0) { return $null }
  return @($found | Sort-Object { Get-ConnectorActivity $_ $names.Mql } -Descending)[0]
}

function Get-ConnectorInstallDirectory([string]$Data, [string]$Exe) {
  if (Test-Path -LiteralPath (Join-Path $Data $Exe)) { return @{ Path = $Data; Portable = $true } }
  $origin = Join-Path $Data 'origin.txt'
  if (Test-Path -LiteralPath $origin) {
    $path = ([IO.File]::ReadAllText($origin)).Trim([char]0xFEFF, "`r", "`n", ' ')
    if ($path -and (Test-Path -LiteralPath (Join-Path $path $Exe))) { return @{ Path = $path; Portable = $false } }
  }
  return $null
}

# Text helpers that keep each MetaTrader file's own encoding: MT5 writes UTF-16LE, MT4 ANSI.
function Read-ConnectorText([string]$Path) {
  $bytes = [IO.File]::ReadAllBytes($Path)
  if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
    return @{ Text = [Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2); Unicode = $true }
  }
  return @{ Text = [Text.Encoding]::Default.GetString($bytes); Unicode = $false }
}

function Write-ConnectorText([string]$Path, [string]$Text, [bool]$Unicode) {
  $text = ($Text -replace "`r`n", "`n") -replace "`n", "`r`n"
  if ($Unicode) {
    $bytes = [byte[]](0xFF, 0xFE) + [Text.Encoding]::Unicode.GetBytes($text)
  } else {
    $bytes = [Text.Encoding]::Default.GetBytes($text)
  }
  $temp = "$Path.connector-tmp"
  [IO.File]::WriteAllBytes($temp, $bytes)
  if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
  Move-Item -LiteralPath $temp -Destination $Path
}

function Set-ConnectorIniValue([string]$Path, [string]$Section, [string]$Key, [string]$Value, [bool]$UnicodeWhenNew) {
  $unicode = $UnicodeWhenNew
  $lines = @()
  if (Test-Path -LiteralPath $Path) {
    $read = Read-ConnectorText $Path
    $unicode = $read.Unicode
    $lines = @($read.Text -split "`r?`n" | Where-Object { $_ -ne '' })
  }
  $out = New-Object Collections.Generic.List[string]
  $inSection = $false; $seen = $false; $done = $false
  foreach ($line in $lines) {
    if ($line -match '^\[') {
      if ($inSection -and -not $done) { $out.Add("$Key=$Value"); $done = $true }
      $inSection = ($line -ceq "[$Section]")
      if ($inSection) { $seen = $true }
      $out.Add($line); continue
    }
    if ($inSection -and $line.StartsWith("$Key=")) {
      if (-not $done) { $out.Add("$Key=$Value"); $done = $true }
      continue
    }
    $out.Add($line)
  }
  if (-not $seen) { $out.Add("[$Section]"); $out.Add("$Key=$Value") }
  elseif (-not $done) { $out.Add("$Key=$Value") }
  Write-ConnectorText $Path (($out -join "`n") + "`n") $unicode
}

function Get-ConnectorIniValue([string]$Path, [string]$Section, [string]$Key) {
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  $inSection = $false
  foreach ($line in ((Read-ConnectorText $Path).Text -split "`r?`n")) {
    if ($line -match '^\[') { $inSection = ($line -ceq "[$Section]"); continue }
    if ($inSection -and $line.StartsWith("$Key=")) { return $line.Substring($Key.Length + 1) }
  }
  return ''
}

function Get-ConnectorExpertBlock([hashtable]$Setup) {
  $names = Get-ConnectorNames $Setup.platform
  $inputs = @(
    '<inputs>',
    "Platform=$($Setup.platform)",
    "ConnectorId=$($Setup.connector_id)",
    "ConnectorSecret=$($Setup.connector_secret)",
    "IngestUrl=$($Setup.ingest_url)",
    "SecretVersion=$($Setup.secret_version)",
    'SignEnvelopes=true',
    '</inputs>'
  )
  if ($Setup.platform -eq 'mt5') {
    # expertmode: 1 = algo trading allowed, 4 = DLL imports allowed (this EA only).
    return @('<expert>', "name=$($names.Ea)", "path=Experts\$($names.File)", 'expertmode=5') + $inputs + @('</expert>')
  }
  # flags 279: live trading and DLL imports allowed for this EA.
  return @('<expert>', "name=$($names.Ea)", 'flags=279', 'window_num=0') + $inputs + @('</expert>')
}

# Attaches the EA to a chart of the terminal's last profile. The terminal must be closed: it rewrites
# its profile on exit. A rerun replaces the earlier chart instead of adding a second EA.
function Write-ConnectorChart([string]$Data, [hashtable]$Setup) {
  $names = Get-ConnectorNames $Setup.platform
  if ($Setup.platform -eq 'mt5') {
    $profileName = Get-ConnectorIniValue ([IO.Path]::Combine($Data, 'config', 'common.ini')) 'Charts' 'ProfileLast'
    if (-not $profileName) { $profileName = 'Default' }
    $dir = [IO.Path]::Combine($Data, 'MQL5', 'Profiles', 'Charts', $profileName)
  } else {
    $last = [IO.Path]::Combine($Data, 'profiles', 'lastprofile.ini')
    $profileName = if (Test-Path -LiteralPath $last) { ([IO.File]::ReadAllLines($last) | Select-Object -First 1) } else { '' }
    if (-not $profileName) { $profileName = 'default' }
    $dir = [IO.Path]::Combine($Data, 'profiles', $profileName)
  }
  $null = [IO.Directory]::CreateDirectory($dir)
  $template = $null
  foreach ($chart in @(Get-ChildItem -LiteralPath $dir -Filter '*.chr' -File -Force | Sort-Object Name)) {
    $text = (Read-ConnectorText $chart.FullName).Text
    if (@($text -split "`r?`n" | Where-Object { $_ -ceq "name=$($names.Ea)" }).Count -gt 0) {
      Remove-Item -LiteralPath $chart.FullName -Force
    } elseif (-not $template) {
      $template = $chart.FullName
    }
  }
  $block = Get-ConnectorExpertBlock $Setup
  $id = [string]([BitConverter]::ToUInt64([guid]::NewGuid().ToByteArray(), 0) -shr 8)
  $unicode = ($Setup.platform -eq 'mt5')
  $out = New-Object Collections.Generic.List[string]
  if ($template) {
    $read = Read-ConnectorText $template
    $unicode = $read.Unicode
    $skip = $false; $idSet = $false; $placed = $false
    foreach ($line in ($read.Text -split "`r?`n")) {
      if ($line -ceq '<expert>') { $skip = $true; continue }
      if ($skip) { if ($line -ceq '</expert>') { $skip = $false }; continue }
      if (-not $idSet -and $line.StartsWith('id=')) { $out.Add("id=$id"); $idSet = $true; continue }
      if (-not $placed -and (($Setup.platform -eq 'mt5' -and $line -ceq '<window>') -or ($Setup.platform -eq 'mt4' -and $line -ceq '</chart>'))) {
        foreach ($b in $block) { $out.Add($b) }
        if ($Setup.platform -eq 'mt5') { $out.Add('') }
        $placed = $true
      }
      $out.Add($line)
    }
  } elseif ($Setup.platform -eq 'mt5') {
    foreach ($l in @('<chart>', "id=$id", 'symbol=EURUSD', 'period_type=0', 'period_size=1') + $block +
        @('', '<window>', 'height=100.000000', 'objects=0', '', '<indicator>', 'name=Main', 'path=', 'apply=1', '</indicator>', '</window>', '</chart>')) { $out.Add($l) }
  } else {
    foreach ($l in @('<chart>', "id=$id", 'symbol=EURUSD', 'period=60', '<window>', 'height=100', '</window>') + $block + @('</chart>')) { $out.Add($l) }
  }
  $n = 1
  while ((Test-Path -LiteralPath (Join-Path $dir ('chart{0:D2}.chr' -f $n)))) { $n++ }
  $path = Join-Path $dir ('chart{0:D2}.chr' -f $n)
  Write-ConnectorText $path (($out -join "`n").TrimEnd("`n") + "`n") $unicode
  return @{ Profile = $profileName; Chart = $path }
}

function Enable-ConnectorAlgoTrading([string]$Data, [string]$Platform) {
  if ($Platform -eq 'mt5') {
    $common = [IO.Path]::Combine($Data, 'config', 'common.ini')
    if (Test-Path -LiteralPath $common) { Set-ConnectorIniValue $common 'Experts' 'Enabled' '1' $true }
  } else {
    $null = [IO.Directory]::CreateDirectory([IO.Path]::Combine($Data, 'config'))
    Set-ConnectorIniValue ([IO.Path]::Combine($Data, 'config', 'experts.ini')) 'Experts' 'Enabled' '1' $false
  }
}

function Get-ConnectorTerminalProcesses([string]$InstallPath, [string]$Exe) {
  $name = [IO.Path]::GetFileNameWithoutExtension($Exe)
  $want = if ($InstallPath) { [IO.Path]::GetFullPath((Join-Path $InstallPath $Exe)) } else { '' }
  return @(Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object {
    # Without a known installation folder every terminal of this platform counts.
    -not $want -or -not $_.Path -or ([string]::Equals($_.Path, $want, [StringComparison]::OrdinalIgnoreCase))
  })
}

function Stop-ConnectorTerminal([string]$InstallPath, [hashtable]$Names) {
  $running = @(Get-ConnectorTerminalProcesses $InstallPath $Names.Exe)
  if ($running.Count -eq 0) { return $false }
  Write-Host "Closing $($Names.App) so the connector can be attached..."
  # A terminal that is still loading (login, symbol sync) can ignore the first request: repeat it.
  $deadline = (Get-Date).AddSeconds(45)
  $nextClose = Get-Date
  while (@(Get-ConnectorTerminalProcesses $InstallPath $Names.Exe).Count -gt 0 -and (Get-Date) -lt $deadline) {
    if ((Get-Date) -ge $nextClose) {
      foreach ($process in (Get-ConnectorTerminalProcesses $InstallPath $Names.Exe)) {
        $null = $process.CloseMainWindow()
        # Also asks every window of the process (a dialog on top of the main window blocks CloseMainWindow). Not /F.
        $null = & taskkill.exe /PID $process.Id 2>&1
      }
      $nextClose = (Get-Date).AddSeconds(10)
    }
    Start-Sleep -Milliseconds 500
  }
  if (@(Get-ConnectorTerminalProcesses $InstallPath $Names.Exe).Count -gt 0) {
    $null = Read-Host "Please close $($Names.App) (File > Exit), then press Enter"
    $deadline = (Get-Date).AddSeconds(30)
    while (@(Get-ConnectorTerminalProcesses $InstallPath $Names.Exe).Count -gt 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (@(Get-ConnectorTerminalProcesses $InstallPath $Names.Exe).Count -gt 0) { throw "$($Names.App) is still running. Close it, then run the setup file again." }
  }
  return $true
}

# Downloads the release through the verified installer core and puts the EA in place (keeps a backup of a different EA file).
function Install-ConnectorEa([string]$Tag, [string]$Data, [hashtable]$Names) {
  $null = Assert-ConnectorTag $Tag
  $experts = [IO.Path]::Combine($Data, $Names.Mql, 'Experts')
  $target = Join-Path $experts $Names.File
  $stage = New-ConnectorPrivateStage
  try {
    $hashes = Get-ConnectorRelease $Tag $stage
    $expected = $hashes[$Names.File]
    if ((Test-Path -LiteralPath $target) -and (Get-ConnectorHash $target) -ceq $expected) { return 'current' }
    $incoming = Join-Path $experts ('.connector-incoming-' + [guid]::NewGuid().ToString('N'))
    Copy-Item -LiteralPath (Join-Path $stage $Names.File) -Destination $incoming
    if ((Get-ConnectorHash $incoming) -cne $expected) { Remove-Item -LiteralPath $incoming -Force; throw 'Staged copy mismatch.' }
    if (Test-Path -LiteralPath $target) {
      $backup = Join-Path $experts ('.connector-backup-' + [guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($Names.File))
      Invoke-ConnectorReplace $incoming $target $backup
    } else {
      [IO.File]::Move($incoming, $target)
    }
    if ((Get-ConnectorHash $target) -cne $expected) { throw 'Installation verification failed.' }
    return 'installed'
  } finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
  }
}

# "DLL loading is not allowed" lines for the connector in the newest MQL and terminal logs.
function Get-ConnectorDllRefusals([string]$Data, [hashtable]$Names) {
  $count = 0
  foreach ($dir in @([IO.Path]::Combine($Data, $Names.Mql, 'Logs'), [IO.Path]::Combine($Data, 'Logs'))) {
    $log = Get-ChildItem -LiteralPath $dir -Filter '*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $log) { continue }
    try { $text = (Read-ConnectorText $log.FullName).Text } catch { continue }
    $count += @($text -split "`r?`n" | Where-Object { $_ -match 'ConnectorEA' -and $_ -match 'DLL loading is not allowed' }).Count
  }
  return $count
}

function Wait-ConnectorStarted([string]$Data, [hashtable]$Names, [datetime]$Since, [int]$DllRefusalsBefore = 0) {
  $logs = [IO.Path]::Combine($Data, $Names.Mql, 'Logs')
  $deadline = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2
    if ((Get-ConnectorDllRefusals $Data $Names) -gt $DllRefusalsBefore) { return 'dll-blocked' }
    $log = Get-ChildItem -LiteralPath $logs -Filter '*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $log -or $log.LastWriteTime -lt $Since) { continue }
    try { $text = (Read-ConnectorText $log.FullName).Text } catch { continue }
    $line = @($text -split "`r?`n" | Where-Object { $_ -match 'Connector v' }) | Select-Object -Last 1
    if ($line -match 'transport=') { return 'running' }
  }
  return 'unknown'
}

# ---- No MetaTrader yet: offer the official MetaQuotes installer -----------------------------------
# Downloads come straight from MetaQuotes (we never re-host their installers) and must carry a valid
# Authenticode signature issued to MetaQuotes before they run.
function Get-ConnectorNotFoundMessage([hashtable]$Names) {
  return "No $($Names.App) found. Install $($Names.App), start it once and log in to your account, then run the setup file again."
}

function Test-ConnectorInteractive {
  return [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
}

function Get-ConnectorMetaQuotesUri([string]$Platform) {
  $name = if ($Platform -eq 'mt5') { 'mt5setup.exe' } else { 'mt4setup.exe' }
  return "https://download.mql5.com/cdn/web/metaquotes.software.corp/$Platform/$name"
}

function Assert-ConnectorMetaQuotesInstaller([string]$Path, [string]$App) {
  $item = Get-Item -LiteralPath $Path
  if ($item.Length -lt 1MB -or $item.Length -gt 500MB) { throw "The $App download has an unexpected size. Nothing was installed." }
  $head = New-Object byte[] 2
  $stream = [IO.File]::OpenRead($Path)
  try { $null = $stream.Read($head, 0, 2) } finally { $stream.Dispose() }
  if ($head[0] -ne 0x4D -or $head[1] -ne 0x5A) { throw "The $App installer is not a Windows program. Nothing was installed." }
  $signature = Get-AuthenticodeSignature -LiteralPath $Path
  if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
      $signature.SignerCertificate.Subject -notmatch '(^|,\s*)O=MetaQuotes') {
    throw "The $App installer is not signed by MetaQuotes. Nothing was installed."
  }
}

function Find-ConnectorInstalledTerminal([hashtable]$Names) {
  $found = @()
  foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
    foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue) {
      $exe = Join-Path $dir.FullName $Names.Exe
      if (Test-Path -LiteralPath $exe) { $found += Get-Item -LiteralPath $exe }
    }
  }
  if ($found.Count -eq 0) { return $null }
  return @($found | Sort-Object LastWriteTimeUtc -Descending)[0].FullName
}

function Install-ConnectorMetaTrader([hashtable]$Names, [string]$Platform) {
  if (-not (Test-ConnectorInteractive)) { throw (Get-ConnectorNotFoundMessage $Names) }
  Write-Host "If your broker gives you its own $($Names.App), answer n, install your broker's version, then run this setup file again."
  $answer = Read-Host "$($Names.App) isn't installed on this computer. Download and install it now? [Y/n]"
  if ($answer -and $answer.Trim() -notmatch '^(y|yes)$') { throw (Get-ConnectorNotFoundMessage $Names) }
  $stage = New-ConnectorPrivateStage
  try {
    $installer = Join-Path $stage ([IO.Path]::GetFileName((Get-ConnectorMetaQuotesUri $Platform)))
    Write-Host "Downloading $($Names.App) from MetaQuotes..."
    try {
      Invoke-WebRequest -UseBasicParsing -Uri (Get-ConnectorMetaQuotesUri $Platform) -OutFile $installer -TimeoutSec 1800
    } catch { throw "Could not download $($Names.App) from MetaQuotes. Check your internet connection and try again." }
    Assert-ConnectorMetaQuotesInstaller $installer $Names.App
    Write-Host "Running the $($Names.App) installer. Follow its steps and click Finish when it is done."
    # The installed terminal (checked below) is the success test; the installer's exit code is not reliable.
    $null = Start-Process -FilePath $installer -WorkingDirectory $stage -PassThru -Wait
  } finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
  }
  $exe = Find-ConnectorInstalledTerminal $Names
  if (-not $exe) { throw "$($Names.App) was not installed. Run the setup file again to retry." }
  if (@(Get-ConnectorTerminalProcesses (Split-Path -Parent $exe) $Names.Exe).Count -eq 0) {
    Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe)
  }
  $null = Read-Host "Log in to your broker account in $($Names.App) (File > Login to Trade Account), then press Enter here"
}

function Invoke-ConnectorSetup {
  $setup = Read-ConnectorSetup $env:CONNECTOR_SETUP
  $tag = [string]$env:CONNECTOR_RELEASE_TAG
  $null = Assert-ConnectorTag $tag
  $names = Get-ConnectorNames $setup.platform
  $data = $DataDirectory
  if (-not $data) {
    $portableRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
    $terminalRoots = @(([IO.Path]::Combine($env:APPDATA, 'MetaQuotes', 'Terminal')))
    $data = Find-ConnectorDataDirectory $setup.platform $terminalRoots $portableRoots
    if (-not $data) {
      Install-ConnectorMetaTrader $names $setup.platform
      # The terminal creates its data folder on first start: give it a moment.
      $deadline = (Get-Date).AddSeconds(60)
      while (-not $data -and (Get-Date) -lt $deadline) {
        $data = Find-ConnectorDataDirectory $setup.platform $terminalRoots $portableRoots
        if (-not $data) { Start-Sleep -Seconds 2 }
      }
      if (-not $data) { throw "$($names.App) is installed, but its data folder was not found. Start $($names.App) once and log in to your account, then run the setup file again." }
    }
  }
  if (-not (Test-Path -LiteralPath ([IO.Path]::Combine($data, $names.Mql, 'Experts')))) { throw "Not a $($names.App) data folder." }
  Write-Host "$($names.App) data folder: $data"
  $install = Get-ConnectorInstallDirectory $data $names.Exe
  $installPath = if ($install) { $install.Path } else { '' }
  $null = Stop-ConnectorTerminal $installPath $names
  $result = Install-ConnectorEa $tag $data $names
  if ($result -eq 'current') { Write-Host "EA already up to date ($tag)." } else { Write-Host "Installed the EA ($tag)." }
  $chart = Write-ConnectorChart $data $setup
  Write-Host "Attached the connector to a chart in profile `"$($chart.Profile)`" with your settings."
  Enable-ConnectorAlgoTrading $data $setup.platform
  $setupFile = [string]$env:CONNECTOR_SETUP_FILE
  if ($setupFile -and (Test-Path -LiteralPath $setupFile)) { Remove-Item -LiteralPath $setupFile -Force -ErrorAction SilentlyContinue }
  if ($NoRestart -or -not $install) {
    Write-Host "Done. Start $($names.App): the connector starts by itself and the connect page shows Connected."
    return
  }
  $dllRefusals = Get-ConnectorDllRefusals $data $names
  $since = Get-Date
  $arguments = @(if ($install.Portable) { '/portable' })
  Write-Host "Starting $($names.App)..."
  if ($arguments.Count -gt 0) {
    Start-Process -FilePath (Join-Path $install.Path $names.Exe) -WorkingDirectory $install.Path -ArgumentList $arguments
  } else {
    Start-Process -FilePath (Join-Path $install.Path $names.Exe) -WorkingDirectory $install.Path
  }
  switch (Wait-ConnectorStarted $data $names $since $dllRefusals) {
    'running' { Write-Host "The connector is running in $($names.App). Return to the connect page: it shows Connected within a minute." }
    'dll-blocked' { Write-Host "DLL imports are blocked for the connector, so $($names.App) did not start it. Run this setup file again, or open the EA's settings (Common tab), tick `"Allow DLL imports`", and click OK. If your prop firm does not allow DLLs, use the no-DLL build from the setup guide instead." }
    default { Write-Host "$($names.App) is starting. If you are asked to log in, log in to your account; the connector then starts by itself and the connect page shows Connected." }
  }
}

# Dot-sourcing (tests) loads the functions only.
if ($MyInvocation.InvocationName -ne '.') {
  try {
    Invoke-ConnectorSetup
  } catch {
    # Messages are ours and never contain the secret.
    [Console]::Error.WriteLine("Setup stopped: $($_.Exception.Message)")
    exit 1
  }
}
