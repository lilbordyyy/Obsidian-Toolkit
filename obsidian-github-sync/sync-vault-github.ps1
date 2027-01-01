param(
    [Parameter(Mandatory = $true)]
    [string]$VaultPath,
    [string]$Branch = 'main',
    [string]$Remote = 'origin',
    [switch]$NoFilenames,
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\sync.log'),
    [ValidateSet('FastForwardOnly', 'Rebase', 'ConflictCopy')]
    [string]$SyncStrategy = 'FastForwardOnly',
    [ValidateRange(0, 1048576)]
    [int]$MaxFileMB = 95,
    [switch]$SkipSafetyGates,
    [switch]$NoPopup,
    [string]$StatusPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\status.json')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force
if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
    $LogPath = Get-NormalizedLocalPath -Path $LogPath
}
if (-not [string]::IsNullOrWhiteSpace($StatusPath)) {
    $StatusPath = Get-NormalizedLocalPath -Path $StatusPath
}
$script:StatusWritten = $false
$script:PreviousStatus = $null
$script:ConsecutiveFailures = 0
$script:LastErrorReason = $null
$script:LastSuccessTimestamp = $null
$script:StatusBranch = $Branch
$script:StatusRemote = $Remote
$script:StatusAhead = 0
$script:StatusBehind = 0
$script:StatusVault = $VaultPath

