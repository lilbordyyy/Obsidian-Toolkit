param(
    [Parameter(Mandatory = $true)]
    [string]$VaultPath,
    [string]$BackupDir = '',
    [string]$IndexFile = '',
    [ValidateRange(1, 1000000)]
    [int]$MaxIndexLines = 50,
    [ValidateRange(0, 1048576)]
    [int]$MaxFileSizeMB = 10,
    [switch]$SkipLinks,
    [switch]$SkipOrphans,
    [string[]]$TaskNames = @(),
    [string[]]$RequiredFiles = @(),
    [string]$Branch = 'main',
    [string]$Remote = 'origin'
)

$ErrorActionPreference = 'Continue'
$fails = 0
$warns = 0

function Find-Git {
    $candidates = @(
        'C:\Program Files\Git\cmd\git.exe',
        'C:\Program Files (x86)\Git\cmd\git.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$script:JsonDocType = 'System.Text.Json.JsonDocument' -as [type]
if ($null -eq $script:JsonDocType) {
    $script:JsonDocType = 'System.Text.Json.JsonDocument, System.Text.Json' -as [type]
}

function Test-JsonText {
    param([string]$RawText)
    if ([string]::IsNullOrWhiteSpace($RawText)) { return $false }
    $jsonDocType = $script:JsonDocType
    if ($null -ne $jsonDocType) {
        $doc = $null
        try {
            $doc = $jsonDocType::Parse($RawText)
            return $true
        } catch {
            return $false
        } finally {
            if ($null -ne $doc) { $doc.Dispose() }
        }
    }
    try {
        ConvertFrom-Json -InputObject $RawText -ErrorAction Stop | Out-Null
        return $true
    } catch {
        # Fallback for Windows PowerShell 5.1 default 2 MB limit and case-differing keys
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
            $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
            $serializer.MaxJsonLength = [int]::MaxValue
            $null = $serializer.DeserializeObject($RawText)
            return $true
        } catch {
            return $false
        }
    }
}

if ($Branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Branch -match '\.\.' -or $Branch.EndsWith('.') -or $Branch.EndsWith('/')) {
    Write-Host "[FAIL] Invalid branch name '$Branch'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
    exit 1
}
if ($Remote -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Remote -match '\.\.' -or $Remote.EndsWith('.') -or $Remote.EndsWith('/')) {
    Write-Host "[FAIL] Invalid remote name '$Remote'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
    exit 1
}

$cleanVault = $VaultPath.Trim().Trim('"', "'")
if ($cleanVault -match '^[A-Za-z]:[/\\]*$') {
    $cleanVault = $cleanVault.Substring(0, 2) + '\'
} else {
    $cleanVault = $cleanVault.TrimEnd('\', '/')
}
if ($BackupDir) {
    $BackupDir = $BackupDir.Trim().Trim('"', "'")
}
if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
    Write-Host "[FAIL] Vault path not found: $cleanVault"
    exit 1
}

$vaultRoot = (Resolve-Path -LiteralPath $cleanVault).ProviderPath
if ($vaultRoot -notmatch '^[A-Za-z]:\\$') { $vaultRoot = $vaultRoot.TrimEnd('\', '/') }
$rootPrefixLen = if ($vaultRoot.EndsWith('\')) { $vaultRoot.Length } else { $vaultRoot.Length + 1 }

Write-Host "=== Vault Health Check ($(Get-Date -Format 'dd-MM-yyyy HH:mm')) ==="

# Single pruned directory walk (never descends into .git or .trash)
$limitBytes = [int64]$MaxFileSizeMB * 1MB
$obsidianJsonFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$allVaultFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$mdFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$largeFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'

$dirStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
$obsStack = New-Object 'System.Collections.Generic.Stack[bool]'
$depthStack = New-Object 'System.Collections.Generic.Stack[int]'
$dirStack.Push((New-Object System.IO.DirectoryInfo $vaultRoot))
$obsStack.Push($false)
$depthStack.Push(0)

while ($dirStack.Count -gt 0) {
    $curDir = $dirStack.Pop()
    $inObsidian = $obsStack.Pop()
    $curDepth = $depthStack.Pop()
    $isRoot = ($curDepth -eq 0)
    try {
        foreach ($f in $curDir.EnumerateFiles()) {
            if ($f.Length -gt $limitBytes) {
                $largeFiles.Add($f)
            }
            if ($inObsidian) {
                if ($f.Extension -ieq '.json') {
                    $obsidianJsonFiles.Add($f)
                }
            } else {
                $allVaultFiles.Add($f)
                if ($f.Extension -ieq '.md') {
                    $mdFiles.Add($f)
                }
            }
        }
    } catch {
        # Skip unreadable directories/files
    }
    if ($curDepth -ge 64) {
        continue
    }
    try {
        foreach ($sub in $curDir.EnumerateDirectories()) {
            if ($sub.Name -ieq '.git' -or $sub.Name -ieq '.trash') {
                continue
            }
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $linkType = (Get-Item -LiteralPath $sub.FullName -Force -ErrorAction SilentlyContinue).LinkType
                if ($linkType -eq 'SymbolicLink' -or $linkType -eq 'Junction') {
                    continue
                }
            }
            $dirStack.Push($sub)
            $obsStack.Push(($inObsidian -or ($isRoot -and $sub.Name -ieq '.obsidian')))
            $depthStack.Push($curDepth + 1)
        }
    } catch {
        # Skip unreadable directories
    }
}

# 1. Obsidian JSON validity
$obsidianDir = Join-Path $vaultRoot '.obsidian'
if (Test-Path -LiteralPath $obsidianDir -PathType Container) {
    $badJson = New-Object 'System.Collections.Generic.List[string]'
    foreach ($jf in $obsidianJsonFiles) {
        $raw = $null
        try {
            $raw = [System.IO.File]::ReadAllText($jf.FullName, [System.Text.Encoding]::UTF8)
        } catch {
            $raw = $null
        }
        if ($null -eq $raw -or -not (Test-JsonText -RawText $raw)) {
            $badJson.Add($jf.FullName.Substring($rootPrefixLen))
        }
    }
    if ($badJson.Count -eq 0) {
        Write-Host "[PASS] Obsidian JSONs valid: $($obsidianJsonFiles.Count)/$($obsidianJsonFiles.Count)"
    } else {
        $fails++
        Write-Host "[FAIL] Invalid Obsidian JSONs: $($badJson -join ', ')"
    }
} else {
    Write-Host '[SKIP] No .obsidian folder found'
}

# 2. Broken [[wikilinks]] & 3. Orphan notes
if (-not $SkipLinks -or -not $SkipOrphans) {
    $ordIgnore = [System.StringComparer]::OrdinalIgnoreCase
    $validTargets = [System.Collections.Generic.HashSet[string]]::new($ordIgnore)
    $exactVaultTargets = [System.Collections.Generic.HashSet[string]]::new($ordIgnore)
    $incoming = [System.Collections.Generic.Dictionary[string, int]]::new($ordIgnore)
    $noteMeta = [System.Collections.Generic.List[object]]::new($mdFiles.Count)
    $baseToKeys = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new($ordIgnore)
    $suffixToKeys = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new($ordIgnore)
    $buildOrphanIndex = (-not $SkipOrphans)

    foreach ($vf in $allVaultFiles) {
        $relPath = $vf.FullName.Substring($rootPrefixLen).Replace('\', '/')
        [void]$validTargets.Add($relPath)
        [void]$exactVaultTargets.Add($relPath)
        [void]$validTargets.Add($vf.Name)

        if ($vf.Extension -ieq '.md') {
            $relNoExt = $relPath.Substring(0, $relPath.Length - 3)
            $relNoExtKey = $relNoExt.ToLowerInvariant()
            $baseName = $vf.BaseName
            $lastSlash = $relPath.LastIndexOf('/')
            $parentParts = if ($lastSlash -gt 0) { $relPath.Substring(0, $lastSlash).Split('/') } else { @() }
            [void]$validTargets.Add($relNoExt)
            [void]$exactVaultTargets.Add($relNoExt)
            [void]$validTargets.Add($baseName)
            $incoming[$relNoExtKey] = 0
            $noteMeta.Add([PSCustomObject]@{
                File        = $vf
                RelPath     = $relPath
                RelNoExt    = $relNoExtKey
                ParentParts = $parentParts
            })

            if ($buildOrphanIndex) {
                $baseList = $null
                if (-not $baseToKeys.TryGetValue($baseName, [ref]$baseList)) {
                    $baseList = [System.Collections.Generic.List[string]]::new()
                    $baseToKeys[$baseName] = $baseList
                }
                $baseList.Add($relNoExtKey)

                $slashIdx = $relNoExt.IndexOf('/')
                while ($slashIdx -ge 0) {
                    $suffixNoExt = $relNoExt.Substring($slashIdx + 1)
                    [void]$validTargets.Add($suffixNoExt)
                    [void]$validTargets.Add($suffixNoExt + '.md')
                    $sufList = $null
                    if (-not $suffixToKeys.TryGetValue($suffixNoExt, [ref]$sufList)) {
                        $sufList = [System.Collections.Generic.List[string]]::new()
                        $suffixToKeys[$suffixNoExt] = $sufList
                    }
                    $sufList.Add($relNoExtKey)
                    $slashIdx = $relNoExt.IndexOf('/', $slashIdx + 1)
                }
            } else {
                $slashIdx = $relNoExt.IndexOf('/')
                while ($slashIdx -ge 0) {
                    $suffixNoExt = $relNoExt.Substring($slashIdx + 1)
                    [void]$validTargets.Add($suffixNoExt)
                    [void]$validTargets.Add($suffixNoExt + '.md')
                    $slashIdx = $relNoExt.IndexOf('/', $slashIdx + 1)
                }
            }
        } else {
            $slashIdx = $relPath.IndexOf('/')
            while ($slashIdx -ge 0) {
                [void]$validTargets.Add($relPath.Substring($slashIdx + 1))
                $slashIdx = $relPath.IndexOf('/', $slashIdx + 1)
            }
        }
    }

    $checkedLinks = 0
    $brokenLinks = New-Object 'System.Collections.Generic.List[string]'
    $rxOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled
    $rxFencedBacktick = New-Object System.Text.RegularExpressions.Regex '(?ms)^[ \t>]*(`{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$', $rxOpts
    $rxFencedTilde = New-Object System.Text.RegularExpressions.Regex '(?ms)^[ \t>]*(~{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$', $rxOpts
    $rxObsidianComment = New-Object System.Text.RegularExpressions.Regex '(?s)%%.*?%%', $rxOpts
    $rxHtmlComment = New-Object System.Text.RegularExpressions.Regex '(?s)<!--.*?-->', $rxOpts
    $rxInlineMulti = New-Object System.Text.RegularExpressions.Regex '(`{2,})[\s\S]*?\1', $rxOpts
    $rxInlineSingle = New-Object System.Text.RegularExpressions.Regex '`[^`\r\n]*`', $rxOpts
    $rxLink = New-Object System.Text.RegularExpressions.Regex '\[\[([^\]\r\n]+)\]\]', $rxOpts
    $ord = [System.StringComparison]::Ordinal

    foreach ($n in $noteMeta) {
        $rawText = $null
        try {
            $rawText = [System.IO.File]::ReadAllText($n.File.FullName, [System.Text.Encoding]::UTF8)
        } catch {
            continue
        }
        if ([string]::IsNullOrEmpty($rawText) -or $rawText.IndexOf('[[', $ord) -lt 0) { continue }

        $cleaned = $rawText
        if ($cleaned.IndexOf('```', $ord) -ge 0) { $cleaned = $rxFencedBacktick.Replace($cleaned, '') }
        if ($cleaned.IndexOf('~~~', $ord) -ge 0) { $cleaned = $rxFencedTilde.Replace($cleaned, '') }
        if ($cleaned.IndexOf('%%', $ord) -ge 0) { $cleaned = $rxObsidianComment.Replace($cleaned, '') }
        if ($cleaned.IndexOf('<!--', $ord) -ge 0) { $cleaned = $rxHtmlComment.Replace($cleaned, '') }
        if ($cleaned.IndexOf('``', $ord) -ge 0) { $cleaned = $rxInlineMulti.Replace($cleaned, '') }
        if ($cleaned.IndexOf('`', $ord) -ge 0) { $cleaned = $rxInlineSingle.Replace($cleaned, '') }

        foreach ($m in $rxLink.Matches($cleaned)) {
            $rawLink = $m.Groups[1].Value.Trim()
            # Handle escaped pipes inside Markdown tables ([[Note\|Alias]])
            $target = $rawLink
            $pipeIdx = $target.IndexOf('|')
            if ($pipeIdx -ge 0) {
                $target = $target.Substring(0, $pipeIdx).TrimEnd('\')
            }
            $hashIdx = $target.IndexOf('#')
            if ($hashIdx -ge 0) {
                $target = $target.Substring(0, $hashIdx)
            }
            $target = $target.Trim().Replace('\', '/')
            if ($target.Length -eq 0) { continue }
            if ($target.StartsWith('http://', [System.StringComparison]::OrdinalIgnoreCase) -or $target.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $openBrace = $target.IndexOf('{{', $ord)
            if ($openBrace -ge 0 -and $target.IndexOf('}}', $openBrace + 2, $ord) -ge 0) { continue }
            $openTemplater = $target.IndexOf('<%', $ord)
            if ($openTemplater -ge 0 -and $target.IndexOf('%>', $openTemplater + 2, $ord) -ge 0) { continue }

            $isRelative = ($target -eq '.') -or ($target -eq '..') -or
                $target.StartsWith('./', $ord) -or $target.StartsWith('../', $ord) -or
                ($target.IndexOf('/./', $ord) -ge 0) -or ($target.IndexOf('/../', $ord) -ge 0) -or
                $target.EndsWith('/.', $ord) -or $target.EndsWith('/..', $ord)

            if ($isRelative) {
                $checkedLinks++
                $resolvedTarget = $null
                if (-not $target.EndsWith('/', $ord)) {
                    $parts = New-Object 'System.Collections.Generic.List[string]'
                    if (-not $target.StartsWith('/', $ord)) {
                        foreach ($pp in $n.ParentParts) {
                            $parts.Add($pp)
                        }
                    }
                    $escapedRoot = $false
                    foreach ($seg in $target.Split('/')) {
                        if ($seg.Length -eq 0 -or $seg -eq '.') {
                            continue
                        }
                        if ($seg -eq '..') {
                            if ($parts.Count -eq 0) {
                                $escapedRoot = $true
                                break
                            }
                            $parts.RemoveAt($parts.Count - 1)
                        } else {
                            $parts.Add($seg)
                        }
                    }
                    if (-not $escapedRoot -and $parts.Count -gt 0) {
                        $resolvedTarget = [string]::Join('/', $parts.ToArray())
                    }
                }

                $exists = ($null -ne $resolvedTarget) -and $exactVaultTargets.Contains($resolvedTarget)
                if (-not $exists) {
                    $brokenLinks.Add("$($n.RelPath) -> [[$rawLink]]")
                } elseif (-not $SkipOrphans) {
                    $targetLower = $resolvedTarget.ToLowerInvariant()
                    $targetNoExt = if ($targetLower.EndsWith('.md')) {
                        $targetLower.Substring(0, $targetLower.Length - 3)
                    } else { $targetLower }
                    if ($incoming.ContainsKey($targetNoExt) -and $targetNoExt -ne $n.RelNoExt) {
                        $incoming[$targetNoExt]++
                    }
                }
                continue
            }

            $target = $target.TrimStart('/')
            if ($target.Length -eq 0) { continue }

            $checkedLinks++
            $targetLower = $target.ToLowerInvariant()
            $targetNoExt = if ($targetLower.EndsWith('.md')) {
                $targetLower.Substring(0, $targetLower.Length - 3)
            } else { $targetLower }

            $exists = $validTargets.Contains($target)
            if (-not $exists) {
                $brokenLinks.Add("$($n.RelPath) -> [[$rawLink]]")
            } elseif (-not $SkipOrphans) {
                if ($incoming.ContainsKey($targetNoExt)) {
                    if ($targetNoExt -ne $n.RelNoExt) { $incoming[$targetNoExt]++ }
                } elseif ($suffixToKeys.ContainsKey($targetNoExt)) {
                    foreach ($k in $suffixToKeys[$targetNoExt]) {
                        if ($k -ne $n.RelNoExt) { $incoming[$k]++ }
                    }
                } elseif ($baseToKeys.ContainsKey($targetNoExt)) {
                    foreach ($k in $baseToKeys[$targetNoExt]) {
                        if ($k -ne $n.RelNoExt) { $incoming[$k]++ }
                    }
                }
            }
        }
    }

    if (-not $SkipLinks) {
        if ($brokenLinks.Count -eq 0) {
            Write-Host "[PASS] Wikilinks: $checkedLinks checked, 0 broken"
        } else {
            $warns++
            $sample = ($brokenLinks | Select-Object -First 5) -join ', '
            $extra = if ($brokenLinks.Count -gt 5) { ", +$($brokenLinks.Count - 5) more" } else { '' }
            Write-Host "[WARN] Broken wikilinks: $($brokenLinks.Count) ($sample$extra)"
        }
    }

    if (-not $SkipOrphans) {
        $excludeRoot = @('readme.md', 'index.md', 'home.md')
        if ($IndexFile) {
            $normIdx = ($IndexFile.Replace('\', '/') -replace '^(\./)+', '').TrimStart('/').ToLowerInvariant()
            if (-not $normIdx.EndsWith('.md')) { $normIdx += '.md' }
            $excludeRoot += $normIdx
        }
        $orphans = New-Object 'System.Collections.Generic.List[string]'
        foreach ($n in $noteMeta) {
            if ($excludeRoot -contains $n.RelPath.ToLowerInvariant()) { continue }
            if ($incoming[$n.RelNoExt] -eq 0) {
                $orphans.Add($n.RelPath)
            }
        }
        if ($orphans.Count -eq 0) {
            Write-Host '[PASS] Orphan notes: 0'
        } else {
            $sample = ($orphans | Select-Object -First 5) -join ', '
            $extra = if ($orphans.Count -gt 5) { ", +$($orphans.Count - 5) more" } else { '' }
            Write-Host "[INFO] Orphan notes: $($orphans.Count) ($sample$extra)"
        }
    }
}

# 4. Large files (>$MaxFileSizeMB MB, excluding .git and .trash)
if ($largeFiles.Count -eq 0) {
    Write-Host "[PASS] Large files (>$MaxFileSizeMB MB): 0"
} else {
    $warns++
    $sample = ($largeFiles | Select-Object -First 5 | ForEach-Object {
        "$($_.Name) ($([math]::Round($_.Length / 1MB, 1)) MB)"
    }) -join ', '
    $extra = if ($largeFiles.Count -gt 5) { ", +$($largeFiles.Count - 5) more" } else { '' }
    Write-Host "[WARN] Large files (>$MaxFileSizeMB MB): $($largeFiles.Count) ($sample$extra)"
}

# 5. Optional index line count
if ($IndexFile) {
    $normIdxPath = ($IndexFile.Replace('\', '/') -replace '^(\./)+', '').TrimStart('/')
    if (-not $normIdxPath.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) { $normIdxPath += '.md' }
    $idxPath = Join-Path $vaultRoot $normIdxPath
    if (Test-Path -LiteralPath $idxPath -PathType Leaf) {
        $lines = [System.IO.File]::ReadAllLines($idxPath, [System.Text.Encoding]::UTF8).Length
        $status = if ($lines -lt $MaxIndexLines) { 'PASS' } else { $fails++; 'FAIL' }
        Write-Host "[$status] $normIdxPath lines: $lines (cap <$MaxIndexLines)"
    } else {
        $fails++
        Write-Host "[FAIL] $normIdxPath missing"
    }
}

# 6. Optional Scheduled Tasks (exact name match, root folder; Schedule.Service COM)
if ($TaskNames.Count -gt 0) {
    $schedFolder = $null
    try {
        $sched = New-Object -ComObject Schedule.Service
        $sched.Connect()
        $schedFolder = $sched.GetFolder('\')
    } catch {
        $schedFolder = $null
    }
    $stateNames = @{
        0 = 'Unknown'
        1 = 'Disabled'
        2 = 'Queued'
        3 = 'Ready'
        4 = 'Running'
    }
    foreach ($tn in $TaskNames) {
        $t = $null
        if ($null -ne $schedFolder) {
            try {
                $t = $schedFolder.GetTask($tn)
            } catch {
                $t = $null
            }
        }
        if ($null -ne $t) {
            $stateInt = [int]$t.State
            $stateText = if ($stateNames.ContainsKey($stateInt)) { $stateNames[$stateInt] } else { $stateInt.ToString() }
            $lastResult = $null
            try {
                $lastResult = [int64]$t.LastTaskResult
            } catch {
                $lastResult = $null
            }
            $nextRun = $t.NextRunTime
            if ($stateText -eq 'Disabled') {
                $warns++
                Write-Host "[WARN] Task $tn : State=Disabled"
            } elseif ($stateText -eq 'Running') {
                Write-Host "[INFO] Task $tn : State=Running, Next=$nextRun"
            } elseif ($null -ne $lastResult -and $lastResult -eq 267011) {
                Write-Host "[INFO] Task $tn : State=$stateText, has not run yet, Next=$nextRun"
            } elseif ($stateText -eq 'Ready' -and $null -ne $lastResult -and $lastResult -eq 0) {
                Write-Host "[PASS] Task $tn : State=$stateText, LastResult=0, Next=$nextRun"
            } else {
                $warns++
                $lrText = if ($null -ne $lastResult) { $lastResult } else { 'unknown' }
                Write-Host "[WARN] Task $tn : State=$stateText, LastResult=$lrText, Next=$nextRun"
            }
        } else {
            $fails++
            Write-Host "[FAIL] Task $tn missing"
        }
    }
}

# 7. Optional Latest Backup ZIP age
if ($BackupDir) {
    if (Test-Path -LiteralPath $BackupDir -PathType Container) {
        $latest = Get-ChildItem -LiteralPath $BackupDir -Filter '*.zip' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) {
            $ageH = [math]::Round(((Get-Date) - $latest.LastWriteTime).TotalHours, 1)
            $status = if ($ageH -le 36) { 'PASS' } else { $warns++; 'WARN' }
            Write-Host "[$status] Latest backup ZIP: $($latest.Name) ($([math]::Round($latest.Length / 1KB, 1)) KB, ${ageH}h old)"
        } else {
            $fails++
            Write-Host "[FAIL] No ZIP backup found in $BackupDir"
        }
    } else {
        $fails++
        Write-Host "[FAIL] Backup directory not reachable: $BackupDir"
    }
}

# 8. Optional Required files
if ($RequiredFiles.Count -gt 0) {
    $missing = New-Object 'System.Collections.Generic.List[string]'
    foreach ($rel in $RequiredFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $vaultRoot $rel))) { $missing.Add($rel) }
    }
    if ($missing.Count -eq 0) {
        Write-Host "[PASS] Required files: $($RequiredFiles.Count)/$($RequiredFiles.Count) present"
    } else {
        $fails++
        Write-Host "[FAIL] Missing required files: $($missing -join ', ')"
    }
}

# 9. Git branch, dirty tree, and remote sync
if (Test-Path -LiteralPath (Join-Path $vaultRoot '.git')) {
    $git = Find-Git
    if (-not $git) {
        Write-Host '[WARN] Git repository detected, but git executable was not found'
        $warns++
    } else {
        Push-Location -LiteralPath $vaultRoot
        try {
            $statusOut = & $git status --porcelain=v2 --branch 2>&1
            $statusExit = $LASTEXITCODE
            $curBranch = ''
            $upstream = ''
            $abRaw = ''
            $abExit = 1
            $dirtyCount = 0

            if ($statusExit -eq 0) {
                $targetRef = "$Remote/$Branch"
                foreach ($line in $statusOut) {
                    $s = if ($null -ne $line) { $line.ToString() } else { '' }
                    if (-not $s) { continue }
                    if ($s.StartsWith('# branch.head ', [System.StringComparison]::Ordinal)) {
                        $curBranch = $s.Substring(14).Trim()
                    } elseif ($s.StartsWith('# branch.upstream ', [System.StringComparison]::Ordinal)) {
                        $upstream = $s.Substring(18).Trim()
                    } elseif ($s.StartsWith('# branch.ab ', [System.StringComparison]::Ordinal)) {
                        $abLine = $s.Substring(12).Trim()
                        if ($abLine -match '^\+(\d+)\s+-(\d+)$') {
                            $abRaw = "$($Matches[1]) $($Matches[2])"
                        }
                    } elseif (-not $s.StartsWith('# ', [System.StringComparison]::Ordinal)) {
                        if ($s.Trim()) { $dirtyCount++ }
                    }
                }
                if (-not $curBranch -or $curBranch -eq '(detached)') { $curBranch = '(detached)' }
                if ($upstream -eq $targetRef -and $abRaw) {
                    $abExit = 0
                } else {
                    $abRaw = (& $git rev-list --left-right --count "HEAD...$targetRef" 2>$null | Out-String).Trim()
                    $abExit = $LASTEXITCODE
                }
            } else {
                $errJoined = (($statusOut | ForEach-Object { $_.ToString() }) -join ' ').Trim()
                if ($errJoined -match 'not a git repository') {
                    $statusOut = @('Folder contains .git, but is not a valid Git working tree.')
                }
            }
        } finally {
            Pop-Location
        }
        if ($statusExit -ne 0) {
            $warns++
            $errMsg = (($statusOut | ForEach-Object { $_.ToString() }) -join ' ').Trim()
            Write-Host "[WARN] Git status failed: $errMsg"
        } else {
            $abText = if ($abExit -eq 0 -and $abRaw -match '^(\d+)\s+(\d+)$') {
                "ahead $($Matches[1]) / behind $($Matches[2])"
            } else {
                'no upstream'
            }
            $bStatus = if ($curBranch -eq $Branch) { 'PASS' } else { $warns++; 'WARN' }
            Write-Host "[$bStatus] Git branch: $curBranch | Uncommitted: $dirtyCount | vs $Remote/$Branch : $abText"
        }
    }
} else {
    Write-Host '[INFO] Git: not a Git repository'
}

if ($fails -eq 0) {
    Write-Host "=== OVERALL: PASS (0 fails, $warns warning(s)) ==="
    exit 0
} else {
    Write-Host "=== OVERALL: ATTENTION ($fails fail(s), $warns warning(s)) ==="
    exit 1
}
