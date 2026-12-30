<#
.SYNOPSIS
    Shared FileDO CLI wrapper for hub repository automation scripts (HUBSIT-0060, HUBSIT-0126).

.DESCRIPTION
    Dot-sourced helper library modeled on FileDO scripts/filedo-cli.ps1 and canon
    tools/harness/lib/filedo-cli.ps1. Works under both PowerShell 7 (pwsh) and
    Windows PowerShell 5.1 (powershell), including under Set-StrictMode -Version Latest.

    Uses a direct PATH scan (skipping extensionless Windows shims), probes
    `filedo commands --compact --json` (falling back to `commands --json` on older builds)
    with a process-wide and on-disk probe cache keyed by exe path/size/mtime, tracks
    per-operation options (`Test-FileDoCliOption`), appends `nohist` only on operations
    that advertise it, appends `--json`, detects unexpected exit codes or JSON/exitCode
    mismatches with concrete fix hints, and falls back cleanly to native PowerShell/.NET
    operations when `filedo.exe` is absent or lacks the requested operation or option.

    Set FILEDO_CLI_DISABLE=1 to force native fallback, FILEDO_CLI_PROBE_CACHE=0 to
    disable the on-disk probe cache, or FILEDO_CLI_FRICTION_LOG to a JSONL path to
    capture structured friction records.
#>

if (-not (Get-Variable -Name 'HubFileDoCliProbed' -Scope Global -ErrorAction SilentlyContinue)) {
    $global:HubFileDoCliProbed = $false
}
if (-not (Get-Variable -Name 'HubFileDoCliCache' -Scope Global -ErrorAction SilentlyContinue)) {
    $global:HubFileDoCliCache = $null
}

function Reset-FileDoCliCache {
    $global:HubFileDoCliCache = $null
    $global:HubFileDoCliProbed = $false
}

function Write-FileDoFrictionRecord {
    param(
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][string]$Friction,
        [string]$FixHint = '',
        [string]$RawTail = ''
    )

    $logPath = $env:FILEDO_CLI_FRICTION_LOG
    if ([string]::IsNullOrWhiteSpace($logPath)) { return }

    try {
        $dir = Split-Path -Parent $logPath
        if ($dir -and -not [IO.Directory]::Exists($dir)) {
            [void][IO.Directory]::CreateDirectory($dir)
        }
        $tail = if ($RawTail.Length -gt 600) { $RawTail.Substring($RawTail.Length - 600) } else { $RawTail }
        $row = [ordered]@{
            timestampUtc = [DateTime]::UtcNow.ToString('o')
            operation    = $Operation
            arguments    = @($Arguments)
            exitCode     = $ExitCode
            friction     = $Friction
            fixHint      = $FixHint
            outputTail   = $tail
        }
        $line = ($row | ConvertTo-Json -Compress -Depth 4) + [Environment]::NewLine
        [IO.File]::AppendAllText($logPath, $line, [Text.UTF8Encoding]::new($false))
    } catch {
        # Never turn friction telemetry into a caller failure.
    }
}

function Get-FileDoFrictionFixHint {
    param(
        [string]$Operation,
        [int]$ExitCode,
        [string]$FrictionText,
        [string]$RawText
    )

    $combined = "$FrictionText $RawText"
    if ($combined -match 'nohist|Expected --name with one non-empty value') {
        return "Accept/ignore 'nohist' across all FileDO command families or filter by 'commands --json' options."
    }
    if ($combined -match 'non-JSON|JSON parse|empty output') {
        return "Ensure 'filedo $Operation --json' emits a single valid JSON object on stdout even on errors."
    }
    if ($combined -match 'ExitCode mismatch') {
        return "Align process exitCode with the JSON payload 'exitCode' field for 'filedo $Operation'."
    }
    if ($ExitCode -eq 10) {
        return "Verify CLI argument order/flags for 'filedo $Operation' against 'filedo commands --json'."
    }
    return "Inspect 'filedo $Operation' failure (exit $ExitCode) and log a FileDO fix ticket if unexpected."
}

