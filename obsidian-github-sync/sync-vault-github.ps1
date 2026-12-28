param(
    [Parameter(Mandatory = $true)]
    [string]$VaultPath,
    [string]$Branch = 'main',
    [string]$Remote = 'origin',
    [switch]$NoFilenames,
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\sync.log')
)

$ErrorActionPreference = 'Stop'

function Write-SyncLog {
    param([string]$Message)
    $line = "[$(Get-Date -Format 'dd-MM-yyyy HH:mm:ss')] $Message"
    Write-Output $line
    if ($LogPath) {
        try {
            $logDir = Split-Path -Path $LogPath -Parent
            if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
                New-Item -ItemType Directory -Force -Path $logDir | Out-Null
            }
            if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
                $info = Get-Item -LiteralPath $LogPath
                if ($info.Length -gt 1MB) {
                    $tail = @(Get-Content -LiteralPath $LogPath -Tail 500 -Encoding UTF8)
                    $tmpLog = "$LogPath.tmp.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
                    [System.IO.File]::WriteAllLines($tmpLog, [string[]]$tail, (New-Object System.Text.UTF8Encoding($false)))
                    Move-Item -LiteralPath $tmpLog -Destination $LogPath -Force
                }
            }
            [System.IO.File]::AppendAllText($LogPath, ($line + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            # Do not fail sync if logging cannot write
        }
    }
}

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
    throw 'Git not found. Install Git for Windows from https://git-scm.com/download/win'
}

function Invoke-GitCapture {
    param([string]$GitExe, [string[]]$GitArgs)
    $prevErr = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $GitExe @GitArgs 2>&1
        return [PSCustomObject]@{
            ExitCode = $LASTEXITCODE
            Output   = $output
        }
    } finally {
        $ErrorActionPreference = $prevErr
    }
}

