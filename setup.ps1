[CmdletBinding()]
param(
    [string]$SyncLogPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\sync.log'),
    [string]$SyncStatusPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\status.json'),
    [ValidateRange(1, 1000)]
    [int]$DefaultLogLines = 30
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\ObsidianTools.Common.psm1') -Force
if (-not [string]::IsNullOrWhiteSpace($SyncLogPath)) {
    $SyncLogPath = Get-NormalizedLocalPath -Path $SyncLogPath
}
if (-not [string]::IsNullOrWhiteSpace($SyncStatusPath)) {
    $SyncStatusPath = Get-NormalizedLocalPath -Path $SyncStatusPath
}

function Invoke-Safe {
    param([scriptblock]$Action)
    try {
        & $Action
    } catch {
        Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Read-CleanPath {
    param([string]$Prompt)
    $raw = Read-Host $Prompt
    return (Format-NormalizedPath -RawPath $raw)
}

function Write-StatusHeader {
    param(
        [object[]]$Vaults = @(),
        [object[]]$Tasks = @()
    )
    $gitExe = Find-Git
    $markitdownExe = Find-MarkItDown
    $gitStatus = if ($gitExe) { 'available' } else { 'not found' }
    $markitdownStatus = if ($markitdownExe) { 'available' } else { 'not found' }
    Write-Host '=== Live Status ==='
    Write-Host "Git: $gitStatus"
    Write-Host "MarkItDown: $markitdownStatus"
    foreach ($extension in @('.pdf', '.docx', '.pptx', '.xlsx')) {
        $registryPath = "HKCU:\Software\Classes\SystemFileAssociations\$extension\shell\MarkItDown"
        $isRegistered = $false
        try { $isRegistered = Test-Path -LiteralPath $registryPath } catch {}
        $registration = if ($isRegistered) { 'registered' } else { 'not registered' }
        Write-Host "Explorer $extension menu: $registration"
    }
    $folderRegistered = $false
    try {
        $folderRegistered = (Test-Path -LiteralPath 'HKCU:\Software\Classes\Directory\shell\MarkItDownFolder') -or (Test-Path -LiteralPath 'HKCU:\Software\Classes\Directory\shell\MarkItDown')
    } catch {}
    if ($folderRegistered) {
        Write-Host 'Explorer folder menu: registered'
    }
    if ($Tasks.Count -eq 0) {
        Write-Host 'Obsidian sync tasks: none found'
    } else {
        Write-Host "Obsidian sync tasks: $($Tasks.Count) found"
        foreach ($task in $Tasks) {
            Write-Host "  - $($task.Name): $($task.State), $($task.LastResultText)"
        }
    }
    if (Test-Path -LiteralPath $SyncStatusPath -PathType Leaf) {
        try {
            $rawSyncStatus = [System.IO.File]::ReadAllText($SyncStatusPath, [System.Text.Encoding]::UTF8)
            if (-not (Test-JsonText -RawText $rawSyncStatus)) { throw 'Invalid JSON.' }
            $syncStatus = ConvertFrom-JsonCompat -JsonText $rawSyncStatus
            if (-not ($syncStatus -is [System.Collections.IDictionary])) { throw 'Root is not a JSON object.' }
            $statusKeys = @($syncStatus.Keys)
            $syncOutcome = if (($statusKeys -contains 'outcome') -and $syncStatus['outcome']) { [string]$syncStatus['outcome'] } else { 'Unknown' }
            $syncText = "Vault sync health: $syncOutcome"
            $syncFailures = if (($statusKeys -contains 'consecutiveFailures') -and $null -ne $syncStatus['consecutiveFailures']) { [int]$syncStatus['consecutiveFailures'] } else { 0 }
            if ($syncFailures -gt 0) {
                $syncText += " ($syncFailures consecutive failure(s))"
            }
            if (($statusKeys -contains 'lastErrorReason') -and $syncStatus['lastErrorReason']) { $syncText += " - $($syncStatus['lastErrorReason'])" }
            Write-Host $syncText
        } catch {
            Write-Host 'Vault sync health: status file is invalid' -ForegroundColor Yellow
        }
    }
    Write-Host "Discovered Obsidian vaults: $($Vaults.Count)"
}

function Get-VaultPathFromPicker {
    param(
        [string]$ManualPrompt = 'Enter the full path to your Obsidian vault',
        [object[]]$Vaults = $null
    )
    if ($null -eq $Vaults) {
        $Vaults = @(Get-DiscoveredVaults)
    }
    if ($Vaults.Count -eq 0) {
        return (Read-CleanPath "$ManualPrompt (or press Enter to cancel)")
    }
    Write-Host 'Obsidian vaults:'
    for ($index = 0; $index -lt $Vaults.Count; $index++) {
        $gitTag = if (Test-Path -LiteralPath (Join-Path $Vaults[$index].Path '.git')) { ' [Git]' } else { '' }
        Write-Host "[$($index + 1)] $($Vaults[$index].Name) ($($Vaults[$index].Path))$gitTag"
    }
    Write-Host '[M] Enter a path manually'
    Write-Host '[0] Cancel'
    $selection = Read-Host 'Select a vault (number, M, full path, or 0 to cancel)'
    if ($null -eq $selection) { return '' }
    $selection = $selection.Trim()
    if (-not $selection) { return '' }
    if ($selection -match '^[0-9]+$') {
        $number = [int]$selection
        if ($number -eq 0) { return '' }
        if ($number -le $Vaults.Count) { return [string]$Vaults[$number - 1].Path }
        Write-Host 'That vault number is not in the list.' -ForegroundColor Yellow
        return ''
    }
    if ($selection -match '^(?i:m)$') {
        return (Read-CleanPath $ManualPrompt)
    }
    $directPath = Format-NormalizedPath -RawPath $selection
    if ($directPath -match '^[A-Za-z]:[/\\]' -or $directPath.StartsWith('\\', [System.StringComparison]::Ordinal)) {
        return $directPath
    }
    Write-Host 'Choose a listed number, M, a full path, or 0.' -ForegroundColor Yellow
    return ''
}

function Get-SyncTaskSelection {
    param([object[]]$Tasks)
    if ($Tasks.Count -eq 0) { return $null }
    Write-Host 'Installed Obsidian sync tasks:'
    for ($index = 0; $index -lt $Tasks.Count; $index++) {
        Write-Host "[$($index + 1)] $($Tasks[$index].Name) ($($Tasks[$index].State))"
    }
    $selection = Read-Host 'Select a task by number or exact name (0 to cancel)'
    if ($null -eq $selection) { return $null }
    $selection = $selection.Trim()
    if ($selection -match '^[0-9]+$') {
        $number = [int]$selection
        if ($number -gt 0 -and $number -le $Tasks.Count) { return $Tasks[$number - 1] }
        return $null
    }
    foreach ($task in $Tasks) {
        if ([string]::Equals($task.Name, $selection, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $task
        }
    }
    Write-Host "No installed sync task named '$selection' was found." -ForegroundColor Yellow
    return $null
}

function Test-VaultGitSetup {
    param(
        [string]$Path,
        [string]$RemoteName
    )
    $hasGitDirectory = Test-Path -LiteralPath (Join-Path $Path '.git')
    $hasRemote = $false
    $gitExe = Find-Git
    if ($hasGitDirectory -and $gitExe) {
        $remoteResult = Invoke-GitCapture -GitExe $gitExe -GitArgs @('-C', $Path, 'remote', 'get-url', '--', $RemoteName)
        $hasRemote = ($remoteResult.ExitCode -eq 0)
    }
    return [PSCustomObject]@{
        HasGit    = $hasGitDirectory
        HasRemote = $hasRemote
    }
}

while ($true) {
    $discoveredVaults = @(Get-DiscoveredVaults)
    $installedTasks = @(Get-InstalledSyncTasks)
    Write-Host ''
    Write-StatusHeader -Vaults $discoveredVaults -Tasks $installedTasks
    Write-Host ''
    Write-Host '=== Obsidian Toolkit ==='
    Write-Host '1. Install MarkItDown Explorer right-click menu'
    Write-Host '2. Uninstall MarkItDown Explorer right-click menu'
    Write-Host '3. Install Hourly Obsidian GitHub Sync task'
    Write-Host '4. Uninstall Hourly Obsidian GitHub Sync task'
    Write-Host '5. Run Vault Health Check'
    Write-Host '6. Sync Vault Now'
    Write-Host '7. View Sync Log'
    Write-Host '8. Bootstrap Vault for Git Sync'
    Write-Host '9. Manage the optional otw PATH shim'
    Write-Host '0. Exit'
    $choice = Read-Host 'Select an option (0-9)'
    if ($null -eq $choice) {
        Write-Host 'Goodbye.'
        return
    }

    switch ($choice.Trim()) {
        '1' {
            Invoke-Safe {
                $scriptPath = Join-Path $PSScriptRoot 'markitdown-explorer\install-context-menu.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'MarkItDown installer is not present next to setup.ps1.' }
                $outputDir = ''
                if ($discoveredVaults.Count -gt 0) {
                    Write-Host 'Optional output inbox vaults:'
                    for ($index = 0; $index -lt $discoveredVaults.Count; $index++) {
                        Write-Host "[$($index + 1)] $($discoveredVaults[$index].Name) ($($discoveredVaults[$index].Path))"
                    }
                    $inboxSelection = Read-Host 'Select an output inbox number, or press Enter to save beside each source file'
                    $inboxSelection = if ($null -ne $inboxSelection) { $inboxSelection.Trim() } else { '' }
                    if ($inboxSelection -match '^[0-9]+$') {
                        $inboxNumber = [int]$inboxSelection
                        if ($inboxNumber -gt 0 -and $inboxNumber -le $discoveredVaults.Count) {
                            $outputDir = [string]$discoveredVaults[$inboxNumber - 1].Path
                        } elseif ($inboxNumber -ne 0) {
                            throw 'Output inbox number is not in the discovered vault list.'
                        }
                    } elseif (-not [string]::IsNullOrWhiteSpace($inboxSelection)) {
                        throw 'Enter a listed output inbox number or press Enter to skip.'
                    }
                }
                $frontmatterRaw = Read-Host 'Add YAML frontmatter to converted notes? (y/N)'
                $frontmatter = ($null -ne $frontmatterRaw -and $frontmatterRaw.Trim() -match '^(?i:y|yes)$')
                $includeExtraRaw = Read-Host 'Include EPUB, HTML, and CSV formats? (y/N)'
                $includeExtra = ($null -ne $includeExtraRaw -and $includeExtraRaw.Trim() -match '^(?i:y|yes)$')
                $recursiveRaw = Read-Host 'Convert files in subfolders too? (y/N)'
                $recursive = ($null -ne $recursiveRaw -and $recursiveRaw.Trim() -match '^(?i:y|yes)$')
                $installArguments = @{}
                if ($outputDir) { $installArguments.OutputDir = $outputDir }
                if ($frontmatter) { $installArguments.Frontmatter = $true }
                if ($includeExtra) { $installArguments.IncludeExtraFormats = $true }
                if ($recursive) { $installArguments.Recursive = $true }
                & $scriptPath @installArguments
            }
        }
        '2' {
            Invoke-Safe {
                $scriptPath = Join-Path $PSScriptRoot 'markitdown-explorer\uninstall-context-menu.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'MarkItDown uninstaller is not present next to setup.ps1.' }
                & $scriptPath
            }
        }
        '3' {
            Invoke-Safe {
                $vaultPath = Get-VaultPathFromPicker -ManualPrompt 'Enter the full path to your Obsidian vault' -Vaults $discoveredVaults
                if (-not $vaultPath) { return }
                if (-not (Test-Path -LiteralPath $vaultPath -PathType Container)) { throw "Vault folder not found: $vaultPath" }
                $taskNameRaw = Read-Host 'Task name (press Enter for ObsidianVaultGitSync)'
                $taskName = if ($taskNameRaw -and $taskNameRaw.Trim()) { $taskNameRaw.Trim() } else { 'ObsidianVaultGitSync' }
                $intervalRaw = Read-Host 'Sync interval in hours (1-168, press Enter for 1)'
                $interval = 1
                if ($intervalRaw -and $intervalRaw.Trim()) {
                    if (-not [int]::TryParse($intervalRaw.Trim(), [ref]$interval) -or $interval -lt 1 -or $interval -gt 168) {
                        throw 'Interval must be a whole number between 1 and 168.'
                    }
                }
                $branchRaw = Read-Host 'Git branch (press Enter for main)'
                $branch = if ($branchRaw -and $branchRaw.Trim()) { $branchRaw.Trim() } else { 'main' }
                $remoteRaw = Read-Host 'Git remote (press Enter for origin)'
                $remote = if ($remoteRaw -and $remoteRaw.Trim()) { $remoteRaw.Trim() } else { 'origin' }
                $hideRaw = Read-Host 'Hide note filenames from commit messages? (Y/n)'
                $hideRaw = if ($null -ne $hideRaw) { $hideRaw.Trim() } else { '' }
                $noFilenames = -not ($hideRaw -match '^[Nn]')
                $setupState = Test-VaultGitSetup -Path $vaultPath -RemoteName $remote
                if (-not $setupState.HasGit -or -not $setupState.HasRemote) {
                    $initializeScript = Join-Path $PSScriptRoot 'obsidian-github-sync\Initialize-VaultGit.ps1'
                    if (-not (Test-Path -LiteralPath $initializeScript -PathType Leaf)) {
                        throw 'Git setup is missing. Initialize-VaultGit.ps1 is not present next to setup.ps1.'
                    }
                    $answer = Read-Host 'This vault lacks a Git repository or the selected remote. Run the Git setup wizard now? (Y/n)'
                    if (-not ($answer -and $answer.Trim() -match '^[Nn]')) {
                        & $initializeScript -VaultPath $vaultPath -Branch $branch -Remote $remote -NoFilenames:$noFilenames -LogPath $SyncLogPath -StatusPath $SyncStatusPath
                        $setupState = Test-VaultGitSetup -Path $vaultPath -RemoteName $remote
                    }
                    if (-not $setupState.HasGit -or -not $setupState.HasRemote) {
                        throw 'Git setup is incomplete. Run option 8 or initialize the vault and remote before installing the task.'
                    }
                }
                $strategyRaw = Read-Host 'Sync strategy (FastForwardOnly, Rebase, ConflictCopy; press Enter for FastForwardOnly)'
                $syncStrategy = if ($strategyRaw -and $strategyRaw.Trim()) { $strategyRaw.Trim() } else { 'FastForwardOnly' }
                if ($syncStrategy -notin @('FastForwardOnly', 'Rebase', 'ConflictCopy')) {
                    throw 'Sync strategy must be FastForwardOnly, Rebase, or ConflictCopy.'
                }
                $scriptPath = Join-Path $PSScriptRoot 'obsidian-github-sync\install-hourly-task.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'Hourly sync installer is not present next to setup.ps1.' }
                & $scriptPath -VaultPath $vaultPath -TaskName $taskName -IntervalHours $interval -Branch $branch -Remote $remote -NoFilenames:$noFilenames -SyncStrategy $syncStrategy
            }
        }
        '4' {
            Invoke-Safe {
                $selectedTask = Get-SyncTaskSelection -Tasks $installedTasks
                $taskName = if ($null -ne $selectedTask) {
                    $selectedTask.Name
                } elseif ($installedTasks.Count -eq 0) {
                    $taskNameRaw = Read-Host 'No installed sync tasks found. Enter task name to remove (press Enter for ObsidianVaultGitSync)'
                    if ($taskNameRaw -and $taskNameRaw.Trim()) { $taskNameRaw.Trim() } else { 'ObsidianVaultGitSync' }
                } else {
                    return
                }
                $scriptPath = Join-Path $PSScriptRoot 'obsidian-github-sync\uninstall-hourly-task.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'Hourly sync uninstaller is not present next to setup.ps1.' }
                & $scriptPath -TaskName $taskName
            }
        }
        '5' {
            Invoke-Safe {
                $vaultPath = Get-VaultPathFromPicker -ManualPrompt 'Enter the full path to your Obsidian vault' -Vaults $discoveredVaults
                if (-not $vaultPath) { return }
                if (-not (Test-Path -LiteralPath $vaultPath -PathType Container)) { throw "Vault folder not found: $vaultPath" }
                $scriptPath = Join-Path $PSScriptRoot 'vault-health-check\Test-VaultHealth.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'Vault health checker is not present next to setup.ps1.' }
                $saveReport = Read-Host 'Save a Markdown checklist report into this vault? (y/N)'
                $saveReport = if ($null -ne $saveReport) { $saveReport.Trim() } else { '' }
                $global:LASTEXITCODE = 0
                if ($saveReport -match '^(?i:y|yes)$') {
                    $reportPath = Join-Path $vaultPath 'Vault Health Report.md'
                    if (Test-Path -LiteralPath $reportPath -PathType Leaf) {
                        $overwriteReport = Read-Host 'Vault Health Report.md already exists. Overwrite it? (y/N)'
                        $overwriteReport = if ($null -ne $overwriteReport) { $overwriteReport.Trim() } else { '' }
                        if ($overwriteReport -match '^(?i:y|yes)$') {
                            & $scriptPath -VaultPath $vaultPath -ReportPath $reportPath -Force -SyncStatusPath $SyncStatusPath
                        } else {
                            Write-Host 'Report export skipped; running check without overwriting.'
                            & $scriptPath -VaultPath $vaultPath -SyncStatusPath $SyncStatusPath
                        }
                    } else {
                        & $scriptPath -VaultPath $vaultPath -ReportPath $reportPath -SyncStatusPath $SyncStatusPath
                    }
                } else {
                    & $scriptPath -VaultPath $vaultPath -SyncStatusPath $SyncStatusPath
                }
                if ($LASTEXITCODE -gt 1) {
                    throw "Vault health check failed unexpectedly (exit code $LASTEXITCODE)."
                }
                $repairAnswer = Read-Host 'Preview optional vault repairs? (y/N)'
                if ($repairAnswer -and $repairAnswer.Trim() -match '^[Yy]') {
                    $repairScript = Join-Path $PSScriptRoot 'vault-health-check\Repair-VaultHealth.ps1'
                    if (-not (Test-Path -LiteralPath $repairScript -PathType Leaf)) { throw 'Vault repair script is not present next to setup.ps1.' }
                    $global:LASTEXITCODE = 0
                    & $repairScript -VaultPath $vaultPath
                    if ($LASTEXITCODE -eq 0) {
                        $applyAnswer = Read-Host 'Apply these repairs now (creates a backup ZIP first)? (y/N)'
                        if ($applyAnswer -and $applyAnswer.Trim() -match '^[Yy]') {
                            & $repairScript -VaultPath $vaultPath -Apply
                        }
                    } else {
                        Write-Host "Repair preview failed (exit code $LASTEXITCODE); skipping apply prompt." -ForegroundColor Yellow
                    }
                }
            }
        }
        '6' {
            Invoke-Safe {
                if ($installedTasks.Count -gt 0) {
                    for ($index = 0; $index -lt $installedTasks.Count; $index++) {
                        Write-Host "[$($index + 1)] $($installedTasks[$index].Name) ($($installedTasks[$index].State))"
                    }
                    Write-Host '[V] Choose a vault and sync now'
                    $selection = Read-Host 'Select a task number, exact task name, V, or 0 to cancel'
                    if ($null -eq $selection) { return }
                    $trimmedSelection = $selection.Trim()
                    if ($trimmedSelection -notmatch '^(?i:v)$') {
                        $selectedTask = $null
                        if ($trimmedSelection -match '^[0-9]+$') {
                            $taskNumber = [int]$trimmedSelection
                            if ($taskNumber -gt 0 -and $taskNumber -le $installedTasks.Count) {
                                $selectedTask = $installedTasks[$taskNumber - 1]
                            }
                        } else {
                            foreach ($task in $installedTasks) {
                                if ([string]::Equals($task.Name, $trimmedSelection, [System.StringComparison]::OrdinalIgnoreCase)) {
                                    $selectedTask = $task
                                    break
                                }
                            }
                        }
                        if ($null -eq $selectedTask) { return }
                        if ($selectedTask.State -eq 'Disabled') {
                            throw 'The selected sync task is disabled. Enable it in Task Scheduler or choose V to sync a vault directly.'
                        }
                        $selectedTask.Task.Run($null) | Out-Null
                        Write-Host "Started scheduled sync task '$($selectedTask.Name)'."
                        return
                    }
                }
                $vaultPath = Get-VaultPathFromPicker -ManualPrompt 'Enter the full path to your Git-initialized Obsidian vault' -Vaults $discoveredVaults
                if (-not $vaultPath) { return }
                if (-not (Test-Path -LiteralPath $vaultPath -PathType Container)) { throw "Vault folder not found: $vaultPath" }
                $scriptPath = Join-Path $PSScriptRoot 'obsidian-github-sync\sync-vault-github.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'Vault sync script is not present next to setup.ps1.' }
                & $scriptPath -VaultPath $vaultPath -NoFilenames -LogPath $SyncLogPath -StatusPath $SyncStatusPath
            }
        }
        '7' {
            Invoke-Safe {
                if (-not (Test-Path -LiteralPath $SyncLogPath -PathType Leaf)) {
                    Write-Host "Sync log not found: $SyncLogPath"
                } else {
                    $linesRaw = Read-Host "Number of recent log lines to view (1-1000, press Enter for $DefaultLogLines)"
                    $lineCount = $DefaultLogLines
                    if ($linesRaw -and $linesRaw.Trim()) {
                        if (-not [int]::TryParse($linesRaw.Trim(), [ref]$lineCount) -or $lineCount -lt 1 -or $lineCount -gt 1000) {
                            throw 'Line count must be a whole number between 1 and 1000.'
                        }
                    }
                    $tailLines = @(Get-Content -LiteralPath $SyncLogPath -Tail $lineCount -Encoding UTF8)
                    if ($tailLines.Count -eq 0) {
                        Write-Host "Sync log is empty: $SyncLogPath"
                    } else {
                        foreach ($line in $tailLines) {
                            Write-Host $line
                        }
                    }
                }
            }
        }
        '8' {
            Invoke-Safe {
                $vaultPath = Get-VaultPathFromPicker -ManualPrompt 'Enter the full path to your Obsidian vault' -Vaults $discoveredVaults
                if (-not $vaultPath) { return }
                if (-not (Test-Path -LiteralPath $vaultPath -PathType Container)) { throw "Vault folder not found: $vaultPath" }
                $scriptPath = Join-Path $PSScriptRoot 'obsidian-github-sync\Initialize-VaultGit.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'Initialize-VaultGit.ps1 is not present next to setup.ps1.' }
                & $scriptPath -VaultPath $vaultPath -NoFilenames -LogPath $SyncLogPath -StatusPath $SyncStatusPath
            }
        }
        '9' {
            Invoke-Safe {
                $cliScript = Join-Path $PSScriptRoot 'obsidian-tools.ps1'
                if (-not (Test-Path -LiteralPath $cliScript -PathType Leaf)) { throw 'obsidian-tools.ps1 is not present next to setup.ps1.' }
                $action = Read-Host 'Install or remove the optional otw PATH shim? (I/U, 0 to cancel)'
                $action = if ($null -ne $action) { $action.Trim() } else { '' }
                if ($action -match '^(?i:i|install)$') {
                    & $cliScript install-shim
                } elseif ($action -match '^(?i:u|uninstall)$') {
                    & $cliScript uninstall-shim
                } elseif ($action -ne '0' -and -not [string]::IsNullOrWhiteSpace($action)) {
                    throw 'Enter I to install, U to remove, or 0 to cancel.'
                }
            }
        }
        '0' {
            Write-Host 'Goodbye.'
            return
        }
        default {
            Write-Host 'Invalid choice. Enter 0-9.' -ForegroundColor Yellow
        }
    }
}
