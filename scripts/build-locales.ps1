<#
build-locales.ps1 - render the hub's locale pages and AI-discovery files from one source.

Source (edit these, never the outputs):
  scripts/hub/template.html   the page, with {{key}} text slots and {{@name}} build slots
  scripts/hub/strings.json    the text of all 13 locales (en ru uk de it es fr pt ar hi bn ur zh); every key in every locale
  scripts/hub/products.json   the cards: landing, per-locale landings (localeUrls), icon, text keys, verified channels
  scripts/hub/releases.json   the product releases behind the Latest releases strip and feed.xml (HUBSIT-0066; scripts/refresh-releases.ps1 adds new ones)
  scripts/hub/previews.json   per card quick preview (HUBSIT-0065): capture, alt, three scenarios, platform/privacy line, every locale
  scripts/hub/history.json    chronological project milestones across all 13 locales (HUBSIT-0135)
  scripts/hub/details.json    plain-text long descriptions for all 17 cards across all 13 locales (HUBSIT-0134, HUBSIT-0136)

Outputs (render targets - regenerate, never hand-edit):
  index.html, embed.html    English, x-default (embed.html is the byte copy Google Sites embeds)
  uk/index.html             Ukrainian
  ru/index.html             Russian
  <code>/index.html         de it es fr pt ar hi bn ur zh (HUBSIT-0067); ar and ur render right to left
  llms.txt, llms-full.txt   the AI-discovery summary and the full product list, in English
  feed.xml                  the RSS 2.0 feed of product releases, in English (HUBSIT-0066)
  sitemap.xml               every locale page with its reciprocal hreflang alternates (HUBSIT-0067)

Usage:
  pwsh -NoProfile -File scripts/build-locales.ps1          write every output
  pwsh -NoProfile -File scripts/build-locales.ps1 -Check   write nothing; fail when an output is stale

Exit codes: 0 = written, or -Check found every output current; 1 = -Check found a stale or missing output;
2 = the source is invalid (missing key, unknown slot, bad JSON).
#>
[CmdletBinding()]
param([switch]$Check)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$src = Join-Path $PSScriptRoot 'hub'
. (Join-Path $PSScriptRoot 'filedo-cli.ps1')

function Fail([string]$msg) { Write-Host "build-locales: ERROR - $msg"; exit 2 }

function Esc([string]$s) {
  return $s.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')
}

try {
  $srcFiles = @(
    (Join-Path $src 'template.html'),
    (Join-Path $src 'strings.json'),
    (Join-Path $src 'products.json'),
    (Join-Path $src 'previews.json'),
    (Join-Path $src 'releases.json'),
    (Join-Path $src 'history.json'),
    (Join-Path $src 'details.json')
  )
  $srcTexts = Read-FileDoTextBatch -Paths $srcFiles -KeepEol
  $template = $srcTexts[(ConvertTo-FileDoFullPath $srcFiles[0])]
  $strings = $srcTexts[(ConvertTo-FileDoFullPath $srcFiles[1])] | ConvertFrom-Json -AsHashtable
  $products = ($srcTexts[(ConvertTo-FileDoFullPath $srcFiles[2])] | ConvertFrom-Json -AsHashtable).products
  $previews = $srcTexts[(ConvertTo-FileDoFullPath $srcFiles[3])] | ConvertFrom-Json -AsHashtable
  $releasesDoc = $srcTexts[(ConvertTo-FileDoFullPath $srcFiles[4])] | ConvertFrom-Json -AsHashtable
  $historyDoc = $srcTexts[(ConvertTo-FileDoFullPath $srcFiles[5])] | ConvertFrom-Json -AsHashtable
  $detailsDoc = $srcTexts[(ConvertTo-FileDoFullPath $srcFiles[6])] | ConvertFrom-Json -AsHashtable
} catch { Fail "cannot read the source: $($_.Exception.Message)" }

$locales = @(
  @{ code = 'en'; key = 'en'; url = 'https://sza.od.ua/'; root = ''; forward = 'true'; files = @('index.html', 'embed.html') },
  @{ code = 'uk'; key = 'ua'; url = 'https://sza.od.ua/uk/'; root = '../'; forward = 'false'; files = @('uk/index.html') },
  @{ code = 'ru'; key = 'ru'; url = 'https://sza.od.ua/ru/'; root = '../'; forward = 'false'; files = @('ru/index.html') }
)
# The ten further locales of the portfolio's 13-language set (HUBSIT-0067): each its own static page at /<code>/, reached
# from the header picker; never written to sza-lang and never forwarded to (PAGE-STYLE 4.2). ar and ur read right to left.
foreach ($c in 'de', 'it', 'es', 'fr', 'pt', 'ar', 'hi', 'bn', 'ur', 'zh') {
  $locales += @{ code = $c; key = $c; url = "https://sza.od.ua/$c/"; root = '../'; forward = 'false'; files = @("$c/index.html") }
}
$primaryCodes = @('ru', 'en', 'uk')
# Picker and hreflang order: RU, EN, UA first, then the portfolio order. Endonyms are shown as written in their own language.
$localeOrder = @('ru', 'en', 'uk', 'de', 'it', 'es', 'fr', 'pt', 'ar', 'hi', 'bn', 'ur', 'zh')
$endonyms = @{ ru = 'Русский'; en = 'English'; uk = 'Українська'; de = 'Deutsch'; it = 'Italiano'; es = 'Español'; fr = 'Français'
  pt = 'Português'; ar = 'العربية'; hi = 'हिन्दी'; bn = 'বাংলা'; ur = 'اردو'; zh = '简体中文' }
$rtlCodes = @('ar', 'ur')
$allCodes = @($locales | ForEach-Object { $_.code })

