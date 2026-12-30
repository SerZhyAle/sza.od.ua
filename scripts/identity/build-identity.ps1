<#
.SYNOPSIS
  Writes every picture of the hub's own mark from its one master, and the identity manifest (PRODUCT-IDENTITY section 5).

.DESCRIPTION
  The master is assets/identity/master/mark.svg, the 800 x 800 vector SZ mark (declared as master.svg,
  rule 1). Every rendition below is cut from it and is never edited by hand:

    favicon.ico                         web.favicon-ico        16, 32, 48 px frames, rounded plate
    favicon-16x16.png, -32x32.png       web.favicon-png        rounded plate
    favicon-96x96.png                   other.favicon-96       rounded plate
    apple-touch-icon.png                web.apple-touch        180 px, full square plate (the OS rounds it)
    android-chrome-192x192.png, -512    web.manifest-192/512   rounded plate
    assets/sza-hub-preview.png          web.og-image           1200 x 630, composed from mark + name + background (rule 6)
    assets/identity/out/identity-120-on-dark.png, -on-light.png
                                        site.identity          the identity avatar, light mark and dark mark

  The plate is the master's declared background #0A0F0A, corner radius 22 %, the mark fills 80 % of the plate: the
  proportions of the pictures the hub carried before the master was recovered. The generator also writes
  assets/identity/identity-manifest.json, listing each file with its SHA-256.

  -Check regenerates everything into a scratch folder and compares bytes with the files in the tree; it writes nothing
  to the tree. A clean tree with an unchanged master is byte-identical (conformance rung 3).

  Needs Windows PowerShell 7 and System.Drawing. The share card name is set in Segoe UI Semibold (the page's heading
  face, Manrope, is not an installed font).

  Exit codes: 0 written, or -Check found the tree identical; 1 -Check found a difference, or a missing master.

.EXAMPLE
  pwsh -NoProfile -File scripts/identity/build-identity.ps1
.EXAMPLE
  pwsh -NoProfile -File scripts/identity/build-identity.ps1 -Check
#>
[CmdletBinding()]
param([switch]$Check)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Drawing

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'filedo-cli.ps1')
$masterRel = 'assets/identity/master/mark.svg'
$manifestRel = 'assets/identity/identity-manifest.json'
$masterPath = Join-Path $repo $masterRel
if (-not (Test-FileDoPath -Path $masterPath -PathType Leaf)) {
    Write-Error "build-identity: master not found: $masterRel" -ErrorAction Continue
    exit 1
}

$bg = [System.Drawing.Color]::FromArgb(255, 10, 15, 10)    # #0A0F0A, the master's background
$white = [System.Drawing.Color]::FromArgb(255, 255, 255, 255)
$radiusFrac = 0.22
$markFrac = 0.80
$productName = 'Serhii Zhyhunenko (SZA)'

