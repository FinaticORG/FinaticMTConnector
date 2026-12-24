# Writes the release tag into the update files (update-connector.cmd / .sh) of a release bundle, before the
# white-label gate and the checksums. The files are committed with a placeholder so a checkout cannot be run by mistake.
function Set-UpdateFileTag {
  param(
    [Parameter(Mandatory=$true)][string]$Directory,
    [Parameter(Mandatory=$true)][string]$Tag
  )
  if ($Tag -cnotmatch '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') { throw 'Invalid release tag.' }
  $placeholder = '__CONNECTOR_RELEASE_TAG__'
  foreach ($name in @('update-connector.cmd', 'update-connector.sh')) {
    $path = Join-Path $Directory $name
    $text = [IO.File]::ReadAllText($path)
    if (@([regex]::Matches($text, [regex]::Escape($placeholder))).Count -ne 1) { throw "Update file $name must name its release in exactly one place." }
    $text = $text.Replace($placeholder, $Tag)
    # Same bytes on every runner: the .cmd is CRLF, the shell script LF.
    $text = $text -replace "`r`n", "`n"
    if ($name -ceq 'update-connector.cmd') { $text = $text -replace "`n", "`r`n" }
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
  }
}

# Writes the release tag and commit into the installer scripts, which compare the release provenance with them.
function Set-InstallerReleaseStamp {
  param(
    [Parameter(Mandatory=$true)][string]$Directory,
    [Parameter(Mandatory=$true)][string]$Tag,
    [Parameter(Mandatory=$true)][string]$Commit
  )
  if ($Tag -cnotmatch '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') { throw 'Invalid release tag.' }
  if ($Commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Invalid release commit.' }
  foreach ($name in @('installer-core.ps1', 'setup-connector.sh')) {
    $path = Join-Path $Directory $name
    $text = [IO.File]::ReadAllText($path)
    foreach ($pair in @(@('__CONNECTOR_RELEASE_TAG__', $Tag), @('__CONNECTOR_RELEASE_COMMIT__', $Commit))) {
      if (@([regex]::Matches($text, [regex]::Escape($pair[0]))).Count -ne 1) { throw "Installer file $name must hold each release stamp in exactly one place." }
      $text = $text.Replace($pair[0], $pair[1])
    }
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
  }
}
