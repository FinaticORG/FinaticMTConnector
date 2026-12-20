@echo off
rem MetaTrader connector update. Open this file to update the connector to the latest release.
rem It holds no connector secret and no account data. It keeps your settings and your open positions.
setlocal
set "CONNECTOR_UPDATE_SELF=%~f0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=[IO.File]::ReadAllText($env:CONNECTOR_UPDATE_SELF); $m=[char]10+'#CONNECTOR-UPDATE-'+'BODY'; Invoke-Expression $s.Substring($s.IndexOf($m)+1)" && (echo. & echo Update finished. You can close this window. & pause & exit /b 0) || (echo. & echo The update did not finish. See the message above. & pause & exit /b 1)
exit /b 1
#CONNECTOR-UPDATE-BODY
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
# The release build writes its own tag here. A checkout (tests) names the release in CONNECTOR_RELEASE_TAG instead.
$tag = '__CONNECTOR_RELEASE_TAG__'
if ($tag -like '__*') { $tag = [string]$env:CONNECTOR_RELEASE_TAG }
if ($tag -cnotmatch '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') { Write-Host 'Update failed: this file does not name a release.' -ForegroundColor Red; exit 1 }
# Release files come from the release itself. Only a loopback address may replace that (tests).
$repo = -join [char[]](70,105,110,97,116,105,99,79,82,71,47,70,105,110,97,116,105,99,77,84,67,111,110,110,101,99,116,111,114)
$base = "https://github.com/$repo/releases/download/$tag"
if ($env:CONNECTOR_ASSET_BASE -cmatch '^http://(127\.0\.0\.1|localhost)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$') { $base = $env:CONNECTOR_ASSET_BASE }
$work = Join-Path ([IO.Path]::GetTempPath()) ('connector-update-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
$code = 1
try {
  foreach ($name in @('checksums.sha256', 'setup-connector.ps1', 'installer-core.ps1')) {
    Invoke-WebRequest -UseBasicParsing -Uri ($base + '/' + $name) -OutFile (Join-Path $work $name) -TimeoutSec 120
  }
  $sums = @{}
  foreach ($line in [IO.File]::ReadAllLines((Join-Path $work 'checksums.sha256'))) {
    if ($line -cmatch '^([0-9a-f]{64})  ([A-Za-z0-9.-]+)$') { $sums[$Matches[2]] = $Matches[1] }
  }
  foreach ($name in @('setup-connector.ps1', 'installer-core.ps1')) {
    $hash = (Get-FileHash -LiteralPath (Join-Path $work $name) -Algorithm SHA256).Hash.ToLowerInvariant()
    if (-not $sums.ContainsKey($name) -or $sums[$name] -cne $hash) { throw 'The downloaded update does not match the release checksums.' }
  }
  $env:CONNECTOR_RELEASE_TAG = $tag
  $global:LASTEXITCODE = 0
  & (Join-Path $work 'setup-connector.ps1') -Update
  $code = if ($?) { [int]$global:LASTEXITCODE } else { 1 }
} catch {
  Write-Host ('Update failed: ' + $_.Exception.Message) -ForegroundColor Red
  $code = 1
} finally {
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
exit $code