# Every locale carries exactly the keys of English.
$enKeys = @($strings['en'].Keys | Where-Object { $_ -ne '$comment' })
foreach ($l in @($allCodes | Where-Object { $_ -ne 'en' })) {
  if (-not $strings.ContainsKey($l)) { Fail "strings.json has no '$l' block" }
  $missing = @($enKeys | Where-Object { -not $strings[$l].ContainsKey($_) })
  $extra = @($strings[$l].Keys | Where-Object { $_ -notin $enKeys })
  if ($missing.Count) { Fail "strings.json '$l' lacks: $($missing -join ', ')" }
  if ($extra.Count) { Fail "strings.json '$l' has keys English lacks: $($extra -join ', ')" }
}

# Every card picture is recorded with its SHA-256 and its kind (PRODUCT-IDENTITY rule 9): "hub.card" is the product's own
# card rendition copied byte for byte, "legacy" a hub-made re-encode that waits for the product's hub.card rendition (rule 10).
# A missing file or a hash that differs from the record refuses the build, so a picture never changes unrecorded.
$legacyIcons = 0
$assetsDir = Join-Path $root 'assets'
$avatarFiles = @('assets/identity/out/identity-120-on-dark.png', 'assets/identity/out/identity-120-on-light.png')
$pathsToCheck = New-Object System.Collections.Generic.List[string]
[void]$pathsToCheck.Add($assetsDir)
foreach ($p in $products) {
  if ($p.icon) { [void]$pathsToCheck.Add((Join-Path $root "assets/$($p.icon)")) }
  if ($previews.ContainsKey($p.id) -and $previews[$p.id].image) { [void]$pathsToCheck.Add((Join-Path $root "assets/$($previews[$p.id].image)")) }
}
foreach ($f in $avatarFiles) { [void]$pathsToCheck.Add((Join-Path $root $f)) }
$pathExists = Test-FileDoPathBatch -Paths $pathsToCheck.ToArray()
$assetsFull = ConvertTo-FileDoFullPath $assetsDir
$assetHashes = if ($pathExists[$assetsFull].Exists -and $pathExists[$assetsFull].Kind -eq 'folder') { Get-FileDoDirSha256Map -Path $assetsDir } else { @{} }
foreach ($p in $products) {
  if (-not $p.icon) { Fail "card '$($p.id)' has no icon" }
  if ($p.iconKind -notin 'hub.card', 'legacy') { Fail "card '$($p.id)' needs iconKind hub.card or legacy" }
  $iconPath = ConvertTo-FileDoFullPath (Join-Path $root "assets/$($p.icon)")
  if (-not $pathExists[$iconPath].Exists) { Fail "card '$($p.id)' icon not found: assets/$($p.icon)" }
  $iconRel = ([string]$p.icon) -replace '\\', '/'
  $have = if ($assetHashes.ContainsKey($iconRel)) { $assetHashes[$iconRel] } else { Get-FileDoSha256 -Path $iconPath }
  if ($have -ne ([string]$p.iconSha256).ToLowerInvariant()) { Fail "card '$($p.id)' icon assets/$($p.icon) has SHA-256 $have, products.json records $($p.iconSha256)" }
  if ($p.iconKind -eq 'legacy') { $legacyIcons++ }
  # Quick preview (PAGE-CONTENT 1.6): three scenarios and a platform/privacy line in every locale; a capture, when named,
  # is a file of the hub's own origin under assets/previews/ with its size and alt text.
  if (-not $previews.ContainsKey($p.id)) { Fail "card '$($p.id)' has no record in previews.json" }
  $pv = $previews[$p.id]
  foreach ($l in $allCodes) {
    if (@($pv.scenarios[$l] | Where-Object { $_ }).Count -ne 3) { Fail "preview '$($p.id)' needs three '$l' scenarios" }
    if (-not $pv.facts[$l]) { Fail "preview '$($p.id)' has no '$l' platform and privacy line" }
    if ($pv.image -and -not $pv.alt[$l]) { Fail "preview '$($p.id)' has no '$l' alt text" }
  }
  if ($pv.image) {
    if ([string]$pv.image -notmatch '^previews/[a-z0-9-]+\.(png|jpg|webp)$') { Fail "preview '$($p.id)' capture must sit in assets/previews/" }
    $pvPath = ConvertTo-FileDoFullPath (Join-Path $root "assets/$($pv.image)")
    if (-not $pathExists[$pvPath].Exists) { Fail "preview '$($p.id)' capture not found: assets/$($pv.image)" }
    if (-not ($pv.w -gt 0 -and $pv.h -gt 0)) { Fail "preview '$($p.id)' capture needs w and h" }
  }
}
foreach ($f in $avatarFiles) {
  $avPath = ConvertTo-FileDoFullPath (Join-Path $root $f)
  if (-not $pathExists[$avPath].Exists) { Fail "identity avatar rendition missing: $f (run scripts/identity/build-identity.ps1)" }
}