function Format-FileDoWinArg([string]$Arg) {
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = [Text.StringBuilder]::new()
    [void]$sb.Append('"')
    $bs = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $c = $Arg[$i]
        if ($c -eq '\') {
            $bs++
        } elseif ($c -eq '"') {
            [void]$sb.Append('\', $bs * 2 + 1)
            [void]$sb.Append('"')
            $bs = 0
        } else {
            if ($bs -gt 0) { [void]$sb.Append('\', $bs); $bs = 0 }
            [void]$sb.Append($c)
        }
    }
    if ($bs -gt 0) { [void]$sb.Append('\', $bs * 2) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-FileDoExe {
    # FileDO writes UTF-8, while PowerShell decodes a native program with the console encoding: an OEM console
    # (cp866) would damage every non-ASCII path in the answer.
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $saved = $null
    try {
        $saved = [Console]::OutputEncoding
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    } catch {
        $saved = $null
    }
    try {
        & $Exe @Arguments 2>&1
    } finally {
        if ($null -ne $saved) {
            try { [Console]::OutputEncoding = $saved } catch { }
        }
    }
}

function Invoke-FileDoExeWithStdin {
    # Pipes exact UTF-8 text (without adding PowerShell's trailing CRLF) into FileDO's standard input.
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$Arguments,
        [AllowEmptyString()][string]$StdinText = ''
    )
    $utf8 = [Text.UTF8Encoding]::new($false)
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    if ($psi.PSObject.Properties['ArgumentList']) {
        foreach ($a in $Arguments) { [void]$psi.ArgumentList.Add($a) }
    } else {
        $psi.Arguments = (@($Arguments | ForEach-Object { Format-FileDoWinArg $_ }) -join ' ')
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding = $utf8

    $proc = [Diagnostics.Process]::Start($psi)
    try {
        $errTask = $proc.StandardError.ReadToEndAsync()
        $writer = [IO.StreamWriter]::new($proc.StandardInput.BaseStream, $utf8)
        $writer.Write($StdinText)
        $writer.Flush()
        $writer.Close()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $stderr = $errTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
    } finally {
        $proc.Dispose()
    }

    $lines = New-Object System.Collections.Generic.List[string]
    if ($stdout) {
        foreach ($l in ($stdout -split '\r?\n')) { [void]$lines.Add($l) }
    }
    if ($stderr) {
        foreach ($l in ($stderr -split '\r?\n')) {
            if ($l) { [void]$lines.Add($l) }
        }
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Lines    = $lines.ToArray()
    }
}

function Find-FileDoOnPath {
    # Direct PATH scan: avoids Get-Command's ~3 s module discovery cost when absent, and skips
    # extensionless Windows shims (e.g. Git Bash ~/bin/filedo) that open the "Select an app" dialog.
    $dirs = ([string]$env:PATH).Split([IO.Path]::PathSeparator)
    $sep = [IO.Path]::DirectorySeparatorChar
    $isWin = ($env:OS -eq 'Windows_NT')
    foreach ($dir in $dirs) {
        $d = $dir.Trim().Trim([char]34)
        if (-not $d) { continue }
        $prefix = $d.TrimEnd([char]92, [char]47) + $sep
        if ($isWin) {
            if ([IO.File]::Exists($prefix + 'filedo.exe')) { return ($prefix + 'filedo.exe') }
            if ([IO.File]::Exists($prefix + 'filedo.com')) { return ($prefix + 'filedo.com') }
            if ([IO.File]::Exists($prefix + 'filedo.cmd')) { return ($prefix + 'filedo.cmd') }
            if ([IO.File]::Exists($prefix + 'filedo.bat')) { return ($prefix + 'filedo.bat') }
        } else {
            if ([IO.File]::Exists($prefix + 'filedo')) { return ($prefix + 'filedo') }
        }
    }
    return $null
}

function Resolve-FileDoProbeCachePath {
    param([Parameter(Mandatory)][string]$ExePath)
    $override = $env:FILEDO_CLI_PROBE_CACHE
    if (-not [string]::IsNullOrWhiteSpace($override)) {
        $trimmed = $override.Trim()
        if ($trimmed -iin @('0', 'off', 'none', 'false')) { return '' }
        return $trimmed
    }
    $base = if ($env:OS -eq 'Windows_NT') {
        if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            [IO.Path]::Combine($env:LOCALAPPDATA, 'sza', 'filedo-cli-probe-cache')
        } else {
            [IO.Path]::Combine([IO.Path]::GetTempPath(), 'sza-filedo-cli-probe-cache')
        }
    } else {
        [IO.Path]::Combine([IO.Path]::GetTempPath(), 'sza-filedo-cli-probe-cache')
    }
    $keyText = if ($env:OS -eq 'Windows_NT') { $ExePath.ToLowerInvariant() } else { $ExePath }
    $safe = $keyText
    foreach ($ch in [IO.Path]::GetInvalidFileNameChars()) { $safe = $safe.Replace($ch, [char]'_') }
    $safe = $safe.Replace([char]' ', [char]'_')
    if ($safe.Length -gt 120) { $safe = $safe.Substring(0, 40) + '__' + $safe.Substring($safe.Length - 78) }
    return [IO.Path]::Combine($base, "hub-probe-$safe.tsv")
}

function Read-FileDoProbeCache {
    param(
        [Parameter(Mandatory)][string]$CachePath,
        [Parameter(Mandatory)][string]$ExePath,
        [Parameter(Mandatory)][long]$Length,
        [Parameter(Mandatory)][long]$LastWriteTicks
    )
    if ([string]::IsNullOrWhiteSpace($CachePath) -or -not [IO.File]::Exists($CachePath)) { return $null }
    try {
        $lines = [IO.File]::ReadAllLines($CachePath, [Text.Encoding]::UTF8)
        if ($lines.Length -lt 6 -or $lines[0] -cne 'hub-filedo-probe-v1') { return $null }
        $cmp = if ($env:OS -eq 'Windows_NT') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        if (-not [string]::Equals($lines[1], $ExePath, $cmp)) { return $null }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        if ($lines[2] -cne $Length.ToString($inv) -or $lines[3] -cne $LastWriteTicks.ToString($inv)) { return $null }

        $opsArr = $lines[4].Split([char]9, [StringSplitOptions]::RemoveEmptyEntries)
        if ($opsArr.Length -eq 0) { return $null }
        $ops = [System.Collections.Generic.HashSet[string]]::new($opsArr, [System.StringComparer]::OrdinalIgnoreCase)
        $noHistArr = $lines[5].Split([char]9, [StringSplitOptions]::RemoveEmptyEntries)
        $noHistOps = [System.Collections.Generic.HashSet[string]]::new($noHistArr, [System.StringComparer]::OrdinalIgnoreCase)
        $options = @{}
        for ($i = 6; $i -lt $lines.Length; $i++) {
            if ([string]::IsNullOrEmpty($lines[$i])) { continue }
            $parts = $lines[$i].Split([char]9, [StringSplitOptions]::RemoveEmptyEntries)
            if ($parts.Length -lt 1) { continue }
            $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            for ($j = 1; $j -lt $parts.Length; $j++) { [void]$set.Add($parts[$j]) }
            $options[$parts[0].ToLowerInvariant()] = $set
        }
        return @{
            Exe       = $ExePath
            Ops       = $ops
            NoHistOps = $noHistOps
            Options   = $options
        }
    } catch {
        return $null
    }
}

function Write-FileDoProbeCache {
    param(
        [Parameter(Mandatory)][string]$CachePath,
        [Parameter(Mandatory)][string]$ExePath,
        [Parameter(Mandatory)][long]$Length,
        [Parameter(Mandatory)][long]$LastWriteTicks,
        [Parameter(Mandatory)][hashtable]$Cache
    )
    if ([string]::IsNullOrWhiteSpace($CachePath)) { return }
    $tmpPath = ''
    try {
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $sb = [Text.StringBuilder]::new(4096)
        [void]$sb.Append("hub-filedo-probe-v1`n")
        [void]$sb.Append($ExePath).Append("`n")
        [void]$sb.Append($Length.ToString($inv)).Append("`n")
        [void]$sb.Append($LastWriteTicks.ToString($inv)).Append("`n")
        [void]$sb.Append((@($Cache.Ops) -join "`t")).Append("`n")
        [void]$sb.Append((@($Cache.NoHistOps) -join "`t")).Append("`n")
        foreach ($opKey in $Cache.Options.Keys) {
            [void]$sb.Append($opKey)
            foreach ($opt in $Cache.Options[$opKey]) {
                [void]$sb.Append("`t").Append([string]$opt)
            }
            [void]$sb.Append("`n")
        }
        $dir = [IO.Path]::GetDirectoryName($CachePath)
        if ($dir -and -not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
        $tmpPath = "$CachePath.$PID." + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.tmp'
        [IO.File]::WriteAllText($tmpPath, $sb.ToString(), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($CachePath)) {
            try { [IO.File]::Replace($tmpPath, $CachePath, $null); $tmpPath = ''; return }
            catch { [IO.File]::Delete($CachePath) }
        }
        [IO.File]::Move($tmpPath, $CachePath)
        $tmpPath = ''
    } catch {
        # Never fail a caller because the probe cache could not be written.
    } finally {
        if ($tmpPath -and [IO.File]::Exists($tmpPath)) {
            try { [IO.File]::Delete($tmpPath) } catch { }
        }
    }
}

function Resolve-FileDoCli {
    if ($env:FILEDO_CLI_DISABLE -eq '1') {
        return $null
    }
    if ($global:HubFileDoCliProbed) {
        return $global:HubFileDoCliCache
    }
    $global:HubFileDoCliProbed = $true

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:FILEDO_CLI_EXE)) {
        [void]$candidates.Add($env:FILEDO_CLI_EXE)
    }
    $onPath = Find-FileDoOnPath
    if ($onPath) {
        [void]$candidates.Add($onPath)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:SZA_DELIVERY_ROOT)) {
        [void]$candidates.Add((Join-Path $env:SZA_DELIVERY_ROOT 'filedo.exe'))
    }

    $exe = $null
    foreach ($c in $candidates) {
        if ($c -and [IO.File]::Exists($c)) {
            $exe = $c
            break
        }
    }
    if (-not $exe) {
        $global:HubFileDoCliCache = $null
        return $null
    }

    $exeFull = $exe
    $exeLen = -1L
    $exeTicks = -1L
    $cachePath = ''
    try {
        $exeFull = [IO.Path]::GetFullPath($exe)
        $fi = [IO.FileInfo]::new($exeFull)
        $exeLen = $fi.Length
        $exeTicks = $fi.LastWriteTimeUtc.Ticks
        $cachePath = Resolve-FileDoProbeCachePath -ExePath $exeFull
        if ($cachePath) {
            $cached = Read-FileDoProbeCache -CachePath $cachePath -ExePath $exeFull -Length $exeLen -LastWriteTicks $exeTicks
            if ($null -ne $cached) {
                $global:HubFileDoCliCache = $cached
                return $global:HubFileDoCliCache
            }
        }
    } catch {
        $cachePath = ''
    }

    $ops = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $noHistOps = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $options = @{}
    try {
        $raw = Invoke-FileDoExe -Exe $exeFull -Arguments @('commands', '--compact', '--json')
        $code = $LASTEXITCODE
        if ($code -eq 10) {
            # Older FileDO build without --compact: fall back without logging friction.
            $raw = Invoke-FileDoExe -Exe $exeFull -Arguments @('commands', '--json')
            $code = $LASTEXITCODE
        }
        $text = ($raw | Out-String).Trim()
        if ($code -ne 0 -or -not $text) {
            $friction = "friction on 'commands --json': exit=$code"
            $hint = "Ensure 'filedo commands --json' returns exit 0 and valid JSON."
            Write-Warning "[filedo-cli] $friction | fix: $hint"
            Write-FileDoFrictionRecord -Operation 'commands' -Arguments @('commands', '--json') -ExitCode $code -Friction $friction -FixHint $hint -RawTail $text
            $global:HubFileDoCliCache = $null
            return $null
        }
        $manifest = $text | ConvertFrom-Json
        if ($manifest.PSObject.Properties['families']) {
            foreach ($fam in @($manifest.families)) {
                if ($null -eq $fam -or -not $fam.PSObject.Properties['operations']) { continue }
                foreach ($op in @($fam.operations)) {
                    if ($null -ne $op -and $op.PSObject.Properties['name'] -and $op.name) {
                        $opName = [string]$op.name
                        [void]$ops.Add($opName)
                        $optSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                        if ($op.PSObject.Properties['options']) {
                            foreach ($o in @($op.options)) {
                                if ($null -ne $o -and [string]$o) { [void]$optSet.Add([string]$o) }
                            }
                            if ($optSet.Contains('nohist')) { [void]$noHistOps.Add($opName) }
                        }
                        $options[$opName.ToLowerInvariant()] = $optSet
                    }
                }
            }
        }
        if ($manifest.PSObject.Properties['commands']) {
            foreach ($c in @($manifest.commands)) {
                if ($null -ne $c -and $c.PSObject.Properties['name'] -and $c.name) {
                    $cName = [string]$c.name
                    [void]$ops.Add($cName)
                    if (-not $options.ContainsKey($cName.ToLowerInvariant())) {
                        $optSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                        if ($c.PSObject.Properties['options']) {
                            foreach ($o in @($c.options)) {
                                if ($null -ne $o -and [string]$o) { [void]$optSet.Add([string]$o) }
                            }
                        }
                        $options[$cName.ToLowerInvariant()] = $optSet
                    }
                }
            }
        }
    } catch {
        $friction = "friction probing '$exeFull commands --json': $($_.Exception.Message)"
        $hint = "Ensure 'filedo commands --json' outputs valid UTF-8 JSON."
        Write-Warning "[filedo-cli] $friction | fix: $hint"
        Write-FileDoFrictionRecord -Operation 'commands' -Arguments @('commands', '--json') -ExitCode -1 -Friction $friction -FixHint $hint -RawTail $_.Exception.Message
        $global:HubFileDoCliCache = $null
        return $null
    }

    $cacheObj = @{
        Exe       = $exeFull
        Ops       = $ops
        NoHistOps = $noHistOps
        Options   = $options
    }
    $global:HubFileDoCliCache = $cacheObj
    if ($cachePath -and $exeLen -ge 0 -and $exeTicks -ge 0) {
        Write-FileDoProbeCache -CachePath $cachePath -ExePath $exeFull -Length $exeLen -LastWriteTicks $exeTicks -Cache $cacheObj
    }
    return $global:HubFileDoCliCache
}

function Test-FileDoCliOperation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name
    )
    $cli = Resolve-FileDoCli
    if ($null -eq $cli) { return $false }
    return $cli.Ops.Contains($Name)
}

