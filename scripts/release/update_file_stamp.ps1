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
