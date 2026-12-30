<#
fast-check.ps1 - fast, read-only checks for work between publishes.
Exit 0 when the hub page and its embed are byte-identical, every page rendered by build-locales.ps1 is
current, every picture of the hub's own mark equals a fresh run of identity/build-identity.ps1
(PRODUCT-IDENTITY rung 3), and docs-check.ps1 passes (skipping with a note only on fresh clones where
the gitignored local script or registry is absent); otherwise exit 1.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'filedo-cli.ps1')
try {
  if (-not (Test-FileDoFileEqual -PathA (Join-Path $root 'index.html') -PathB (Join-Path $root 'embed.html'))) {
    Write-Host 'fast-check: FAIL - index.html and embed.html differ.'
    exit 1
  }
  Write-Host 'fast-check: PASS - index.html and embed.html are byte-identical.'
  $global:LASTEXITCODE = 0
  & (Join-Path $PSScriptRoot 'build-locales.ps1') -Check
  if ($LASTEXITCODE -ne 0) { Write-Host 'fast-check: FAIL - the rendered pages are stale; run scripts/build-locales.ps1.'; exit 1 }
  $global:LASTEXITCODE = 0
  & (Join-Path $PSScriptRoot 'identity/build-identity.ps1') -Check
  if ($LASTEXITCODE -ne 0) { Write-Host 'fast-check: FAIL - the mark pictures differ from the generator; run scripts/identity/build-identity.ps1.'; exit 1 }
  $docsCheck = Join-Path $PSScriptRoot 'docs-check.ps1'
  if (Test-FileDoPath -Path $docsCheck -PathType Leaf) {
    $global:LASTEXITCODE = 0
    & $docsCheck
    $docsExit = $LASTEXITCODE
    if ($docsExit -eq 2) {
      Write-Host 'fast-check: SKIP - local document registry absent (fresh clone).'
    } elseif ($docsExit -ne 0) {
      Write-Host 'fast-check: FAIL - docs-check reported findings; run scripts/docs-check.ps1.'
      exit 1
    }
  } else {
    Write-Host 'fast-check: SKIP - scripts/docs-check.ps1 absent (fresh clone).'
  }
  exit 0
} catch {
  Write-Host "fast-check: FAIL - $($_.Exception.Message)"
  exit 1
}