function Test-FileDoCliOption {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Option
    )
    $cli = Resolve-FileDoCli
    if ($null -eq $cli -or -not $cli.Ops.Contains($Name)) { return $false }
    $key = $Name.ToLowerInvariant()
    if (-not $cli.Options.ContainsKey($key)) { return $false }
    return $cli.Options[$key].Contains($Option)
}

function Invoke-FileDoJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)][string[]]$Arguments,
        [int[]]$AllowExitCodes = @(0),
        [AllowNull()][string]$StdinText = $null
    )
    $cli = Resolve-FileDoCli
    if ($null -eq $cli -or -not $cli.Ops.Contains($Operation)) {
        return [pscustomobject]@{
            Available = $false
            Ok        = $false
            ExitCode  = -1
            Json      = $null
            Raw       = ''
            Friction  = $null
            FixHint   = $null
        }
    }

    $argv = New-Object System.Collections.Generic.List[string]
    foreach ($a in $Arguments) {
        if ($null -ne $a -and $a -ne '') { [void]$argv.Add([string]$a) }
    }
    if ($cli.NoHistOps.Contains($Operation) -and ($argv -notcontains 'nohist') -and ($argv -notcontains 'no_history')) {
        [void]$argv.Add('nohist')
    }
    if ($argv -notcontains '--json') {
        [void]$argv.Add('--json')
    }

    if ($null -ne $StdinText) {
        $execRes = Invoke-FileDoExeWithStdin -Exe $cli.Exe -Arguments $argv.ToArray() -StdinText $StdinText
        $rawLines = @($execRes.Lines)
        $exitCode = $execRes.ExitCode
    } else {
        $rawLines = @(Invoke-FileDoExe -Exe $cli.Exe -Arguments $argv.ToArray())
        $exitCode = $LASTEXITCODE
    }
    $rawText = ($rawLines | ForEach-Object { [string]$_ }) -join "`n"
    $lastLine = @($rawLines | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) | Select-Object -Last 1

    $parsed = $null
    $parseErr = $null
    if ($lastLine -and $lastLine.StartsWith('{')) {
        try {
            $parsed = $lastLine | ConvertFrom-Json
        } catch {
            $parseErr = $_.Exception.Message
        }
    } elseif ($lastLine) {
        $parseErr = "non-JSON output: $lastLine"
    } else {
        $parseErr = 'empty output'
    }

    $friction = $null
    if ($parseErr) {
        $friction = "JSON parse friction on '$Operation' (exit $exitCode): $parseErr"
    } elseif ($parsed.PSObject.Properties['exitCode'] -and [int]$parsed.exitCode -ne $exitCode) {
        $friction = "ExitCode mismatch on '$Operation': process=$exitCode json=$($parsed.exitCode)"
    } elseif ($AllowExitCodes -notcontains $exitCode) {
        $msg = if ($parsed.PSObject.Properties['message'] -and $parsed.message) { [string]$parsed.message } else { $lastLine }
        $friction = "Command '$Operation' exited $($exitCode): $msg"
    }

    $fixHint = $null
    if ($friction) {
        $fixHint = Get-FileDoFrictionFixHint -Operation $Operation -ExitCode $exitCode -FrictionText $friction -RawText $rawText
        Write-Warning "[filedo-cli] $friction | fix: $fixHint"
        Write-FileDoFrictionRecord -Operation $Operation -Arguments $argv.ToArray() -ExitCode $exitCode -Friction $friction -FixHint $fixHint -RawTail $rawText
    }

    $ok = ($AllowExitCodes -contains $exitCode) -and ($null -ne $parsed)
    return [pscustomobject]@{
        Available = $true
        Ok        = $ok
        ExitCode  = $exitCode
        Json      = $parsed
        Raw       = $rawText
        Friction  = $friction
        FixHint   = $fixHint
    }
}

function ConvertTo-FileDoFullPath([string]$Path) {
    if ([IO.Path]::IsPathRooted($Path)) {
        return [IO.Path]::GetFullPath($Path)
    }
    return [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function ConvertTo-FileDoDurationMs([string]$Duration, [int]$DefaultMs = 10000) {
    if ($Duration -match '^(\d+)ms$') { return [int]$Matches[1] }
    if ($Duration -match '^(\d+)s$') { return [int]$Matches[1] * 1000 }
    if ($Duration -match '^(\d+)m$') { return [int]$Matches[1] * 60000 }
    return $DefaultMs
}

function Get-FileDoSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Upper
    )
    $full = ConvertTo-FileDoFullPath $Path
    $res = Invoke-FileDoJson -Operation 'hash' -Arguments @('hash', $full)
    if ($res.Available) {
        if (-not $res.Ok -or -not $res.Json.PSObject.Properties['data'] -or -not $res.Json.data -or -not $res.Json.data.PSObject.Properties['hash'] -or -not $res.Json.data.hash) {
            throw "filedo hash failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
        }
        $hex = [string]$res.Json.data.hash
        if ($Upper) { return $hex.ToUpperInvariant() }
        return $hex.ToLowerInvariant()
    }
    $hex = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash
    if ($Upper) { return $hex.ToUpperInvariant() }
    return $hex.ToLowerInvariant()
}

