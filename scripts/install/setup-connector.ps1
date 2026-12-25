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
#
# Update mode (-Update, started by the downloaded update file; no secret, no account data):
#   CONNECTOR_RELEASE_TAG  release to update to
# It finds every terminal that has the connector EA, keeps each one's build (standard or no-DLL), verifies the
# release checksums, replaces only the EA file, and restarts the terminals it had to close. Charts, inputs
# and account data are never changed, and open positions and orders are never touched. It reads the connector
# settings from the connector's own chart only to sign the same setup ping the setup sends (the new installer
# version); the secret is never printed or sent.
[CmdletBinding()]
param(
  [string]$DataDirectory = '',
  [switch]$NoRestart,
  [switch]$Update,
  [switch]$Yes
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
  $problem = Get-ConnectorSettingsProblem $setup
  if ($problem) { throw "Invalid $problem in the settings." }
  return $setup
}

# The first setting that is not well formed, or $null.
function Get-ConnectorSettingsProblem([hashtable]$Setup) {
  if ($Setup.ingest_url -cnotmatch '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/[A-Za-z0-9._~/%-]*$') { return 'ingest URL' }
  if ($Setup.connector_id -cnotmatch '^[A-Za-z0-9-]{8,64}$') { return 'connector id' }
  if ($Setup.connector_secret -cnotmatch '^[A-Za-z0-9_=+/.-]{16,256}$') { return 'connector secret' }
  if ($Setup.secret_version -cnotmatch '^[0-9]{1,6}$') { return 'secret version' }
  return $null
}

# ---- Setup ping: a signed progress report (step, ok/fail, a short reason code, installer version, OS; never the
# secret or account data), so a stalled setup shows where it stopped. A failed ping never affects setup. -------
$script:SetupPing = $null
$script:SetupStep = 'started'

function Initialize-ConnectorSetupPing([hashtable]$Setup, [string]$Tag) {
  $script:SetupStep = 'started'
  $script:SetupPing = $null
  if ($env:CONNECTOR_SETUP_PING -eq 'off') { return }
  # Pings go to the connector's own ingest URL; only a loopback http address may replace it (tests).
  $url = "$($Setup.ingest_url)/setup-ping"
  if ($env:CONNECTOR_PING_BASE -cmatch '^http://(127\.0\.0\.1|localhost)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$') { $url = "$($env:CONNECTOR_PING_BASE)/setup-ping" }
  $script:SetupPing = @{
    Url = $url; Platform = $Setup.platform; SecretVersion = $Setup.secret_version; Secret = $Setup.connector_secret
    Version = $Tag.Substring(1); Failures = 0
  }
}

