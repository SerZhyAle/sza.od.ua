<#
refresh-releases.ps1 - add each product's newest published release to scripts/hub/releases.json (HUBSIT-0066).

The hub page never calls GitHub: this script is the one place that does, and only when it is run by hand (it needs
the `gh` CLI, signed in). For every card in products.json that has a "GitHub Releases" channel it reads the repository's
latest release and, when that version is not in releases.json yet and is newer than the strip's oldest entry, appends a record with an empty summary. The build
(scripts/build-locales.ps1) refuses a record without a summary in each of the 13 hub locales, so fill every line, then rebuild.

Usage:
  pwsh -NoProfile -File scripts/refresh-releases.ps1          append new releases, print what is new
  pwsh -NoProfile -File scripts/refresh-releases.ps1 -Check   write nothing; exit 1 when a newer release exists

Exit codes: 0 = nothing new (or new records written); 1 = -Check found a release missing from releases.json;
2 = gh is missing or a request failed.
#>
[CmdletBinding()]
param([switch]$Check)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'filedo-cli.ps1')
$src = Join-Path $PSScriptRoot 'hub'
$prodPath = ConvertTo-FileDoFullPath (Join-Path $src 'products.json')
$relPath = ConvertTo-FileDoFullPath (Join-Path $src 'releases.json')
$srcTexts = Read-FileDoTextBatch -Paths @($prodPath, $relPath) -KeepEol
$products = ($srcTexts[$prodPath] | ConvertFrom-Json -AsHashtable).products
$data = $srcTexts[$relPath] | ConvertFrom-Json -AsHashtable
if (-not (Find-FileDoProgram -Name 'gh')) { Write-Host 'refresh-releases: ERROR - the gh CLI is not installed.'; exit 2 }

$known = @{}
foreach ($i in $data.items) {
  # ConvertFrom-Json turns an ISO time into a [datetime]; keep the recorded UTC text.
  if ($i.published -is [datetime]) { $i.published = $i.published.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
  $known["$($i.product)|$($i.version)"] = $true }
$added = @()
$recorded = @($data.items | ForEach-Object { [datetime]$_.published } | Sort-Object -Descending)
$stripCount = [int]$data.stripCount
$floor = if ($recorded.Count -ge $stripCount) { $recorded[$stripCount - 1] } else { [datetime]::MinValue }
foreach ($p in $products) {
  $ch = @($p.channels | Where-Object { $_.kind -eq 'link' -and $_.url -match '^https://github\.com/([^/]+/[^/]+)/releases' }) | Select-Object -First 1
  if (-not $ch) { continue }
  $repo = ([regex]::Match([string]$ch.url, '^https://github\.com/([^/]+/[^/]+)/releases')).Groups[1].Value
  $json = & gh api "repos/$repo/releases/latest" 2>$null
  if ($LASTEXITCODE -ne 0) { Write-Host "refresh-releases: ERROR - no latest release readable for $repo"; exit 2 }
  $r = $json | ConvertFrom-Json -AsHashtable
  $version = ([string]$r.tag_name) -replace '^(desktop-)?v', ''
  if ($known.ContainsKey("$($p.id)|$version")) { continue }
  # Only a release that would enter the strip matters; older ones stay out of the file and need no summary.
  if ([datetime]$r.published_at -le $floor) { continue }
  $added += [ordered]@{
    product = $p.id; version = $version; published = ([datetime]$r.published_at).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    url = [string]$r.html_url; summary = [ordered]@{ en = ''; ru = ''; uk = ''; de = ''; it = ''; es = ''; fr = ''; pt = ''; ar = ''; hi = ''; bn = ''; ur = ''; zh = '' }
  }
}
if (-not $added.Count) { Write-Host 'refresh-releases: nothing new.'; exit 0 }
foreach ($a in $added) { Write-Host "refresh-releases: new - $($a.product) $($a.version) ($($a.published)) $($a.url)" }
if ($Check) { Write-Host 'refresh-releases: FAIL - releases.json lacks the releases above.'; exit 1 }
$data.items = @($data.items) + $added | Sort-Object { [datetime]$_.published } -Descending
Write-FileDoText -Path $relPath -Content (($data | ConvertTo-Json -Depth 8) + "`n")
Write-Host "refresh-releases: wrote $($added.Count) record(s) with empty summaries - fill all 13 locales, then run scripts/build-locales.ps1."
exit 0