function Get-FileDoDirSha256Map {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Upper
    )
    $full = ConvertTo-FileDoFullPath $Path
    $map = @{}
    $res = Invoke-FileDoJson -Operation 'hash' -Arguments @('hash', $full)
    if ($res.Available) {
        if (-not $res.Ok -or -not $res.Json.PSObject.Properties['data'] -or -not $res.Json.data) {
            throw "filedo hash failed for folder '$Path' (exit $($res.ExitCode)): $($res.Friction)"
        }
        $entries = if ($res.Json.data.PSObject.Properties['files']) { @($res.Json.data.files) } else { @() }
        foreach ($entry in $entries) {
            if ($null -eq $entry -or -not $entry.PSObject.Properties['path'] -or -not $entry.PSObject.Properties['hash']) { continue }
            if (-not $entry.path -or -not $entry.hash) { continue }
            $rel = ([string]$entry.path) -replace '\\', '/'
            $hex = [string]$entry.hash
            $hex = if ($Upper) { $hex.ToUpperInvariant() } else { $hex.ToLowerInvariant() }
            $map[$rel] = $hex
            $abs = [IO.Path]::GetFullPath((Join-Path $full ($rel -replace '/', '\')))
            $map[$abs] = $hex
        }
        return $map
    }

    if ([IO.Directory]::Exists($full)) {
        $basePrefix = $full.TrimEnd('\', '/') + '\'
        foreach ($f in (Get-ChildItem -LiteralPath $full -Recurse -File)) {
            $rel = if ($f.FullName.StartsWith($basePrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $f.FullName.Substring($basePrefix.Length) -replace '\\', '/'
            } else {
                $f.Name
            }
            $hex = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
            $hex = if ($Upper) { $hex.ToUpperInvariant() } else { $hex.ToLowerInvariant() }
            $map[$rel] = $hex
            $map[$f.FullName] = $hex
        }
    }
    return $map
}

function Test-FileDoFileEqual {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PathA,
        [Parameter(Mandatory)][string]$PathB
    )
    $fullA = ConvertTo-FileDoFullPath $PathA
    $fullB = ConvertTo-FileDoFullPath $PathB
    $probe = Test-FileDoPathBatch -Paths @($fullA, $fullB)
    if (-not $probe[$fullA].Exists -or $probe[$fullA].Kind -ne 'file') {
        throw "file not found: $PathA"
    }
    if (-not $probe[$fullB].Exists -or $probe[$fullB].Kind -ne 'file') {
        throw "file not found: $PathB"
    }

    if ((Test-FileDoCliOption 'compare' '--strict') -and (Test-FileDoCliOption 'compare' '--by-hash')) {
        $cmp = Invoke-FileDoJson -Operation 'compare' -Arguments @('compare', $fullA, $fullB, '--strict', '--by-hash') -AllowExitCodes @(0, 1, 10)
        if ($cmp.Available -and $cmp.Ok -and ($cmp.ExitCode -eq 0 -or $cmp.ExitCode -eq 1)) {
            return ($cmp.ExitCode -eq 0)
        }
        # Older FileDO builds exit 10 on single-file compare; fall through to hash --expect.
    }

    if (Test-FileDoCliOperation 'hash') {
        $hashA = Get-FileDoSha256 -Path $fullA
        $res = Invoke-FileDoJson -Operation 'hash' -Arguments @('hash', $fullB, '--expect', $hashA) -AllowExitCodes @(0, 1)
        if (-not $res.Ok) {
            throw "filedo hash --expect failed comparing '$PathA' and '$PathB' (exit $($res.ExitCode)): $($res.Friction)"
        }
        return ($res.ExitCode -eq 0)
    }

    $bytesA = [System.IO.File]::ReadAllBytes($fullA)
    $bytesB = [System.IO.File]::ReadAllBytes($fullB)
    return [System.Collections.StructuralComparisons]::StructuralEqualityComparer.Equals($bytesA, $bytesB)
}

function Test-FileDoPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('Any', 'Leaf', 'Container')][string]$PathType = 'Any'
    )
    $full = ConvertTo-FileDoFullPath $Path
    $res = Invoke-FileDoJson -Operation 'exists' -Arguments @('exists', $full)
    if ($res.Available) {
        if (-not $res.Ok -or -not $res.Json.PSObject.Properties['data'] -or -not $res.Json.data -or -not $res.Json.data.PSObject.Properties['paths']) {
            throw "filedo exists failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
        }
        $row = @($res.Json.data.paths) | Select-Object -First 1
        if ($null -eq $row -or -not [bool]$row.exists) { return $false }
        $kind = if ($row.PSObject.Properties['kind']) { [string]$row.kind } else { '' }
        if ($PathType -eq 'Leaf') { return ($kind -eq 'file') }
        if ($PathType -eq 'Container') { return ($kind -eq 'folder') }
        return $true
    }
    if ($PathType -eq 'Leaf') { return [IO.File]::Exists($full) }
    if ($PathType -eq 'Container') { return [IO.Directory]::Exists($full) }
    return ([IO.File]::Exists($full) -or [IO.Directory]::Exists($full))
}

function Test-FileDoPathBatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Paths
    )
    $cmp = if ($env:OS -eq 'Windows_NT') { [System.StringComparer]::OrdinalIgnoreCase } else { [System.StringComparer]::Ordinal }
    $map = [System.Collections.Generic.Dictionary[string, object]]::new($cmp)
    $unique = New-Object System.Collections.Generic.List[string]
    $seen = [System.Collections.Generic.HashSet[string]]::new($cmp)
    foreach ($p in $Paths) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $full = ConvertTo-FileDoFullPath $p
        if ($seen.Add($full)) { [void]$unique.Add($full) }
    }
    if ($unique.Count -eq 0) { return $map }

    if ($unique.Count -eq 1 -and (Test-FileDoCliOperation 'exists')) {
        $p0 = $unique[0]
        $res = Invoke-FileDoJson -Operation 'exists' -Arguments @('exists', $p0)
        if ($res.Available -and $res.Ok -and $res.Json.data.PSObject.Properties['paths']) {
            foreach ($row in @($res.Json.data.paths)) {
                $rp = ConvertTo-FileDoFullPath ([string]$row.path)
                $map[$rp] = [pscustomobject]@{ Exists = [bool]$row.exists; Kind = [string]$row.kind }
            }
            if ($map.ContainsKey($p0)) { return $map }
        }
    } elseif ($unique.Count -gt 1 -and (Test-FileDoCliOption 'exists' '--items-from')) {
        $listFile = Join-Path ([IO.Path]::GetTempPath()) ('hub-fd-exists-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
        try {
            [IO.File]::WriteAllText($listFile, ($unique -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
            $res = Invoke-FileDoJson -Operation 'exists' -Arguments @('exists', '--items-from', $listFile)
            if ($res.Available -and $res.Ok -and $res.Json.data.PSObject.Properties['paths']) {
                foreach ($row in @($res.Json.data.paths)) {
                    $rp = ConvertTo-FileDoFullPath ([string]$row.path)
                    $map[$rp] = [pscustomobject]@{ Exists = [bool]$row.exists; Kind = [string]$row.kind }
                }
                return $map
            }
        } finally {
            if ([IO.File]::Exists($listFile)) { try { [IO.File]::Delete($listFile) } catch { } }
        }
    }

    foreach ($full in $unique) {
        if ([IO.File]::Exists($full)) {
            $map[$full] = [pscustomobject]@{ Exists = $true; Kind = 'file' }
        } elseif ([IO.Directory]::Exists($full)) {
            $map[$full] = [pscustomobject]@{ Exists = $true; Kind = 'folder' }
        } else {
            $map[$full] = [pscustomobject]@{ Exists = $false; Kind = 'none' }
        }
    }
    return $map
}

function New-FileDoDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )
    $full = ConvertTo-FileDoFullPath $Path
    if (Test-FileDoCliOperation 'mkdir') {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('mkdir')
        [void]$argsList.Add($full)
        if (Test-FileDoCliOption 'mkdir' '--no-undo') { [void]$argsList.Add('--no-undo') }
        $res = Invoke-FileDoJson -Operation 'mkdir' -Arguments $argsList.ToArray()
        if ($res.Available) {
            if (-not $res.Ok) {
                throw "filedo mkdir failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
            }
            return
        }
    }
    [void][IO.Directory]::CreateDirectory($full)
}

function Read-FileDoText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$KeepEol,
        [string]$MaxBytes = '8MB'
    )
    $full = ConvertTo-FileDoFullPath $Path
    if (Test-FileDoCliOperation 'read-text') {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('read-text')
        [void]$argsList.Add($full)
        if ($KeepEol -and (Test-FileDoCliOption 'read-text' '--keep-eol')) { [void]$argsList.Add('--keep-eol') }
        if (Test-FileDoCliOption 'read-text' '--only') {
            [void]$argsList.Add('--only')
            [void]$argsList.Add('text')
        }
        if (Test-FileDoCliOption 'read-text' '--max-bytes') {
            [void]$argsList.Add('--max-bytes')
            [void]$argsList.Add($MaxBytes)
        }
        $res = Invoke-FileDoJson -Operation 'read-text' -Arguments $argsList.ToArray()
        if ($res.Available) {
            if (-not $res.Ok -or -not $res.Json.PSObject.Properties['data'] -or -not $res.Json.data -or -not $res.Json.data.PSObject.Properties['text']) {
                throw "filedo read-text failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
            }
            if ($res.Json.data.PSObject.Properties['truncated'] -and [bool]$res.Json.data.truncated) {
                return [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8)
            }
            return [string]$res.Json.data.text
        }
    }
    return [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8)
}