# HMAC-SHA256 (lowercase hex) of the body bytes, the same signature the EA puts on every ingress request.
function Get-ConnectorBodySignature([string]$Secret, [byte[]]$Body) {
  $hmac = New-Object Security.Cryptography.HMACSHA256 (,[Text.Encoding]::UTF8.GetBytes($Secret))
  try { return (($hmac.ComputeHash($Body) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $hmac.Dispose() }
}

function Send-ConnectorSetupPing([string]$Step, [string]$Status, [string]$Reason = '') {
  $ping = $script:SetupPing
  if (-not $ping) { return }
  try {
    $reasonJson = if ($Reason) { '"reason":"' + $Reason + '",' } else { '' }
    $json = '{"payload":{"installer_version":"' + $ping.Version + '","os":"windows",' + $reasonJson + '"source":"installer","status":"' + $Status + '","step":"' + $Step + '"},"platform":"' + $ping.Platform + '","secret_version":' + $ping.SecretVersion + ',"sequence":0}'
    $body = [Text.Encoding]::UTF8.GetBytes($json)
    $wire = -join [char[]](88,45,70,105,110,97,116,105,99,45)   # request header prefix (installer files carry no brand name)
    $headers = @{
      ($wire + 'Timestamp') = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
      ($wire + 'Signature') = (Get-ConnectorBodySignature $ping.Secret $body)
    }
    $null = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $ping.Url -Body $body -ContentType 'application/json' -Headers $headers -TimeoutSec 5 -ErrorAction Stop
    $ping.Failures = 0
  } catch {
    # Two failures in a row (offline) end the pings.
    $ping.Failures++
    if ($ping.Failures -ge 2) { $script:SetupPing = $null }
  }
}

# Short reason code for a setup that stopped in $Step with this message (messages are ours; the code never holds text of the error).
function Get-ConnectorFailReason([string]$Step, [string]$Message) {
  switch ($Step) {
    'found_terminal' {
      if ($Message -match 'data folder was not found') { return 'data_folder_not_found' }
      if ($Message -match '^Not a .* data folder') { return 'data_dir_invalid' }
      if ($Message -match 'MetaQuotes|installer|was not installed|unexpected size') { return 'metatrader_install_failed' }
      return 'terminal_not_found'
    }
    'closed_terminal' { return 'terminal_still_running' }
    'installed_ea' {
      if ($Message -match 'provenance') { return 'provenance_failed' }
      if ($Message -match 'Checksum|checksum|manifest|mismatch') { return 'checksum_mismatch' }
      if ($Message -match 'remote server|Unable to connect|could not be resolved|timed out|rate limit|\(40[0-9]\)|\(50[0-9]\)|Incomplete download') { return 'download_failed' }
      return 'ea_install_failed'
    }
    'attached_chart' { return 'chart_write_failed' }
    'enabled_algo' { return 'algo_flag_failed' }
    'restarted' { return 'terminal_start_failed' }
    default { return 'setup_failed' }
  }
}

function Get-ConnectorNames([string]$Platform) {
  if ($Platform -eq 'mt5') {
    return @{ Ea = 'MT5ConnectorEA'; File = 'MT5ConnectorEA.ex5'; NoDllFile = 'MT5ConnectorEANoDLL.ex5'; Mql = 'MQL5'; Exe = 'terminal64.exe'; App = 'MetaTrader 5' }
  }
  return @{ Ea = 'MT4ConnectorEA'; File = 'MT4ConnectorEA.ex4'; NoDllFile = 'MT4ConnectorEANoDLL.ex4'; Mql = 'MQL4'; Exe = 'terminal.exe'; App = 'MetaTrader 4' }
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
function Find-ConnectorDataDirectories([string]$Platform, [string[]]$Roots, [string[]]$PortableRoots) {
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
  return @($found | Sort-Object { Get-ConnectorActivity $_ $names.Mql } -Descending)
}

# The data folder of the terminal the trader used last, or $null.
function Find-ConnectorDataDirectory([string]$Platform, [string[]]$Roots, [string[]]$PortableRoots) {
  $found = @(Find-ConnectorDataDirectories $Platform $Roots $PortableRoots)
  if ($found.Count -eq 0) { return $null }
  return $found[0]
}

# The account server the terminal last used; '' when unknown. MT5 writes it to config\common.ini. MT4's settings
# files are binary: it keeps history\<server>\symbols.raw for each server it has used.
function Get-ConnectorLastServer([string]$Data, [string]$Platform) {
  if ($Platform -eq 'mt5') { return [string](Get-ConnectorIniValue ([IO.Path]::Combine($Data, 'config', 'common.ini')) 'Common' 'Server') }
  $used = @(Get-ChildItem -LiteralPath ([IO.Path]::Combine($Data, 'history')) -Directory -Force -ErrorAction SilentlyContinue |
      ForEach-Object { Get-Item -LiteralPath (Join-Path $_.FullName 'symbols.raw') -ErrorAction SilentlyContinue } |
      Sort-Object LastWriteTimeUtc -Descending)
  if ($used.Count -eq 0) { return '' }
  return $used[0].Directory.Name
}

# Several terminals on one computer (the broker's own, MetaQuotes', a prop firm's) is normal: never guess
# silently. List them with the account server each last used; the trader picks (Enter = the one used most
# recently). Without a keyboard (-Yes, redirected input) the most recent is used and the list says how to pick another.
function Get-ConnectorDataDirectoryLabel([string]$Directory, [string]$Mql) {
  $server = Get-ConnectorLastServer $Directory $(if ($Mql -eq 'MQL4') { 'mt4' } else { 'mt5' })
  if (-not $server) { $server = 'not logged in yet' }
  $when = Get-ConnectorActivity $Directory $Mql
  if ($when -gt [datetime]::MinValue) { return "$server, last used $($when.ToLocalTime().ToString('yyyy-MM-dd HH:mm'))" }
  return $server
}

function Select-ConnectorDataDirectory([string]$Platform, [string[]]$Roots, [string[]]$PortableRoots, [bool]$AssumeYes) {
  $found = @(Find-ConnectorDataDirectories $Platform $Roots $PortableRoots)
  if ($found.Count -eq 0) { return $null }
  if ($found.Count -eq 1) { return $found[0] }
  $names = Get-ConnectorNames $Platform
  Write-Host "Found $($found.Count) $($names.App) terminals on this computer:"
  for ($i = 0; $i -lt $found.Count; $i++) {
    Write-Host ("  {0}) {1}" -f ($i + 1), $found[$i])
    Write-Host ("     {0}" -f (Get-ConnectorDataDirectoryLabel $found[$i] $names.Mql))
  }
  if (-not $AssumeYes -and (Test-ConnectorInteractive)) {
    # Setup stops at this question until the trader answers: say so (reports the last finished step, so it reads as waiting, not failed).
    Send-ConnectorSetupPing 'started' 'ok' 'waiting_choose_terminal'
    $answer = (Read-Host 'Which one do you trade in? Enter its number [1]').Trim()
    if (-not $answer) { return $found[0] }
    $number = 0
    if (-not [int]::TryParse($answer, [ref]$number) -or $number -lt 1 -or $number -gt $found.Count) {
      throw 'That is not one of the numbers above. Run the setup file again.'
    }
    return $found[$number - 1]
  }
  Write-Host 'Using number 1, the most recently used. To pick another, run the setup with -DataDirectory <folder>.'
  return $found[0]
}

# A chart only opens when its symbol exists at the broker (a chart for a missing symbol is dropped and the EA
# never runs). With no chart to copy, use a symbol this terminal already holds history for (prefer EURUSD*).
function Get-ConnectorChartSymbol([string]$Data, [string]$Platform) {
  $server = Get-ConnectorLastServer $Data $Platform
  $symbols = @()
  if ($server) {
    if ($Platform -eq 'mt5') {
      $dir = [IO.Path]::Combine($Data, 'bases', $server, 'history')
      if (Test-Path -LiteralPath $dir) { $symbols = @(Get-ChildItem -LiteralPath $dir -Directory -Force | ForEach-Object { $_.Name }) }
    } else {
      $dir = [IO.Path]::Combine($Data, 'history', $server)
      if (Test-Path -LiteralPath $dir) {
        $symbols = @(Get-ChildItem -LiteralPath $dir -Filter '*.hst' -File -Force | ForEach-Object {
            if ($_.BaseName -match '^(.*[^0-9])(1|5|15|30|60|240|1440|10080|43200)$') { $Matches[1] }
          } | Sort-Object -Unique)
      }
    }
  }
  $symbols = @($symbols | Where-Object { $_ -match '^[A-Za-z0-9._#-]+$' })
  $preferred = @($symbols | Where-Object { $_ -match '^EURUSD' })
  if ($preferred.Count -gt 0) { return $preferred[0] }
  if ($symbols.Count -gt 0) { return $symbols[0] }
  return 'EURUSD'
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

# Limits a file to the current user (no inherited access). The chart holds the connector secret.
function Set-ConnectorOwnerOnlyAcl([string]$Path) {
  if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {  # fixtures on Linux/macOS
    [IO.File]::SetUnixFileMode($Path, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
    return
  }
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
  $acl = New-Object Security.AccessControl.FileSecurity
  $acl.SetAccessRuleProtection($true, $false)
  $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($user, 'FullControl', 'Allow')))
  Set-Acl -LiteralPath $Path -AclObject $acl
}

# Writes through a temp file and replaces the target in one step, so a crash never leaves the user's file missing.
# -Private creates the temp file owner-only before the content (a secret) goes in; it applies to a new file.
function Write-ConnectorText([string]$Path, [string]$Text, [bool]$Unicode, [switch]$Private) {
  $text = ($Text -replace "`r`n", "`n") -replace "`n", "`r`n"
  if ($Unicode) {
    $bytes = [byte[]](0xFF, 0xFE) + [Text.Encoding]::Unicode.GetBytes($text)
  } else {
    $bytes = [Text.Encoding]::Default.GetBytes($text)
  }
  $temp = "$Path.connector-tmp"
  if (Test-Path -LiteralPath $temp) { [IO.File]::Delete($temp) }
  if ($Private) {
    [IO.File]::WriteAllBytes($temp, [byte[]]@())
    Set-ConnectorOwnerOnlyAcl $temp
  }
  [IO.File]::WriteAllBytes($temp, $bytes)
  if (Test-Path -LiteralPath $Path) {
    # An explicit discard path: PS 5.1 marshals null strings as empty.
    $discard = "$Path.connector-old"
    if (Test-Path -LiteralPath $discard) { [IO.File]::Delete($discard) }
    [IO.File]::Replace($temp, $Path, $discard)
    [IO.File]::Delete($discard)
  } else {
    [IO.File]::Move($temp, $Path)
  }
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
  # flags 343: live trading (4), DLL imports (64) and external experts (256) allowed for this EA, plus MT4's defaults.
  return @('<expert>', "name=$($names.Ea)", 'flags=343', 'window_num=0') + $inputs + @('</expert>')
}

# The profile the terminal last used and its chart folder.
function Get-ConnectorChartProfile([string]$Data, [string]$Platform) {
  if ($Platform -eq 'mt5') {
    $name = Get-ConnectorIniValue ([IO.Path]::Combine($Data, 'config', 'common.ini')) 'Charts' 'ProfileLast'
    if (-not $name) { $name = 'Default' }
    return @{ Name = $name; Directory = [IO.Path]::Combine($Data, 'MQL5', 'Profiles', 'Charts', $name) }
  }
  $last = [IO.Path]::Combine($Data, 'profiles', 'lastprofile.ini')
  $name = if (Test-Path -LiteralPath $last) { ([IO.File]::ReadAllLines($last) | Select-Object -First 1) } else { '' }
  if (-not $name) { $name = 'default' }
  return @{ Name = $name; Directory = [IO.Path]::Combine($Data, 'profiles', $name) }
}

# The connector settings of the terminal's own connector chart (to sign the update's setup ping), or $null.
# Never printed.
function Get-ConnectorChartSettings([string]$Data, [string]$Platform) {
  $names = Get-ConnectorNames $Platform
  $dir = (Get-ConnectorChartProfile $Data $Platform).Directory
  foreach ($chart in @(Get-ChildItem -LiteralPath $dir -Filter '*.chr' -File -Force -ErrorAction SilentlyContinue | Sort-Object Name)) {
    try { $text = (Read-ConnectorText $chart.FullName).Text } catch { continue }
    $values = $null; $mine = $false
    foreach ($line in ($text -split "`r?`n")) {
      if ($line -ceq '<expert>') { $values = @{}; $mine = $false; continue }
      if ($null -eq $values) { continue }
      if ($line -ceq '</expert>') {
        if ($mine) {
          $setup = @{
            platform = $Platform; ingest_url = [string]$values['IngestUrl']; connector_id = [string]$values['ConnectorId']
            connector_secret = [string]$values['ConnectorSecret']; secret_version = [string]$values['SecretVersion']
          }
          if (Get-ConnectorSettingsProblem $setup) { return $null }
          return $setup
        }
        $values = $null; continue
      }
      if ($line -ceq "name=$($names.Ea)" -or $line -ceq "name=$($names.Ea)NoDLL") { $mine = $true; continue }
      $pair = $line.Split('=', 2)
      if ($pair.Count -eq 2) { $values[$pair[0]] = $pair[1] }
    }
  }
  return $null
}

# The update reports the installer version it just installed the same way the setup does.
function Send-ConnectorUpdatePing([string]$Data, [string]$Platform, [string]$Tag, [string]$Status, [string]$Reason) {
  try {
    $setup = Get-ConnectorChartSettings $Data $Platform
    if (-not $setup) { return }
    Initialize-ConnectorSetupPing $setup $Tag
    Send-ConnectorSetupPing 'waiting_login' $Status $Reason
  } catch { } finally { $script:SetupPing = $null }
}

# Attaches the EA to a chart of the terminal's last profile. The terminal must be closed: it rewrites
# its profile on exit. A rerun replaces the earlier chart instead of adding a second EA.
function Write-ConnectorChart([string]$Data, [hashtable]$Setup) {
  $names = Get-ConnectorNames $Setup.platform
  $chartProfile = Get-ConnectorChartProfile $Data $Setup.platform
  $profileName = $chartProfile.Name; $dir = $chartProfile.Directory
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
    $symbol = Get-ConnectorChartSymbol $Data 'mt5'
    foreach ($l in @('<chart>', "id=$id", "symbol=$symbol", 'period_type=0', 'period_size=1') + $block +
        @('', '<window>', 'height=100.000000', 'objects=0', '', '<indicator>', 'name=Main', 'path=', 'apply=1', '</indicator>', '</window>', '</chart>')) { $out.Add($l) }
  } else {
    $symbol = Get-ConnectorChartSymbol $Data 'mt4'
    foreach ($l in @('<chart>', "id=$id", "symbol=$symbol", 'period=60', '<window>', 'height=100', '</window>') + $block + @('</chart>')) { $out.Add($l) }
  }
  $n = 1
  while ((Test-Path -LiteralPath (Join-Path $dir ('chart{0:D2}.chr' -f $n)))) { $n++ }
  $path = Join-Path $dir ('chart{0:D2}.chr' -f $n)
  Write-ConnectorText $path (($out -join "`n").TrimEnd("`n") + "`n") $unicode -Private
  return @{ Profile = $profileName; Chart = $path }
}

# MT4's experts.ini is a binary file (400 as a 32-bit number first, 4388 bytes). AutoTrading is the number at
# byte 36. Never rewrite it as text: that loses the trader's Expert Advisor options and WebRequest list.
function Read-ConnectorMt4Options([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  $bytes = [IO.File]::ReadAllBytes($Path)
  if ($bytes.Length -ne 4388 -or [BitConverter]::ToInt32($bytes, 0) -ne 400) { return $null }
  return , $bytes
}

function Test-ConnectorMt4AutoTrading([string]$Path) {
  $bytes = Read-ConnectorMt4Options $Path
  return ($null -ne $bytes -and [BitConverter]::ToInt32($bytes, 36) -eq 1)
}

function Enable-ConnectorMt4AutoTrading([string]$Path) {
  $bytes = Read-ConnectorMt4Options $Path
  if ($null -eq $bytes) { return $false }
  [BitConverter]::GetBytes([int]1).CopyTo($bytes, 36)
  [IO.File]::WriteAllBytes($Path, $bytes)
  return $true
}

$script:AutoTradingHint = 'To place orders through the connector, also turn AutoTrading on in MetaTrader 4 (the toolbar button).'

# An MT4 that never saved its Expert Advisor options has no experts.ini. We do not make that binary file up:
# MetaTrader writes it, with its own defaults, when it starts with MetaQuotes' startup setting ExpertsTrades=true.
# With -CanStart (we start the terminal next) returns the startup file to pass to it, else $null.
function Enable-ConnectorAlgoTrading([string]$Data, [string]$Platform, [bool]$CanStart = $false) {
  if ($Platform -eq 'mt5') {
    $common = [IO.Path]::Combine($Data, 'config', 'common.ini')
    if (Test-Path -LiteralPath $common) { Set-ConnectorIniValue $common 'Experts' 'Enabled' '1' $true }
    return $null
  }
  $options = [IO.Path]::Combine($Data, 'config', 'experts.ini')
  if (Enable-ConnectorMt4AutoTrading $options) { return $null }
  if ($CanStart -and -not (Test-Path -LiteralPath $options) -and (Test-Path -LiteralPath ([IO.Path]::Combine($Data, 'config')))) {
    $startup = [IO.Path]::Combine($Data, 'config', 'connector-start.ini')
    [IO.File]::WriteAllText($startup, "ExpertsTrades=true`r`n")
    return $startup
  }
  Write-Host $script:AutoTradingHint
  return $null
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
  if ($Update) { Write-Host "Closing $($Names.App)..." } else { Write-Host "Closing $($Names.App) so the connector can be attached..." }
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
    Send-ConnectorSetupPing 'found_terminal' 'ok' 'waiting_close_terminal'
    $null = Read-Host "Please close $($Names.App) (File > Exit), then press Enter"
    $deadline = (Get-Date).AddSeconds(30)
    while (@(Get-ConnectorTerminalProcesses $InstallPath $Names.Exe).Count -gt 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (@(Get-ConnectorTerminalProcesses $InstallPath $Names.Exe).Count -gt 0) { throw "$($Names.App) is still running. Close it, then run the setup file again." }
  }
  return $true
}

# Puts one verified file of a downloaded release in the terminal's Experts folder under $FileName (keeps a backup of a
# different file there, and only the newest backup). $Asset is the release file whose bytes are installed.
function Install-ConnectorEaFile([string]$Stage, [hashtable]$Hashes, [string]$Experts, [string]$Asset, [string]$FileName) {
  $expected = $Hashes[$Asset]
  Assert-ConnectorPlainPath $Experts
  $target = Join-Path $Experts $FileName
  $lockPath = Join-Path $Experts '.connector-install.lock'
  $lock = $null; $incoming = $null
  try {
    # CreateNew refuses an existing lock (including a reparse point), like the verified installer core.
    $lock = [IO.File]::Open($lockPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    if (Test-Path -LiteralPath $target) {
      Assert-ConnectorPlainPath $target
      if ((Get-Item -LiteralPath $target).PSIsContainer) { throw 'Occupied target.' }
      if ((Get-ConnectorHash $target) -ceq $expected) { return 'current' }
    }
    $incoming = Join-Path $Experts ('.connector-incoming-' + [guid]::NewGuid().ToString('N'))
    $source = [IO.File]::OpenRead((Join-Path $Stage $Asset))
    try {
      $dest = [IO.File]::Open($incoming, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try { $source.CopyTo($dest); $dest.Flush($true) } finally { $dest.Dispose() }
    } finally { $source.Dispose() }
    if ((Get-ConnectorHash $incoming) -cne $expected) { throw 'Staged copy mismatch.' }
    Assert-ConnectorPlainPath $incoming
    if (Test-Path -LiteralPath $target) {
      Assert-ConnectorPlainPath $target
      # Refuse an occupied (running) file instead of failing half way.
      $probe = [IO.File]::Open($target, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
      $probe.Dispose()
      $extension = [IO.Path]::GetExtension($FileName)
      $backup = Join-Path $Experts ('.connector-backup-' + [guid]::NewGuid().ToString('N') + $extension)
      Invoke-ConnectorReplace $incoming $target $backup
      foreach ($old in @(Get-ChildItem -LiteralPath $Experts -Filter ('.connector-backup-*' + $extension) -File -Force | Where-Object { $_.FullName -cne $backup })) {
        Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
      }
    } else {
      [IO.File]::Move($incoming, $target)
    }
    if ((Get-ConnectorHash $target) -cne $expected) { throw 'Installation verification failed.' }
    return 'installed'
  } finally {
    if ($incoming -and [IO.File]::Exists($incoming)) { [IO.File]::Delete($incoming) }
    if ($lock) { $lock.Dispose(); [IO.File]::Delete($lockPath) }
  }
}

# Downloads the release through the verified installer core and puts the EA in place (keeps a backup of a different EA file).
function Install-ConnectorEa([string]$Tag, [string]$Data, [hashtable]$Names, [scriptblock]$BeforeInstall) {
  $null = Assert-ConnectorTag $Tag
  $experts = [IO.Path]::Combine($Data, $Names.Mql, 'Experts')
  $stage = New-ConnectorPrivateStage
  try {
    $hashes = Get-ConnectorRelease $Tag $stage
    if ($BeforeInstall) { $null = & $BeforeInstall }
    return Install-ConnectorEaFile $stage $hashes $experts $Names.File $Names.File
  } finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
  }
}

# MT5 logs "DLL loading is not allowed" with the EA's name; MT4 logs "Cannot call 'wininet.dll::...', DLL is not
# allowed" without it.
$script:DllRefusalPattern = "ConnectorEA.*DLL loading is not allowed|'wininet\.dll::[A-Za-z]+', DLL is not allowed"

# Those lines in the newest MQL and terminal logs.
function Get-ConnectorDllRefusals([string]$Data, [hashtable]$Names) {
  $count = 0
  foreach ($dir in @([IO.Path]::Combine($Data, $Names.Mql, 'Logs'), [IO.Path]::Combine($Data, 'Logs'))) {
    $log = Get-ChildItem -LiteralPath $dir -Filter '*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $log) { continue }
    try { $text = (Read-ConnectorText $log.FullName).Text } catch { continue }
    $count += @($text -split "`r?`n" | Where-Object { $_ -match $script:DllRefusalPattern }).Count
  }
  return $count
}

# The EA only runs once the terminal is logged in. MetaTrader writes Login and Server to common.ini after a
# login; without them it starts at a login window and the connector never starts. Say which it will be.
function Get-ConnectorLoginHint([string]$Data, [hashtable]$Names) {
  $platform = if ($Names.Mql -eq 'MQL4') { 'mt4' } else { 'mt5' }
  $server = Get-ConnectorLastServer $Data $platform
  # MT4 has no readable login number; a server it holds data for means it has logged in.
  $login = if ($platform -eq 'mt4') { $server } else { [string](Get-ConnectorIniValue ([IO.Path]::Combine($Data, 'config', 'common.ini')) 'Common' 'Login') }
  if ($login -and $login -ne '0' -and $server) {
    return "$($Names.App) last logged in to server $server and should sign in by itself. If it shows a login window, log in to your account."
  }
  return "ACTION NEEDED: log in to your account in $($Names.App) now (File, Login to Trade Account). The connector only starts after you are logged in."
}

# MT4 holds its log lines in memory for many minutes, so its EA also writes how it started to this file.
# Remove it before starting the terminal.
function Get-ConnectorStartStatePath([string]$Data, [hashtable]$Names) {
  return [IO.Path]::Combine($Data, $Names.Mql, 'Files', 'connector-start.txt')
}

# The newest MQL log and the number of EA start lines in it: the log is the day's, so it holds earlier runs too.
function Get-ConnectorStartLines([string]$Data, [hashtable]$Names) {
  $log = Get-ChildItem -LiteralPath ([IO.Path]::Combine($Data, $Names.Mql, 'Logs')) -Filter '*.log' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $log) { return @{ Path = ''; Count = 0; Time = [datetime]::MinValue } }
  try { $text = (Read-ConnectorText $log.FullName).Text } catch { $text = '' }
  $count = @($text -split "`r?`n" | Where-Object { $_ -match 'Connector v.*transport=' }).Count
  return @{ Path = $log.FullName; Count = $count; Time = $log.LastWriteTime }
}

# Waits up to 2 minutes for the EA to start: the file it writes, or (MT5, fallback) a new start line in the MQL log.
# Before starting the terminal, remove the file and take both counts.
function Wait-ConnectorStarted([string]$Data, [hashtable]$Names, [datetime]$Since, [int]$DllRefusalsBefore = 0, [hashtable]$StartLinesBefore = $null) {
  $deadline = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2
    $state = ''
    try { $state = [IO.File]::ReadAllText((Get-ConnectorStartStatePath $Data $Names)).Trim() } catch { $state = '' }
    if ($state -ceq 'running' -or $state -ceq 'dll-blocked') { return $state }
    if ((Get-ConnectorDllRefusals $Data $Names) -gt $DllRefusalsBefore) { return 'dll-blocked' }
    # An MT4 start line in the log can be an earlier run's, written out late: only the file counts there.
    if ($Names.Mql -eq 'MQL4') { continue }
    $now = Get-ConnectorStartLines $Data $Names
    if ($now.Time -lt $Since) { continue }
    $before = if ($StartLinesBefore -and $StartLinesBefore.Path -ceq $now.Path) { $StartLinesBefore.Count } else { 0 }
    if ($now.Count -gt $before) { return 'running' }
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
  Send-ConnectorSetupPing 'started' 'ok' 'waiting_install_choice'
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
  Send-ConnectorSetupPing 'started' 'ok' 'waiting_first_login'
  $null = Read-Host "Log in to your broker account in $($Names.App) (File > Login to Trade Account), then press Enter here"
}

# ---- Update: keep the terminal's connector settings, replace only the EA file -----------------------
# Which chart settings let the EA use DLLs: MT5 expertmode bit 4, MT4 flags bit 64.
# Returns $true / $false for the charts that carry the standard EA, $null when no chart carries it.
function Get-ConnectorChartDllAllowed([string]$Data, [string]$Platform) {
  $names = Get-ConnectorNames $Platform
  $dirs = if ($Platform -eq 'mt5') { @([IO.Path]::Combine($Data, 'MQL5', 'Profiles', 'Charts'), [IO.Path]::Combine($Data, 'Profiles', 'Charts')) } else { @([IO.Path]::Combine($Data, 'profiles')) }
  $key = if ($Platform -eq 'mt5') { 'expertmode' } else { 'flags' }
  $bit = if ($Platform -eq 'mt5') { 4 } else { 64 }
  $seen = $false
  foreach ($root in $dirs) {
    if (-not (Test-Path -LiteralPath $root)) { continue }
    foreach ($chart in @(Get-ChildItem -LiteralPath $root -Filter '*.chr' -File -Recurse -Force -ErrorAction SilentlyContinue)) {
      try { $text = (Read-ConnectorText $chart.FullName).Text } catch { continue }
      $inExpert = $false; $mine = $false; $value = -1
      foreach ($line in ($text -split "`r?`n")) {
        if ($line -ceq '<expert>') { $inExpert = $true; $mine = $false; $value = -1; continue }
        if ($line -ceq '</expert>') {
          if ($inExpert -and $mine) { $seen = $true; if ($value -ge 0 -and (($value -band $bit) -ne 0)) { return $true } }
          $inExpert = $false; continue
        }
        if (-not $inExpert) { continue }
        if ($line -ceq "name=$($names.Ea)") { $mine = $true }
        elseif ($line.StartsWith("$key=")) { $parsed = 0; if ([int]::TryParse($line.Substring($key.Length + 1), [ref]$parsed)) { $value = $parsed } }
      }
    }
  }
  if ($seen) { return $false }
  return $null
}

# The release file whose bytes belong in an installed EA file. The no-DLL file stays the no-DLL build. The standard
# file stays standard only where its chart lets it use DLLs; releases before v1.0.7 sent through WebRequest and need
# no DLL, so a terminal without DLL permission (or without a chart) gets the no-DLL build, which behaves the same way.
function Resolve-ConnectorUpdateAsset([hashtable]$Names, [string]$InstalledFile, $DllAllowed) {
  if ($InstalledFile -ceq $Names.NoDllFile) { return $Names.NoDllFile }
  if ($DllAllowed -eq $true) { return $Names.File }
  return $Names.NoDllFile
}

# MetaTrader 4 refused this connector its DLL import and no chart allows it now: an install from a setup file
# before v1.0.26, or "Allow DLL imports" unticked. The update cannot repair it (MetaTrader removes a refused EA
# from its chart, settings included) and the no-DLL build would not help. MT4 writes its logs out when it exits, so
# a running terminal may not show the refusal yet: ask before (to say so up front) and again once it is closed.
function Test-ConnectorMt4DllRefused([string]$Data, [string]$Platform) {
  $names = Get-ConnectorNames $Platform
  if ($Platform -ne 'mt4' -or (Test-Path -LiteralPath ([IO.Path]::Combine($Data, $names.Mql, 'Experts', $names.NoDllFile)))) { return $false }
  if ((Get-ConnectorChartDllAllowed $Data $Platform) -eq $true) { return $false }
  $state = ''
  try { $state = [IO.File]::ReadAllText((Get-ConnectorStartStatePath $Data $names)).Trim() } catch { $state = '' }
  if ($state -ceq 'dll-blocked') { return $true }
  foreach ($log in @(Get-ChildItem -LiteralPath ([IO.Path]::Combine($Data, $names.Mql, 'Logs')) -Filter '*.log' -File -ErrorAction SilentlyContinue)) {
    try { $text = (Read-ConnectorText $log.FullName).Text } catch { continue }
    if ($text -match $script:DllRefusalPattern) { return $true }
  }
  return $false
}

# One entry per terminal that has the connector EA: the files to look at and what to do with each.
function Get-ConnectorUpdatePlan([string]$Platform, [string]$Data, [hashtable]$Hashes) {
  $names = Get-ConnectorNames $Platform
  $experts = [IO.Path]::Combine($Data, $names.Mql, 'Experts')
  $items = @()
  $dll = $null; $dllRead = $false
  foreach ($file in @($names.File, $names.NoDllFile)) {
    $path = Join-Path $experts $file
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    if (-not $dllRead -and $file -ceq $names.File) { $dll = Get-ConnectorChartDllAllowed $Data $Platform; $dllRead = $true }
    $asset = Resolve-ConnectorUpdateAsset $names $file $dll
    $build = if ($asset -ceq $names.NoDllFile) { 'no-DLL' } else { 'standard' }
    $status = if (-not $Hashes.ContainsKey($asset)) { 'unavailable' }
      elseif ((Get-ConnectorHash $path) -ceq $Hashes[$asset]) { 'current' } else { 'update' }
    if ($status -eq 'update' -and $asset -cne $file -and (Test-ConnectorMt4DllRefused $Data $Platform)) { $status = 'broken' }
    $items += @{ File = $file; Asset = $asset; Build = $build; Status = $status }
  }
  return $items
}

function Get-ConnectorUpdateTerminals([string]$Only) {
  $portableRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
  $terminalRoots = @(([IO.Path]::Combine($env:APPDATA, 'MetaQuotes', 'Terminal')))
  $terminals = @()
  foreach ($platform in @('mt5', 'mt4')) {
    $names = Get-ConnectorNames $platform
    $dirs = if ($Only) {
      if (Test-Path -LiteralPath ([IO.Path]::Combine($Only, $names.Mql, 'Experts'))) { @($Only) } else { @() }
    } else { @(Find-ConnectorDataDirectories $platform $terminalRoots $portableRoots) }
    foreach ($dir in $dirs) {
      $experts = [IO.Path]::Combine($dir, $names.Mql, 'Experts')
      if ((Test-Path -LiteralPath (Join-Path $experts $names.File)) -or (Test-Path -LiteralPath (Join-Path $experts $names.NoDllFile))) {
        $terminals += @{ Platform = $platform; Names = $names; Data = $dir }
      }
    }
  }
  return $terminals
}

function Invoke-ConnectorUpdate {
  $tag = [string]$env:CONNECTOR_RELEASE_TAG
  $null = Assert-ConnectorTag $tag
  $terminals = @(Get-ConnectorUpdateTerminals $DataDirectory)
  if ($terminals.Count -eq 0) {
    throw 'No MetaTrader with the connector was found. Use the setup file from the connect page to install it.'
  }
  $stage = New-ConnectorPrivateStage
  try {
    $hashes = Get-ConnectorRelease $tag $stage
    $work = @()
    $unrepairable = 0
    foreach ($terminal in $terminals) {
      Write-Host "$($terminal.Names.App): $($terminal.Data)"
      $plan = @(Get-ConnectorUpdatePlan $terminal.Platform $terminal.Data $hashes)
      foreach ($item in $plan) {
        if ($item.Status -eq 'broken') {
          $unrepairable++
          Write-Host "  This install can't be repaired by the update. $($terminal.Names.App) blocked DLL imports for the connector and removed it from its chart, settings included. To repair it, download a new setup file from the connection page and run it. Nothing is changed here."
          continue
        }
        $text = switch ($item.Status) {
          'update' { "will be updated to $tag" }
          'current' { "is already $tag" }
          default { "has no $($item.Build) build in $tag and stays as it is" }
        }
        Write-Host "  $($item.File) ($($item.Build) build) $text."
        if ($item.Status -eq 'update' -and $terminal.Platform -eq 'mt4' -and $item.Asset -cne $item.File) {
          $install = Get-ConnectorInstallDirectory $terminal.Data $terminal.Names.Exe
          if (@(Get-ConnectorTerminalProcesses $(if ($install) { $install.Path } else { '' }) $terminal.Names.Exe).Count -gt 0) {
            Write-Host "  $($terminal.Names.App) saves its log when it closes. If the log then shows that DLL imports were blocked, this install is left unchanged and needs a new setup file from the connection page."
          }
        }
      }
      if (@($plan | Where-Object { $_.Status -eq 'update' }).Count -gt 0) { $work += @{ Terminal = $terminal; Plan = $plan } }
    }
    if ($work.Count -eq 0) {
      if ($unrepairable -gt 0) { throw 'The connector was not updated. Download a new setup file from the connection page and run it.' }
      Write-Host "Nothing to update: the connector is already $tag."; return
    }
    Write-Host ''
    Write-Host 'MetaTrader will be closed and started again to load the new connector (about a minute).'
    Write-Host 'Close any open manual work in it first, such as an order window you are filling in.'
    Write-Host 'Your open positions and orders are not touched: they stay with your broker. Your connector settings are kept.'
    if (-not $Yes -and (Test-ConnectorInteractive)) {
      $null = Read-Host 'Press Enter to update now, or close this window to cancel'
    }
    $failed = $unrepairable
    foreach ($entry in $work) {
      $terminal = $entry.Terminal
      $names = $terminal.Names
      $install = Get-ConnectorInstallDirectory $terminal.Data $names.Exe
      $installPath = if ($install) { $install.Path } else { '' }
      $wasRunning = @(Get-ConnectorTerminalProcesses $installPath $names.Exe).Count -gt 0
      $null = Stop-ConnectorTerminal $installPath $names
      $experts = [IO.Path]::Combine($terminal.Data, $names.Mql, 'Experts')
      $broken = $false; $updated = $false
      foreach ($item in ($entry.Plan | Where-Object { $_.Status -eq 'update' })) {
        if ($item.Asset -cne $item.File -and (Test-ConnectorMt4DllRefused $terminal.Data $terminal.Platform)) {
          $broken = $true; $failed++
          Write-Host "DLL imports were blocked, so the connector never started in this $($names.App). Nothing was changed there. To repair it, download a new setup file from the connect page and run it."
          continue
        }
        $null = Install-ConnectorEaFile $stage $hashes $experts $item.Asset $item.File
        $updated = $true
        Write-Host "Updated $($item.File) ($($item.Build) build) to $tag."
      }
      if ($NoRestart -or -not $install -or -not $wasRunning) {
        if (-not $broken) { Write-Host "Done. The new connector loads the next time $($names.App) starts." }
        if ($updated) { Send-ConnectorUpdatePing $terminal.Data $terminal.Platform $tag 'ok' 'updated_not_started' }
        continue
      }
      Remove-Item -LiteralPath (Get-ConnectorStartStatePath $terminal.Data $names) -Force -ErrorAction SilentlyContinue
      $dllRefusals = Get-ConnectorDllRefusals $terminal.Data $names
      $startLines = Get-ConnectorStartLines $terminal.Data $names
      $since = Get-Date
      Write-Host "Starting $($names.App)..."
      $arguments = @(if ($install.Portable) { '/portable' })
      if ($arguments.Count -gt 0) {
        Start-Process -FilePath (Join-Path $install.Path $names.Exe) -WorkingDirectory $install.Path -ArgumentList $arguments
      } else {
        Start-Process -FilePath (Join-Path $install.Path $names.Exe) -WorkingDirectory $install.Path
      }
      if ($broken) { continue }
      $state = Wait-ConnectorStarted $terminal.Data $names $since $dllRefusals $startLines
      if ($updated) {
        switch ($state) {
          'running' { Send-ConnectorUpdatePing $terminal.Data $terminal.Platform $tag 'ok' 'updated' }
          'dll-blocked' { Send-ConnectorUpdatePing $terminal.Data $terminal.Platform $tag 'fail' 'dll_blocked' }
          default { Send-ConnectorUpdatePing $terminal.Data $terminal.Platform $tag 'ok' 'update_start_unconfirmed' }
        }
      }
      switch ($state) {
        'running' { Write-Host "The connector $tag is running in $($names.App). The connect page shows the new version within a minute." }
        'dll-blocked' { $failed++; Write-Host "DLL imports are blocked for the connector, so $($names.App) did not start it. Open the EA's settings (Common tab), tick `"Allow DLL imports`", and click OK, or use the no-DLL build from the setup guide if your prop firm does not allow DLLs." }
        default { Write-Host "$($names.App) is starting. If you are asked to log in, log in to your account; the connector then starts by itself." }
      }
    }
    if ($failed -gt 0) { throw 'The connector did not start in every terminal. See the message above.' }
  } finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Invoke-ConnectorSetup {
  $setup = Read-ConnectorSetup $env:CONNECTOR_SETUP
  $tag = [string]$env:CONNECTOR_RELEASE_TAG
  $null = Assert-ConnectorTag $tag
  $names = Get-ConnectorNames $setup.platform
  Initialize-ConnectorSetupPing $setup $tag
  Send-ConnectorSetupPing 'started' 'ok'
  $script:SetupStep = 'found_terminal'
  $data = $DataDirectory
  if (-not $data) {
    $portableRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
    $terminalRoots = @(([IO.Path]::Combine($env:APPDATA, 'MetaQuotes', 'Terminal')))
    $data = Select-ConnectorDataDirectory $setup.platform $terminalRoots $portableRoots $Yes.IsPresent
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
  Send-ConnectorSetupPing 'found_terminal' 'ok'
  $script:SetupStep = 'installed_ea'
  $install = Get-ConnectorInstallDirectory $data $names.Exe
  $installPath = if ($install) { $install.Path } else { '' }
  # Close only after the download is verified: a failed download leaves the running terminal alone.
  $result = Install-ConnectorEa $tag $data $names {
    $script:SetupStep = 'closed_terminal'
    $null = Stop-ConnectorTerminal $installPath $names
    Send-ConnectorSetupPing 'closed_terminal' 'ok'
    $script:SetupStep = 'installed_ea'
  }
  if ($result -eq 'current') { Write-Host "EA already up to date ($tag)." } else { Write-Host "Installed the EA ($tag)." }
  Send-ConnectorSetupPing 'installed_ea' 'ok'
  $script:SetupStep = 'attached_chart'
  $chart = Write-ConnectorChart $data $setup
  Write-Host "Attached the connector to a chart in profile `"$($chart.Profile)`" with your settings."
  Send-ConnectorSetupPing 'attached_chart' 'ok'
  $script:SetupStep = 'enabled_algo'
  $startupFile = Enable-ConnectorAlgoTrading $data $setup.platform ([bool](-not $NoRestart -and $install))
  Send-ConnectorSetupPing 'enabled_algo' 'ok'
  $script:SetupStep = 'restarted'
  $setupFile = [string]$env:CONNECTOR_SETUP_FILE
  if ($setupFile -and (Test-Path -LiteralPath $setupFile)) { Remove-Item -LiteralPath $setupFile -Force -ErrorAction SilentlyContinue }
  if ($NoRestart -or -not $install) {
    if ($NoRestart) { Send-ConnectorSetupPing 'restarted' 'ok' 'not_requested' } else { Send-ConnectorSetupPing 'restarted' 'fail' 'terminal_start_failed' }
    Write-Host "Done. Start $($names.App): the connector starts by itself and the connect page shows Connected."
    Write-Host (Get-ConnectorLoginHint $data $names)
    return
  }
  Remove-Item -LiteralPath (Get-ConnectorStartStatePath $data $names) -Force -ErrorAction SilentlyContinue
  $dllRefusals = Get-ConnectorDllRefusals $data $names
  $startLines = Get-ConnectorStartLines $data $names
  $since = Get-Date
  # Start-Process joins the arguments with spaces, so the path is quoted.
  $arguments = @(if ($install.Portable) { '/portable' }) + @(if ($startupFile) { '"' + $startupFile + '"' })
  Write-Host "Starting $($names.App)..."
  if ($arguments.Count -gt 0) {
    Start-Process -FilePath (Join-Path $install.Path $names.Exe) -WorkingDirectory $install.Path -ArgumentList $arguments
  } else {
    Start-Process -FilePath (Join-Path $install.Path $names.Exe) -WorkingDirectory $install.Path
  }
  Send-ConnectorSetupPing 'restarted' 'ok'
  $script:SetupStep = 'waiting_login'
  $state = Wait-ConnectorStarted $data $names $since $dllRefusals $startLines
  # MetaTrader has read its startup file by now.
  if ($startupFile) {
    Remove-Item -LiteralPath $startupFile -Force -ErrorAction SilentlyContinue
    if (-not (Test-ConnectorMt4AutoTrading ([IO.Path]::Combine($data, 'config', 'experts.ini')))) { Write-Host $script:AutoTradingHint }
  }
  switch ($state) {
    'running' {
      Send-ConnectorSetupPing 'waiting_login' 'ok' 'ea_started'; Write-Host "The connector is running in $($names.App). Return to the connect page: it shows Connected within a minute."
      # MT4 starts the EA before any login.
      if ($setup.platform -eq 'mt4' -and -not (Get-ConnectorLastServer $data 'mt4')) { Write-Host (Get-ConnectorLoginHint $data $names) }
    }
    'dll-blocked' { $script:ExitCode = 1; Send-ConnectorSetupPing 'waiting_login' 'fail' 'dll_blocked'; [Console]::Error.WriteLine("Setup did not finish: DLL imports are blocked for the connector, so $($names.App) did not start it. Download a new setup file from the connect page and run it, or open the EA's settings (Common tab), tick `"Allow DLL imports`", and click OK. If your prop firm does not allow DLLs, use the no-DLL build from the setup guide instead.") }
    default { Send-ConnectorSetupPing 'waiting_login' 'ok' 'ea_start_unconfirmed'; Write-Host "$($names.App) is starting. $(Get-ConnectorLoginHint $data $names) The connector then starts by itself and the connect page shows Connected." }
  }
}

# Runs setup or update and reports a failure on stderr (and as a setup ping). Sets $script:ExitCode.
function Invoke-ConnectorMain {
  $script:ExitCode = 0
  try {
    if ($Update) { Invoke-ConnectorUpdate } else { Invoke-ConnectorSetup }
  } catch {
    # Messages are ours and never contain the secret.
    if (-not $Update) { Send-ConnectorSetupPing $script:SetupStep 'fail' (Get-ConnectorFailReason $script:SetupStep $_.Exception.Message) }
    [Console]::Error.WriteLine($(if ($Update) { "Update stopped: $($_.Exception.Message)" } else { "Setup stopped: $($_.Exception.Message)" }))
    $script:ExitCode = 1
  }
}

# Dot-sourcing (tests) loads the functions only.
if ($MyInvocation.InvocationName -ne '.') {
  Invoke-ConnectorMain
  exit $script:ExitCode
}
