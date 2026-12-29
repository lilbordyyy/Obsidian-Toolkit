[CmdletBinding()]
param(
    [string]$SyncLogPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\sync.log'),
    [string]$SyncStatusPath = (Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\status.json'),
    [ValidateRange(1, 1000)]
    [int]$DefaultLogLines = 30
)

$ErrorActionPreference = 'Stop'

function Invoke-Safe {
    param([scriptblock]$Action)
    try {
        & $Action
    } catch {
        Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Format-CleanPath {
    param([string]$RawPath)
    if ($null -eq $RawPath) { return '' }
    $cleaned = $RawPath.Trim().Trim('"', "'")
    if (-not $cleaned) { return '' }
    if ($cleaned -match '^[A-Za-z]:[/\\]*$') {
        return ($cleaned.Substring(0, 2) + '\')
    }
    return $cleaned.TrimEnd('\', '/')
}

function Read-CleanPath {
    param([string]$Prompt)
    $raw = Read-Host $Prompt
    return (Format-CleanPath -RawPath $raw)
}

function Find-Git {
    $candidates = @(
        'C:\Program Files\Git\cmd\git.exe',
        'C:\Program Files (x86)\Git\cmd\git.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Find-MarkItDown {
    $cmd = Get-Command markitdown -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $localExe = Join-Path $env:USERPROFILE '.local\bin\markitdown.exe'
        if (Test-Path -LiteralPath $localExe -PathType Leaf) { return $localExe }
    }
    return $null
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

function Get-VaultDisplayName {
    param([string]$VaultPath)
    if ($VaultPath -match '^[A-Za-z]:\\$') { return $VaultPath }
    $leaf = [System.IO.Path]::GetFileName($VaultPath.TrimEnd('\', '/'))
    if ([string]::IsNullOrWhiteSpace($leaf)) { return $VaultPath }
    return $leaf
}

function Get-MapValue {
    param(
        $Container,
        [string]$Key
    )
    if ($null -eq $Container) { return $null }
    if ($Container -is [System.Collections.IDictionary]) {
        if ($null -ne $Container.PSObject.Methods['ContainsKey']) {
            if ($Container.ContainsKey($Key)) { return $Container[$Key] }
            return $null
        }
        if ($Container.Contains($Key)) { return $Container[$Key] }
        return $null
    }
    $prop = $Container.PSObject.Properties[$Key]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Get-DiscoveredVaults {
    if ([string]::IsNullOrWhiteSpace($env:APPDATA)) { return @() }
    try {
        $settingsPath = Join-Path $env:APPDATA 'Obsidian\obsidian.json'
        if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) { return @() }
        $jsonText = [System.IO.File]::ReadAllText($settingsPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($jsonText)) { return @() }

        $entries = New-Object 'System.Collections.Generic.List[object]'
        $jsonDocType = 'System.Text.Json.JsonDocument' -as [type]
        if ($null -eq $jsonDocType) {
            $jsonDocType = 'System.Text.Json.JsonDocument, System.Text.Json' -as [type]
        }

        if ($null -ne $jsonDocType) {
            $document = $jsonDocType::Parse($jsonText)
            try {
                $root = $document.RootElement
                if ($root.ValueKind.ToString() -eq 'Object') {
                    foreach ($rootProp in $root.EnumerateObject()) {
                        if ($rootProp.Name -cne 'vaults' -or $rootProp.Value.ValueKind.ToString() -ne 'Object') { continue }
                        foreach ($vaultElement in $rootProp.Value.EnumerateObject()) {
                            $value = $vaultElement.Value
                            if ($value.ValueKind.ToString() -ne 'Object') { continue }
                            $rawVaultPath = $null
                            $open = $false
                            $timestamp = [int64]0
                            foreach ($fieldProp in $value.EnumerateObject()) {
                                if ($fieldProp.Name -ceq 'path' -and $fieldProp.Value.ValueKind.ToString() -eq 'String') {
                                    $rawVaultPath = $fieldProp.Value.GetString()
                                } elseif ($fieldProp.Name -ceq 'open' -and ($fieldProp.Value.ValueKind.ToString() -eq 'True' -or $fieldProp.Value.ValueKind.ToString() -eq 'False')) {
                                    $open = $fieldProp.Value.GetBoolean()
                                } elseif ($fieldProp.Name -ceq 'ts' -and $fieldProp.Value.ValueKind.ToString() -eq 'Number') {
                                    $tmpTs = [int64]0
                                    if ($fieldProp.Value.TryGetInt64([ref]$tmpTs)) {
                                        $timestamp = $tmpTs
                                    }
                                }
                            }
                            if ([string]::IsNullOrWhiteSpace($rawVaultPath)) { continue }
                            $vaultPath = Format-CleanPath -RawPath $rawVaultPath
                            if (-not $vaultPath) { continue }
                            $entries.Add([PSCustomObject]@{
                                Name      = (Get-VaultDisplayName -VaultPath $vaultPath)
                                Path      = $vaultPath
                                Open      = $open
                                Timestamp = $timestamp
                            })
                        }
                    }
                }
            } finally {
                $document.Dispose()
            }
        } else {
            $parsed = $null
            try {
                Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
                $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
                $serializer.MaxJsonLength = [int]::MaxValue
                $parsed = $serializer.DeserializeObject($jsonText)
            } catch {
                $parsed = ConvertFrom-Json -InputObject $jsonText -ErrorAction Stop
            }

            $vaultEntries = Get-MapValue -Container $parsed -Key 'vaults'

            $rawItems = New-Object 'System.Collections.Generic.List[object]'
            if ($vaultEntries -is [System.Collections.IDictionary]) {
                foreach ($ve in $vaultEntries.GetEnumerator()) {
                    $rawItems.Add($ve.Value)
                }
            } elseif ($null -ne $vaultEntries) {
                foreach ($prop in @($vaultEntries.PSObject.Properties)) {
                    $rawItems.Add($prop.Value)
                }
            }

            foreach ($value in $rawItems) {
                if ($null -eq $value) { continue }
                $rawVaultPath = Get-MapValue -Container $value -Key 'path'
                $rawOpen = Get-MapValue -Container $value -Key 'open'
                $rawTs = Get-MapValue -Container $value -Key 'ts'
                $open = if ($rawOpen -is [bool]) { $rawOpen } else { $false }
                $timestamp = [long]0
                if ($null -ne $rawTs) {
                    [void][long]::TryParse(
                        [string]$rawTs,
                        [System.Globalization.NumberStyles]::Integer,
                        [System.Globalization.CultureInfo]::InvariantCulture,
                        [ref]$timestamp
                    )
                }
                if (-not ($rawVaultPath -is [string])) { continue }
                $vaultPath = Format-CleanPath -RawPath $rawVaultPath
                if (-not $vaultPath) { continue }
                $entries.Add([PSCustomObject]@{
                    Name      = (Get-VaultDisplayName -VaultPath $vaultPath)
                    Path      = $vaultPath
                    Open      = $open
                    Timestamp = $timestamp
                })
            }
        }

        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $existing = New-Object 'System.Collections.Generic.List[object]'
        foreach ($entry in $entries) {
            if (-not (Test-Path -LiteralPath $entry.Path -PathType Container)) { continue }
            $normKey = $entry.Path.Replace('/', '\')
            if ($seen.Add($normKey)) { $existing.Add($entry) }
        }
        return @($existing | Sort-Object @{ Expression = 'Open'; Descending = $true }, @{ Expression = 'Timestamp'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
    } catch {
        return @()
    }
}

function Get-InstalledSyncTasks {
    $tasks = New-Object 'System.Collections.Generic.List[object]'
    try {
        $schedule = New-Object -ComObject Schedule.Service
        $schedule.Connect()
        $rootFolder = $schedule.GetFolder('\')
        foreach ($task in $rootFolder.GetTasks(1)) {
            $isSyncTask = $false
            try {
                foreach ($action in $task.Definition.Actions) {
                    if ([int]$action.Type -ne 0) { continue }
                    $actArgs = [string]$action.Arguments
                    if ($actArgs -match '(?i)sync-vault-github\.ps1') {
                        $isSyncTask = $true
                        break
                    }
                }
            } catch {}
            if (-not $isSyncTask -and $task.Name -notmatch '(?i)obsidian.*sync|sync.*obsidian') { continue }
            $stateNames = @{
                0 = 'Unknown'
                1 = 'Disabled'
                2 = 'Queued'
                3 = 'Ready'
                4 = 'Running'
            }
            $stateNumber = [int]$task.State
            $state = if ($stateNames.ContainsKey($stateNumber)) { $stateNames[$stateNumber] } else { $stateNumber.ToString() }
            $lastResult = $null
            try { $lastResult = [int64]$task.LastTaskResult } catch {}
            $lastResultText = if ($state -eq 'Disabled') {
                if ($null -ne $lastResult) { "Last result: $lastResult" } else { 'Last result: unknown' }
            } elseif ($null -ne $lastResult -and $lastResult -eq 267011) {
                'Has not run yet (267011)'
            } elseif ($null -ne $lastResult -and $lastResult -eq 0) {
                'Last result: 0 (OK)'
            } elseif ($null -ne $lastResult) {
                "Last result: $lastResult"
            } else {
                'Last result: unknown'
            }
            $tasks.Add([PSCustomObject]@{
                Name           = [string]$task.Name
                Task           = $task
                State          = $state
                LastResult     = $lastResult
                LastResultText = $lastResultText
            })
        }
    } catch {
        Write-Host "[WARN] Scheduled task status unavailable: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    return @($tasks | Sort-Object Name)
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
            $syncStatus = Get-Content -LiteralPath $SyncStatusPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            $syncOutcome = if ($syncStatus.outcome) { $syncStatus.outcome } else { 'Unknown' }
            $syncText = "Vault sync health: $syncOutcome"
            if ([int]$syncStatus.consecutiveFailures -gt 0) {
                $syncText += " ($($syncStatus.consecutiveFailures) consecutive failure(s))"
            }
            if ($syncStatus.lastErrorReason) { $syncText += " - $($syncStatus.lastErrorReason)" }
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
    $directPath = Format-CleanPath -RawPath $selection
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
    Write-Host '=== Obsidian Tools for Windows ==='
    Write-Host '1. Install MarkItDown Explorer right-click menu'
    Write-Host '2. Uninstall MarkItDown Explorer right-click menu'
    Write-Host '3. Install Hourly Obsidian GitHub Sync task'
    Write-Host '4. Uninstall Hourly Obsidian GitHub Sync task'
    Write-Host '5. Run Vault Health Check'
    Write-Host '6. Sync Vault Now'
    Write-Host '7. View Sync Log'
    Write-Host '8. Bootstrap Vault for Git Sync'
    Write-Host '0. Exit'
    $choice = Read-Host 'Select an option (0-8)'
    if ($null -eq $choice) {
        Write-Host 'Goodbye.'
        return
    }

    switch ($choice.Trim()) {
        '1' {
            Invoke-Safe {
                $scriptPath = Join-Path $PSScriptRoot 'markitdown-explorer\install-context-menu.ps1'
                if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw 'MarkItDown installer is not present next to setup.ps1.' }
                & $scriptPath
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
                        & $initializeScript -VaultPath $vaultPath -Branch $branch -Remote $remote -NoFilenames:$noFilenames -LogPath $SyncLogPath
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
                & $scriptPath -VaultPath $vaultPath
                $repairAnswer = Read-Host 'Preview optional vault repairs? (y/N)'
                if ($repairAnswer -and $repairAnswer.Trim() -match '^[Yy]') {
                    $repairScript = Join-Path $PSScriptRoot 'vault-health-check\Repair-VaultHealth.ps1'
                    if (-not (Test-Path -LiteralPath $repairScript -PathType Leaf)) { throw 'Vault repair script is not present next to setup.ps1.' }
                    & $repairScript -VaultPath $vaultPath
                    $applyAnswer = Read-Host 'Apply these repairs now (creates a backup ZIP first)? (y/N)'
                    if ($applyAnswer -and $applyAnswer.Trim() -match '^[Yy]') {
                        & $repairScript -VaultPath $vaultPath -Apply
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
                & $scriptPath -VaultPath $vaultPath -NoFilenames -LogPath $SyncLogPath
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
                & $scriptPath -VaultPath $vaultPath -NoFilenames -LogPath $SyncLogPath
            }
        }
        '0' {
            Write-Host 'Goodbye.'
            return
        }
        default {
            Write-Host 'Invalid choice. Enter 0-8.' -ForegroundColor Yellow
        }
    }
}