function Read-FileDoTextBatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Paths,
        [switch]$KeepEol,
        [switch]$AllowMissing,
        [string]$MaxBytes = '8MB'
    )
    $cmp = if ($env:OS -eq 'Windows_NT') { [System.StringComparer]::OrdinalIgnoreCase } else { [System.StringComparer]::Ordinal }
    $map = [System.Collections.Generic.Dictionary[string, string]]::new($cmp)
    $unique = New-Object System.Collections.Generic.List[string]
    $seen = [System.Collections.Generic.HashSet[string]]::new($cmp)
    foreach ($p in $Paths) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $full = ConvertTo-FileDoFullPath $p
        if ($seen.Add($full)) { [void]$unique.Add($full) }
    }
    if ($unique.Count -eq 0) { return $map }

    if ($unique.Count -eq 1 -and (Test-FileDoCliOperation 'read-text')) {
        $p0 = $unique[0]
        if ($AllowMissing -and -not (Test-FileDoPath -Path $p0 -PathType Leaf)) { return $map }
        $map[$p0] = Read-FileDoText -Path $p0 -KeepEol:$KeepEol -MaxBytes $MaxBytes
        return $map
    }

    if ($unique.Count -gt 1 -and (Test-FileDoCliOption 'read-text' '--items-from')) {
        $listFile = Join-Path ([IO.Path]::GetTempPath()) ('hub-fd-read-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
        try {
            [IO.File]::WriteAllText($listFile, ($unique -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
            $argsList = New-Object System.Collections.Generic.List[string]
            [void]$argsList.Add('read-text')
            [void]$argsList.Add('--items-from')
            [void]$argsList.Add($listFile)
            if ($KeepEol -and (Test-FileDoCliOption 'read-text' '--keep-eol')) { [void]$argsList.Add('--keep-eol') }
            if (Test-FileDoCliOption 'read-text' '--only') {
                [void]$argsList.Add('--only')
                [void]$argsList.Add('text')
            }
            if (Test-FileDoCliOption 'read-text' '--max-bytes') {
                [void]$argsList.Add('--max-bytes')
                [void]$argsList.Add($MaxBytes)
            }
            $allow = if ($AllowMissing) { @(0, 11) } else { @(0) }
            $res = Invoke-FileDoJson -Operation 'read-text' -Arguments $argsList.ToArray() -AllowExitCodes $allow
            if ($res.Available) {
                if (-not $res.Ok -or -not $res.Json.PSObject.Properties['data'] -or -not $res.Json.data -or -not $res.Json.data.PSObject.Properties['parts']) {
                    throw "filedo read-text --items-from failed (exit $($res.ExitCode)): $($res.Friction)"
                }
                foreach ($part in @($res.Json.data.parts)) {
                    if ($null -eq $part -or -not $part.PSObject.Properties['path']) { continue }
                    $rp = ConvertTo-FileDoFullPath ([string]$part.path)
                    if ($part.PSObject.Properties['error'] -and $part.error) {
                        if ($AllowMissing) { continue }
                        throw "filedo read-text failed for '$rp': $($part.error)"
                    }
                    if ($part.PSObject.Properties['truncated'] -and [bool]$part.truncated) {
                        $map[$rp] = [IO.File]::ReadAllText($rp, [Text.Encoding]::UTF8)
                    } elseif ($part.PSObject.Properties['text']) {
                        $map[$rp] = [string]$part.text
                    }
                }
                return $map
            }
        } finally {
            if ([IO.File]::Exists($listFile)) { try { [IO.File]::Delete($listFile) } catch { } }
        }
    }

    foreach ($full in $unique) {
        if (-not [IO.File]::Exists($full)) {
            if ($AllowMissing) { continue }
            throw "file not found: $full"
        }
        $map[$full] = [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8)
    }
    return $map
}

function Write-FileDoText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [AllowEmptyString()][string]$Content = '',
        [switch]$Bom,
        [switch]$Append
    )
    $full = ConvertTo-FileDoFullPath $Path
    $parent = [IO.Path]::GetDirectoryName($full)
    if ($parent -and -not [IO.Directory]::Exists($parent)) {
        New-FileDoDirectory -Path $parent
    }

    $modeFlag = if ($Append) { '--append' } else { '--replace' }
    if ((Test-FileDoCliOption 'write-text' '--stdin') -and (Test-FileDoCliOption 'write-text' $modeFlag)) {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('write-text')
        [void]$argsList.Add($full)
        [void]$argsList.Add('--stdin')
        [void]$argsList.Add($modeFlag)
        if ($Bom -and (Test-FileDoCliOption 'write-text' '--bom')) { [void]$argsList.Add('--bom') }
        $res = Invoke-FileDoJson -Operation 'write-text' -Arguments $argsList.ToArray() -StdinText $Content
        if ($res.Available) {
            if (-not $res.Ok) {
                throw "filedo write-text failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
            }
            return
        }
    }

    if ($Append) {
        [IO.File]::AppendAllText($full, $Content, [Text.UTF8Encoding]::new([bool]$Bom))
    } else {
        [IO.File]::WriteAllText($full, $Content, [Text.UTF8Encoding]::new([bool]$Bom))
    }
}

function Write-FileDoBytes {
    [CmdletBinding(DefaultParameterSetName = 'Bytes')]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Bytes')][byte[]]$Bytes,
        [Parameter(Mandatory, ParameterSetName = 'Base64')][string]$Base64
    )
    $full = ConvertTo-FileDoFullPath $Path
    $parent = [IO.Path]::GetDirectoryName($full)
    if ($parent -and -not [IO.Directory]::Exists($parent)) {
        New-FileDoDirectory -Path $parent
    }

    if ((Test-FileDoCliOption 'write-text' '--stdin') -and (Test-FileDoCliOption 'write-text' '--base64') -and (Test-FileDoCliOption 'write-text' '--replace')) {
        $payload = if ($PSCmdlet.ParameterSetName -eq 'Base64') { $Base64 } else { [Convert]::ToBase64String($Bytes) }
        $res = Invoke-FileDoJson -Operation 'write-text' -Arguments @('write-text', $full, '--stdin', '--base64', '--replace') -StdinText $payload
        if ($res.Available) {
            if (-not $res.Ok) {
                throw "filedo write-text --base64 failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
            }
            return
        }
    }

    $raw = if ($PSCmdlet.ParameterSetName -eq 'Base64') { [Convert]::FromBase64String($Base64) } else { $Bytes }
    [IO.File]::WriteAllBytes($full, $raw)
}