function Get-NormalizedLocalPath {
    param([string]$Path)
    $cleaned = $Path.Trim().Replace('/', '\')
    if ($cleaned -match '^[A-Za-z]:\\*$') {
        return ($cleaned.Substring(0, 2) + '\')
    }
    $norm = [System.IO.Path]::GetFullPath($cleaned)
    if ($norm -notmatch '^[A-Za-z]:\\$') {
        $norm = $norm.TrimEnd('\', '/')
    }
    return $norm
}

function Expand-ShortPathSegments {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.IndexOf('~') -lt 0) { return $Path }
    try {
        $di = New-Object System.IO.DirectoryInfo $Path
        $parts = New-Object 'System.Collections.Generic.Stack[string]'
        $cur = $di
        while ($null -ne $cur.Parent) {
            $parts.Push($cur.Name)
            $cur = $cur.Parent
        }
        $built = $cur.FullName
        while ($parts.Count -gt 0) {
            $seg = $parts.Pop()
            if ($seg.IndexOf('~') -ge 0 -and $seg.IndexOfAny([char[]]@('*', '?')) -lt 0) {
                $found = [System.IO.Directory]::GetDirectories($built, $seg)
                if ($found.Length -eq 1) {
                    $built = $found[0]
                    continue
                }
            }
            $built = Join-Path $built $seg
        }
        return (Get-NormalizedLocalPath -Path $built)
    } catch {
        return $Path
    }
}

if ($Branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Branch -match '\.\.' -or $Branch.EndsWith('.') -or $Branch.EndsWith('/')) {
    Write-SyncLog "ERROR: Invalid branch name '$Branch'."
    throw "Invalid branch name '$Branch'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
}
if ($Remote -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Remote -match '\.\.' -or $Remote.EndsWith('.') -or $Remote.EndsWith('/')) {
    Write-SyncLog "ERROR: Invalid remote name '$Remote'."
    throw "Invalid remote name '$Remote'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
}

$git = Find-Git

$cleanVault = $VaultPath.Trim().Trim('"', "'")
if ($cleanVault -match '^[A-Za-z]:[/\\]*$') {
    $cleanVault = $cleanVault.Substring(0, 2) + '\'
} else {
    $cleanVault = $cleanVault.TrimEnd('\', '/')
}
if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
    Write-SyncLog "ERROR: Vault folder not found: $cleanVault"
    throw "Vault folder not found: $cleanVault"
}

$resolvedVault = (Resolve-Path -LiteralPath $cleanVault).ProviderPath
if ($resolvedVault -notmatch '^[A-Za-z]:\\$') { $resolvedVault = $resolvedVault.TrimEnd('\', '/') }

$prevRevParseEnc = $null
try {
    try {
        $prevRevParseEnc = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    } catch {
        # Headless/redirected hosts may not expose a console handle
    }

    $topLevelRes = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'rev-parse', '--show-toplevel')
    if ($topLevelRes.ExitCode -ne 0) {
        Write-SyncLog "ERROR: Git repository not found at: $resolvedVault"
        throw "Git repository not found at: $resolvedVault"
    }
    $rawTopLevel = ($topLevelRes.Output | Out-String).Trim()
    if (-not $rawTopLevel) {
        Write-SyncLog "ERROR: Git repository not found at: $resolvedVault"
        throw "Git repository not found at: $resolvedVault"
    }
    $normVault = Get-NormalizedLocalPath -Path $resolvedVault
    $normTopLevel = Get-NormalizedLocalPath -Path $rawTopLevel
    if (-not [string]::Equals($normTopLevel, $normVault, [System.StringComparison]::OrdinalIgnoreCase)) {
        $expandedVault = Expand-ShortPathSegments -Path $normVault
        $expandedTop = Expand-ShortPathSegments -Path $normTopLevel
        if (-not [string]::Equals($expandedTop, $expandedVault, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-SyncLog "ERROR: Vault path is not a Git repository root: $resolvedVault (enclosing root: $normTopLevel)"
            throw "Vault path is not a Git repository root: $resolvedVault (enclosing root: $normTopLevel)"
        }
    }

    $gitDirRes = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'rev-parse', '--git-dir')
    if ($gitDirRes.ExitCode -ne 0) {
        Write-SyncLog "ERROR: Git repository not found at: $resolvedVault"
        throw "Git repository not found at: $resolvedVault"
    }
    $rawGitDir = ($gitDirRes.Output | Out-String).Trim()
} finally {
    if ($null -ne $prevRevParseEnc) {
        try { [Console]::OutputEncoding = $prevRevParseEnc } catch {}
    }
}
$gitDir = if ([System.IO.Path]::IsPathRooted($rawGitDir)) {
    $rawGitDir
} else {
    [System.IO.Path]::GetFullPath((Join-Path $resolvedVault $rawGitDir))
}

# Abort safely if a merge, rebase, revert, bisect, or lock file is active
foreach ($stateFile in @('MERGE_HEAD', 'REBASE_HEAD', 'rebase-merge', 'rebase-apply', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'BISECT_LOG', 'index.lock')) {
    if (Test-Path -LiteralPath (Join-Path $gitDir $stateFile)) {
        Write-SyncLog "SKIP: Active Git state ($stateFile) detected. Resolve it manually before syncing."
        return
    }
}

$prevGitPromptSet = Test-Path Env:GIT_TERMINAL_PROMPT
$prevGitPromptVal = $env:GIT_TERMINAL_PROMPT
$env:GIT_TERMINAL_PROMPT = '0'
$prevGcmInteractiveSet = Test-Path Env:GCM_INTERACTIVE
$prevGcmInteractiveVal = $env:GCM_INTERACTIVE
$env:GCM_INTERACTIVE = 'never'
$prevEncoding = $null
try {
    $prevEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
    # Headless/redirected hosts may not expose a console handle
}

Push-Location -LiteralPath $resolvedVault
try {
    $statusRes = Invoke-GitCapture -GitExe $git -GitArgs @('-c', 'core.quotepath=false', 'status', '--porcelain=v2', '--branch')
    if ($statusRes.ExitCode -ne 0) {
        $msg = ($statusRes.Output | Out-String).Trim()
        Write-SyncLog "ERROR: git status failed: $msg"
        throw "git status failed with exit code $($statusRes.ExitCode)"
    }

    $headOid = ''
    $activeBranch = ''
    $upstream = ''
    $aheadCount = 0
    $hasUpstreamAb = $false
    $dirtyCount = 0
    $unmergedCount = 0

    foreach ($line in $statusRes.Output) {
        if ($null -eq $line) { continue }
        $s = $line.ToString()
        if (-not $s) { continue }
        if ($s.StartsWith('# branch.oid ', [System.StringComparison]::Ordinal)) {
            $headOid = $s.Substring(13).Trim()
        } elseif ($s.StartsWith('# branch.head ', [System.StringComparison]::Ordinal)) {
            $activeBranch = $s.Substring(14).Trim()
        } elseif ($s.StartsWith('# branch.upstream ', [System.StringComparison]::Ordinal)) {
            $upstream = $s.Substring(18).Trim()
        } elseif ($s.StartsWith('# branch.ab ', [System.StringComparison]::Ordinal)) {
            $abLine = $s.Substring(12).Trim()
            if ($abLine -match '^\+(\d+)\s+-(\d+)$') {
                $aheadCount = [int]$Matches[1]
                $hasUpstreamAb = $true
            }
        } elseif (-not $s.StartsWith('# ', [System.StringComparison]::Ordinal)) {
            if ($s.StartsWith('u ', [System.StringComparison]::Ordinal)) {
                $unmergedCount++
            }
            if ($s.Trim().Length -gt 0) { $dirtyCount++ }
        }
    }

    if ($unmergedCount -gt 0) {
        Write-SyncLog "SKIP: Unmerged Git conflict(s) detected ($unmergedCount file(s)). Resolve them manually before syncing."
        return
    }

    if (-not $activeBranch -or $activeBranch -eq '(detached)') {
        Write-SyncLog 'SKIP: Detached HEAD detected. Check out a branch before syncing.'
        return
    }
    if ($activeBranch -ne $Branch) {
        Write-SyncLog "WARN: Active branch is '$activeBranch' (expected '$Branch'). Using '$activeBranch'."
        $Branch = $activeBranch
    }

    # Pull remote updates only when the working tree is clean and HEAD exists
    $hasHead = ($headOid -and $headOid -ne '(initial)')
    $pulledUpdates = $false
    if ($dirtyCount -eq 0 -and $hasHead) {
        $beforeHead = $headOid
        $pullRes = Invoke-GitCapture -GitExe $git -GitArgs @('pull', '--ff-only', '--', $Remote, $Branch)
        $pullDetail = ($pullRes.Output | ForEach-Object { $_.ToString() } | Out-String).Trim()
        if ($pullRes.ExitCode -eq 0) {
            if ($pullDetail.IndexOf('Already up to date.', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                $afterRes = Invoke-GitCapture -GitExe $git -GitArgs @('rev-parse', 'HEAD')
                $afterHead = if ($afterRes.ExitCode -eq 0) { ($afterRes.Output | Out-String).Trim() } else { '' }
                if ($beforeHead -and $afterHead -and ($beforeHead -ne $afterHead)) {
                    $pulledUpdates = $true
                    Write-SyncLog "Pulled remote updates ($($beforeHead.Substring(0,7)) -> $($afterHead.Substring(0,7)))."
                }
            }
        } else {
            if ($pullDetail -match 'Not possible to fast-forward|divergent') {
                Write-SyncLog "WARN: Fast-forward pull failed (local and remote diverged). Resolve manually before pushing."
                throw "Fast-forward pull failed: local and remote branches diverged."
            } elseif ($pullDetail -match 'Authentication failed|Permission denied|could not read Username') {
                Write-SyncLog "WARN: Fast-forward pull failed (authentication failed). Re-authenticate Git credentials."
                throw "Fast-forward pull failed: authentication failed."
            } elseif ($pullDetail -match "couldn't find remote ref|does not appear to be a git repository") {
                Write-SyncLog "WARN: Fast-forward pull skipped (remote branch '$Remote/$Branch' not found yet)."
            } else {
                Write-SyncLog "Skipped fast-forward pull (offline or unreachable); continuing."
            }
        }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $resolvedVault '.gitignore') -PathType Leaf)) {
        Write-SyncLog 'WARN: No .gitignore found in vault. Add one to avoid pushing plugin data.json, .env, or .trash/.'
    }

    $changed = @()
    if ($dirtyCount -gt 0) {
        $addRes = Invoke-GitCapture -GitExe $git -GitArgs @('add', '-A')
        if ($addRes.ExitCode -ne 0) {
            $msg = ($addRes.Output | Out-String).Trim()
            Write-SyncLog "ERROR: git add -A failed: $msg"
            throw "git add -A failed with exit code $($addRes.ExitCode)"
        }

        $diffRes = Invoke-GitCapture -GitExe $git -GitArgs @('-c', 'core.quotepath=false', 'diff', '--cached', '--name-only')
        if ($diffRes.ExitCode -eq 0) {
            $changed = @($diffRes.Output | Where-Object { $_ -and $_.ToString().Trim() } | ForEach-Object { $_.ToString().Trim() })
        }

        foreach ($relChanged in $changed) {
            $fullChanged = Join-Path $resolvedVault $relChanged
            if (Test-Path -LiteralPath $fullChanged -PathType Leaf) {
                $lenMB = (Get-Item -LiteralPath $fullChanged).Length / 1MB
                if ($lenMB -gt 50) {
                    Write-SyncLog "WARN: Large staged file ($relChanged, $([math]::Round($lenMB, 1)) MB) may be rejected by GitHub."
                }
            }
        }
    }

    $stamp = Get-Date -Format 'dd-MM-yyyy HH:mm'
    if ($changed.Count -gt 0) {
        if ($NoFilenames) {
            $commitMsg = "Vault sync $stamp ($($changed.Count) file(s))"
        } else {
            $names = @($changed | ForEach-Object { Split-Path $_ -Leaf } | Select-Object -Unique)
            $shown = $names | Select-Object -First 4
            $summary = $shown -join ', '
            if ($names.Count -gt 4) {
                $summary += ", +$($names.Count - 4) more"
            }
            $commitMsg = "Vault sync $stamp - $summary"
        }

        $commitRes = Invoke-GitCapture -GitExe $git -GitArgs @('commit', '-m', $commitMsg)
        if ($commitRes.ExitCode -ne 0) {
            $msg = ($commitRes.Output | Out-String).Trim()
            Write-SyncLog "ERROR: git commit failed: $msg"
            throw "git commit failed with exit code $($commitRes.ExitCode)"
        }
    }

    $targetRef = "$Remote/$Branch"
    $remoteTrackingRef = "refs/remotes/$targetRef"
    if ($hasHead -or $changed.Count -gt 0) {
        if ($changed.Count -eq 0 -and $hasUpstreamAb -and ($upstream -eq $targetRef) -and -not $pulledUpdates) {
            $ahead = $aheadCount
        } elseif ($changed.Count -gt 0 -and $hasUpstreamAb -and ($upstream -eq $targetRef)) {
            $ahead = $aheadCount + 1
        } else {
            $verifyRef = Invoke-GitCapture -GitExe $git -GitArgs @('show-ref', '--verify', '--quiet', $remoteTrackingRef)
            if ($verifyRef.ExitCode -eq 0) {
                $aheadRes = Invoke-GitCapture -GitExe $git -GitArgs @('rev-list', '--count', "$remoteTrackingRef..HEAD")
            } else {
                $aheadRes = Invoke-GitCapture -GitExe $git -GitArgs @('rev-list', '--count', 'HEAD')
            }
            $aheadText = ($aheadRes.Output | Out-String).Trim()
            $ahead = if ($aheadRes.ExitCode -eq 0 -and $aheadText -match '^\d+$') { [int]$aheadText } else { if ($changed.Count -gt 0) { 1 } else { 0 } }
        }
    } else {
        $ahead = 0
    }

    if ($ahead -eq 0) {
        Write-SyncLog 'No vault changes to sync.'
        return
    }

    $pushRes = Invoke-GitCapture -GitExe $git -GitArgs @('push', '-u', '--', $Remote, $Branch)
    if ($pushRes.ExitCode -ne 0) {
        $msg = ($pushRes.Output | Out-String).Trim()
        Write-SyncLog "ERROR: git push failed: $msg"
        throw "git push failed with exit code $($pushRes.ExitCode)"
    }
    Write-SyncLog "Synced vault to GitHub ($stamp, $ahead commit(s) pushed)."
} finally {
    Pop-Location
    if ($prevGitPromptSet) {
        $env:GIT_TERMINAL_PROMPT = $prevGitPromptVal
    } else {
        Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue
    }
    if ($prevGcmInteractiveSet) {
        $env:GCM_INTERACTIVE = $prevGcmInteractiveVal
    } else {
        Remove-Item Env:GCM_INTERACTIVE -ErrorAction SilentlyContinue
    }
    if ($null -ne $prevEncoding) {
        try { [Console]::OutputEncoding = $prevEncoding } catch {}
    }
}