function ConvertFrom-SvgMaster([string]$svgPath) {
    [xml]$doc = Read-FileDoText -Path $svgPath -KeepEol
    $rootEl = $doc.DocumentElement
    $vx = [single]0; $vy = [single]0; $vw = [single]800; $vh = [single]800
    $vb = $rootEl.GetAttribute('viewBox')
    if ($vb) {
        $nums = [regex]::Matches($vb, '[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?') |
            ForEach-Object { [single]::Parse($_.Value, [System.Globalization.CultureInfo]::InvariantCulture) }
        if ($nums.Count -eq 4) { $vx = $nums[0]; $vy = $nums[1]; $vw = $nums[2]; $vh = $nums[3] }
    }
    $gp = New-Object System.Drawing.Drawing2D.GraphicsPath ([System.Drawing.Drawing2D.FillMode]::Winding)
    $ci = [System.Globalization.CultureInfo]::InvariantCulture
    foreach ($pNode in $doc.SelectNodes('//*[local-name()="path"]')) {
        $d = $pNode.GetAttribute('d')
        if (-not $d) { continue }
        $ms = [regex]::Matches($d, '[MmLlHhVvCcSsQqZz]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?')
        $state = @{ Idx = 0 }
        $cx = [single]0; $cy = [single]0; $sx = [single]0; $sy = [single]0
        $lcx = [single]0; $lcy = [single]0; $lqx = [single]0; $lqy = [single]0
        $cmd = ''; $prevCmd = ''
        $nextNum = {
            $val = [single]::Parse($ms[$state.Idx].Value, $ci)
            $state.Idx++
            return $val
        }
        while ($state.Idx -lt $ms.Count) {
            $tok = $ms[$state.Idx].Value
            if ($tok -match '^[A-Za-z]$') { $cmd = $tok; $state.Idx++ }
            elseif ($cmd -ceq 'M') { $cmd = 'L' }
            elseif ($cmd -ceq 'm') { $cmd = 'l' }
            switch -CaseSensitive ($cmd) {
                'M' { $gp.StartFigure(); $cx = & $nextNum; $cy = & $nextNum; $sx = $cx; $sy = $cy; $prevCmd = 'M' }
                'm' { $gp.StartFigure(); $cx += & $nextNum; $cy += & $nextNum; $sx = $cx; $sy = $cy; $prevCmd = 'm' }
                'L' { $nx = & $nextNum; $ny = & $nextNum; $gp.AddLine($cx, $cy, $nx, $ny); $cx = $nx; $cy = $ny; $prevCmd = 'L' }
                'l' { $nx = $cx + (& $nextNum); $ny = $cy + (& $nextNum); $gp.AddLine($cx, $cy, $nx, $ny); $cx = $nx; $cy = $ny; $prevCmd = 'l' }
                'H' { $nx = & $nextNum; $gp.AddLine($cx, $cy, $nx, $cy); $cx = $nx; $prevCmd = 'H' }
                'h' { $nx = $cx + (& $nextNum); $gp.AddLine($cx, $cy, $nx, $cy); $cx = $nx; $prevCmd = 'h' }
                'V' { $ny = & $nextNum; $gp.AddLine($cx, $cy, $cx, $ny); $cy = $ny; $prevCmd = 'V' }
                'v' { $ny = $cy + (& $nextNum); $gp.AddLine($cx, $cy, $cx, $ny); $cy = $ny; $prevCmd = 'v' }
                'C' {
                    $x1 = & $nextNum; $y1 = & $nextNum; $x2 = & $nextNum; $y2 = & $nextNum; $x3 = & $nextNum; $y3 = & $nextNum
                    $gp.AddBezier($cx, $cy, $x1, $y1, $x2, $y2, $x3, $y3)
                    $lcx = $x2; $lcy = $y2; $cx = $x3; $cy = $y3; $prevCmd = 'C'
                }
                'c' {
                    $x1 = $cx + (& $nextNum); $y1 = $cy + (& $nextNum)
                    $x2 = $cx + (& $nextNum); $y2 = $cy + (& $nextNum)
                    $x3 = $cx + (& $nextNum); $y3 = $cy + (& $nextNum)
                    $gp.AddBezier($cx, $cy, $x1, $y1, $x2, $y2, $x3, $y3)
                    $lcx = $x2; $lcy = $y2; $cx = $x3; $cy = $y3; $prevCmd = 'c'
                }
                'S' {
                    $x1 = if ($prevCmd -cin 'C','c','S','s') { 2 * $cx - $lcx } else { $cx }
                    $y1 = if ($prevCmd -cin 'C','c','S','s') { 2 * $cy - $lcy } else { $cy }
                    $x2 = & $nextNum; $y2 = & $nextNum; $x3 = & $nextNum; $y3 = & $nextNum
                    $gp.AddBezier($cx, $cy, $x1, $y1, $x2, $y2, $x3, $y3)
                    $lcx = $x2; $lcy = $y2; $cx = $x3; $cy = $y3; $prevCmd = 'S'
                }
                's' {
                    $x1 = if ($prevCmd -cin 'C','c','S','s') { 2 * $cx - $lcx } else { $cx }
                    $y1 = if ($prevCmd -cin 'C','c','S','s') { 2 * $cy - $lcy } else { $cy }
                    $x2 = $cx + (& $nextNum); $y2 = $cy + (& $nextNum)
                    $x3 = $cx + (& $nextNum); $y3 = $cy + (& $nextNum)
                    $gp.AddBezier($cx, $cy, $x1, $y1, $x2, $y2, $x3, $y3)
                    $lcx = $x2; $lcy = $y2; $cx = $x3; $cy = $y3; $prevCmd = 's'
                }
                'Q' {
                    $qx = & $nextNum; $qy = & $nextNum; $x3 = & $nextNum; $y3 = & $nextNum
                    $x1 = $cx + [single]((2.0 / 3.0) * ($qx - $cx)); $y1 = $cy + [single]((2.0 / 3.0) * ($qy - $cy))
                    $x2 = $x3 + [single]((2.0 / 3.0) * ($qx - $x3)); $y2 = $y3 + [single]((2.0 / 3.0) * ($qy - $y3))
                    $gp.AddBezier($cx, $cy, $x1, $y1, $x2, $y2, $x3, $y3)
                    $lqx = $qx; $lqy = $qy; $cx = $x3; $cy = $y3; $prevCmd = 'Q'
                }
                'q' {
                    $qx = $cx + (& $nextNum); $qy = $cy + (& $nextNum); $x3 = $cx + (& $nextNum); $y3 = $cy + (& $nextNum)
                    $x1 = $cx + [single]((2.0 / 3.0) * ($qx - $cx)); $y1 = $cy + [single]((2.0 / 3.0) * ($qy - $cy))
                    $x2 = $x3 + [single]((2.0 / 3.0) * ($qx - $x3)); $y2 = $y3 + [single]((2.0 / 3.0) * ($qy - $y3))
                    $gp.AddBezier($cx, $cy, $x1, $y1, $x2, $y2, $x3, $y3)
                    $lqx = $qx; $lqy = $qy; $cx = $x3; $cy = $y3; $prevCmd = 'q'
                }
                { $_ -cin 'Z', 'z' } {
                    $gp.CloseFigure(); $cx = $sx; $cy = $sy; $prevCmd = $_
                }
                default { throw "Unsupported SVG path command '$cmd' in $svgPath" }
            }
        }
    }
    return @{ Path = $gp; VX = $vx; VY = $vy; VW = $vw; VH = $vh }
}