function Get-FileDoFileList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Name = '',
        [int]$Depth = 0
    )
    $full = ConvertTo-FileDoFullPath $Path
    if (-not (Test-FileDoPath -Path $full -PathType Container)) {
        return @()
    }

    $argsList = New-Object System.Collections.Generic.List[string]
    [void]$argsList.Add('list')
    [void]$argsList.Add($full)
    if (-not [string]::IsNullOrWhiteSpace($Name)) {
        [void]$argsList.Add('--name')
        [void]$argsList.Add($Name)
    }
    if ($Depth -gt 0 -and (Test-FileDoCliOption 'list' '--depth')) {
        [void]$argsList.Add('--depth')
        [void]$argsList.Add([string]$Depth)
    }

    $res = Invoke-FileDoJson -Operation 'list' -Arguments $argsList.ToArray()
    if ($res.Available) {
        if (-not $res.Ok -or -not $res.Json.PSObject.Properties['data'] -or -not $res.Json.data) {
            throw "filedo list failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
        }
        $items = New-Object System.Collections.Generic.List[object]
        $entries = if ($res.Json.data.PSObject.Properties['files']) { @($res.Json.data.files) } else { @() }
        foreach ($entry in $entries) {
            if ($null -eq $entry -or -not $entry.PSObject.Properties['path'] -or -not $entry.path) { continue }
            $rel = ([string]$entry.path) -replace '\\', '/'
            if ($Depth -gt 0 -and (($rel -split '/').Count -gt $Depth)) { continue }
            $abs = [IO.Path]::GetFullPath((Join-Path $full ($rel -replace '/', '\')))
            [void]$items.Add([pscustomobject]@{
                RelativePath  = $rel
                FullPath      = $abs
                Name          = [IO.Path]::GetFileName($abs)
                Extension     = [IO.Path]::GetExtension($abs)
                DirectoryName = [IO.Path]::GetDirectoryName($abs)
            })
        }
        return $items.ToArray()
    }

    $basePrefix = $full.TrimEnd('\', '/') + '\'
    $gciParams = @{ LiteralPath = $full; Recurse = $true; File = $true }
    if (-not [string]::IsNullOrWhiteSpace($Name)) { $gciParams['Filter'] = $Name }
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($f in (Get-ChildItem @gciParams)) {
        $rel = if ($f.FullName.StartsWith($basePrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $f.FullName.Substring($basePrefix.Length) -replace '\\', '/'
        } else {
            $f.Name
        }
        if ($Depth -gt 0 -and (($rel -split '/').Count -gt $Depth)) { continue }
        [void]$items.Add([pscustomobject]@{
            RelativePath  = $rel
            FullPath      = $f.FullName
            Name          = $f.Name
            Extension     = $f.Extension
            DirectoryName = $f.DirectoryName
        })
    }
    return $items.ToArray()
}

function Copy-FileDoItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [switch]$Replace,
        [switch]$Permanent
    )
    $srcFull = ConvertTo-FileDoFullPath $Source
    $dstFull = ConvertTo-FileDoFullPath $Destination

    if (Test-FileDoCliOperation 'copy') {
        $srcIsDir = [IO.Directory]::Exists($srcFull)
        if ($srcIsDir) {
            if (-not [IO.Directory]::Exists($dstFull)) {
                New-FileDoDirectory -Path $dstFull
            }
        } else {
            $dstParent = if ([IO.Directory]::Exists($dstFull)) { $dstFull } else { [IO.Path]::GetDirectoryName($dstFull) }
            if ($dstParent -and -not [IO.Directory]::Exists($dstParent)) {
                New-FileDoDirectory -Path $dstParent
            }
        }

        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('copy')
        [void]$argsList.Add($srcFull)
        [void]$argsList.Add($dstFull)
        if ($Replace) { [void]$argsList.Add('replace') }
        if ($Permanent) { [void]$argsList.Add('--permanent') }
        $allow = if ($Replace) { @(0) } else { @(0, 2) }
        $res = Invoke-FileDoJson -Operation 'copy' -Arguments $argsList.ToArray() -AllowExitCodes $allow
        if (-not $res.Ok) {
            throw "filedo copy failed '$Source' -> '$Destination' (exit $($res.ExitCode)): $($res.Friction)"
        }
        return
    }

    if ([IO.Directory]::Exists($srcFull)) {
        if (-not [IO.Directory]::Exists($dstFull)) {
            [void][IO.Directory]::CreateDirectory($dstFull)
        }
        foreach ($child in @(Get-ChildItem -LiteralPath $srcFull -Force)) {
            Copy-Item -LiteralPath $child.FullName -Destination $dstFull -Recurse -Force:$Replace
        }
    } else {
        $dstParent = if ([IO.Directory]::Exists($dstFull)) { $dstFull } else { [IO.Path]::GetDirectoryName($dstFull) }
        if ($dstParent -and -not [IO.Directory]::Exists($dstParent)) {
            [void][IO.Directory]::CreateDirectory($dstParent)
        }
        Copy-Item -LiteralPath $srcFull -Destination $dstFull -Force:$Replace
    }
}

function Remove-FileDoItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Permanent,
        [switch]$IgnoreErrors
    )
    $full = ConvertTo-FileDoFullPath $Path
    if (-not ([IO.File]::Exists($full) -or [IO.Directory]::Exists($full))) {
        return
    }

    if (Test-FileDoCliOperation 'delete') {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('delete')
        [void]$argsList.Add($full)
        [void]$argsList.Add('--yes')
        if ($Permanent) { [void]$argsList.Add('--permanent') }
        $res = Invoke-FileDoJson -Operation 'delete' -Arguments $argsList.ToArray() -AllowExitCodes @(0, 11)
        if ($res.Ok -and -not ([IO.File]::Exists($full) -or [IO.Directory]::Exists($full))) {
            return
        }
        if ($res.ExitCode -eq 11 -and -not ([IO.File]::Exists($full) -or [IO.Directory]::Exists($full))) {
            return
        }
        if ($IgnoreErrors) {
            Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue
            return
        }
        throw "filedo delete failed for '$Path' (exit $($res.ExitCode)): $($res.Friction)"
    }

    if ($IgnoreErrors) {
        Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Remove-Item -LiteralPath $full -Recurse -Force
    }
}

function Get-FileDoGitLastDate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )
    # Committer date (yyyy-MM-dd) of the newest commit touching the file, '' when there is none.
    $full = ConvertTo-FileDoFullPath $Path
    # No '--' separator: the wrapper appends nohist/--json after the file.
    $res = Invoke-FileDoJson -Operation 'query git' -Arguments @('query', 'git', '--limit', '1', $full)
    if ($res.Ok) {
        # Read the date from the raw line: ConvertFrom-Json would shift it into the local zone.
        if ($res.Raw -match '"committedAt"\s*:\s*"(\d{4}-\d{2}-\d{2})') { return $Matches[1] }
        return ''
    }
    $date = git -C (Split-Path -Parent $full) log -1 --format=%cs -- $full
    return "$date".Trim()
}

function Get-FileDoProcesses {
    [CmdletBinding()]
    param(
        [string]$Name = '',
        [string]$CommandLineLike = ''
    )
    $needDetails = -not [string]::IsNullOrWhiteSpace($CommandLineLike)
    $canFileDo = (Test-FileDoCliOperation 'query processes') -and
        (-not $needDetails -or ((Test-FileDoCliOption 'query processes' '--details') -and (Test-FileDoCliOption 'query processes' '--cmdline')))

    if ($canFileDo) {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('query')
        [void]$argsList.Add('processes')
        if (-not [string]::IsNullOrWhiteSpace($Name)) {
            [void]$argsList.Add('--name')
            [void]$argsList.Add($Name)
        }
        if (Test-FileDoCliOption 'query processes' '--details') { [void]$argsList.Add('--details') }
        if (-not [string]::IsNullOrWhiteSpace($CommandLineLike)) {
            [void]$argsList.Add('--cmdline')
            [void]$argsList.Add($CommandLineLike)
        }
        $res = Invoke-FileDoJson -Operation 'query processes' -Arguments $argsList.ToArray()
        if ($res.Available -and $res.Ok -and $res.Json.PSObject.Properties['data'] -and $res.Json.data -and $res.Json.data.PSObject.Properties['processes']) {
            $out = New-Object System.Collections.Generic.List[object]
            foreach ($p in @($res.Json.data.processes)) {
                if ($null -eq $p -or -not $p.PSObject.Properties['pid']) { continue }
                $cmd = if ($p.PSObject.Properties['commandLine'] -and $null -ne $p.commandLine) { [string]$p.commandLine } else { '' }
                $pPath = if ($p.PSObject.Properties['path'] -and $null -ne $p.path) { [string]$p.path } else { '' }
                $ppid = if ($p.PSObject.Properties['parentPid'] -and $null -ne $p.parentPid) { [int]$p.parentPid } else { 0 }
                [void]$out.Add([pscustomobject]@{
                    ProcessId   = [int]$p.pid
                    Name        = [string]$p.name
                    CommandLine = $cmd
                    Path        = $pPath
                    ParentPid   = $ppid
                })
            }
            return $out.ToArray()
        }
    }

    $cimParams = @{ ClassName = 'Win32_Process'; ErrorAction = 'SilentlyContinue' }
    if (-not [string]::IsNullOrWhiteSpace($Name)) {
        $escaped = $Name.Replace("'", "''")
        $cimParams['Filter'] = "Name='$escaped'"
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($p in @(Get-CimInstance @cimParams)) {
        $cmd = if ($null -ne $p.CommandLine) { [string]$p.CommandLine } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($CommandLineLike) -and $cmd.IndexOf($CommandLineLike, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            continue
        }
        [void]$out.Add([pscustomobject]@{
            ProcessId   = [int]$p.ProcessId
            Name        = [string]$p.Name
            CommandLine = $cmd
            Path        = if ($null -ne $p.ExecutablePath) { [string]$p.ExecutablePath } else { '' }
            ParentPid   = [int]$p.ParentProcessId
        })
    }
    return $out.ToArray()
}

function Stop-FileDoProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [Parameter(Mandatory)][string]$Name,
        [switch]$Force,
        [string]$Wait = '2s',
        [switch]$IgnoreMissing
    )
    if (Test-FileDoCliOperation 'process stop') {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('process')
        [void]$argsList.Add('stop')
        [void]$argsList.Add('--pid')
        [void]$argsList.Add([string]$ProcessId)
        [void]$argsList.Add('--name')
        [void]$argsList.Add($Name)
        if ($Force -and (Test-FileDoCliOption 'process stop' '--force')) { [void]$argsList.Add('--force') }
        if (-not [string]::IsNullOrWhiteSpace($Wait) -and (Test-FileDoCliOption 'process stop' '--wait')) {
            [void]$argsList.Add('--wait')
            [void]$argsList.Add($Wait)
        }
        $allow = if ($IgnoreMissing) { @(0, 11) } else { @(0) }
        $res = Invoke-FileDoJson -Operation 'process stop' -Arguments $argsList.ToArray() -AllowExitCodes $allow
        if ($res.Available) {
            return [bool]$res.Ok
        }
    }

    try {
        Stop-Process -Id $ProcessId -Force:$Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return [bool]$IgnoreMissing
    }
}