# Latest releases (HUBSIT-0066): every record names a card, carries a UTC time, a release page and a summary in all three
# locales; the newest records feed the strip and feed.xml. A record that fails any of this refuses the build.
$releaseItems = @()
foreach ($r in @($releasesDoc.items)) {
  $card = @($products | Where-Object { $_.id -eq $r.product }) | Select-Object -First 1
  if (-not $card) { Fail "releases.json: '$($r.product)' is not a card id in products.json" }
  if (-not [string]$r.version) { Fail "releases.json: '$($r.product)' has no version" }
  # ConvertFrom-Json turns an ISO time into a [datetime]; bring it back to the recorded UTC text.
  if ($r.published -is [datetime]) { $r.published = $r.published.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
  if ([string]$r.published -notmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$') { Fail "releases.json: '$($r.product) $($r.version)' needs published as yyyy-MM-ddTHH:mm:ssZ" }
  if ([string]$r.url -notmatch '^https://') { Fail "releases.json: '$($r.product) $($r.version)' needs an https url" }
  foreach ($l in $allCodes) {
    if (-not ($r.summary -and [string]$r.summary[$l])) { Fail "releases.json: '$($r.product) $($r.version)' has no '$l' summary" }
  }
  $when = [datetime]::ParseExact([string]$r.published, "yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
  $releaseItems += [pscustomobject]@{ card = $card; version = [string]$r.version; when = $when; url = [string]$r.url; summary = $r.summary }
}
$releaseItems = @($releaseItems | Sort-Object when -Descending)

# Page-text date used for sitemap lastmod and as fallback when no release records exist.
$pageTextDate = '2026-12-30'

# Project history & portfolio statistics (HUBSIT-0135): validate chronological milestones across all 13 locales
# and derive portfolio statistics mechanically from products.json, releases.json, and $locales.
if (-not (@($historyDoc.items).Count -ge 1)) { Fail 'history.json has no items' }
$historyItems = @()
$prevDate = ''
foreach ($h in @($historyDoc.items)) {
  $hDate = [string]$h.date
  if ($hDate -notmatch '^\d{4}(-(0[1-9]|1[0-2]))?$') { Fail "history.json: invalid date '$hDate' (expected yyyy or yyyy-MM)" }
  if ($prevDate -and ($hDate -lt $prevDate)) { Fail "history.json is not in chronological order at '$hDate'" }
  foreach ($l in $allCodes) {
    if (-not ($h.text -and [string]$h.text[$l])) { Fail "history.json: '$hDate' has no '$l' text" }
  }
  $historyItems += [pscustomobject]@{ date = $hDate; text = $h.text }
  $prevDate = $hDate
}

$portfolioStats = @{
  products  = @($products).Count
  windows   = @($products | Where-Object { [string]$_.os -match 'Windows' }).Count
  android   = @($products | Where-Object { [string]$_.os -match 'Android|Wear' }).Count
  languages = $locales.Count
  releases  = $releaseItems.Count
  latest    = $(if ($releaseItems.Count) { $releaseItems[0].when.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { $pageTextDate })
}

# Long descriptions (HUBSIT-0134, HUBSIT-0136): plain text only for every product x locale.
$productIds = @($products | ForEach-Object { [string]$_.id })
$extraDetails = @($detailsDoc.Keys | Where-Object { $_ -notin $productIds })
if ($extraDetails.Count) { Fail "details.json has unknown product id(s): $($extraDetails -join ', ')" }
foreach ($p in $products) {
  $pidKey = [string]$p.id
  if (-not $detailsDoc.ContainsKey($pidKey) -or $detailsDoc[$pidKey] -isnot [hashtable]) { Fail "details.json has no entry for '$pidKey'" }
  $det = $detailsDoc[$pidKey]
  $extraLocales = @($det.Keys | Where-Object { $_ -notin $allCodes })
  if ($extraLocales.Count) { Fail "details.json '$pidKey' has unknown locale(s): $($extraLocales -join ', ')" }
  foreach ($l in $allCodes) {
    if (-not $det.ContainsKey($l) -or [string]::IsNullOrWhiteSpace([string]$det[$l])) { Fail "details.json: '$pidKey' has no '$l' text" }
    $dt = [string]$det[$l]
    if ($dt -match '<[^>]+>' -or $dt -match 'https?://') { Fail "details.json: '$pidKey' '$l' must be plain text with no HTML tags or URLs" }
  }
}

# A title link never leaves its external-link arrow alone on a line (HUBSIT-0098): the last word and the glyph share one
# nowrap span. A last word in CJK script, which wraps between any two characters, keeps only its last character with the glyph.
function Render-TitleText([string]$name, [hashtable]$s) {
  $cut = $name.LastIndexOf(' ') + 1
  if ($name.Substring($cut) -match '[\p{IsHiragana}\p{IsKatakana}\p{IsCJKUnifiedIdeographs}]') { $cut = $name.Length - 1 }
  return "$(Esc $name.Substring(0, $cut))<span class=""nw"">$(Esc $name.Substring($cut))<span class=""gi gi-external"" aria-hidden=""true""></span></span><span class=""sr"">, $(Esc (T $s 'ext-window'))</span>"
}

function Render-Releases([hashtable]$s, [string]$lang, [string]$rootPrefix) {
  $top = @($releaseItems | Select-Object -First ([int]$releasesDoc.stripCount))
  if (-not $top.Count) { return '' }
  $o = [Text.StringBuilder]::new()
  [void]$o.AppendLine('    <!-- LATEST RELEASES -->')
  [void]$o.AppendLine('    <section class="section" id="releases">')
  [void]$o.AppendLine("      <h2 class=""section-title""><span class=""h"" aria-hidden=""true"">#</span> <span>$(Esc (T $s 'releases-title'))</span></h2>")
  [void]$o.AppendLine("      <p class=""section-desc"">$(Esc (T $s 'releases-desc'))</p>")
  [void]$o.AppendLine("      <details class=""rel-box"" id=""relBox"" open>")
  [void]$o.AppendLine("        <summary>$(Esc (T $s 'releases-toggle').Replace('{n}', [string]$top.Count))</summary>")
  [void]$o.AppendLine('        <ul class="rel-list">')
  foreach ($i in $top) {
    $name = Name-Of $i.card $s
    $day = $i.when.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    [void]$o.AppendLine("          <li class=""rel-item""><span class=""rel-name""><a href=""$(Esc $i.url)"" target=""_blank"" rel=""noopener noreferrer"">$(Render-TitleText $name $s)</a><span class=""rel-meta"">$(Esc $i.version) &middot; <time datetime=""$day"">$day</time></span></span><p class=""rel-sum"">$(Esc ([string]$i.summary[$lang]))</p></li>")
  }
  [void]$o.AppendLine('        </ul>')
  [void]$o.AppendLine("        <p class=""rel-feed""><a href=""https://sza.od.ua/feed.xml"">$(Esc (T $s 'releases-feed'))</a> - $(Esc (T $s 'releases-feed-hint'))</p>")
  [void]$o.AppendLine('      </details>')
  [void]$o.Append('    </section>')
  return $o.ToString()
}

function Render-ProjectHistory([hashtable]$s, [string]$lang) {
  $o = [Text.StringBuilder]::new()
  [void]$o.AppendLine('        <details class="hist-box" id="histBox">')
  [void]$o.AppendLine("          <summary>$(Esc (T $s 'hist-toggle'))</summary>")
  [void]$o.AppendLine('          <div class="hist-body">')
  [void]$o.AppendLine("            <h3 class=""hist-sub"">$(Esc (T $s 'hist-stats-title'))</h3>")
  [void]$o.AppendLine('            <dl class="hist-stats">')
  [void]$o.AppendLine("              <div class=""hist-stat""><dt>$(Esc (T $s 'hist-stat-products'))</dt><dd dir=""ltr"">$($portfolioStats.products)</dd></div>")
  [void]$o.AppendLine("              <div class=""hist-stat""><dt>$(Esc (T $s 'hist-stat-windows'))</dt><dd dir=""ltr"">$($portfolioStats.windows)</dd></div>")
  [void]$o.AppendLine("              <div class=""hist-stat""><dt>$(Esc (T $s 'hist-stat-android'))</dt><dd dir=""ltr"">$($portfolioStats.android)</dd></div>")
  [void]$o.AppendLine("              <div class=""hist-stat""><dt>$(Esc (T $s 'hist-stat-languages'))</dt><dd dir=""ltr"">$($portfolioStats.languages)</dd></div>")
  [void]$o.AppendLine("              <div class=""hist-stat""><dt>$(Esc (T $s 'hist-stat-releases'))</dt><dd dir=""ltr"">$($portfolioStats.releases)</dd></div>")
  [void]$o.AppendLine("              <div class=""hist-stat""><dt>$(Esc (T $s 'hist-stat-latest'))</dt><dd dir=""ltr""><time datetime=""$($portfolioStats.latest)"" dir=""ltr"">$($portfolioStats.latest)</time></dd></div>")
  [void]$o.AppendLine('            </dl>')
  [void]$o.AppendLine("            <h3 class=""hist-sub"">$(Esc (T $s 'hist-timeline-title'))</h3>")
  [void]$o.AppendLine('            <ol class="hist-list">')
  foreach ($h in $historyItems) {
    [void]$o.AppendLine("              <li class=""hist-item""><time class=""hist-date"" datetime=""$($h.date)"" dir=""ltr"">$($h.date)</time><span class=""hist-text"">$(Esc ([string]$h.text[$lang]))</span></li>")
  }
  [void]$o.AppendLine('            </ol>')
  [void]$o.AppendLine('          </div>')
  [void]$o.Append('        </details>')
  return $o.ToString()
}

function Render-FeedLink([hashtable]$s) {
  if (-not $releaseItems.Count) { return '' }
  return "  <link rel=""alternate"" type=""application/rss+xml"" title=""$(Esc (T $s 'releases-feed-title'))"" href=""https://sza.od.ua/feed.xml"">"
}

function Render-FooterFeed([hashtable]$s, [string]$rootPrefix) {
  if (-not $releaseItems.Count) { return '' }
  return " &middot; <a href=""https://sza.od.ua/feed.xml"">$(Esc (T $s 'releases-feed'))</a>"
}

# One English RSS 2.0 feed for every product (HUBSIT-0066); it carries no tracking and its build time is the newest release,
# so a rebuild with the same releases.json is byte-identical.
function Render-Feed {
  $s = $strings['en']
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $items = @($releaseItems | Select-Object -First ([int]$releasesDoc.feedCount))
  $o = [Text.StringBuilder]::new()
  [void]$o.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
  [void]$o.AppendLine('<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">')
  [void]$o.AppendLine('  <channel>')
  [void]$o.AppendLine("    <title>$(Esc (T $s 'releases-feed-title'))</title>")
  [void]$o.AppendLine('    <link>https://sza.od.ua/</link>')
  [void]$o.AppendLine("    <description>$(Esc (T $s 'releases-feed-desc'))</description>")
  [void]$o.AppendLine('    <language>en</language>')
  [void]$o.AppendLine('    <atom:link href="https://sza.od.ua/feed.xml" rel="self" type="application/rss+xml"/>')
  if ($items.Count) { [void]$o.AppendLine("    <lastBuildDate>$($items[0].when.ToString('ddd, dd MMM yyyy HH:mm:ss', $inv)) +0000</lastBuildDate>") }
  foreach ($i in $items) {
    $name = Name-Of $i.card $s
    [void]$o.AppendLine('    <item>')
    [void]$o.AppendLine("      <title>$(Esc "$name $($i.version)")</title>")
    [void]$o.AppendLine("      <link>$(Esc $i.url)</link>")
    [void]$o.AppendLine("      <guid isPermaLink=""true"">$(Esc $i.url)</guid>")
    [void]$o.AppendLine("      <pubDate>$($i.when.ToString('ddd, dd MMM yyyy HH:mm:ss', $inv)) +0000</pubDate>")
    [void]$o.AppendLine("      <description>$(Esc ([string]$i.summary['en']))</description>")
    [void]$o.AppendLine('    </item>')
  }
  [void]$o.AppendLine('  </channel>')
  [void]$o.Append('</rss>')
  return $o.ToString() + "`n"
}

function T([hashtable]$s, [string]$k) {
  if (-not $s.ContainsKey($k)) { Fail "no string '$k'" }
  return [string]$s[$k]
}

function Name-Of($p, [hashtable]$s) { if ($p.nameKey) { return (T $s $p.nameKey) } else { return [string]$p.name } }

function Winget-Command([string]$id) { return "winget install --id $id -e" }

function Render-Foot($p, [hashtable]$s, [string]$landing, [string]$name, [string]$idPrefix, [string]$landingLabel, [string]$pad) {
  $ext = "<span class=""gi gi-external"" aria-hidden=""true""></span><span class=""sr"">, $(Esc (T $s 'ext-window'))</span>"
  $about = "<span class=""sr""> - $(Esc $name)</span>"
  $o = [Text.StringBuilder]::new()
  foreach ($c in @($p.channels | Where-Object { $_.kind -eq 'winget' })) {
    $cmd = Winget-Command $c.id
    $lid = "$($idPrefix)wg-$($p.id)"
    [void]$o.AppendLine("$pad<div class=""cbx"" data-os=""windows""><span class=""cbx-label"" id=""$lid"">$(Esc (T $s 'winget-label'))</span><div class=""copybox""><span class=""cb-text"" dir=""ltr"">$(Esc $cmd)</span><button type=""button"" class=""copy"" aria-describedby=""$lid"" data-copy=""$(Esc $cmd)""><span class=""gi gi-copy"" aria-hidden=""true""></span><span class=""cl""><span class=""cl-idle"">$(Esc (T $s 'copy'))</span><span class=""cl-done"">$(Esc (T $s 'copied'))</span></span></button></div></div>")
  }
  [void]$o.AppendLine("$pad<div class=""btn-row"">")
  $rank = if ($idPrefix -eq 'pv-') { 'btn btn-primary' } else { 'btn' }   # the dialog's one primary action (HUBSIT-0104)
  [void]$o.AppendLine("$pad  <a href=""$(Esc $landing)"" class=""$rank"" target=""_blank"" rel=""noopener noreferrer""><span>$(Esc $landingLabel)</span>$about$ext</a>")
  foreach ($c in @($p.channels | Where-Object { $_.kind -eq 'link' })) {
    $label = if ($c.labelKey) { T $s $c.labelKey } else { [string]$c.label }
    $isExt = -not ($c.ContainsKey('external') -and $c.external -eq $false)
    $attrs = if ($isExt) { ' target="_blank" rel="noopener noreferrer"' } else { '' }
    $tail = if ($isExt) { $ext } else { '' }
    [void]$o.AppendLine("$pad  <a href=""$(Esc $c.url)"" class=""btn btn-ghost""$attrs><span>$(Esc $label)</span>$about$tail</a>")
  }
  return $o.ToString()
}

# The quick preview (PAGE-CONTENT 1.6, SITE-FAMILY-MAP 1.25): a hidden Preview button the script reveals, and the dialog body
# in an inert <template>. The capture carries its address in data-src only, so nothing is fetched before the dialog opens.
function Render-Preview($p, [hashtable]$s, [string]$rootPrefix, [string]$lang, [string]$landing, [string]$name) {
  $pv = $previews[$p.id]
  $o = [Text.StringBuilder]::new()
  [void]$o.AppendLine("              <button type=""button"" class=""btn btn-ghost pv-open"" hidden data-pv=""$($p.id)""><span class=""gi gi-view"" aria-hidden=""true""></span><span>$(Esc (T $s 'pv-open'))</span><span class=""sr""> - $(Esc $name)</span></button>")
  [void]$o.AppendLine("            </div>")
  [void]$o.AppendLine("            <template id=""pv-$($p.id)"">")
  [void]$o.AppendLine("              <div class=""pv-head""><img src=""$($rootPrefix)assets/$($p.icon)"" alt="""" width=""46"" height=""46""><div><h2 class=""pv-title"">$(Esc $name)</h2><span class=""pill"">$(Esc (T $s $p.typeKey))</span></div></div>")
  if ($pv.image) {
    [void]$o.AppendLine("              <figure class=""pv-shot""><img data-src=""$($rootPrefix)assets/$($pv.image)"" alt=""$(Esc ([string]$pv.alt[$lang]))"" width=""$($pv.w)"" height=""$($pv.h)"" decoding=""async""></figure>")
  }
  [void]$o.AppendLine("              <h3 class=""pv-sub"">$(Esc (T $s 'pv-scenarios'))</h3>")
  [void]$o.AppendLine("              <ul class=""pv-list"">$((@($pv.scenarios[$lang]) | ForEach-Object { "<li>$(Esc ([string]$_))</li>" }) -join '')</ul>")
  [void]$o.AppendLine("              <p class=""pv-facts"">$(Esc ([string]$pv.facts[$lang]))</p>")
  [void]$o.AppendLine('              <div class="pv-foot">')
  [void]$o.Append((Render-Foot $p $s $landing $name 'pv-' (T $s 'pv-full-page') '                '))
  [void]$o.AppendLine('                </div>')
  [void]$o.AppendLine('              </div>')
  [void]$o.Append('            </template>')
  return $o.ToString()
}

function Render-Desc($p, [hashtable]$s, [string]$lang) {
  $cur = T $s $p.descKey
  if (-not $p.descLinks -or -not @($p.descLinks).Count) { return (Esc $cur) }
  $tokens = @()
  $idx = 0
  foreach ($lnk in @($p.descLinks)) {
    $label = [string]$lnk.text
    if (-not $label) { Fail "card '$($p.id)' descLinks entry has empty text" }
    $pos = $cur.IndexOf($label, [StringComparison]::Ordinal)
    if ($pos -lt 0) { Fail "card '$($p.id)' descLinks text '$label' not found in '$($p.descKey)' for '$lang'" }
    $href = if ($lnk.localeUrls -and $lnk.localeUrls.ContainsKey($lang)) { [string]$lnk.localeUrls[$lang] } else { [string]$lnk.url }
    if ($href -notmatch '^https://') { Fail "card '$($p.id)' descLinks '$label' needs an https url" }
    $token = "DESC_LINK_TOKEN_${idx}_END"
    $html = "<a href=""$(Esc $href)"" target=""_blank"" rel=""noopener noreferrer"">$(Render-TitleText $label $s)</a>"
    $cur = $cur.Substring(0, $pos) + $token + $cur.Substring($pos + $label.Length)
    $tokens += @{ token = $token; html = $html }
    $idx++
  }
  $esc = Esc $cur
  foreach ($t in $tokens) { $esc = $esc.Replace($t.token, $t.html) }
  return $esc
}

function Render-Card($p, [hashtable]$s, [string]$rootPrefix, [string]$lang) {
  $name = Name-Of $p $s
  # The landing in the page's language, where the product itself declares one by hreflang (S0007 F17).
  $landing = if ($p.localeUrls -and $p.localeUrls.ContainsKey($lang)) { [string]$p.localeUrls[$lang] } else { [string]$p.url }
  $o = [Text.StringBuilder]::new()
  $plat = @(); if ([string]$p.os -match 'Windows') { $plat += 'windows' }; if ([string]$p.os -match 'Android|Wear') { $plat += 'android' }; if ([string]$p.os -match 'Web') { $plat += 'web' }
  if (-not $plat) { $plat += 'any' }
  [void]$o.AppendLine("        <article class=""card project-card"" data-platforms=""$($plat -join ' ')"">")
  [void]$o.AppendLine('          <div class="proj-head">')
  [void]$o.AppendLine("            <img src=""$($rootPrefix)assets/$($p.icon)"" alt="""" width=""46"" height=""46"" loading=""lazy"" decoding=""async"">")
  [void]$o.AppendLine("            <div><h3 class=""proj-title""><a href=""$(Esc $landing)"" target=""_blank"" rel=""noopener noreferrer"">$(Render-TitleText $name $s)</a></h3><span class=""pill"">$(Esc (T $s $p.typeKey))</span></div>")
  [void]$o.AppendLine('          </div>')
  [void]$o.AppendLine("          <p class=""proj-desc"">$(Render-Desc $p $s $lang)</p>")
  $detailText = ([string]$detailsDoc[$p.id][$lang]).Trim()
  [void]$o.AppendLine('          <details class="proj-more">')
  [void]$o.AppendLine("            <summary>$(Esc (T $s 'more-details'))</summary>")
  [void]$o.AppendLine("            <p class=""proj-more-body"">$(Esc $detailText)</p>")
  [void]$o.AppendLine('          </details>')
  [void]$o.AppendLine('          <div class="proj-foot">')
  [void]$o.Append((Render-Foot $p $s $landing $name '' (T $s 'product-page') '            '))
  [void]$o.AppendLine((Render-Preview $p $s $rootPrefix $lang $landing $name))
  [void]$o.AppendLine('          </div>')
  [void]$o.Append('        </article>')
  return $o.ToString()
}

function Render-JsonLd($loc, [hashtable]$s) {
  $items = @(); $i = 0
  foreach ($p in $products) { $i++; $items += [ordered]@{ '@type' = 'ListItem'; position = $i; name = (Name-Of $p $s); url = $p.url } }
  $graph = [ordered]@{
    '@context' = 'https://schema.org'
    '@graph'   = @(
      [ordered]@{ '@type' = 'WebSite'; '@id' = 'https://sza.od.ua/#website'; url = 'https://sza.od.ua/'; name = 'Serhii Zhyhunenko (SZA)'
        inLanguage = $allCodes; publisher = @{ '@id' = 'https://sza.od.ua/#person' } },
      [ordered]@{ '@type' = 'WebPage'; '@id' = "$($loc.url)#webpage"; url = $loc.url; name = (T $s 'title'); description = (T $s 'meta-description')
        inLanguage = $loc.code; isPartOf = @{ '@id' = 'https://sza.od.ua/#website' }; about = @{ '@id' = 'https://sza.od.ua/#person' }
        mainEntity = @{ '@id' = "$($loc.url)#products" } },
      [ordered]@{ '@type' = 'Person'; '@id' = 'https://sza.od.ua/#person'; name = 'Serhii Zhyhunenko'; alternateName = 'SZA'; url = 'https://sza.od.ua/'
        image = 'https://sza.od.ua/android-chrome-512x512.png'; email = 'mailto:sza@ukr.net'
        sameAs = @('https://github.com/SerZhyAle', 'https://www.linkedin.com/in/serhii-zhyhunenko-a4600388/') },
      [ordered]@{ '@type' = 'ItemList'; '@id' = "$($loc.url)#products"; name = (T $s 'projects-title'); numberOfItems = $items.Count; itemListElement = $items }
    )
  }
  $json = $graph | ConvertTo-Json -Depth 10
  if ($json.Contains('</')) { Fail 'JSON-LD would close its script element' }
  return (($json -split "`r?`n") | ForEach-Object { "  $_" }) -join "`n"
}

function Locale-Url([string]$code) { if ($code -eq 'en') { return 'https://sza.od.ua/' } else { return "https://sza.od.ua/$code/" } }

# Reciprocal hreflang alternates: every page names all 13 and x-default (PAGE-STYLE 3.7).
function Render-Hreflang {
  $lines = @($localeOrder | ForEach-Object { "  <link rel=""alternate"" hreflang=""$_"" href=""$(Locale-Url $_)"">" })
  $lines += '  <link rel="alternate" hreflang="x-default" href="https://sza.od.ua/">'
  return $lines -join "`n"
}

function Render-OgAlternates($loc) {
  return (@($localeOrder | Where-Object { $_ -ne $loc.code } | ForEach-Object { "  <meta property=""og:locale:alternate"" content=""$(Esc (T $strings[$_] 'og-locale'))"">" }) -join "`n")
}

# The header picker (HUBSIT-0067, PAGE-STYLE 4.2 and 1.6 picker form): a native details list of every locale by endonym and
# code, RU EN UA first. Entries are plain links to each static page, so the list works without script; RU, EN and UA carry
# data-primary so the page script writes sza-lang before navigating. On a further locale the button shows that code.
function Render-Picker($loc, [hashtable]$s) {
  $isPrimary = $loc.code -in $primaryCodes
  $label = if ($isPrimary) { Esc (T $s 'lang-more') } else { $loc.code.ToUpperInvariant() }
  $cls = if ($isPrimary) { '' } else { ' class="on"' }
  $o = [Text.StringBuilder]::new()
  [void]$o.AppendLine('    <details class="lang-more" id="langMore">')
  [void]$o.AppendLine("      <summary$cls><span lang=""$($loc.code)"">$label</span><span class=""sr""> - $(Esc (T $s 'lang-more-label'))</span></summary>")
  [void]$o.AppendLine("      <ul class=""lang-list"" aria-label=""$(Esc (T $s 'lang-more-label'))"">")
  foreach ($c in $localeOrder) {
    $href = if ($c -eq 'en') { if ($loc.root) { $loc.root } else { './' } } else { "$($loc.root)$c/" }
    $code = if ($c -eq 'uk') { 'UA' } else { $c.ToUpperInvariant() }
    $prim = if ($c -in $primaryCodes) { " data-primary=""$(if ($c -eq 'uk') { 'ua' } else { $c })""" } else { '' }
    $cur = if ($c -eq $loc.code) { ' aria-current="page"' } else { '' }
    $dir = if ($c -in $rtlCodes) { 'rtl' } else { 'ltr' }
    $sep = if ($c -eq 'de') { ' class="sep"' } else { '' }
    [void]$o.AppendLine("        <li$sep><a href=""$href"" hreflang=""$c"" lang=""$c"" dir=""ltr""$prim$cur><span dir=""$dir"">$($endonyms[$c])</span><span class=""lc"">$code</span></a></li>")
  }
  [void]$o.AppendLine('      </ul>')
  [void]$o.Append('    </details>')
  return $o.ToString()
}

function Render-Page($loc) {
  $s = $strings[$loc.code]
  $build = @{
    'lang' = $loc.code; 'key' = $loc.key; 'url' = $loc.url; 'root' = $loc.root; 'forward' = $loc.forward
    'dir' = $(if ($loc.code -in $rtlCodes) { 'rtl' } else { 'ltr' })
    'hreflang' = (Render-Hreflang); 'og-alternates' = (Render-OgAlternates $loc); 'lang-picker' = (Render-Picker $loc $s)
    'pressed-ru' = ($loc.key -eq 'ru').ToString().ToLower(); 'pressed-en' = ($loc.key -eq 'en').ToString().ToLower(); 'pressed-ua' = ($loc.key -eq 'ua').ToString().ToLower()
    'generated' = 'Generated by scripts/build-locales.ps1 from scripts/hub/ - edit the source there and rebuild; never edit this file.'
    'cards-main' = (@($products | Where-Object { $_.section -eq 'main' } | ForEach-Object { Render-Card $_ $s $loc.root $loc.code }) -join "`n")
    'cards-1c' = (@($products | Where-Object { $_.section -eq '1c' } | ForEach-Object { Render-Card $_ $s $loc.root $loc.code }) -join "`n")
    'jsonld' = (Render-JsonLd $loc $s)
    'releases' = (Render-Releases $s $loc.code $loc.root)
    'project-history' = (Render-ProjectHistory $s $loc.code)
    'feed-link' = (Render-FeedLink $s)
    'footer-feed' = (Render-FooterFeed $s $loc.root)
  }
  $out = [regex]::Replace($template, '\{\{(@?)([a-z0-9-]+)\}\}', {
      param($m)
      $k = $m.Groups[2].Value
      if ($m.Groups[1].Value -eq '@') { if (-not $build.ContainsKey($k)) { Fail "unknown build slot {{@$k}}" }; return [string]$build[$k] }
      return (Esc (T $s $k))
    })
  if ($out -match '\{\{') { Fail 'an unresolved {{ slot remains in the output' }
  return $out
}

function Render-LlmsDesc($p, [hashtable]$s) {
  $text = T $s $p.descKey
  if (-not $p.descLinks -or -not @($p.descLinks).Count) { return $text }
  foreach ($lnk in @($p.descLinks)) {
    $label = [string]$lnk.text
    if (-not $label) { Fail "card '$($p.id)' descLinks entry has empty text" }
    $pos = $text.IndexOf($label, [StringComparison]::Ordinal)
    if ($pos -lt 0) { Fail "card '$($p.id)' descLinks text '$label' not found in '$($p.descKey)' for 'en'" }
    $href = [string]$lnk.url
    if ($href -notmatch '^https://') { Fail "card '$($p.id)' descLinks '$label' needs an https url" }
    $text = $text.Substring(0, $pos) + "[$label]($href)" + $text.Substring($pos + $label.Length)
  }
  return $text
}

function Render-Llms([bool]$full) {
  $s = $strings['en']
  $o = [Text.StringBuilder]::new()
  [void]$o.AppendLine('# SZA - Serhii Zhyhunenko')
  [void]$o.AppendLine()
  [void]$o.AppendLine("> $(T $s 'meta-description')")
  [void]$o.AppendLine()
  [void]$o.AppendLine("$(T $s 'hero-desc') $(T $s 'hero-desc-more') The hub at https://sza.od.ua/ is a static page in English, with $($localeOrder.Count - 1) more languages each at https://sza.od.ua/<code>/ ($((@($localeOrder | Where-Object { $_ -ne 'en' })) -join ', ')). Each product page is the authority for what it does and how to install it.")
  [void]$o.AppendLine()
  [void]$o.AppendLine('## Products')
  [void]$o.AppendLine()
  foreach ($p in $products) {
    $name = Name-Of $p $s
    if (-not $full) { [void]$o.AppendLine("- [$name]($($p.url)): $(Render-LlmsDesc $p $s)"); continue }
    [void]$o.AppendLine("### $name")
    [void]$o.AppendLine()
    [void]$o.AppendLine("- Type: $(T $s $p.typeKey)")
    if ($p.os) { [void]$o.AppendLine("- Platform: $($p.os)") }
    [void]$o.AppendLine("- Product page: $($p.url)")
    foreach ($c in $p.channels) {
      if ($c.kind -eq 'winget') { [void]$o.AppendLine("- Install with winget: ``$(Winget-Command $c.id)``") }
      else { $label = if ($c.labelKey) { T $s $c.labelKey } else { [string]$c.label }; [void]$o.AppendLine("- ${label}: $($c.url)") }
    }
    [void]$o.AppendLine()
    [void]$o.AppendLine((Render-LlmsDesc $p $s))
    [void]$o.AppendLine()
  }
  if (-not $full) { [void]$o.AppendLine() }
  [void]$o.AppendLine('## Contact')
  [void]$o.AppendLine()
  [void]$o.AppendLine('- Email: sza@ukr.net')
  [void]$o.AppendLine('- GitHub: https://github.com/SerZhyAle')
  [void]$o.AppendLine('- LinkedIn: https://www.linkedin.com/in/serhii-zhyhunenko-a4600388/')
  if (-not $full) {
    [void]$o.AppendLine()
    [void]$o.AppendLine('## Optional')
    [void]$o.AppendLine()
    [void]$o.AppendLine('- [Full product list with install channels](https://sza.od.ua/llms-full.txt)')
    foreach ($c in @($localeOrder | Where-Object { $_ -ne 'en' })) { [void]$o.AppendLine("- [$($endonyms[$c])]($(Locale-Url $c))") }
  }
  return $o.ToString().Replace("`r`n", "`n")
}

# sitemap.xml (HUBSIT-0067): one entry per locale page, each with the same reciprocal alternates. lastmod is the later of
# $pageTextDate (defined above; move it when the page text changes) and the newest release in the strip, so a rebuild is byte-stable.
function Render-Sitemap {
  $last = $pageTextDate
  if ($releaseItems.Count) { $r = $releaseItems[0].when.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture); if ($r -gt $last) { $last = $r } }
  $alts = @($localeOrder | ForEach-Object { "    <xhtml:link rel=""alternate"" hreflang=""$_"" href=""$(Locale-Url $_)""/>" }) + '    <xhtml:link rel="alternate" hreflang="x-default" href="https://sza.od.ua/"/>'
  $o = [Text.StringBuilder]::new()
  [void]$o.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
  [void]$o.AppendLine('<!--')
  [void]$o.AppendLine("  Generated by scripts/build-locales.ps1 - never edit. The hub is one page in $($localeOrder.Count) languages: English at / (also")
  [void]$o.AppendLine('  x-default) and every other locale at /<code>/. Each entry repeats the same alternates. embed.html is served too, but it is')
  [void]$o.AppendLine('  byte-identical to index.html and canonicalizes to https://sza.od.ua/, so it is not listed. google-sites-publish/,')
  [void]$o.AppendLine('  github-root-redirect/ and scripts/ are not destinations and are excluded in robots.txt.')
  [void]$o.AppendLine('-->')
  [void]$o.AppendLine('<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">')
  foreach ($c in @('en') + @($localeOrder | Where-Object { $_ -ne 'en' })) {
    [void]$o.AppendLine('  <url>')
    [void]$o.AppendLine("    <loc>$(Locale-Url $c)</loc>")
    [void]$o.AppendLine("    <lastmod>$last</lastmod>")
    foreach ($a in $alts) { [void]$o.AppendLine($a) }
    [void]$o.AppendLine('  </url>')
  }
  [void]$o.Append('</urlset>')
  return $o.ToString() + "`n"
}

$outputs = [ordered]@{}
foreach ($loc in $locales) { $html = Render-Page $loc; foreach ($f in $loc.files) { $outputs[$f] = $html } }
$outputs['llms.txt'] = Render-Llms $false
$outputs['llms-full.txt'] = Render-Llms $true
if ($releaseItems.Count) { $outputs['feed.xml'] = Render-Feed }
$outputs['sitemap.xml'] = Render-Sitemap

$outFullPaths = @($outputs.Keys | ForEach-Object { ConvertTo-FileDoFullPath (Join-Path $root $_) })
$existingTexts = Read-FileDoTextBatch -Paths $outFullPaths -KeepEol -AllowMissing
$stale = @()
foreach ($f in $outputs.Keys) {
  $path = ConvertTo-FileDoFullPath (Join-Path $root $f)
  $want = $outputs[$f].Replace("`r`n", "`n")
  $have = if ($existingTexts.ContainsKey($path)) { $existingTexts[$path] } else { $null }
  if ($have -ceq $want) { continue }
  if ($Check) { $stale += $f; continue }
  Write-FileDoText -Path $path -Content $want
  Write-Host "build-locales: wrote $f"
}
if ($Check) {
  if ($stale.Count) { Write-Host "build-locales: FAIL - stale or missing: $($stale -join ', '). Run scripts/build-locales.ps1."; exit 1 }
  Write-Host "build-locales: PASS - $($outputs.Count) outputs are current."
}
if ($legacyIcons) { Write-Host "build-locales: note - $legacyIcons of $(@($products).Count) card pictures are legacy re-encodes, each waiting for its product's own hub.card (PRODUCT-IDENTITY rules 9 and 10)." }
exit 0
