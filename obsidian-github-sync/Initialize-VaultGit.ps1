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
    [switch]$NoPopup,
    [ValidateRange(0, 1048576)]
    [int]$LargeFileWarnMB = 50,
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\sync.log'),
    [string]$StatusPath = ''
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force
if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
    $LogPath = Get-NormalizedLocalPath -Path $LogPath
}
if (-not [string]::IsNullOrWhiteSpace($StatusPath)) {
    $StatusPath = Get-NormalizedLocalPath -Path $StatusPath
}
$invCulture = [System.Globalization.CultureInfo]::InvariantCulture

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

[void](Assert-GitRefName -Name $Branch -Kind branch)
[void](Assert-GitRefName -Name $Remote -Kind remote)
$UserName = if ([string]::IsNullOrWhiteSpace($UserName)) { '' } else { $UserName.Trim() }
$UserEmail = if ([string]::IsNullOrWhiteSpace($UserEmail)) { '' } else { $UserEmail.Trim() }
$RemoteUrl = if ([string]::IsNullOrWhiteSpace($RemoteUrl)) { '' } else { $RemoteUrl.Trim() }
if (-not [string]::IsNullOrWhiteSpace($RemoteUrl) -and $RemoteUrl.StartsWith('-', [System.StringComparison]::Ordinal)) {
    throw 'RemoteUrl cannot begin with a hyphen.'
}

$cleanVault = Format-NormalizedPath -RawPath $VaultPath
if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
    throw "Vault folder not found: $cleanVault"
}
$resolvedVault = Get-NormalizedLocalPath -Path (Resolve-Path -LiteralPath $cleanVault).ProviderPath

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

$git = Find-Git -ThrowIfMissing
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
    $nameResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'config', '--local', '--', 'user.name', $UserName.Trim())
    if ($nameResult.ExitCode -ne 0) { throw "Could not set repo-local user.name: $(($nameResult.Output | Out-String).Trim())" }
}
if (-not [string]::IsNullOrWhiteSpace($UserEmail)) {
    $emailResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'config', '--local', '--', 'user.email', $UserEmail.Trim())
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
$largeFileCandidates = New-Object 'System.Collections.Generic.List[object]'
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
                        $largeFileCandidates.Add([PSCustomObject]@{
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
$largeFiles = New-Object 'System.Collections.Generic.List[object]'
if ($largeFileCandidates.Count -gt 0) {
    $ignoredSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $checkIgnoreProc = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $git
        $psi.Arguments = (@('-C', $resolvedVault, 'check-ignore', '--stdin', '-z') | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $checkIgnoreProc = Start-ProcessWithBomFreeStdin -StartInfo $psi
        $errTask = $checkIgnoreProc.StandardError.ReadToEndAsync()
        $outTask = $checkIgnoreProc.StandardOutput.ReadToEndAsync()
        $payload = (($largeFileCandidates | ForEach-Object { $_.RelPath }) -join [char]0) + [char]0
        $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $checkIgnoreProc.StandardInput.BaseStream.Write($payloadBytes, 0, $payloadBytes.Length)
        $checkIgnoreProc.StandardInput.Close()
        $outText = $outTask.Result
        $checkIgnoreProc.WaitForExit()
        [void]$errTask.Result
        if ($checkIgnoreProc.ExitCode -eq 0 -and $outText) {
            foreach ($ignoredPath in $outText.Split([char]0)) {
                if ($ignoredPath) { [void]$ignoredSet.Add($ignoredPath.Replace('\', '/')) }
            }
        }
    } finally {
        if ($null -ne $checkIgnoreProc) { $checkIgnoreProc.Dispose() }
    }
    foreach ($candidate in $largeFileCandidates) {
        if (-not $ignoredSet.Contains($candidate.RelPath)) {
            $largeFiles.Add($candidate)
        }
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
        if (-not [string]::IsNullOrWhiteSpace($StatusPath)) { $syncArguments.StatusPath = $StatusPath }
        if ($NoFilenames) { $syncArguments.NoFilenames = $true }
        if ($NoPopup -or $NonInteractive) { $syncArguments.NoPopup = $true }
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