function Wait-FileDoPid {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [string]$Timeout = '10s'
    )
    $hasAllowMissing = Test-FileDoCliOption 'wait' '--allow-missing'
    $argsList = New-Object System.Collections.Generic.List[string]
    [void]$argsList.Add('wait')
    [void]$argsList.Add('--pid')
    [void]$argsList.Add([string]$ProcessId)
    if ($hasAllowMissing) { [void]$argsList.Add('--allow-missing') }
    [void]$argsList.Add('--timeout')
    [void]$argsList.Add($Timeout)
    $allow = if ($hasAllowMissing) { @(0, 2) } else { @(0, 2, 11) }
    $res = Invoke-FileDoJson -Operation 'wait' -Arguments $argsList.ToArray() -AllowExitCodes $allow
    if ($res.Available) {
        return ($res.ExitCode -eq 0 -or (-not $hasAllowMissing -and $res.ExitCode -eq 11))
    }
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if (-not $p) { return $true }
        return $p.WaitForExit((ConvertTo-FileDoDurationMs $Timeout))
    } catch {
        return $true
    }
}

function Wait-FileDoPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('exists', 'absent', 'stable', 'unlocked')][string]$Condition,
        [string]$Timeout = '10s'
    )
    $full = ConvertTo-FileDoFullPath $Path
    $res = Invoke-FileDoJson -Operation 'wait' -Arguments @('wait', $full, "--$Condition", '--timeout', $Timeout) -AllowExitCodes @(0, 2)
    if ($res.Available) {
        return ($res.ExitCode -eq 0)
    }
    $deadline = [datetime]::UtcNow.AddMilliseconds((ConvertTo-FileDoDurationMs $Timeout))
    while ([datetime]::UtcNow -lt $deadline) {
        $exists = ([IO.File]::Exists($full) -or [IO.Directory]::Exists($full))
        if ($Condition -eq 'exists' -and $exists) { return $true }
        if ($Condition -eq 'absent' -and -not $exists) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return $false
}

function Wait-FileDoUrl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        [string]$Method = 'GET',
        [string]$Status = '200',
        [string]$Timeout = '15s',
        [string]$Poll = '250ms'
    )
    if (Test-FileDoCliOption 'wait' '--url') {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('wait')
        [void]$argsList.Add('--url')
        [void]$argsList.Add($Url)
        if (Test-FileDoCliOption 'wait' '--method') { [void]$argsList.Add('--method'); [void]$argsList.Add($Method) }
        if (Test-FileDoCliOption 'wait' '--status') { [void]$argsList.Add('--status'); [void]$argsList.Add($Status) }
        [void]$argsList.Add('--timeout')
        [void]$argsList.Add($Timeout)
        if (Test-FileDoCliOption 'wait' '--poll') { [void]$argsList.Add('--poll'); [void]$argsList.Add($Poll) }
        $res = Invoke-FileDoJson -Operation 'wait' -Arguments $argsList.ToArray() -AllowExitCodes @(0, 2)
        if ($res.Available) {
            return ($res.ExitCode -eq 0)
        }
    }

    $deadline = [datetime]::UtcNow.AddMilliseconds((ConvertTo-FileDoDurationMs $Timeout 15000))
    $pollMs = ConvertTo-FileDoDurationMs $Poll 250
    while ([datetime]::UtcNow -lt $deadline) {
        try {
            $resp = Invoke-WebRequest -Uri $Url -Method $Method -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
            if ([string]$resp.StatusCode -eq $Status) { return $true }
        } catch { }
        Start-Sleep -Milliseconds $pollMs
    }
    return $false
}

function Wait-FileDoDelay {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Duration
    )
    if (Test-FileDoCliOption 'wait' '--for') {
        $res = Invoke-FileDoJson -Operation 'wait' -Arguments @('wait', '--for', $Duration)
        if ($res.Available -and $res.Ok) { return }
    }
    Start-Sleep -Milliseconds (ConvertTo-FileDoDurationMs $Duration 100)
}

function Invoke-FileDoFetchCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        [string]$Method = 'GET',
        [string]$Timeout = '15s',
        [switch]$NoFollow
    )
    if (Test-FileDoCliOperation 'fetch check') {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('fetch')
        [void]$argsList.Add('check')
        [void]$argsList.Add($Url)
        if (Test-FileDoCliOption 'fetch check' '--method') { [void]$argsList.Add('--method'); [void]$argsList.Add($Method) }
        if (Test-FileDoCliOption 'fetch check' '--timeout') { [void]$argsList.Add('--timeout'); [void]$argsList.Add($Timeout) }
        if ($NoFollow -and (Test-FileDoCliOption 'fetch check' '--no-follow')) { [void]$argsList.Add('--no-follow') }
        $res = Invoke-FileDoJson -Operation 'fetch check' -Arguments $argsList.ToArray() -AllowExitCodes @(0, 15)
        if ($res.Available) {
            if ($res.Ok -and $res.ExitCode -eq 0 -and $res.Json.PSObject.Properties['data'] -and $res.Json.data) {
                $d = $res.Json.data
                $code = if ($d.PSObject.Properties['statusCode'] -and $null -ne $d.statusCode) { [string]$d.statusCode } else { 'unknown' }
                $redir = ''
                if ($d.PSObject.Properties['redirects'] -and @($d.redirects).Count -gt 0) {
                    $first = @($d.redirects)[0]
                    if ($first -and $first.PSObject.Properties['location'] -and $first.location) {
                        $redir = [string]$first.location
                    }
                }
                return [pscustomobject]@{
                    Ok          = $true
                    StatusCode  = $code
                    RedirectUrl = $redir
                    FinalUrl    = if ($d.PSObject.Properties['finalUrl']) { [string]$d.finalUrl } else { $Url }
                    Error       = ''
                }
            }
            return [pscustomobject]@{
                Ok          = $false
                StatusCode  = 'error'
                RedirectUrl = ''
                FinalUrl    = $Url
                Error       = if ($res.Friction) { $res.Friction } else { 'network error' }
            }
        }
    }

    try {
        $curlArgs = @('-s', '-o', 'NUL', '-w', '%{http_code} %{redirect_url}')
        if (-not $NoFollow) { $curlArgs = @('-L') + $curlArgs }
        $resp = ((& curl.exe @curlArgs $Url) | Out-String).Trim()
        $parts = $resp -split '\s+', 2
        $code = if ($parts.Length -ge 1 -and $parts[0]) { $parts[0] } else { 'unknown' }
        $redir = if ($parts.Length -ge 2) { $parts[1] } else { '' }
        return [pscustomobject]@{
            Ok          = ($code -match '^\d{3}$')
            StatusCode  = $code
            RedirectUrl = $redir
            FinalUrl    = $Url
            Error       = ''
        }
    } catch {
        return [pscustomobject]@{
            Ok          = $false
            StatusCode  = 'error'
            RedirectUrl = ''
            FinalUrl    = $Url
            Error       = $_.Exception.Message
        }
    }
}

