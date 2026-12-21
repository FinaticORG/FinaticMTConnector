#requires -Version 5.1
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReleaseTag,
  [Parameter(Mandatory = $true)][ValidateSet('MT4', 'MT5')][string]$Platform,
  [Parameter(Mandatory = $true)][string]$TerminalDataDirectory,
  [string]$InstalledReleaseTag = '',
  [switch]$AllowDowngrade,
  [switch]$TerminalStopped
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'installer-core.ps1')
try {
  Invoke-ConnectorInstaller @PSBoundParameters | ConvertTo-Json -Compress
} catch {
  # Never print paths, release text, terminal/account information or exception data.
  [Console]::Error.WriteLine('Connector installer refused or failed. Keep the terminal stopped; inspect the binary and any backup using the recovery runbook before retrying.')
  exit 1
}
