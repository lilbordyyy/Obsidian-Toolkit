[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$VaultPath,
    [string]$Branch = 'main',
    [string]$Remote = 'origin',
    [string]$RemoteUrl,
    [string]$UserName,
    [string]$UserEmail,
    [switch]$NoFilenames,
    [switch]$OverwriteGitignore,
    [switch]$SkipInitialSync,
    [switch]$NonInteractive,
    [ValidateRange(0, 1048576)]
    [int]$LargeFileWarnMB = 50,
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\sync.log')
)

$ErrorActionPreference = 'Stop'
$invCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Find-Git {
    $candidates = @(
        'C:\Program Files\Git\cmd\git.exe',
        'C:\Program Files (x86)\Git\cmd\git.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    $command = Get-Command git -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    throw 'Git not found. Install Git for Windows from https://git-scm.com/download/win'
}

function Invoke-GitCapture {
    param(
        [string]$GitExe,
        [string[]]$GitArgs
    )
    $previousPreference = $ErrorActionPreference
    $output = @()
    $exitCode = $null
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $GitExe @GitArgs 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($null -eq $exitCode) {
        throw "Git did not return an exit code for: git $($GitArgs -join ' ')"
    }
    return [PSCustomObject]@{
        ExitCode = [int]$exitCode
        Output   = @($output)
    }
}

function Invoke-GitCaptureWithUtf8OutputEncoding {
    param(
        [string]$GitExe,
        [string[]]$GitArgs
    )
    $previousOutputEncoding = $null
    try {
        try {
            $previousOutputEncoding = [Console]::OutputEncoding
            [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        } catch {
            $previousOutputEncoding = $null
        }
        return (Invoke-GitCapture -GitExe $GitExe -GitArgs $GitArgs)
    } finally {
        if ($null -ne $previousOutputEncoding) {
            try {
                [Console]::OutputEncoding = $previousOutputEncoding
            } catch {
                Write-Warning "Could not restore console output encoding: $($_.Exception.Message)"
            }
        }
    }
}

function Get-NormalizedLocalPath {
    param([string]$Path)
    $cleaned = $Path.Trim().Replace('/', '\')
    if ($cleaned -match '^[A-Za-z]:\\*$') {
        return ($cleaned.Substring(0, 2) + '\')
    }
    $normalized = [System.IO.Path]::GetFullPath($cleaned)
    $root = [System.IO.Path]::GetPathRoot($normalized)
    if (-not [string]::Equals($normalized, $root, [System.StringComparison]::OrdinalIgnoreCase)) {
        $normalized = $normalized.TrimEnd('\', '/')
    }
    return $normalized
}

function Write-InitMessage {
    param(
        [string]$Message,
        [switch]$Warning
    )
    if ($Warning) {
        Write-Warning $Message
    } else {
        Write-Output $Message
    }
    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        try {
            $logDirectory = Split-Path -Path $LogPath -Parent
            if ($logDirectory -and -not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
                [void][System.IO.Directory]::CreateDirectory($logDirectory)
            }
            [System.IO.File]::AppendAllText(
                $LogPath,
                "[$(Get-Date -Format 'dd-MM-yyyy HH:mm:ss')] $Message$([Environment]::NewLine)",
                (New-Object System.Text.UTF8Encoding($false))
            )
        } catch {
            Write-Warning "Could not write setup log '$LogPath': $($_.Exception.Message)"
        }
    }
}

function Get-GitValue {
    param(
        [string]$GitExe,
        [string]$WorkingPath,
        [string[]]$GitArgs
    )
    $result = Invoke-GitCapture -GitExe $GitExe -GitArgs (@('-C', $WorkingPath) + $GitArgs)
    if ($result.ExitCode -ne 0) { return '' }
    return (($result.Output | Out-String).Trim())
}

if ($Branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Branch -match '\.\.' -or $Branch.EndsWith('.') -or $Branch.EndsWith('/')) {
    throw "Invalid branch name '$Branch'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
}
if ($Remote -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Remote -match '\.\.' -or $Remote.EndsWith('.') -or $Remote.EndsWith('/')) {
    throw "Invalid remote name '$Remote'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
}
$UserName = if ([string]::IsNullOrWhiteSpace($UserName)) { '' } else { $UserName.Trim() }
$UserEmail = if ([string]::IsNullOrWhiteSpace($UserEmail)) { '' } else { $UserEmail.Trim() }
$RemoteUrl = if ([string]::IsNullOrWhiteSpace($RemoteUrl)) { '' } else { $RemoteUrl.Trim() }
if (-not [string]::IsNullOrWhiteSpace($RemoteUrl) -and $RemoteUrl.StartsWith('-', [System.StringComparison]::Ordinal)) {
    throw 'RemoteUrl cannot begin with a hyphen.'
}

$cleanVault = $VaultPath.Trim().Trim('"', "'")
if ($cleanVault -match '^[A-Za-z]:[/\\]*$') {
    $cleanVault = $cleanVault.Substring(0, 2) + '\'
} else {
    $cleanVault = $cleanVault.TrimEnd('\', '/')
}
if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
    throw "Vault folder not found: $cleanVault"
}
$resolvedVault = (Resolve-Path -LiteralPath $cleanVault).ProviderPath
if ($resolvedVault -notmatch '^[A-Za-z]:\\$') {
    $resolvedVault = $resolvedVault.TrimEnd('\', '/')
}

$gitignorePath = Join-Path $resolvedVault '.gitignore'
$recommendedGitignore = @(
    '.obsidian/workspace.json'
    '.obsidian/workspace-mobile.json'
    '.obsidian/plugins/*/data.json'
    '.trash/'
    '.env'
    '.env.*'
    '*.pem'
    '*.key'
    '.DS_Store'
    'Thumbs.db'
    'desktop.ini'
) -join [Environment]::NewLine

if ($WhatIfPreference -or -not $PSCmdlet.ShouldProcess($resolvedVault, 'Initialize Git repository and prepare vault for GitHub sync')) {
    Write-Output "What if: initialize Git and prepare vault '$resolvedVault'; no changes made."
    return
}

$git = Find-Git
$existingGit = Test-Path -LiteralPath (Join-Path $resolvedVault '.git')
if ($existingGit) {
    $headResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'symbolic-ref', '-q', 'HEAD')
    if ($headResult.ExitCode -ne 0) {
        throw 'The existing Git repository has a detached HEAD. Check out a branch before configuring Git sync.'
    }
} else {
    $parentRootResult = Invoke-GitCaptureWithUtf8OutputEncoding -GitExe $git -GitArgs @('-C', $resolvedVault, 'rev-parse', '--show-toplevel')
    if ($parentRootResult.ExitCode -eq 0) {
        $parentRoot = Get-NormalizedLocalPath -Path (($parentRootResult.Output | Out-String).Trim())
        $normalizedVault = Get-NormalizedLocalPath -Path $resolvedVault
        if ($parentRoot -and -not [string]::Equals($parentRoot, $normalizedVault, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-InitMessage "Vault is inside an enclosing Git repository at '$parentRoot'. A nested repository will be created." -Warning
        }
    }
}

$preservedGitignore = $false
if (-not (Test-Path -LiteralPath $gitignorePath -PathType Leaf)) {
    [System.IO.File]::WriteAllText($gitignorePath, ($recommendedGitignore + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
    Write-InitMessage 'Created the recommended vault .gitignore.'
} elseif ($OverwriteGitignore) {
    [System.IO.File]::WriteAllText($gitignorePath, ($recommendedGitignore + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
    Write-InitMessage 'Replaced the existing vault .gitignore as requested.'
} elseif (-not $NonInteractive) {
    $answer = Read-Host 'A .gitignore already exists. Replace it with the recommended Obsidian rules? (y/N)'
    if ($answer -and $answer.Trim() -match '^(?i:y|yes)$') {
        [System.IO.File]::WriteAllText($gitignorePath, ($recommendedGitignore + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
        Write-InitMessage 'Replaced the existing vault .gitignore after confirmation.'
    } else {
        $preservedGitignore = $true
        Write-InitMessage 'Kept the existing vault .gitignore unchanged.'
    }
} else {
    $preservedGitignore = $true
    Write-InitMessage 'Kept the existing vault .gitignore unchanged (use -OverwriteGitignore to replace it).' -Warning
}

if ($preservedGitignore) {
    try {
        $existingIgnoreText = [System.IO.File]::ReadAllText($gitignorePath, [System.Text.Encoding]::UTF8)
        $missingRules = New-Object 'System.Collections.Generic.List[string]'
        foreach ($requiredRule in @('.obsidian/plugins/*/data.json', '.env', '.trash/')) {
            if ($existingIgnoreText.IndexOf($requiredRule, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                $missingRules.Add($requiredRule)
            }
        }
        if ($missingRules.Count -gt 0) {
            Write-InitMessage "Existing .gitignore may be missing recommended privacy rules: $($missingRules -join ', ')" -Warning
        }
    } catch {}
}

if (-not $existingGit) {
    $initResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'init', '-b', $Branch)
    if ($initResult.ExitCode -ne 0) {
        $initText = ($initResult.Output | Out-String)
        if ($initText -match '(?i)unknown option|unknown switch|unrecognized option|usage: git init') {
            $fallbackResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'init')
            if ($fallbackResult.ExitCode -ne 0) {
                throw "git init failed: $(($fallbackResult.Output | Out-String).Trim())"
            }
            $symbolicResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'symbolic-ref', 'HEAD', "refs/heads/$Branch")
            if ($symbolicResult.ExitCode -ne 0) {
                throw "git symbolic-ref failed: $(($symbolicResult.Output | Out-String).Trim())"
            }
        } else {
            throw "git init -b failed: $($initText.Trim())"
        }
    }
    Write-InitMessage "Initialized the vault on branch '$Branch'."
}

$configuredName = Get-GitValue -GitExe $git -WorkingPath $resolvedVault -GitArgs @('config', 'user.name')
$configuredEmail = Get-GitValue -GitExe $git -WorkingPath $resolvedVault -GitArgs @('config', 'user.email')
if ([string]::IsNullOrWhiteSpace($UserName) -and -not $configuredName -and -not $NonInteractive) {
    $UserName = Read-Host 'Git user.name'
    $UserName = if ([string]::IsNullOrWhiteSpace($UserName)) { '' } else { $UserName.Trim() }
}
if ([string]::IsNullOrWhiteSpace($UserEmail) -and -not $configuredEmail -and -not $NonInteractive) {
    $UserEmail = Read-Host 'Git user.email (a GitHub noreply address helps protect your email)'
    $UserEmail = if ([string]::IsNullOrWhiteSpace($UserEmail)) { '' } else { $UserEmail.Trim() }
}
if ([string]::IsNullOrWhiteSpace($UserName) -and -not $configuredName) {
    throw 'Git user.name is missing. Supply -UserName or configure git user.name before running with -NonInteractive.'
}
if ([string]::IsNullOrWhiteSpace($UserEmail) -and -not $configuredEmail) {
    throw 'Git user.email is missing. Supply -UserEmail or configure git user.email before running with -NonInteractive.'
}
if (-not [string]::IsNullOrWhiteSpace($UserName)) {
    $nameResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'config', '--local', 'user.name', $UserName.Trim())
    if ($nameResult.ExitCode -ne 0) { throw "Could not set repo-local user.name: $(($nameResult.Output | Out-String).Trim())" }
}
if (-not [string]::IsNullOrWhiteSpace($UserEmail)) {
    $emailResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'config', '--local', 'user.email', $UserEmail.Trim())
    if ($emailResult.ExitCode -ne 0) { throw "Could not set repo-local user.email: $(($emailResult.Output | Out-String).Trim())" }
}

$remoteResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'remote', 'get-url', '--', $Remote)
$existingRemoteUrl = if ($remoteResult.ExitCode -eq 0) { ($remoteResult.Output | Out-String).Trim() } else { '' }
if ([string]::IsNullOrWhiteSpace($RemoteUrl) -and -not $existingRemoteUrl -and -not $NonInteractive) {
    Write-Host 'Create an empty Private GitHub repository before continuing.'
    $RemoteUrl = Read-Host "Remote URL for '$Remote' (press Enter to configure it later)"
    $RemoteUrl = if ([string]::IsNullOrWhiteSpace($RemoteUrl)) { '' } else { $RemoteUrl.Trim() }
}
if (-not [string]::IsNullOrWhiteSpace($RemoteUrl)) {
    $cleanRemoteUrl = $RemoteUrl.Trim()
    if ($cleanRemoteUrl.StartsWith('-', [System.StringComparison]::Ordinal)) {
        throw 'RemoteUrl cannot begin with a hyphen.'
    }
    if ($existingRemoteUrl) {
        if (-not [string]::Equals($existingRemoteUrl, $cleanRemoteUrl, [System.StringComparison]::Ordinal)) {
            $setRemote = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'remote', 'set-url', '--', $Remote, $cleanRemoteUrl)
            if ($setRemote.ExitCode -ne 0) { throw "Could not update remote '$Remote': $(($setRemote.Output | Out-String).Trim())" }
            Write-InitMessage "Updated remote '$Remote'."
        } else {
            Write-InitMessage "Configured remote '$Remote'."
        }
    } else {
        $addRemote = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'remote', 'add', '--', $Remote, $cleanRemoteUrl)
        if ($addRemote.ExitCode -ne 0) { throw "Could not add remote '$Remote': $(($addRemote.Output | Out-String).Trim())" }
        Write-InitMessage "Configured remote '$Remote'."
    }
    $existingRemoteUrl = $cleanRemoteUrl
}

$thresholdBytes = [int64]$LargeFileWarnMB * 1MB
$rootPrefixLen = if ($resolvedVault.EndsWith('\')) { $resolvedVault.Length } else { $resolvedVault.Length + 1 }
$largeFiles = New-Object 'System.Collections.Generic.List[object]'
$directories = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
$depths = New-Object 'System.Collections.Generic.Stack[int]'
$directories.Push((New-Object System.IO.DirectoryInfo($resolvedVault)))
$depths.Push(0)

while ($directories.Count -gt 0) {
    $directory = $directories.Pop()
    $curDepth = $depths.Pop()
    try {
        foreach ($entry in $directory.EnumerateFileSystemInfos()) {
            try {
                if (($entry.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
                    if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        $linkItem = Get-Item -LiteralPath $entry.FullName -Force -ErrorAction SilentlyContinue
                        $linkType = if ($null -ne $linkItem) { $linkItem.LinkType } else { '' }
                        if ($linkType -eq 'SymbolicLink' -or $linkType -eq 'Junction') { continue }
                    }
                    if ($curDepth -lt 64 -and $entry.Name -ine '.git' -and $entry.Name -ine '.trash') {
                        $directories.Push([System.IO.DirectoryInfo]$entry)
                        $depths.Push($curDepth + 1)
                    }
                } else {
                    if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        $linkItem = Get-Item -LiteralPath $entry.FullName -Force -ErrorAction SilentlyContinue
                        if ($null -ne $linkItem -and $linkItem.LinkType -eq 'SymbolicLink') { continue }
                    }
                    if ($entry.Length -gt $thresholdBytes) {
                        $relPath = $entry.FullName.Substring($rootPrefixLen).Replace('\', '/')
                        $ignoreCheck = Invoke-GitCaptureWithUtf8OutputEncoding -GitExe $git -GitArgs @('-C', $resolvedVault, 'check-ignore', '-q', '--', $relPath)
                        if ($ignoreCheck.ExitCode -eq 0) { continue }
                        $largeFiles.Add([PSCustomObject]@{
                            RelPath = $relPath
                            SizeMB  = [math]::Round(($entry.Length / 1MB), 1)
                        })
                    }
                }
            } catch {
                Write-InitMessage "Could not inspect file system entry '$($entry.FullName)': $($_.Exception.Message)" -Warning
            }
        }
    } catch {
        Write-InitMessage "Could not inspect directory '$($directory.FullName)': $($_.Exception.Message)" -Warning
    }
}
foreach ($largeFile in $largeFiles) {
    $sizeText = $largeFile.SizeMB.ToString('0.0', $invCulture)
    Write-InitMessage "Large vault file ($sizeText MB, threshold $LargeFileWarnMB MB): $($largeFile.RelPath)" -Warning
}

if ($SkipInitialSync) {
    Write-InitMessage 'Initial sync skipped by -SkipInitialSync.'
} elseif (-not $existingRemoteUrl) {
    Write-InitMessage "No '$Remote' remote is configured. Initial sync was skipped." -Warning
} else {
    $syncScript = Join-Path $PSScriptRoot 'sync-vault-github.ps1'
    if (-not (Test-Path -LiteralPath $syncScript -PathType Leaf)) {
        throw "sync-vault-github.ps1 not found at '$syncScript'."
    }
    $activeBranch = Get-GitValue -GitExe $git -WorkingPath $resolvedVault -GitArgs @('symbolic-ref', '--short', 'HEAD')
    $syncBranch = if ($activeBranch) { $activeBranch } else { $Branch }
    Write-InitMessage 'Starting the first verified vault sync.'
    $prevGitPromptSet = Test-Path Env:GIT_TERMINAL_PROMPT
    $prevGitPromptVal = $env:GIT_TERMINAL_PROMPT
    $prevGcmSet = Test-Path Env:GCM_INTERACTIVE
    $prevGcmVal = $env:GCM_INTERACTIVE
    try {
        $syncArguments = @{
            VaultPath = $resolvedVault
            Branch    = $syncBranch
            Remote    = $Remote
            LogPath   = $LogPath
        }
        if ($NoFilenames) { $syncArguments.NoFilenames = $true }
        & $syncScript @syncArguments
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GCM_INTERACTIVE = 'never'
        $verifyResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'ls-remote', '--exit-code', '--heads', '--', $Remote, $syncBranch)
        if ($verifyResult.ExitCode -ne 0) {
            throw "The remote branch '$Remote/$syncBranch' could not be verified after sync. $(($verifyResult.Output | Out-String).Trim())"
        }
        Write-InitMessage "Verified first sync to '$Remote/$syncBranch'."
    } catch {
        $failure = $_.Exception.Message
        if ($failure -match '(?i)authentication|permission denied|could not read username|credential') {
            Write-Warning 'GitHub authentication failed. Sign in with Git Credential Manager, then run this wizard again.'
        }
        throw "First sync failed: $failure"
    } finally {
        if ($prevGitPromptSet) {
            $env:GIT_TERMINAL_PROMPT = $prevGitPromptVal
        } else {
            Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue
        }
        if ($prevGcmSet) {
            $env:GCM_INTERACTIVE = $prevGcmVal
        } else {
            Remove-Item Env:GCM_INTERACTIVE -ErrorAction SilentlyContinue
        }
    }
}
