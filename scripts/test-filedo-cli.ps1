#Requires -Version 7.0
<#
.SYNOPSIS
    Fast (<5 s) self-test for scripts/filedo-cli.ps1 (HUBSIT-0060, HUBSIT-0062, HUBSIT-0126).

.DESCRIPTION
    Verifies capability and option probing, single-file and batch folder hashing, file equality
    (via single-file compare --strict --by-hash), path existence (single and batch), idempotent
    directory creation, text reading/writing (single and batch, exact LF bytes, -AllowMissing),
    binary byte writing (-Bytes and -Base64), directory listing (all, glob, -Depth), copy,
    permanent delete, git commit date, process query (--details --cmdline), process stop,
    PID/URL/delay waiting, offline fetch error handling, friction detection, and native fallback
    parity when FILEDO_CLI_DISABLE=1 on an isolated scratch folder under temp/HUBSIT-0126/.

    Exit codes: 0 = PASS, 1 = FAIL, 2 = COULD NOT VERIFY.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$global:LASTEXITCODE = 0

$repoRoot = Split-Path -Parent $PSScriptRoot
$helperPath = Join-Path $PSScriptRoot 'filedo-cli.ps1'
if (-not (Test-Path -LiteralPath $helperPath -PathType Leaf)) {
    Write-Host 'test-filedo-cli: COULD NOT VERIFY (scripts/filedo-cli.ps1 missing)' -ForegroundColor Yellow
    exit 2
}

. $helperPath

$script:pass = 0
$script:fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) {
        $script:pass++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } else {
        $script:fail++
        Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red
    }
}