function Invoke-FileDoFetchGet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Destination,
        [string]$Timeout = '20s',
        [switch]$Replace
    )
    $dstFull = ConvertTo-FileDoFullPath $Destination
    $parent = [IO.Path]::GetDirectoryName($dstFull)
    if ($parent -and -not [IO.Directory]::Exists($parent)) {
        New-FileDoDirectory -Path $parent
    }

    if (Test-FileDoCliOperation 'fetch get') {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('fetch')
        [void]$argsList.Add('get')
        [void]$argsList.Add($Url)
        [void]$argsList.Add($dstFull)
        if ($Replace -and (Test-FileDoCliOption 'fetch get' '--replace')) { [void]$argsList.Add('--replace') }
        if (Test-FileDoCliOption 'fetch get' '--timeout') { [void]$argsList.Add('--timeout'); [void]$argsList.Add($Timeout) }
        $res = Invoke-FileDoJson -Operation 'fetch get' -Arguments $argsList.ToArray() -AllowExitCodes @(0, 15)
        if ($res.Available) {
            return [pscustomobject]@{
                Ok          = ($res.Ok -and $res.ExitCode -eq 0)
                ExitCode    = $res.ExitCode
                Destination = $dstFull
                Error       = if ($res.ExitCode -eq 0) { '' } elseif ($res.Json -and $res.Json.PSObject.Properties['message']) { [string]$res.Json.message } else { [string]$res.Friction }
            }
        }
    }

    try {
        $sec = [math]::Max(1, [int][math]::Ceiling((ConvertTo-FileDoDurationMs $Timeout 20000) / 1000.0))
        & curl.exe -s -f -L --max-time $sec -o $dstFull $Url 2>$null
        $ec = $LASTEXITCODE
        return [pscustomobject]@{
            Ok          = ($ec -eq 0 -and [IO.File]::Exists($dstFull))
            ExitCode    = $ec
            Destination = $dstFull
            Error       = if ($ec -eq 0) { '' } else { "curl exited $ec" }
        }
    } catch {
        return [pscustomobject]@{
            Ok          = $false
            ExitCode    = -1
            Destination = $dstFull
            Error       = $_.Exception.Message
        }
    }
}

function Read-FileDoUrlText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        [string]$Timeout = '20s'
    )
    $tmpFile = Join-Path ([IO.Path]::GetTempPath()) ('hub-fd-url-' + [guid]::NewGuid().ToString('N').Substring(0, 10) + '.txt')
    try {
        $dl = Invoke-FileDoFetchGet -Url $Url -Destination $tmpFile -Timeout $Timeout -Replace
        if ($dl.Ok) {
            return Read-FileDoText -Path $tmpFile -KeepEol
        }
        return ''
    } finally {
        Remove-FileDoItem -Path $tmpFile -Permanent -IgnoreErrors
    }
}

function Find-FileDoProgram {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name
    )
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    if ($Name -notmatch '[\\/]' -and (Test-FileDoCliOperation 'query path')) {
        $res = Invoke-FileDoJson -Operation 'query path' -Arguments @('query', 'path', $Name)
        if ($res.Available -and $res.Ok -and $res.Json.PSObject.Properties['data'] -and $res.Json.data -and $res.Json.data.PSObject.Properties['matches']) {
            $win = @($res.Json.data.matches) | Where-Object { $_ -and $_.PSObject.Properties['wins'] -and [bool]$_.wins } | Select-Object -First 1
            if ($win -and $win.PSObject.Properties['path'] -and $win.path) {
                return [string]$win.path
            }
            if ($res.Json.data.PSObject.Properties['name'] -and ([string]$res.Json.data.name -ieq $Name)) {
                return ''
            }
        }
    }
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd -and $cmd.Source) { return [string]$cmd.Source }
    return ''
}

function Resolve-FileDoPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )
    $full = ConvertTo-FileDoFullPath $Path
    if (Test-FileDoCliOption 'exists' '--resolve') {
        $res = Invoke-FileDoJson -Operation 'exists' -Arguments @('exists', '--resolve', $full)
        if ($res.Available -and $res.Ok -and $res.Json.PSObject.Properties['data'] -and $res.Json.data -and $res.Json.data.PSObject.Properties['paths']) {
            $row = @($res.Json.data.paths) | Select-Object -First 1
            if ($null -ne $row) {
                if ($row.PSObject.Properties['finalPath'] -and $row.finalPath) { return [string]$row.finalPath }
                if ($row.PSObject.Properties['path'] -and $row.path) { return [string]$row.path }
            }
        }
    }
    try {
        return (Resolve-Path -LiteralPath $full -ErrorAction Stop).Path
    } catch {
        return $full
    }
}

function Get-FileDoEntries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('all', 'file', 'dir')][string]$Type = 'all',
        [string]$Name = '',
        [int]$Depth = 1
    )
    $full = ConvertTo-FileDoFullPath $Path
    if (-not (Test-FileDoPath -Path $full -PathType Container)) {
        return @()
    }

    if ((Test-FileDoCliOperation 'list') -and (Test-FileDoCliOption 'list' '--type')) {
        $argsList = New-Object System.Collections.Generic.List[string]
        [void]$argsList.Add('list')
        [void]$argsList.Add($full)
        [void]$argsList.Add('--type')
        [void]$argsList.Add($Type)
        if ($Depth -gt 0 -and (Test-FileDoCliOption 'list' '--depth')) {
            [void]$argsList.Add('--depth')
            [void]$argsList.Add([string]$Depth)
        }
        if (-not [string]::IsNullOrWhiteSpace($Name) -and $Name -ne '*') {
            [void]$argsList.Add('--name')
            [void]$argsList.Add($Name)
        }
        if (Test-FileDoCliOption 'list' '--full-walk') {
            [void]$argsList.Add('--full-walk')
        }
        $res = Invoke-FileDoJson -Operation 'list' -Arguments $argsList.ToArray()
        if ($res.Available -and $res.Ok -and $res.Json.PSObject.Properties['data'] -and $res.Json.data) {
            $d = $res.Json.data
            $nums = if ($res.Json.PSObject.Properties['numbers']) { $res.Json.numbers } else { $null }
            $truncated = ($d.PSObject.Properties['truncated'] -and [bool]$d.truncated)
            $incomplete = ($d.PSObject.Properties['incomplete'] -and [bool]$d.incomplete)
            $skippedLinks = ($null -ne $nums -and $nums.PSObject.Properties['skippedLinks'] -and [int]$nums.skippedLinks -gt 0)
            $unreadable = ($null -ne $nums -and $nums.PSObject.Properties['unreadableEntries'] -and [int]$nums.unreadableEntries -gt 0)
            if (-not $truncated -and -not $incomplete -and -not $skippedLinks -and -not $unreadable) {
                $rawItems = if ($Type -eq 'file') {
                    if ($d.PSObject.Properties['files']) { @($d.files) } else { @() }
                } else {
                    if ($d.PSObject.Properties['entries']) { @($d.entries) } else { @() }
                }
                $items = New-Object System.Collections.Generic.List[object]
                foreach ($entry in $rawItems) {
                    if ($null -eq $entry -or -not $entry.PSObject.Properties['path'] -or -not $entry.path) { continue }
                    $rel = ([string]$entry.path) -replace '\\', '/'
                    if ($Depth -gt 0 -and (($rel -split '/').Count -gt $Depth)) { continue }
                    $abs = [IO.Path]::GetFullPath((Join-Path $full ($rel -replace '/', '\')))
                    $isDir = if ($Type -eq 'dir') { $true }
                             elseif ($Type -eq 'file') { $false }
                             elseif ($entry.PSObject.Properties['isDir']) { [bool]$entry.isDir }
                             else { [IO.Directory]::Exists($abs) }
                    [void]$items.Add([pscustomobject]@{
                        RelativePath = $rel
                        FullPath     = $abs
                        Name         = [IO.Path]::GetFileName($abs)
                        IsDirectory  = $isDir
                    })
                }
                return $items.ToArray()
            }
        }
    }

    $basePrefix = $full.TrimEnd('\', '/') + '\'
    $gciParams = @{ LiteralPath = $full; Force = $true; ErrorAction = 'SilentlyContinue' }
    if ($Depth -ne 1) { $gciParams['Recurse'] = $true }
    if ($Type -eq 'file') { $gciParams['File'] = $true }
    elseif ($Type -eq 'dir') { $gciParams['Directory'] = $true }
    if (-not [string]::IsNullOrWhiteSpace($Name) -and $Name -ne '*') { $gciParams['Filter'] = $Name }
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($f in @(Get-ChildItem @gciParams)) {
        $rel = if ($f.FullName.StartsWith($basePrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $f.FullName.Substring($basePrefix.Length) -replace '\\', '/'
        } else {
            $f.Name
        }
        if ($Depth -gt 0 -and (($rel -split '/').Count -gt $Depth)) { continue }
        [void]$items.Add([pscustomobject]@{
            RelativePath = $rel
            FullPath     = $f.FullName
            Name         = $f.Name
            IsDirectory  = [bool]$f.PSIsContainer
        })
    }
    return $items.ToArray()
}