function Write-SyncLog {
    param([string]$Message)
    $line = "[$(Get-Date -Format 'dd-MM-yyyy HH:mm:ss')] $Message"
    Write-Output $line
    if ($LogPath) {
        try {
            $logDir = Split-Path -Path $LogPath -Parent
            if ($logDir -and -not (Test-Path -LiteralPath $logDir -PathType Container)) {
                New-Item -ItemType Directory -Force -Path $logDir | Out-Null
            }
            if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
                $info = Get-Item -LiteralPath $LogPath
                if ($info.Length -gt 1MB) {
                    $tail = @(Get-Content -LiteralPath $LogPath -Tail 500 -Encoding UTF8)
                    $tmpLog = "$LogPath.tmp.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
                    try {
                        [System.IO.File]::WriteAllLines($tmpLog, [string[]]$tail, (New-Object System.Text.UTF8Encoding($false)))
                        [System.IO.File]::Replace($tmpLog, $LogPath, [NullString]::Value)
                    } finally {
                        if (Test-Path -LiteralPath $tmpLog -PathType Leaf) {
                            Remove-Item -LiteralPath $tmpLog -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
            }
            [System.IO.File]::AppendAllText($LogPath, ($line + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            # Logging must not prevent a vault sync.
        }
    }
}

function Expand-ShortPathSegments {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.IndexOf('~') -lt 0) { return $Path }
    try {
        $directory = New-Object System.IO.DirectoryInfo $Path
        $segments = New-Object 'System.Collections.Generic.Stack[string]'
        $current = $directory
        while ($null -ne $current.Parent) {
            $segments.Push($current.Name)
            $current = $current.Parent
        }
        $built = $current.FullName
        while ($segments.Count -gt 0) {
            $segment = $segments.Pop()
            if ($segment.IndexOf('~') -ge 0 -and $segment.IndexOfAny([char[]]@('*', '?')) -lt 0) {
                $matchedDirectories = [System.IO.Directory]::GetDirectories($built, $segment)
                if ($matchedDirectories.Length -eq 1) {
                    $built = $matchedDirectories[0]
                    continue
                }
            }
            $built = Join-Path $built $segment
        }
        return (Get-NormalizedLocalPath -Path $built)
    } catch {
        return $Path
    }
}

function Get-GitHeadBlobBytes {
    param([string]$GitExe, [string]$Vault, [string]$RelativePath)
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $GitExe
    $startInfo.Arguments = (@('-C', $Vault, 'cat-file', '-p', "HEAD:$RelativePath") | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = $null
    $stream = New-Object System.IO.MemoryStream
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        $errorTask = $process.StandardError.ReadToEndAsync()
        $process.StandardOutput.BaseStream.CopyTo($stream)
        $process.WaitForExit()
        [void]$errorTask.Result
        if ($process.ExitCode -ne 0) {
            return $null
        }
        return ,$stream.ToArray()
    } finally {
        if ($null -ne $process) { $process.Dispose() }
        $stream.Dispose()
    }
}

function Read-PreviousStatus {
    param([Parameter(Mandatory = $true)][string]$ExpectedVault)
    if (-not (Test-Path -LiteralPath $StatusPath -PathType Leaf)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($StatusPath, [System.Text.Encoding]::UTF8)
        if (-not (Test-JsonText -RawText $raw)) {
            Write-SyncLog 'WARN: Could not read existing status file: invalid JSON.'
            return
        }
        $parsed = ConvertFrom-JsonCompat -JsonText $raw
        if (-not ($parsed -is [System.Collections.IDictionary])) {
            Write-SyncLog 'WARN: Could not read existing status file: root is not a JSON object.'
            return
        }
        $script:PreviousStatus = $parsed
        $hasVaultPath = @($parsed.Keys) -contains 'vaultPath'
        $statusVaultRaw = if ($hasVaultPath) { [string]$parsed['vaultPath'] } else { '' }
        $statusVaultNorm = if ($statusVaultRaw) { Get-NormalizedLocalPath -Path $statusVaultRaw } else { '' }
        if ($statusVaultNorm -and [string]::Equals($statusVaultNorm, $ExpectedVault, [System.StringComparison]::OrdinalIgnoreCase)) {
            if ((@($parsed.Keys) -contains 'consecutiveFailures') -and $null -ne $parsed['consecutiveFailures']) {
                $script:ConsecutiveFailures = [Math]::Max(0, [int]$parsed['consecutiveFailures'])
            }
            if (@($parsed.Keys) -contains 'lastErrorReason') { $script:LastErrorReason = $parsed['lastErrorReason'] }
            if (@($parsed.Keys) -contains 'lastSuccessTimestamp') { $script:LastSuccessTimestamp = $parsed['lastSuccessTimestamp'] }
        }
    } catch {
        Write-SyncLog "WARN: Could not read existing status file: $($_.Exception.Message)"
    }
}

function Write-SyncStatus {
    param(
        [ValidateSet('Success', 'NoChanges', 'Skipped', 'ConflictCopy', 'Blocked', 'Failed')]
        [string]$Outcome,
        [string]$ErrorText = $null,
        [string]$ErrorReason = $null
    )
    $now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffK', [System.Globalization.CultureInfo]::InvariantCulture)
    $isSuccess = $Outcome -in @('Success', 'NoChanges', 'ConflictCopy')
    if ($Outcome -in @('Failed', 'Blocked')) {
        $script:ConsecutiveFailures++
        $script:LastErrorReason = $ErrorReason
    } elseif ($isSuccess) {
        $script:ConsecutiveFailures = 0
        $script:LastErrorReason = $null
        $script:LastSuccessTimestamp = $now
    }
    $record = [ordered]@{
        timestamp             = $now
        vaultPath             = $script:StatusVault
        outcome               = $Outcome
        strategy              = $SyncStrategy
        branch                = $script:StatusBranch
        remote                = $script:StatusRemote
        ahead                 = $script:StatusAhead
        behind                = $script:StatusBehind
        consecutiveFailures   = $script:ConsecutiveFailures
        lastError             = $ErrorText
        lastErrorReason       = $script:LastErrorReason
        lastSuccessTimestamp  = $script:LastSuccessTimestamp
    }
    $parent = Split-Path -Path $StatusPath -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $tempPath = "$StatusPath.tmp.$([guid]::NewGuid().ToString('N'))"
    try {
        $json = $record | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText($tempPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $StatusPath -PathType Leaf) {
            [System.IO.File]::Replace($tempPath, $StatusPath, [NullString]::Value)
        } else {
            Move-Item -LiteralPath $tempPath -Destination $StatusPath -Force
        }
        $script:StatusWritten = $true
    } finally {
        if (Test-Path -LiteralPath $tempPath -PathType Leaf) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
    return ($script:PreviousStatus)
}

function Complete-Sync {
    param(
        [ValidateSet('Success', 'NoChanges', 'Skipped', 'ConflictCopy', 'Blocked', 'Failed')]
        [string]$Outcome,
        [string]$ErrorText = $null,
        [string]$ErrorReason = $null,
        [string]$NotificationMessage = $null
    )
    $previousFailureCount = $script:ConsecutiveFailures
    $previousReason = $script:LastErrorReason
    [void](Write-SyncStatus -Outcome $Outcome -ErrorText $ErrorText -ErrorReason $ErrorReason)
    if ($Outcome -in @('Blocked', 'Failed')) {
        if ($previousFailureCount -eq 0 -or $previousReason -ne $ErrorReason) {
            if (-not $NotificationMessage) { $NotificationMessage = $ErrorReason }
            Show-DesktopNotification -Title 'Obsidian vault sync failed' -Message $NotificationMessage -IsError -NoPopup:$NoPopup
        }
    } elseif ($Outcome -eq 'ConflictCopy') {
        Show-DesktopNotification -Title 'Obsidian sync conflicts saved' -Message $NotificationMessage -IsError -NoPopup:$NoPopup
        if ($previousFailureCount -gt 0) {
            Show-DesktopNotification -Title 'Obsidian vault sync recovered' -Message 'Vault sync is working again.' -NoPopup:$NoPopup
        }
    } elseif ($Outcome -in @('Success', 'NoChanges') -and $previousFailureCount -gt 0) {
        Show-DesktopNotification -Title 'Obsidian vault sync recovered' -Message 'Vault sync is working again.' -NoPopup:$NoPopup
    }
}

function Get-StagedChangeSummary {
    param([string]$GitExe, [string]$Vault)
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $GitExe
    $startInfo.Arguments = (@('-C', $Vault, '-c', 'core.quotepath=false', 'diff', '--cached', '--raw', '--no-renames', '--no-abbrev', '-z') | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = $null
    $stream = New-Object System.IO.MemoryStream
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        $errorTask = $process.StandardError.ReadToEndAsync()
        $process.StandardOutput.BaseStream.CopyTo($stream)
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            throw "Could not list staged files for safety checks: $($errorTask.Result.Trim())"
        }
        $rawBytes = $stream.ToArray()
    } finally {
        if ($null -ne $process) { $process.Dispose() }
        $stream.Dispose()
    }
    $allPaths = New-Object 'System.Collections.Generic.List[string]'
    $blobEntries = New-Object 'System.Collections.Generic.List[object]'
    if ($rawBytes.Length -eq 0) {
        return [PSCustomObject]@{ AllPaths = $allPaths; BlobEntries = $blobEntries }
    }
    $tokens = [System.Text.Encoding]::UTF8.GetString($rawBytes).Split([char]0)
    $idx = 0
    while ($idx + 1 -lt $tokens.Length) {
        $meta = $tokens[$idx]
        $relPath = $tokens[$idx + 1]
        $idx += 2
        if (-not $meta -or -not $relPath) { continue }
        $allPaths.Add($relPath)
        # Format: :<srcMode> <dstMode> <srcOid> <dstOid> <status>
        if ($meta -match '^:\S+\s+(\S+)\s+\S+\s+([0-9a-fA-F]+)\s+([A-Za-z])') {
            $dstMode = $Matches[1]
            $dstOid = $Matches[2]
            $status = $Matches[3]
            if ($status -eq 'D') { continue }
            if ($dstMode -ne '100644' -and $dstMode -ne '100755') { continue }
            $blobEntries.Add([PSCustomObject]@{
                RelativePath = $relPath
                ObjectId     = $dstOid
                Size         = [int64]0
            })
        }
    }
    return [PSCustomObject]@{ AllPaths = $allPaths; BlobEntries = $blobEntries }
}

function Start-GitCatFileProcess {
    param(
        [string]$GitExe,
        [string]$Vault,
        [string]$BatchArg
    )
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $GitExe
    $startInfo.Arguments = (@('-C', $Vault, 'cat-file', $BatchArg) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    return (Start-ProcessWithBomFreeStdin -StartInfo $startInfo)
}

function Test-SyncIgnoreCompiled {
    param(
        [string]$RelativePath,
        [string[]]$Patterns = @(),
        [System.Management.Automation.WildcardPattern[]]$Wildcards = @()
    )
    if ($Patterns.Length -eq 0 -and $Wildcards.Length -eq 0) { return $false }
    $normalizedPath = $RelativePath.Replace('\', '/')
    foreach ($pattern in $Patterns) {
        if ([string]::Equals($normalizedPath, $pattern, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    foreach ($wildcard in $Wildcards) {
        if ($wildcard.IsMatch($normalizedPath)) { return $true }
    }
    return $false
}

function Unstage-All {
    param([string]$GitExe, [bool]$HasHead)
    if ($HasHead) {
        $result = Invoke-GitCapture -GitExe $GitExe -GitArgs @('reset', '-q')
    } else {
        $result = Invoke-GitCapture -GitExe $GitExe -GitArgs @('rm', '--cached', '-r', '-q', '--ignore-unmatch', '--', '.')
    }
    if ($result.ExitCode -ne 0) {
        throw "Could not clear the staged index after a safety gate blocked the sync: $((($result.Output | Out-String).Trim()))"
    }
}

function Assert-StagedSafety {
    param(
        [string]$GitExe,
        [bool]$HasHead,
        [System.Collections.Generic.List[object]]$StagedEntries = $null
    )
    if ($SkipSafetyGates) { return }
    $patternList = New-Object 'System.Collections.Generic.List[string]'
    $wildcardList = New-Object 'System.Collections.Generic.List[System.Management.Automation.WildcardPattern]'
    $syncIgnorePath = Join-Path $script:StatusVault '.syncignore'
    if (Test-Path -LiteralPath $syncIgnorePath -PathType Leaf) {
        foreach ($rawLine in [System.IO.File]::ReadAllLines($syncIgnorePath, [System.Text.Encoding]::UTF8)) {
            $entry = $rawLine.Trim()
            if ($entry -and -not $entry.StartsWith('#', [System.StringComparison]::Ordinal)) {
                $normalizedPattern = $entry.Replace('\', '/')
                $patternList.Add($normalizedPattern)
                $wildcardList.Add((New-Object System.Management.Automation.WildcardPattern($normalizedPattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)))
            }
        }
    }
    $patterns = $patternList.ToArray()
    $wildcards = $wildcardList.ToArray()

    if ($null -eq $StagedEntries) {
        $StagedEntries = (Get-StagedChangeSummary -GitExe $GitExe -Vault $script:StatusVault).BlobEntries
    }
    $candidates = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in $StagedEntries) {
        if (-not (Test-SyncIgnoreCompiled -RelativePath $entry.RelativePath -Patterns $patterns -Wildcards $wildcards)) {
            $candidates.Add($entry)
        }
    }
    if ($candidates.Count -eq 0) { return }

    $safetyComplete = $false
    $alreadyUnstaged = $false
    try {
        # 1. Batch-check all staged blob sizes in a single git cat-file --batch-check process
        $textCandidates = New-Object 'System.Collections.Generic.List[object]'
        $checkProc = $null
        try {
            $checkProc = Start-GitCatFileProcess -GitExe $GitExe -Vault $script:StatusVault -BatchArg '--batch-check'
            $checkErrTask = $checkProc.StandardError.ReadToEndAsync()
            $checkInStream = $checkProc.StandardInput.BaseStream
            $checkOut = $checkProc.StandardOutput
            $chunkSize = 32
            $totalCand = $candidates.Count
            for ($cStart = 0; $cStart -lt $totalCand; $cStart += $chunkSize) {
                $cEnd = [Math]::Min($cStart + $chunkSize, $totalCand)
                $oidSb = New-Object System.Text.StringBuilder (($cEnd - $cStart) * 42)
                for ($ci = $cStart; $ci -lt $cEnd; $ci++) {
                    [void]$oidSb.Append($candidates[$ci].ObjectId)
                    [void]$oidSb.Append("`n")
                }
                $oidBytes = [System.Text.Encoding]::ASCII.GetBytes($oidSb.ToString())
                $checkInStream.Write($oidBytes, 0, $oidBytes.Length)
                $checkInStream.Flush()
                for ($ci = $cStart; $ci -lt $cEnd; $ci++) {
                    $item = $candidates[$ci]
                    $header = $checkOut.ReadLine()
                    if ($null -eq $header) {
                        $checkInStream.Close()
                        if (-not $checkProc.WaitForExit(3000)) { try { $checkProc.Kill() } catch {} }
                        $errDetail = ''
                        try { $errDetail = $checkErrTask.Result.Trim() } catch {}
                        $checkProc.Dispose()
                        $checkProc = $null
                        Unstage-All -GitExe $GitExe -HasHead $HasHead
                        $alreadyUnstaged = $true
                        $detail = "Safety gate failed to inspect staged object '$($item.RelativePath)' ($errDetail)."
                        Write-SyncLog "ERROR: $detail"
                        Complete-Sync -Outcome Failed -ErrorText $detail -ErrorReason 'Safety gate: batch-check failed' -NotificationMessage "Sync failed inspecting staged file $($item.RelativePath)."
                        throw $detail
                    }
                    $parts = $header.Split(' ')
                    if ($parts.Length -lt 3 -or $parts[1] -ne 'blob') {
                        $checkInStream.Close()
                        if (-not $checkProc.WaitForExit(3000)) { try { $checkProc.Kill() } catch {} }
                        $checkProc.Dispose()
                        $checkProc = $null
                        Unstage-All -GitExe $GitExe -HasHead $HasHead
                        $alreadyUnstaged = $true
                        $detail = "Safety gate failed closed for staged object '$($item.RelativePath)' (unexpected header: '$header')."
                        Write-SyncLog "ERROR: $detail"
                        Complete-Sync -Outcome Failed -ErrorText $detail -ErrorReason 'Safety gate: invalid blob response' -NotificationMessage "Sync failed validating staged file $($item.RelativePath)."
                        throw $detail
                    }
                    $fileSize = [int64]$parts[2]
                    $item.Size = $fileSize
                    $sizeMB = $fileSize / 1MB
                    if ($sizeMB -gt $MaxFileMB) {
                        $checkInStream.Close()
                        if (-not $checkProc.WaitForExit(3000)) { try { $checkProc.Kill() } catch {} }
                        $checkProc.Dispose()
                        $checkProc = $null
                        Unstage-All -GitExe $GitExe -HasHead $HasHead
                        $alreadyUnstaged = $true
                        $rule = 'MaxFileMB'
                        $detail = "Safety gate blocked '$($item.RelativePath)' (rule $rule, $([math]::Round($sizeMB, 2)) MB)."
                        Write-SyncLog "BLOCKED: $detail"
                        Complete-Sync -Outcome Blocked -ErrorText $detail -ErrorReason "Safety gate: $rule" -NotificationMessage "Sync blocked by $rule for $($item.RelativePath)."
                        throw $detail
                    }
                    if ($fileSize -le 5MB) {
                        $textCandidates.Add($item)
                    }
                }
            }
            $checkInStream.Close()
            $checkProc.WaitForExit()
            if ($checkProc.ExitCode -ne 0) {
                throw "Could not inspect staged file sizes: $($checkErrTask.Result.Trim())"
            }
        } finally {
            if ($null -ne $checkProc) {
                try { $checkProc.StandardInput.BaseStream.Close() } catch {}
                try {
                    if (-not $checkProc.HasExited) {
                        if (-not $checkProc.WaitForExit(1000)) {
                            try { $checkProc.Kill() } catch {}
                            [void]$checkProc.WaitForExit(2000)
                        }
                    }
                } catch {}
                $checkProc.Dispose()
            }
        }

        if ($textCandidates.Count -eq 0) {
            $safetyComplete = $true
            return
        }

        # 2. Stream all <=5MB blobs via a single git cat-file --batch process; compile detailed secret rules lazily on prefilter match
        $rxOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled
        $secretPrefilter = [System.Text.RegularExpressions.Regex]::new(('-----BE' + 'GIN |gh[pos]_|github' + '_pat_|AK' + 'IA|s' + 'k-'), $rxOpts)
        $secretRules = $null

        $batchProc = $null
        try {
            $batchProc = Start-GitCatFileProcess -GitExe $GitExe -Vault $script:StatusVault -BatchArg '--batch'
            $batchErrTask = $batchProc.StandardError.ReadToEndAsync()
            $batchInStream = $batchProc.StandardInput.BaseStream
            $batchRawStream = $batchProc.StandardOutput.BaseStream
            $readBuf = [byte[]]::new(65536)
            $bufPos = 0
            $bufLen = 0
            $asciiEnc = [System.Text.Encoding]::ASCII
            $utf8Enc = [System.Text.Encoding]::UTF8
            foreach ($item in $textCandidates) {
                $oidBytes = $asciiEnc.GetBytes($item.ObjectId + "`n")
                $batchInStream.Write($oidBytes, 0, $oidBytes.Length)
                $batchInStream.Flush()

                # Read ASCII header line from buffered stream without per-byte function calls
                $header = $null
                $lineBytes = $null
                while ($true) {
                    $avail = $bufLen - $bufPos
                    if ($avail -le 0) {
                        $bufPos = 0
                        $bufLen = $batchRawStream.Read($readBuf, 0, $readBuf.Length)
                        if ($bufLen -le 0) {
                            if ($null -ne $lineBytes -and $lineBytes.Count -gt 0) {
                                $header = $asciiEnc.GetString($lineBytes.ToArray())
                            }
                            break
                        }
                        $avail = $bufLen
                    }
                    $lfIdx = [System.Array]::IndexOf($readBuf, [byte]10, $bufPos, $avail)
                    if ($lfIdx -ge 0) {
                        $chunkLen = $lfIdx - $bufPos
                        $trimLen = if ($chunkLen -gt 0 -and $readBuf[$lfIdx - 1] -eq 13) { $chunkLen - 1 } else { $chunkLen }
                        if ($null -eq $lineBytes) {
                            $header = $asciiEnc.GetString($readBuf, $bufPos, $trimLen)
                        } else {
                            for ($k = 0; $k -lt $trimLen; $k++) { $lineBytes.Add($readBuf[$bufPos + $k]) }
                            if ($lineBytes.Count -gt 0 -and $lineBytes[$lineBytes.Count - 1] -eq 13) { $lineBytes.RemoveAt($lineBytes.Count - 1) }
                            $header = $asciiEnc.GetString($lineBytes.ToArray())
                        }
                        $bufPos = $lfIdx + 1
                        break
                    }
                    if ($null -eq $lineBytes) { $lineBytes = [System.Collections.Generic.List[byte]]::new($avail + 64) }
                    for ($k = 0; $k -lt $avail; $k++) { $lineBytes.Add($readBuf[$bufPos + $k]) }
                    $bufPos = $bufLen
                }

                if ($null -eq $header) {
                    $batchInStream.Close()
                    if (-not $batchProc.WaitForExit(3000)) { try { $batchProc.Kill() } catch {} }
                    $errDetail = ''
                    try { $errDetail = $batchErrTask.Result.Trim() } catch {}
                    $batchProc.Dispose()
                    $batchProc = $null
                    Unstage-All -GitExe $GitExe -HasHead $HasHead
                    $alreadyUnstaged = $true
                    $detail = "Safety gate failed to read staged object '$($item.RelativePath)' ($errDetail)."
                    Write-SyncLog "ERROR: $detail"
                    Complete-Sync -Outcome Failed -ErrorText $detail -ErrorReason 'Safety gate: batch read failed' -NotificationMessage "Sync failed reading staged file $($item.RelativePath)."
                    throw $detail
                }
                $parts = $header.Split(' ')
                if ($parts.Length -lt 3 -or $parts[1] -ne 'blob') {
                    $batchInStream.Close()
                    if (-not $batchProc.WaitForExit(3000)) { try { $batchProc.Kill() } catch {} }
                    $batchProc.Dispose()
                    $batchProc = $null
                    Unstage-All -GitExe $GitExe -HasHead $HasHead
                    $alreadyUnstaged = $true
                    $detail = "Safety gate failed closed for staged object '$($item.RelativePath)' (unexpected header: '$header')."
                    Write-SyncLog "ERROR: $detail"
                    Complete-Sync -Outcome Failed -ErrorText $detail -ErrorReason 'Safety gate: invalid blob response' -NotificationMessage "Sync failed validating staged file $($item.RelativePath)."
                    throw $detail
                }
                $blobSize = [int]$parts[2]
                $bytes = [byte[]]::new($blobSize)
                $offset = 0
                while ($offset -lt $blobSize) {
                    $avail = $bufLen - $bufPos
                    if ($avail -gt 0) {
                        $take = [Math]::Min($avail, $blobSize - $offset)
                        [System.Buffer]::BlockCopy($readBuf, $bufPos, $bytes, $offset, $take)
                        $bufPos += $take
                        $offset += $take
                    } else {
                        $remaining = $blobSize - $offset
                        if ($remaining -ge $readBuf.Length) {
                            $read = $batchRawStream.Read($bytes, $offset, $remaining)
                            if ($read -le 0) { throw 'Unexpected end of stream while reading staged Git object.' }
                            $offset += $read
                        } else {
                            $bufPos = 0
                            $bufLen = $batchRawStream.Read($readBuf, 0, $readBuf.Length)
                            if ($bufLen -le 0) { throw 'Unexpected end of stream while reading staged Git object.' }
                        }
                    }
                }
                # Consume trailing LF emitted by git cat-file --batch
                if ($bufPos -lt $bufLen) {
                    $bufPos++
                } else {
                    $bufPos = 0
                    $bufLen = $batchRawStream.Read($readBuf, 0, $readBuf.Length)
                    if ($bufLen -gt 0) { $bufPos = 1 }
                }

                if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
                    $text = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
                } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
                    $text = [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
                } else {
                    $nulLimit = [Math]::Min(8192, $bytes.Length)
                    if ([System.Array]::IndexOf($bytes, [byte]0, 0, $nulLimit) -ge 0) { continue }
                    $text = $utf8Enc.GetString($bytes)
                }
                if (-not $secretPrefilter.IsMatch($text)) { continue }
                if ($null -eq $secretRules) {
                    $secretRules = @(
                        [PSCustomObject]@{ Name = 'PEM private key header'; Regex = ([System.Text.RegularExpressions.Regex]::new(('-----BE' + 'GIN (?:RSA |EC |OPENSSH |DSA |ENCRYPTED )?PRIVATE KEY-----'), $rxOpts)) },
                        [PSCustomObject]@{ Name = 'GitHub token prefix'; Regex = ([System.Text.RegularExpressions.Regex]::new(('(?<![A-Za-z0-9_])(?:gh' + 'p_|gh' + 'o_|gh' + 's_)[A-Za-z0-9]{20,}\b|(?<![A-Za-z0-9_])github' + '_pat_[A-Za-z0-9_]{20,}\b'), $rxOpts)) },
                        [PSCustomObject]@{ Name = 'AWS access key'; Regex = ([System.Text.RegularExpressions.Regex]::new(('(?<![A-Za-z0-9])AK' + 'IA[A-Z0-9]{16}\b'), $rxOpts)) },
                        [PSCustomObject]@{ Name = 'sk API key'; Regex = ([System.Text.RegularExpressions.Regex]::new(('(?<![A-Za-z0-9_-])s' + 'k-(?:proj-|live-|test-|ant-)?[A-Za-z0-9_-]{20,}\b'), $rxOpts)) }
                    )
                }
                foreach ($rule in $secretRules) {
                    if ($rule.Regex.IsMatch($text)) {
                        $batchInStream.Close()
                        if (-not $batchProc.WaitForExit(3000)) { try { $batchProc.Kill() } catch {} }
                        $batchProc.Dispose()
                        $batchProc = $null
                        Unstage-All -GitExe $GitExe -HasHead $HasHead
                        $alreadyUnstaged = $true
                        $detail = "Safety gate blocked '$($item.RelativePath)' (rule $($rule.Name))."
                        Write-SyncLog "BLOCKED: $detail"
                        Complete-Sync -Outcome Blocked -ErrorText $detail -ErrorReason "Safety gate: $($rule.Name)" -NotificationMessage "Sync blocked by $($rule.Name) in $($item.RelativePath)."
                        throw $detail
                    }
                }
            }
            $batchInStream.Close()
            $batchProc.WaitForExit()
            if ($batchProc.ExitCode -ne 0) {
                throw "Could not read staged Git objects: $($batchErrTask.Result.Trim())"
            }
        } finally {
            if ($null -ne $batchProc) {
                try { $batchProc.StandardInput.BaseStream.Close() } catch {}
                try {
                    if (-not $batchProc.HasExited) {
                        if (-not $batchProc.WaitForExit(1000)) {
                            try { $batchProc.Kill() } catch {}
                            [void]$batchProc.WaitForExit(2000)
                        }
                    }
                } catch {}
                $batchProc.Dispose()
            }
        }
        $safetyComplete = $true
    } finally {
        if (-not $safetyComplete -and -not $alreadyUnstaged) {
            try { Unstage-All -GitExe $GitExe -HasHead $HasHead } catch {}
        }
    }
}

function Get-ConflictPaths {
    param([string]$GitExe, [string]$Vault)
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $GitExe
    $startInfo.Arguments = (@('-C', $Vault, '-c', 'core.quotepath=false', 'diff', '--name-only', '--diff-filter=U', '-z') | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $process = $null
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        $errorTask = $process.StandardError.ReadToEndAsync()
        $outText = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        [void]$errorTask.Result
        if ($process.ExitCode -ne 0 -or [string]::IsNullOrEmpty($outText)) { return @() }
        return @($outText.Split([char]0) | Where-Object { $_ -and $_.Length -gt 0 })
    } finally {
        if ($null -ne $process) { $process.Dispose() }
    }
}

function Get-ConflictCopyPath {
    param([string]$Vault, [string]$RelativePath)
    $originalPath = Join-Path $Vault ($RelativePath.Replace('/', '\'))
    $directory = Split-Path -Path $originalPath -Parent
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($originalPath)
    $extension = [System.IO.Path]::GetExtension($originalPath)
    $dateStamp = Get-Date -Format 'dd-MM-yyyy HHmm'
    $counter = 0
    do {
        $suffix = if ($counter -eq 0) { '' } else { "-$counter" }
        $copyName = "$stem (sync-conflict $dateStamp)$suffix$extension"
        $candidate = Join-Path $directory $copyName
        $counter++
    } while (Test-Path -LiteralPath $candidate)
    return $candidate
}

$cleanVault = Format-NormalizedPath -RawPath $VaultPath
if ($cleanVault -match '^[A-Za-z]:[/\\]*$') {
    $cleanVault = $cleanVault.Substring(0, 2) + '\'
} else {
    $cleanVault = $cleanVault.TrimEnd('\', '/')
}
$script:StatusVault = $cleanVault
$gitPromptWasSet = Test-Path Env:GIT_TERMINAL_PROMPT
$oldGitPrompt = $env:GIT_TERMINAL_PROMPT
$gcmWasSet = Test-Path Env:GCM_INTERACTIVE
$oldGcm = $env:GCM_INTERACTIVE
$oldEncoding = $null
$locationPushed = $false

try {
    if ($Branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Branch -match '\.\.' -or $Branch.EndsWith('.') -or $Branch.EndsWith('/')) {
        throw "Invalid branch name '$Branch'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
    }
    if ($Remote -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Remote -match '\.\.' -or $Remote.EndsWith('.') -or $Remote.EndsWith('/')) {
        throw "Invalid remote name '$Remote'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
    }
    if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
        throw "Vault folder not found: $cleanVault"
    }
    $resolvedVault = (Resolve-Path -LiteralPath $cleanVault).ProviderPath
    if ($resolvedVault -notmatch '^[A-Za-z]:\\$') { $resolvedVault = $resolvedVault.TrimEnd('\', '/') }
    $script:StatusVault = $resolvedVault
    Read-PreviousStatus -ExpectedVault (Get-NormalizedLocalPath -Path $resolvedVault)
    $git = Find-Git -ThrowIfMissing
    Push-Location -LiteralPath $resolvedVault
    $locationPushed = $true
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'never'
    try {
        $oldEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    } catch {
        # Redirected hosts may not have a console encoding.
    }

    $revParseResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'rev-parse', '--show-toplevel', '--git-dir')
    $revParseLines = if ($revParseResult.ExitCode -eq 0) { @($revParseResult.Output | ForEach-Object { if ($null -ne $_) { $_.ToString().Trim() } } | Where-Object { $_ }) } else { @() }
    if ($revParseLines.Count -lt 2) { throw "Git repository not found at: $resolvedVault" }
    $topLevel = $revParseLines[0]
    $normTop = Get-NormalizedLocalPath -Path $topLevel
    $normVault = Get-NormalizedLocalPath -Path $resolvedVault
    if (-not [string]::Equals($normTop, $normVault, [System.StringComparison]::OrdinalIgnoreCase)) {
        $expandedVault = Expand-ShortPathSegments -Path $normVault
        $expandedTop = Expand-ShortPathSegments -Path $normTop
        if (-not [string]::Equals($expandedTop, $expandedVault, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Vault path is not a Git repository root: $resolvedVault (enclosing root: $normTop)"
        }
    }
    $gitDirText = $revParseLines[1]
    $gitDir = if ([System.IO.Path]::IsPathRooted($gitDirText)) { $gitDirText } else { [System.IO.Path]::GetFullPath((Join-Path $resolvedVault $gitDirText)) }

    foreach ($stateFile in @('MERGE_HEAD', 'REBASE_HEAD', 'rebase-merge', 'rebase-apply', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'BISECT_LOG', 'index.lock')) {
        if (Test-Path -LiteralPath (Join-Path $gitDir $stateFile)) {
            $skipMessage = "Active Git state ($stateFile) detected. Resolve it manually before syncing."
            Write-SyncLog "SKIP: $skipMessage"
            Complete-Sync -Outcome Skipped -ErrorText $skipMessage
            return
        }
    }

    $statusResult = Invoke-GitCapture -GitExe $git -GitArgs @('-c', 'core.quotepath=false', 'status', '--porcelain=v2', '--branch')
    if ($statusResult.ExitCode -ne 0) { throw "git status failed: $(($statusResult.Output | Out-String).Trim())" }
    $headOid = ''
    $activeBranch = ''
    $upstreamBranch = ''
    $hasUpstreamAb = $false
    $aheadCount = 0
    $behindCount = 0
    $dirtyCount = 0
    $unmergedCount = 0
    foreach ($line in $statusResult.Output) {
        if ($null -eq $line) { continue }
        $textLine = $line.ToString()
        if ($textLine.StartsWith('# branch.oid ', [System.StringComparison]::Ordinal)) {
            $headOid = $textLine.Substring(13).Trim()
        } elseif ($textLine.StartsWith('# branch.head ', [System.StringComparison]::Ordinal)) {
            $activeBranch = $textLine.Substring(14).Trim()
        } elseif ($textLine.StartsWith('# branch.upstream ', [System.StringComparison]::Ordinal)) {
            $upstreamBranch = $textLine.Substring(18).Trim()
        } elseif ($textLine.StartsWith('# branch.ab ', [System.StringComparison]::Ordinal)) {
            $abText = $textLine.Substring(12).Trim()
            if ($abText -match '^\+(\d+)\s+-(\d+)$') {
                $aheadCount = [int]$Matches[1]
                $behindCount = [int]$Matches[2]
                $hasUpstreamAb = $true
            }
        } elseif (-not $textLine.StartsWith('# ', [System.StringComparison]::Ordinal)) {
            if ($textLine.StartsWith('u ', [System.StringComparison]::Ordinal)) { $unmergedCount++ }
            if ($textLine.Trim().Length -gt 0) { $dirtyCount++ }
        }
    }
    $script:StatusAhead = $aheadCount
    $script:StatusBehind = $behindCount
    $hasHead = ($headOid -and $headOid -ne '(initial)')
    $needsAheadRecheck = (-not $hasUpstreamAb) -or ($upstreamBranch -ne "$Remote/$activeBranch")
    if ($unmergedCount -gt 0) {
        $skipMessage = "Unmerged Git conflict(s) detected ($unmergedCount file(s)). Resolve them manually before syncing."
        Write-SyncLog "SKIP: $skipMessage"
        Complete-Sync -Outcome Skipped -ErrorText $skipMessage
        return
    }
    if (-not $activeBranch -or $activeBranch -eq '(detached)') {
        $skipMessage = 'Detached HEAD detected. Check out a branch before syncing.'
        Write-SyncLog "SKIP: $skipMessage"
        Complete-Sync -Outcome Skipped -ErrorText $skipMessage
        return
    }
    if ($activeBranch -ne $Branch) {
        Write-SyncLog "WARN: Active branch is '$activeBranch' (expected '$Branch'). Using '$activeBranch'."
        $Branch = $activeBranch
        $script:StatusBranch = $Branch
    }
    $targetRef = "$Remote/$Branch"
    $remoteTrackingRef = "refs/remotes/$targetRef"

    $pullOffline = $false
    $authFailureRegex = 'Authentication failed|Permission denied|could not read Username|could not read Password|Logon failed|Host key verification failed|Could not read from remote repository|terminal prompts disabled'

    if ($SyncStrategy -eq 'FastForwardOnly' -and $dirtyCount -eq 0 -and $hasHead) {
        $beforeHead = $headOid
        $pullResult = Invoke-GitCapture -GitExe $git -GitArgs @('pull', '--ff-only', '--', $Remote, $Branch)
        $pullDetail = ($pullResult.Output | ForEach-Object { $_.ToString() } | Out-String).Trim()
        if ($pullResult.ExitCode -eq 0) {
            if ($pullDetail -notmatch '^(?i:Already up to date\.)$') {
                $needsAheadRecheck = $true
                $afterResult = Invoke-GitCapture -GitExe $git -GitArgs @('rev-parse', 'HEAD')
                $afterHead = if ($afterResult.ExitCode -eq 0) { ($afterResult.Output | Out-String).Trim() } else { '' }
                if ($beforeHead -and $afterHead -and $beforeHead -ne $afterHead) {
                    Write-SyncLog "Pulled remote updates ($($beforeHead.Substring(0,7)) -> $($afterHead.Substring(0,7)))."
                }
            }
        } elseif ($pullDetail -match 'Not possible to fast-forward|divergent') {
            throw 'Fast-forward pull failed: local and remote branches diverged.'
        } elseif ($pullDetail -match "couldn't find remote ref|does not appear to be a git repository") {
            $pullOffline = $true
            Write-SyncLog "WARN: Fast-forward pull skipped (remote branch '$Remote/$Branch' not found yet)."
        } elseif ($pullDetail -match $authFailureRegex) {
            throw 'Fast-forward pull failed: authentication failed.'
        } else {
            $pullOffline = $true
            Write-SyncLog 'Skipped fast-forward pull (offline or unreachable); continuing.'
        }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $resolvedVault '.gitignore') -PathType Leaf)) {
        Write-SyncLog 'WARN: No .gitignore found in vault. Add one to avoid pushing plugin data.json, .env, or .trash/.'
    }
    $changed = @()
    if ($dirtyCount -gt 0) {
        $addResult = Invoke-GitCapture -GitExe $git -GitArgs @('add', '-A')
        if ($addResult.ExitCode -ne 0) { throw "git add -A failed: $(($addResult.Output | Out-String).Trim())" }
        $stagedSummary = Get-StagedChangeSummary -GitExe $git -Vault $resolvedVault
        $changed = @($stagedSummary.AllPaths.ToArray())
        if ($changed.Count -gt 0) {
            Assert-StagedSafety -GitExe $git -HasHead ([bool]$hasHead) -StagedEntries $stagedSummary.BlobEntries
            $stamp = Get-Date -Format 'dd-MM-yyyy HH:mm'
            if ($NoFilenames) {
                $commitMessage = "Vault sync $stamp ($($changed.Count) file(s))"
            } else {
                $names = @($changed | ForEach-Object { Split-Path -Path $_ -Leaf } | Select-Object -Unique)
                $shown = $names | Select-Object -First 4
                $summary = $shown -join ', '
                if ($names.Count -gt 4) { $summary += ", +$($names.Count - 4) more" }
                $commitMessage = "Vault sync $stamp - $summary"
            }
            $commitResult = Invoke-GitCapture -GitExe $git -GitArgs @('commit', '-m', $commitMessage)
            if ($commitResult.ExitCode -ne 0) { throw "git commit failed: $(($commitResult.Output | Out-String).Trim())" }
            $hasHead = $true
            $needsAheadRecheck = $true
        }
    }

    $localCommit = ''
    if ($hasHead -and $SyncStrategy -in @('Rebase', 'ConflictCopy')) {
        $headResult = Invoke-GitCapture -GitExe $git -GitArgs @('rev-parse', 'HEAD')
        if ($headResult.ExitCode -eq 0) { $localCommit = ($headResult.Output | Out-String).Trim() }
    }
    $didConflictCopy = $false
    if ($SyncStrategy -in @('Rebase', 'ConflictCopy') -and $hasHead) {
        $needsAheadRecheck = $true
        $pullResult = Invoke-GitCapture -GitExe $git -GitArgs @('pull', '--rebase', '--autostash', '--', $Remote, $Branch)
        if ($pullResult.ExitCode -ne 0) {
            $conflictPaths = @(Get-ConflictPaths -GitExe $git -Vault $resolvedVault)
            if ($conflictPaths.Count -gt 0) {
                $abortResult = Invoke-GitCapture -GitExe $git -GitArgs @('rebase', '--abort')
                if ($abortResult.ExitCode -ne 0) { throw 'Rebase conflicted and Git could not abort it cleanly.' }
                if ($SyncStrategy -eq 'Rebase') {
                    throw "Rebase conflict on $($conflictPaths -join ', '); rebase was aborted."
                }
                $mergeTarget = 'FETCH_HEAD'
                $fetchHeadCheck = Invoke-GitCapture -GitExe $git -GitArgs @('rev-parse', '--verify', '--quiet', 'FETCH_HEAD')
                if ($fetchHeadCheck.ExitCode -ne 0) {
                    $trackingCheck = Invoke-GitCapture -GitExe $git -GitArgs @('show-ref', '--verify', '--quiet', $remoteTrackingRef)
                    if ($trackingCheck.ExitCode -ne 0) {
                        throw "Remote tracking ref '$targetRef' is missing after the failed rebase."
                    }
                    $mergeTarget = $remoteTrackingRef
                }
                $mergeResult = Invoke-GitCapture -GitExe $git -GitArgs @('merge', '--no-commit', '--no-ff', $mergeTarget)
                $savedConflicts = New-Object 'System.Collections.Generic.List[object]'
                try {
                    if ($mergeResult.ExitCode -ne 0) {
                        $mergeConflictPaths = @(Get-ConflictPaths -GitExe $git -Vault $resolvedVault)
                        if ($mergeConflictPaths.Count -eq 0) {
                            throw "Conflict-copy merge failed: $(($mergeResult.Output | Out-String).Trim())"
                        }
                        foreach ($conflictPath in $mergeConflictPaths) {
                            $headBytes = Get-GitHeadBlobBytes -GitExe $git -Vault $resolvedVault -RelativePath $conflictPath
                            if ($null -ne $headBytes) {
                                $savedConflicts.Add([PSCustomObject]@{
                                    RelativePath = $conflictPath
                                    Bytes        = $headBytes
                                })
                            }
                            $inTheirs = Invoke-GitCapture -GitExe $git -GitArgs @('cat-file', '-e', "${mergeTarget}:$conflictPath")
                            if ($inTheirs.ExitCode -eq 0) {
                                $coRes = Invoke-GitCapture -GitExe $git -GitArgs @('checkout', $mergeTarget, '--', $conflictPath)
                                if ($coRes.ExitCode -ne 0) { throw "Could not checkout '$conflictPath' from '$mergeTarget'." }
                                $stageRes = Invoke-GitCapture -GitExe $git -GitArgs @('add', '--', $conflictPath)
                                if ($stageRes.ExitCode -ne 0) { throw "Could not stage resolved '$conflictPath'." }
                            } else {
                                $rmRes = Invoke-GitCapture -GitExe $git -GitArgs @('rm', '-q', '--', $conflictPath)
                                if ($rmRes.ExitCode -ne 0) { throw "Could not remove deleted conflict '$conflictPath'." }
                            }
                        }
                    }
                    if (Test-Path -LiteralPath (Join-Path $gitDir 'MERGE_HEAD')) {
                        $finishMerge = Invoke-GitCapture -GitExe $git -GitArgs @('commit', '--no-edit')
                        if ($finishMerge.ExitCode -ne 0) {
                            throw "Conflict-copy merge commit failed: $(($finishMerge.Output | Out-String).Trim())"
                        }
                    }
                } catch {
                    if (Test-Path -LiteralPath (Join-Path $gitDir 'MERGE_HEAD')) {
                        [void](Invoke-GitCapture -GitExe $git -GitArgs @('merge', '--abort'))
                    }
                    throw
                }
                $copyPaths = New-Object 'System.Collections.Generic.List[string]'
                foreach ($savedConflict in $savedConflicts) {
                    $copyPath = Get-ConflictCopyPath -Vault $resolvedVault -RelativePath $savedConflict.RelativePath
                    $copyParent = Split-Path -Path $copyPath -Parent
                    if ($copyParent -and -not (Test-Path -LiteralPath $copyParent -PathType Container)) {
                        [void][System.IO.Directory]::CreateDirectory($copyParent)
                    }
                    [System.IO.File]::WriteAllBytes($copyPath, [byte[]]$savedConflict.Bytes)
                    $copyPaths.Add($copyPath)
                }
                if ($copyPaths.Count -gt 0) {
                    $copyRelativePaths = @($copyPaths | ForEach-Object { $_.Substring($resolvedVault.Length).TrimStart('\', '/') })
                    $copyAdd = Invoke-GitCapture -GitExe $git -GitArgs (@('add', '--') + $copyRelativePaths)
                    if ($copyAdd.ExitCode -ne 0) { throw 'Could not stage generated conflict copies.' }
                    $copyCommit = Invoke-GitCapture -GitExe $git -GitArgs @('commit', '-m', "Vault sync conflict copies $((Get-Date).ToString('dd-MM-yyyy HH:mm'))")
                    if ($copyCommit.ExitCode -ne 0) { throw "Could not commit conflict copies: $(($copyCommit.Output | Out-String).Trim())" }
                }
                $didConflictCopy = $true
                Write-SyncLog "ConflictCopy: remote changes merged; preserved $($copyPaths.Count) local conflict copy/copies."
            } else {
                $rebaseState = (Test-Path -LiteralPath (Join-Path $gitDir 'REBASE_HEAD')) -or (Test-Path -LiteralPath (Join-Path $gitDir 'rebase-merge')) -or (Test-Path -LiteralPath (Join-Path $gitDir 'rebase-apply'))
                if ($rebaseState) {
                    [void](Invoke-GitCapture -GitExe $git -GitArgs @('rebase', '--abort'))
                }
                $detail = ($pullResult.Output | ForEach-Object { $_.ToString() } | Out-String).Trim()
                if ($detail -match "couldn't find remote ref|does not appear to be a git repository") {
                    $pullOffline = $true
                    Write-SyncLog "WARN: Rebase pull skipped (remote branch '$Remote/$Branch' not found yet)."
                } elseif ($detail -match $authFailureRegex) {
                    throw 'Rebase pull failed: authentication failed.'
                } else {
                    $pullOffline = $true
                    Write-SyncLog 'Skipped rebase pull (offline or unreachable); continuing.'
                }
            }
        } else {
            $afterResult = Invoke-GitCapture -GitExe $git -GitArgs @('rev-parse', 'HEAD')
            $afterHead = if ($afterResult.ExitCode -eq 0) { ($afterResult.Output | Out-String).Trim() } else { '' }
            if ($localCommit -and $afterHead -and $localCommit -ne $afterHead) {
                Write-SyncLog "Rebased local commits onto $targetRef."
            }
        }
    }

    if ($needsAheadRecheck) {
        $trackingResult = Invoke-GitCapture -GitExe $git -GitArgs @('show-ref', '--verify', '--quiet', $remoteTrackingRef)
        if ($trackingResult.ExitCode -eq 0) {
            $countResult = Invoke-GitCapture -GitExe $git -GitArgs @('rev-list', '--left-right', '--count', "HEAD...$remoteTrackingRef")
            $countText = ($countResult.Output | Out-String).Trim()
            if ($countResult.ExitCode -eq 0 -and $countText -match '^(\d+)\s+(\d+)$') {
                $script:StatusAhead = [int]$Matches[1]
                $script:StatusBehind = [int]$Matches[2]
            }
        } else {
            $aheadResult = Invoke-GitCapture -GitExe $git -GitArgs @('rev-list', '--count', 'HEAD')
            $aheadText = ($aheadResult.Output | Out-String).Trim()
            if ($aheadResult.ExitCode -eq 0 -and $aheadText -match '^\d+$') { $script:StatusAhead = [int]$aheadText }
        }
    }
    if ($script:StatusAhead -eq 0) {
        if ($pullOffline) {
            Write-SyncLog 'Remote unreachable during pull; local vault has no commits to push.'
            Complete-Sync -Outcome Skipped -ErrorText 'Remote unreachable during pull; local vault has no commits to push.'
            return
        }
        Write-SyncLog 'No vault changes to sync.'
        Complete-Sync -Outcome NoChanges
        return
    }
    $pushedCommits = $script:StatusAhead
    $pushResult = Invoke-GitCapture -GitExe $git -GitArgs @('push', '-u', '--', $Remote, $Branch)
    if ($pushResult.ExitCode -ne 0) {
        $pushDetail = ($pushResult.Output | ForEach-Object { $_.ToString() } | Out-String).Trim()
        throw "git push failed: $pushDetail"
    }
    $script:StatusAhead = 0
    $script:StatusBehind = 0
    $stamp = Get-Date -Format 'dd-MM-yyyy HH:mm'
    Write-SyncLog "Synced vault to GitHub ($stamp, $pushedCommits commit(s) pushed)."
    if ($didConflictCopy) {
        Complete-Sync -Outcome ConflictCopy -NotificationMessage 'Remote edits were merged. Local conflict copies were saved in the vault.'
    } else {
        Complete-Sync -Outcome Success
    }
} catch {
    $message = $_.Exception.Message
    if (-not $script:StatusWritten) {
        $reason = $message
        if ($message -match 'git push failed') { $reason = 'Git push failed' }
        elseif ($message -match 'git commit failed') { $reason = 'Git commit failed' }
        elseif ($message -match 'Rebase conflict') { $reason = 'Rebase conflict' }
        elseif ($message -match 'Safety gate') { $reason = 'Safety gate blocked' }
        Write-SyncLog "ERROR: $message"
        try {
            Complete-Sync -Outcome Failed -ErrorText $message -ErrorReason $reason -NotificationMessage $reason
        } catch {
            Write-SyncLog "ERROR: Could not write sync status: $($_.Exception.Message)"
        }
    }
    throw
} finally {
    if ($locationPushed) { Pop-Location }
    if ($gitPromptWasSet) { $env:GIT_TERMINAL_PROMPT = $oldGitPrompt } else { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue }
    if ($gcmWasSet) { $env:GCM_INTERACTIVE = $oldGcm } else { Remove-Item Env:GCM_INTERACTIVE -ErrorAction SilentlyContinue }
    if ($null -ne $oldEncoding) {
        try { [Console]::OutputEncoding = $oldEncoding } catch {}
    }
}