$scratch = Join-Path $repoRoot ('temp\HUBSIT-0126\cli-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$savedDisable = $env:FILEDO_CLI_DISABLE
Remove-Item Env:FILEDO_CLI_DISABLE -ErrorAction SilentlyContinue
Reset-FileDoCliCache

try {
    New-FileDoDirectory -Path $scratch
    $srcDir = Join-Path $scratch 'src'
    $subDir = Join-Path $srcDir 'nested'
    New-FileDoDirectory -Path $subDir
    # Idempotent mkdir on existing folder
    New-FileDoDirectory -Path $subDir
    Check 'New-FileDoDirectory creates nested folder and is idempotent' (Test-FileDoPath -Path $subDir -PathType Container)

    $f1 = Join-Path $srcDir 'alpha.txt'
    $f1Copy = Join-Path $srcDir 'alpha-same.txt'
    $f2 = Join-Path $subDir 'beta.md'
    Write-FileDoText -Path $f1 -Content "alpha-content`n"
    Write-FileDoText -Path $f1Copy -Content "alpha-content`n"
    Write-FileDoText -Path $f2 -Content "beta-content`n"

    # 1. Capability and option probing
    $cli = Resolve-FileDoCli
    Check 'Resolve-FileDoCli finds filedo.exe' ($null -ne $cli -and (Test-Path -LiteralPath $cli.Exe -PathType Leaf))
    foreach ($op in @('hash', 'compare', 'list', 'copy', 'delete', 'mkdir', 'exists', 'read-text', 'write-text', 'wait', 'query git', 'query path', 'query processes', 'process stop', 'fetch check', 'fetch get')) {
        Check "Capability '$op' discovered" (Test-FileDoCliOperation $op)
    }
    Check "Option 'wait --allow-missing' discovered" (Test-FileDoCliOption 'wait' '--allow-missing')
    Check "Option 'query processes --cmdline' discovered" (Test-FileDoCliOption 'query processes' '--cmdline')
    Check "Option 'write-text --base64' discovered" (Test-FileDoCliOption 'write-text' '--base64')
    Check "Option 'write-text --append' discovered" (Test-FileDoCliOption 'write-text' '--append')
    Check "Option 'exists --resolve' discovered" (Test-FileDoCliOption 'exists' '--resolve')
    Check "Option 'list --type' discovered" (Test-FileDoCliOption 'list' '--type')

    # 2. Exact LF write-text (replace & append) & single/batch read-text + exists
    $f1Bytes = [IO.File]::ReadAllBytes($f1)
    Check 'Write-FileDoText preserves exact UTF-8 LF bytes' ($f1Bytes.Length -eq 14 -and $f1Bytes[13] -eq 0x0A) "len=$($f1Bytes.Length)"
    $appFile = Join-Path $scratch 'append.jsonl'
    Write-FileDoText -Path $appFile -Content "{`"n`":1}`n" -Append
    Write-FileDoText -Path $appFile -Content "{`"n`":2}`n" -Append
    Check 'Write-FileDoText -Append appends exact UTF-8 LF lines' ((Read-FileDoText -Path $appFile -KeepEol) -ceq "{`"n`":1}`n{`"n`":2}`n")
    Check 'Read-FileDoText -KeepEol returns exact text' ((Read-FileDoText -Path $f1 -KeepEol) -ceq "alpha-content`n")
    $missingPath = Join-Path $srcDir 'absent-0126.txt'
    $rtBatch = Read-FileDoTextBatch -Paths @($f1, $f2, $missingPath) -KeepEol -AllowMissing
    Check 'Read-FileDoTextBatch reads existing files and skips missing' ($rtBatch.Count -eq 2 -and $rtBatch[$f1] -ceq "alpha-content`n" -and $rtBatch[$f2] -ceq "beta-content`n")
    $exBatch = Test-FileDoPathBatch -Paths @($f1, $subDir, $missingPath)
    Check 'Test-FileDoPathBatch classifies file, folder, and missing' ($exBatch[$f1].Kind -eq 'file' -and $exBatch[$subDir].Kind -eq 'folder' -and -not $exBatch[$missingPath].Exists)

    # 3. Binary Write-FileDoBytes (-Bytes and -Base64)
    $binSample = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF)
    $binPath1 = Join-Path $scratch 'bin\sample1.bin'
    $binPath2 = Join-Path $scratch 'bin\sample2.bin'
    Write-FileDoBytes -Path $binPath1 -Bytes $binSample
    Write-FileDoBytes -Path $binPath2 -Base64 ([Convert]::ToBase64String($binSample))
    $binHex = [BitConverter]::ToString($binSample)
    Check 'Write-FileDoBytes -Bytes writes exact bytes' ([BitConverter]::ToString([IO.File]::ReadAllBytes($binPath1)) -ceq $binHex)
    Check 'Write-FileDoBytes -Base64 writes exact bytes' ([BitConverter]::ToString([IO.File]::ReadAllBytes($binPath2)) -ceq $binHex)

    # 4. Single-file hash
    $native1 = (Get-FileHash -LiteralPath $f1 -Algorithm SHA256).Hash
    $gotLower = Get-FileDoSha256 -Path $f1
    $gotUpper = Get-FileDoSha256 -Path $f1 -Upper
    Check 'Get-FileDoSha256 lowercase matches native' ($gotLower -ceq $native1.ToLowerInvariant()) "got=$gotLower want=$($native1.ToLowerInvariant())"
    Check 'Get-FileDoSha256 -Upper matches native' ($gotUpper -ceq $native1.ToUpperInvariant()) "got=$gotUpper want=$($native1.ToUpperInvariant())"

    # 5. Batch directory hash map
    $native2 = (Get-FileHash -LiteralPath $f2 -Algorithm SHA256).Hash.ToLowerInvariant()
    $map = Get-FileDoDirSha256Map -Path $srcDir
    Check 'Get-FileDoDirSha256Map maps top-level file' ($map['alpha.txt'] -ceq $gotLower) "got=$($map['alpha.txt'])"
    Check 'Get-FileDoDirSha256Map maps nested file (slash)' ($map['nested/beta.md'] -ceq $native2) "got=$($map['nested/beta.md'])"
    Check 'Get-FileDoDirSha256Map maps full path' ($map[$f2] -ceq $native2)

    # 6. File equality (single-file compare --strict --by-hash)
    Check 'Test-FileDoFileEqual true for identical files' (Test-FileDoFileEqual -PathA $f1 -PathB $f1Copy)
    Check 'Test-FileDoFileEqual false for differing files' (-not (Test-FileDoFileEqual -PathA $f1 -PathB $f2))

    # 7. Directory file listing (all, glob, -Depth) and Get-FileDoEntries (all/dir/file)
    $allFiles = @(Get-FileDoFileList -Path $srcDir)
    $mdFiles = @(Get-FileDoFileList -Path $srcDir -Name '*.md')
    $depth1 = @(Get-FileDoFileList -Path $srcDir -Depth 1)
    Check 'Get-FileDoFileList finds all 3 files' ($allFiles.Count -eq 3) "count=$($allFiles.Count)"
    Check 'Get-FileDoFileList -Name *.md finds nested/beta.md' ($mdFiles.Count -eq 1 -and $mdFiles[0].RelativePath -ceq 'nested/beta.md') "count=$($mdFiles.Count)"
    Check 'Get-FileDoFileList -Depth 1 excludes nested folder' ($depth1.Count -eq 2) "count=$($depth1.Count)"
    $entDirs = @(Get-FileDoEntries -Path $srcDir -Type 'dir' -Depth 1)
    $entTxt = @(Get-FileDoEntries -Path $srcDir -Type 'file' -Name '*.txt' -Depth 1)
    $entAll = @(Get-FileDoEntries -Path $srcDir -Type 'all' -Depth 1)
    Check 'Get-FileDoEntries -Type dir finds nested folder' ($entDirs.Count -eq 1 -and $entDirs[0].Name -ceq 'nested' -and $entDirs[0].IsDirectory) "count=$($entDirs.Count)"
    Check 'Get-FileDoEntries -Type file -Name *.txt finds 2 files' ($entTxt.Count -eq 2 -and -not $entTxt[0].IsDirectory) "count=$($entTxt.Count)"
    Check 'Get-FileDoEntries -Type all finds 3 immediate entries' ($entAll.Count -eq 3) "count=$($entAll.Count)"
    $resolvedSrc = Resolve-FileDoPath -Path (Join-Path $srcDir '.\nested\..')
    Check 'Resolve-FileDoPath normalizes relative segments' ($resolvedSrc -ieq $srcDir) "got=$resolvedSrc want=$srcDir"
    $pwshFound = Find-FileDoProgram -Name 'pwsh'
    Check 'Find-FileDoProgram locates pwsh on PATH' ($pwshFound -and [IO.File]::Exists($pwshFound)) "got=$pwshFound"
    Check 'Find-FileDoProgram returns empty for missing command' ((Find-FileDoProgram -Name 'definitely-not-a-cmd-0130') -ceq '')

    # 8. Copy (file -> dir, file -> renamed file, overwrite -Replace -Permanent, dir -> dir)
    $dstDir = Join-Path $scratch 'dst'
    New-FileDoDirectory -Path $dstDir
    Copy-FileDoItem -Source $f1 -Destination $dstDir -Replace -Permanent
    Check 'Copy-FileDoItem file -> existing dir' (Test-FileDoPath -Path (Join-Path $dstDir 'alpha.txt') -PathType Leaf)

    $renamed = Join-Path $dstDir 'alpha-renamed.txt'
    Copy-FileDoItem -Source $f1 -Destination $renamed -Replace -Permanent
    Check 'Copy-FileDoItem file -> renamed file' ((Test-FileDoPath -Path $renamed -PathType Leaf) -and (Get-FileDoSha256 $renamed) -ceq $gotLower)

    Write-FileDoText -Path $f1 -Content "alpha-v2`n"
    $v2Hash = Get-FileDoSha256 -Path $f1
    Copy-FileDoItem -Source $f1 -Destination $renamed -Replace -Permanent
    Check 'Copy-FileDoItem overwrite with -Replace -Permanent' ((Get-FileDoSha256 $renamed) -ceq $v2Hash)

    $treeDst = Join-Path $scratch 'tree-copy'
    Copy-FileDoItem -Source $srcDir -Destination $treeDst -Replace -Permanent
    Check 'Copy-FileDoItem directory -> new directory' (Test-FileDoPath -Path (Join-Path $treeDst 'nested\beta.md') -PathType Leaf)

    # 9. Permanent delete (file, folder, missing no-op)
    Remove-FileDoItem -Path $renamed -Permanent
    Check 'Remove-FileDoItem deletes single file' (-not (Test-FileDoPath -Path $renamed))
    Remove-FileDoItem -Path $treeDst -Permanent
    Check 'Remove-FileDoItem deletes folder tree' (-not (Test-FileDoPath -Path $treeDst))
    Remove-FileDoItem -Path (Join-Path $scratch 'does-not-exist.txt') -Permanent
    Check 'Remove-FileDoItem missing path is no-op' $true

    # 10. Git-file query (HUBSIT-0062)
    $tracked = Join-Path $repoRoot 'index.html'
    $gitDate = ([string](git -C $repoRoot log -1 --format=%cs -- index.html)).Trim()
    Check 'Get-FileDoGitLastDate matches git log' ($gitDate -and (Get-FileDoGitLastDate -Path $tracked) -ceq $gitDate) "want=$gitDate"
    Check 'Get-FileDoGitLastDate empty for a file without history' ((Get-FileDoGitLastDate -Path (Join-Path $repoRoot 'no-such-file.0126')) -ceq '')

    # 11. Process query (--details --cmdline), process stop, and wait (--pid --allow-missing, --for, --url)
    $selfProcs = @(Get-FileDoProcesses -Name 'pwsh.exe' -CommandLineLike 'test-filedo-cli')
    Check 'Get-FileDoProcesses finds current script by command line' (@($selfProcs | Where-Object { $_.ProcessId -eq $PID }).Count -eq 1) "hits=$($selfProcs.Count)"
    $noProcs = @(Get-FileDoProcesses -Name 'definitely-not-running-0126.exe')
    Check 'Get-FileDoProcesses returns empty for absent process' ($noProcs.Count -eq 0)
    Check 'Stop-FileDoProcess -IgnoreMissing returns true for absent PID' (Stop-FileDoProcess -ProcessId 999999 -Name 'chrome.exe' -Force -Wait '1s' -IgnoreMissing)
    Check 'Wait-FileDoPid returns true for absent/exited PID' (Wait-FileDoPid -ProcessId 999999 -Timeout '1s')
    Wait-FileDoDelay -Duration '20ms'
    Check 'Wait-FileDoDelay completes cleanly' $true
    Check 'Wait-FileDoUrl returns false on unreachable loopback port' (-not (Wait-FileDoUrl -Url 'http://127.0.0.1:1/nope' -Timeout '200ms' -Poll '100ms'))
    $fcFail = Invoke-FileDoFetchCheck -Url 'http://127.0.0.1:1/nope' -Timeout '500ms' -NoFollow
    Check 'Invoke-FileDoFetchCheck handles unreachable endpoint cleanly' (-not $fcFail.Ok -and $fcFail.StatusCode -eq 'error')

    # Loopback HTTP probe for Read-FileDoUrlText (live and later fallback)
    $loopPort = Get-Random -Minimum 49200 -Maximum 49900
    $loopListener = [Net.HttpListener]::new()
    $loopListener.Prefixes.Add("http://127.0.0.1:$loopPort/")
    $loopListener.Start()
    $loopPs = [PowerShell]::Create()
    try {
        $loopUrl = "http://127.0.0.1:$loopPort/json/list"
        $loopPayload = '[{"type":"page","webSocketDebuggerUrl":"ws://127.0.0.1/p"}]'
        $loopBytes = [Text.Encoding]::UTF8.GetBytes($loopPayload)
        [void]$loopPs.AddScript({
            param($listener, $bytes)
            for ($n = 0; $n -lt 2; $n++) {
                try {
                    $ctx = $listener.GetContext()
                    $ctx.Response.ContentType = 'application/json'
                    $ctx.Response.ContentLength64 = $bytes.Length
                    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                    $ctx.Response.Close()
                } catch { break }
            }
        }).AddArgument($loopListener).AddArgument($loopBytes)
        $srvAsync = $loopPs.BeginInvoke()

        $liveUrlText = Read-FileDoUrlText -Url $loopUrl -Timeout '5s'
        Check 'Read-FileDoUrlText fetches loopback JSON via FileDO' ($liveUrlText -ceq $loopPayload) "got=$liveUrlText"

        # 12. Friction detection on invalid option
        $badRes = Invoke-FileDoJson -Operation 'hash' -Arguments @('hash', '--definitely-invalid-flag-0126') 3>$null
        Check 'Invoke-FileDoJson flags friction on bad option' (-not $badRes.Ok -and [bool]$badRes.Friction) $badRes.Friction

        # 13. Native fallback when FILEDO_CLI_DISABLE=1
        $env:FILEDO_CLI_DISABLE = '1'
        Reset-FileDoCliCache
        Check 'Fallback mode disables Resolve-FileDoCli' ($null -eq (Resolve-FileDoCli))
        $fbUrlText = Read-FileDoUrlText -Url $loopUrl -Timeout '5s'
        Check 'Fallback Read-FileDoUrlText fetches loopback JSON' ($fbUrlText -ceq $loopPayload) "got=$fbUrlText"
        try { [void]$srvAsync.AsyncWaitHandle.WaitOne(2000) } catch { }
    } finally {
        try { $loopListener.Stop(); $loopListener.Close() } catch { }
        try { $loopPs.Dispose() } catch { }
    }
    $fbDir = Join-Path $scratch 'fb\sub'
    New-FileDoDirectory -Path $fbDir
    Check 'Fallback New-FileDoDirectory creates nested dir' (Test-FileDoPath -Path $fbDir -PathType Container)
    $fbText = Join-Path $fbDir 'note.txt'
    Write-FileDoText -Path $fbText -Content "fb-line`n"
    Check 'Fallback Write/Read-FileDoText round-trip' ((Read-FileDoText -Path $fbText -KeepEol) -ceq "fb-line`n")
    Write-FileDoText -Path $fbText -Content "fb-line2`n" -Append
    Check 'Fallback Write-FileDoText -Append appends exact LF line' ((Read-FileDoText -Path $fbText -KeepEol) -ceq "fb-line`nfb-line2`n")
    $fbReadBatch = Read-FileDoTextBatch -Paths @($fbText, $missingPath) -KeepEol -AllowMissing
    Check 'Fallback Read-FileDoTextBatch skips missing' ($fbReadBatch.Count -eq 1 -and $fbReadBatch[$fbText] -ceq "fb-line`nfb-line2`n")
    $fbExBatch = Test-FileDoPathBatch -Paths @($fbText, $fbDir, $missingPath)
    Check 'Fallback Test-FileDoPathBatch classifies paths' ($fbExBatch[$fbText].Kind -eq 'file' -and $fbExBatch[$fbDir].Kind -eq 'folder' -and -not $fbExBatch[$missingPath].Exists)
    $fbBin = Join-Path $fbDir 'bin.dat'
    Write-FileDoBytes -Path $fbBin -Base64 ([Convert]::ToBase64String($binSample))
    Check 'Fallback Write-FileDoBytes writes exact bytes' ([BitConverter]::ToString([IO.File]::ReadAllBytes($fbBin)) -ceq $binHex)
    Check 'Fallback Get-FileDoGitLastDate matches git log' ((Get-FileDoGitLastDate -Path $tracked) -ceq $gitDate)
    Check 'Fallback Get-FileDoGitLastDate empty without history' ((Get-FileDoGitLastDate -Path (Join-Path $repoRoot 'no-such-file.0126')) -ceq '')
    Check 'Fallback Get-FileDoSha256 matches' ((Get-FileDoSha256 -Path $f1) -ceq $v2Hash)
    $fbMap = Get-FileDoDirSha256Map -Path $srcDir
    Check 'Fallback Get-FileDoDirSha256Map maps nested file' ($fbMap['nested/beta.md'] -ceq $native2)
    Check 'Fallback Test-FileDoFileEqual true for identical files' (Test-FileDoFileEqual -PathA $f1Copy -PathB $f1Copy)
    Check 'Fallback Test-FileDoFileEqual false for differing files' (-not (Test-FileDoFileEqual -PathA $f1 -PathB $f2))
    $fbList = @(Get-FileDoFileList -Path $srcDir -Name '*.md')
    $fbDepth1 = @(Get-FileDoFileList -Path $srcDir -Depth 1)
    Check 'Fallback Get-FileDoFileList -Name *.md matches' ($fbList.Count -eq 1 -and $fbList[0].RelativePath -ceq 'nested/beta.md')
    Check 'Fallback Get-FileDoFileList -Depth 1 excludes nested' ($fbDepth1.Count -eq 2)
    $fbEntDirs = @(Get-FileDoEntries -Path $srcDir -Type 'dir' -Depth 1)
    $fbEntAll = @(Get-FileDoEntries -Path $srcDir -Type 'all' -Depth 1)
    Check 'Fallback Get-FileDoEntries -Type dir finds nested' ($fbEntDirs.Count -eq 1 -and $fbEntDirs[0].Name -ceq 'nested' -and $fbEntDirs[0].IsDirectory)
    Check 'Fallback Get-FileDoEntries -Type all finds 3 entries' ($fbEntAll.Count -eq 3)
    Check 'Fallback Resolve-FileDoPath normalizes relative segments' ((Resolve-FileDoPath -Path (Join-Path $srcDir '.\nested\..')) -ieq $srcDir)
    $fbPwsh = Find-FileDoProgram -Name 'pwsh'
    Check 'Fallback Find-FileDoProgram locates pwsh' ($fbPwsh -and [IO.File]::Exists($fbPwsh))
    Check 'Fallback Find-FileDoProgram returns empty for missing command' ((Find-FileDoProgram -Name 'definitely-not-a-cmd-0130') -ceq '')
    $fbCopy = Join-Path $scratch 'fb-copy.txt'
    Copy-FileDoItem -Source $f1 -Destination $fbCopy -Replace -Permanent
    Check 'Fallback Copy-FileDoItem copies file' (Test-FileDoPath -Path $fbCopy -PathType Leaf)
    $fbProcs = @(Get-FileDoProcesses -Name 'pwsh.exe' -CommandLineLike 'test-filedo-cli')
    Check 'Fallback Get-FileDoProcesses finds current script' (@($fbProcs | Where-Object { $_.ProcessId -eq $PID }).Count -eq 1)
    Check 'Fallback Stop-FileDoProcess -IgnoreMissing returns true' (Stop-FileDoProcess -ProcessId 999999 -Name 'chrome.exe' -Force -IgnoreMissing)
    Check 'Fallback Wait-FileDoPid returns true for absent PID' (Wait-FileDoPid -ProcessId 999999 -Timeout '1s')
    Wait-FileDoDelay -Duration '10ms'
    Check 'Fallback Wait-FileDoDelay completes cleanly' $true
    Remove-FileDoItem -Path $fbCopy -Permanent
    Check 'Fallback Remove-FileDoItem deletes file' (-not (Test-FileDoPath -Path $fbCopy))
} finally {
    if ($null -ne $savedDisable) { $env:FILEDO_CLI_DISABLE = $savedDisable } else { Remove-Item Env:FILEDO_CLI_DISABLE -ErrorAction SilentlyContinue }
    Reset-FileDoCliCache
    Remove-FileDoItem -Path $scratch -Permanent -IgnoreErrors
}

$ran = $script:pass + $script:fail
if ($script:fail -eq 0) {
    Write-Host "test-filedo-cli: PASS (run=$ran skipped=0)" -ForegroundColor Green
    exit 0
}
Write-Host "test-filedo-cli: FAIL (run=$ran skipped=0 failed=$($script:fail))" -ForegroundColor Red
exit 1