$masterSvg = ConvertFrom-SvgMaster $masterPath
$masterPathObj = $masterSvg.Path

function New-Canvas([int]$w, [int]$h) {
    $bmp = New-Object System.Drawing.Bitmap $w, $h, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    return @{ Bitmap = $bmp; Graphics = $g }
}

function Add-Mark($g, [single]$x, [single]$y, [single]$side, [System.Drawing.Color]$color) {
    $cloned = $masterPathObj.Clone()
    $m = New-Object System.Drawing.Drawing2D.Matrix
    $m.Translate(-$masterSvg.VX, -$masterSvg.VY)
    $m.Scale($side / $masterSvg.VW, $side / $masterSvg.VH, [System.Drawing.Drawing2D.MatrixOrder]::Append)
    $m.Translate($x, $y, [System.Drawing.Drawing2D.MatrixOrder]::Append)
    $cloned.Transform($m)
    $brush = New-Object System.Drawing.SolidBrush $color
    $g.FillPath($brush, $cloned)
    $brush.Dispose(); $m.Dispose(); $cloned.Dispose()
}

function New-RoundedPath([single]$size, [single]$r) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = 2 * $r
    $p.AddArc(0, 0, $d, $d, 180, 90)
    $p.AddArc($size - $d, 0, $d, $d, 270, 90)
    $p.AddArc($size - $d, $size - $d, $d, $d, 0, 90)
    $p.AddArc(0, $size - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

function Get-PngBytes($bmp) {
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bytes = $ms.ToArray()
    $ms.Dispose()
    return , $bytes
}

# The mark on the plate: radius 0 gives a full square plate.
function New-Plated([int]$size, [double]$radius) {
    $c = New-Canvas $size $size
    $g = $c.Graphics
    $brush = New-Object System.Drawing.SolidBrush $bg
    if ($radius -gt 0) {
        $path = New-RoundedPath $size ([single]($size * $radius))
        $g.FillPath($brush, $path)
        $path.Dispose()
    } else {
        $g.FillRectangle($brush, 0, 0, $size, $size)
    }
    $brush.Dispose()
    $side = [single]($size * $markFrac)
    $off = [single](($size - $side) / 2)
    Add-Mark $g $off $off $side $white
    $g.Dispose()
    return $c.Bitmap
}

function New-BareMark([int]$size, [System.Drawing.Color]$color) {
    $c = New-Canvas $size $size
    Add-Mark $c.Graphics 0 0 $size $color
    $c.Graphics.Dispose()
    return $c.Bitmap
}

function New-IcoBytes([int[]]$sizes) {
    $frames = foreach ($s in $sizes) {
        $b = New-Plated $s $radiusFrac
        $bytes = Get-PngBytes $b
        $b.Dispose()
        , @($s, $bytes)
    }
    $ms = New-Object System.IO.MemoryStream
    $w = New-Object System.IO.BinaryWriter $ms
    $w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
    $offset = 6 + 16 * $sizes.Count
    foreach ($f in $frames) {
        $dim = if ($f[0] -ge 256) { 0 } else { $f[0] }
        $w.Write([byte]$dim); $w.Write([byte]$dim); $w.Write([byte]0); $w.Write([byte]0)
        $w.Write([uint16]1); $w.Write([uint16]32)
        $w.Write([uint32]$f[1].Length); $w.Write([uint32]$offset)
        $offset += $f[1].Length
    }
    foreach ($f in $frames) { $w.Write([byte[]]$f[1]) }
    $w.Flush()
    $out = $ms.ToArray()
    $w.Dispose(); $ms.Dispose()
    return , $out
}

# Rule 6: a composed card holds the master, the product's name and the master's background, and nothing else.
function New-ShareCardBytes {
    $c = New-Canvas 1200 630
    $g = $c.Graphics
    $g.Clear($bg)
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
    Add-Mark $g 150 165 300 $white
    $font = New-Object System.Drawing.Font 'Segoe UI Semibold', 64, ([System.Drawing.FontStyle]::Regular), ([System.Drawing.GraphicsUnit]::Pixel)
    $brush = New-Object System.Drawing.SolidBrush $white
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
    $fmt.Alignment = [System.Drawing.StringAlignment]::Near
    $rect = New-Object System.Drawing.RectangleF 520, 135, 590, 360
    $g.DrawString($productName, $font, $brush, $rect, $fmt)
    $fmt.Dispose(); $brush.Dispose(); $font.Dispose(); $g.Dispose()
    $bytes = Get-PngBytes $c.Bitmap
    $c.Bitmap.Dispose()
    return , $bytes
}

function Get-PlatedPng([int]$size, [double]$radius) {
    $b = New-Plated $size $radius
    $bytes = Get-PngBytes $b
    $b.Dispose()
    return , $bytes
}

function Get-BareMarkPng([int]$size, [System.Drawing.Color]$color) {
    $b = New-BareMark $size $color
    $bytes = Get-PngBytes $b
    $b.Dispose()
    return , $bytes
}

# One row per file: surface, relative path, format, size, bytes.
$files = [System.Collections.Generic.List[object]]::new()
function Add-File([string]$surface, [string]$rel, [string]$format, [int]$w, [int]$h, [byte[]]$bytes, [System.Collections.IDictionary]$extra = ([ordered]@{})) {
    $files.Add([pscustomobject]@{ Surface = $surface; Path = $rel; Format = $format; W = $w; H = $h; Bytes = $bytes; Extra = $extra })
}

Add-File 'web.favicon-ico' 'favicon.ico' 'ico' 48 48 (New-IcoBytes @(16, 32, 48))
Add-File 'web.favicon-png' 'favicon-16x16.png' 'png' 16 16 (Get-PlatedPng 16 $radiusFrac)
Add-File 'web.favicon-png' 'favicon-32x32.png' 'png' 32 32 (Get-PlatedPng 32 $radiusFrac)
Add-File 'other.favicon-96' 'favicon-96x96.png' 'png' 96 96 (Get-PlatedPng 96 $radiusFrac) ([ordered]@{
    source  = 'generated from assets/identity/master/mark.svg by scripts/identity/build-identity.ps1'
    licence = "the owner's own mark"
})
Add-File 'web.apple-touch' 'apple-touch-icon.png' 'png' 180 180 (Get-PlatedPng 180 0)
Add-File 'web.manifest-192' 'android-chrome-192x192.png' 'png' 192 192 (Get-PlatedPng 192 $radiusFrac)
Add-File 'web.manifest-512' 'android-chrome-512x512.png' 'png' 512 512 (Get-PlatedPng 512 $radiusFrac)
Add-File 'web.og-image' 'assets/sza-hub-preview.png' 'png' 1200 630 (New-ShareCardBytes)
Add-File 'site.identity' 'assets/identity/out/identity-120-on-dark.png' 'png' 120 120 (Get-BareMarkPng 120 $white)
Add-File 'site.identity' 'assets/identity/out/identity-120-on-light.png' 'png' 120 120 (Get-BareMarkPng 120 $bg)

function Get-Sha256Hex([byte[]]$bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hex = ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    $sha.Dispose()
    return $hex
}

$masterSha = Get-FileDoSha256 -Path $masterPath
$renditions = foreach ($f in $files) {
    $row = [ordered]@{ surface = $f.Surface; path = $f.Path; format = $f.Format; width = $f.W; height = $f.H; sha256 = (Get-Sha256Hex $f.Bytes) }
    foreach ($k in $f.Extra.Keys) { $row[$k] = $f.Extra[$k] }
    $row
}
$manifest = [ordered]@{
    schemaVersion = 1
    product       = $productName
    family        = $null
    master        = [ordered]@{ svg = $masterRel; background = '#0A0F0A'; sha256 = $masterSha }
    generator     = 'pwsh -NoProfile -File scripts/identity/build-identity.ps1'
    renditions    = @($renditions)
}
$manifestText = ($manifest | ConvertTo-Json -Depth 6) + "`n"
$masterPathObj.Dispose()

$outRoot = if ($Check) { Join-Path ([System.IO.Path]::GetTempPath()) ('identity-check-' + [guid]::NewGuid().ToString('N')) } else { $repo }
foreach ($f in $files) {
    $dest = Join-Path $outRoot $f.Path
    Write-FileDoBytes -Path $dest -Bytes $f.Bytes
}
$destManifest = Join-Path $outRoot $manifestRel
Write-FileDoText -Path $destManifest -Content $manifestText

if (-not $Check) {
    Write-Host "build-identity: wrote $($files.Count) renditions and $manifestRel"
    exit 0
}

$differs = [System.Collections.Generic.List[string]]::new()
$wantHashes = Get-FileDoDirSha256Map -Path $outRoot
$assetsDir = Join-Path $repo 'assets'
$allRels = @($files | ForEach-Object { $_.Path }) + $manifestRel
$checkPaths = @($assetsDir) + @($allRels | ForEach-Object { Join-Path $repo $_ })
$haveExists = Test-FileDoPathBatch -Paths $checkPaths
$assetsFull = ConvertTo-FileDoFullPath $assetsDir
$assetsHashes = if ($haveExists[$assetsFull].Exists -and $haveExists[$assetsFull].Kind -eq 'folder') { Get-FileDoDirSha256Map -Path $assetsDir } else { @{} }
foreach ($rel in $allRels) {
    $have = ConvertTo-FileDoFullPath (Join-Path $repo $rel)
    $want = Join-Path $outRoot $rel
    if (-not $haveExists[$have].Exists) { $differs.Add("$rel (missing)"); continue }
    $relKey = $rel -replace '\\', '/'
    $wantSha = if ($wantHashes.ContainsKey($relKey)) { $wantHashes[$relKey] } else { Get-FileDoSha256 -Path $want }
    $haveSha = if ($relKey.StartsWith('assets/') -and $assetsHashes.ContainsKey($relKey.Substring(7))) { $assetsHashes[$relKey.Substring(7)] } else { Get-FileDoSha256 -Path $have }
    if ($haveSha -ne $wantSha) { $differs.Add($rel) }
}
Remove-FileDoItem -Path $outRoot -Permanent
if ($differs.Count -gt 0) {
    Write-Host "build-identity: -Check FAILED, differs from a fresh run: $($differs -join ', ')"
    exit 1
}
Write-Host "build-identity: -Check PASS ($($files.Count + 1) files byte-identical to a fresh run)"
exit 0
