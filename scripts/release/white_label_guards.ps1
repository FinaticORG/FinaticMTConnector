# Run against the exact bytes that will be published, before checksums/publishing.
function Assert-WhiteLabelBundle {
  param(
    [Parameter(Mandatory=$true)][string]$Directory,
    # Additional required artifacts (for example the hosted builds) checked the same way.
    [string[]]$ExtraNames = @()
  )
  $names = @('MT4ConnectorEA.ex4', 'MT5ConnectorEA.ex5',
    'MT4ConnectorEA.mq4', 'MT5ConnectorEA.mq5',
    'install-ea.ps1', 'installer-core.ps1', 'release-notes.md',
    'MT4ConnectorEA.build.log', 'MT5ConnectorEA.build.log', 'build-provenance.txt') + $ExtraNames
  if (@(Get-ChildItem -LiteralPath $Directory -Recurse -Force | Where-Object { $_.Name -match 'finatic' }).Count -gt 0) {
    throw 'Branded release filename refused.'
  }
  foreach ($name in $names) {
    $path = Join-Path $Directory $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -le 0) {
      throw 'Missing white-label artifact.'
    }
    $bytes = [IO.File]::ReadAllBytes($path)
    foreach ($encoding in @([Text.Encoding]::UTF8, [Text.Encoding]::Unicode, [Text.Encoding]::BigEndianUnicode)) {
      if ($encoding.GetString($bytes) -match 'finatic' -or
          ($bytes.Length -gt 1 -and $encoding.GetString($bytes, 1, $bytes.Length - 1) -match 'finatic')) {
        throw 'Branded release artifact refused.'
      }
    }
  }
}
