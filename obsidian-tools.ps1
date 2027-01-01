[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [Parameter(Position = 1)][string]$Action = '',
    [Parameter(Position = 2, ValueFromRemainingArguments = $true)][string[]]$RemainingArgs = @(),
    [string]$Vault,
    [string]$ConfigPath,
    [string]$Branch,
    [string]$Remote,
    [string]$InputPath,
    [ValidateRange(1, 3600)][int]$TimeoutSeconds,
    [string]$OutputDir,
    [string]$BackupDir,
    [ValidateRange(0, 1048576)][int]$MaxFileSizeMB,
    [ValidateSet('FastForwardOnly', 'Rebase', 'ConflictCopy')][string]$SyncStrategy,
    [ValidateRange(0, 1048576)][int]$MaxFileMB,
    [ValidateSet('Text', 'Json')][string]$OutputFormat,
    [string]$ReportPath,
    [string]$LogPath,
    [string]$StatusPath,
    [string]$BinDir,
    [string]$RegistryPath = 'HKCU:\Environment',
    [string]$RemoteUrl,
    [string]$UserName,
    [string]$UserEmail,
    [string]$Key,
    [string]$Value,
    [switch]$Frontmatter,
    [switch]$NoFrontmatter,
    [switch]$IncludeExtraFormats,
    [switch]$NoExtraFormats,
    [switch]$Recursive,
    [switch]$NoRecursive,
    [switch]$NoFilenames,
    [switch]$ShowFilenames,
    [switch]$NoPopup,
    [switch]$SkipLinks,
    [switch]$SkipOrphans,
    [switch]$SkipAttachments,
    [switch]$SkipFrontmatter,
    [switch]$SkipSafetyGates,
    [switch]$NonInteractive,
    [switch]$SkipInitialSync
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\ObsidianTools.Common.psm1') -Force

function Write-CliHelp {
    Write-Output 'Obsidian Toolkit'
    Write-Output 'Usage: obsidian-tools.ps1 <status|check|sync|convert|init|setup|config|install-shim|uninstall-shim|help> [options]'
    Write-Output 'Common options: -Vault <name-or-path> -ConfigPath <path>'
    Write-Output 'Configure defaults with: obsidian-tools.ps1 config set <key> <value>'
    Write-Output 'The otw command shim is opt-in: use install-shim, then uninstall-shim to remove it.'
}

function Get-EffectiveConfig {
    return (Get-ObsidianToolsConfig -ConfigPath $ConfigPath)
}

function Get-EffectiveVault {
    return (Resolve-VaultPath -Vault $Vault -ConfigPath $ConfigPath)
}

function Invoke-ToolkitScript {
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [hashtable]$ScriptArguments = @{},
        [switch]$PropagateExitCode
    )
    $scriptPath = Join-Path $PSScriptRoot $RelativePath
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        throw "Toolkit script not found: $scriptPath"
    }
    $global:LASTEXITCODE = 0
    & $scriptPath @ScriptArguments
    if ($PropagateExitCode -and $null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}

function Get-EffectiveString {
    param([bool]$Explicit, [string]$Value, [string]$ConfiguredValue, [string]$Fallback)
    if ($Explicit) { return $Value }
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredValue)) { return $ConfiguredValue }
    return $Fallback
}

function Get-EffectiveBoolean {
    param([bool]$PositiveIsSet, [bool]$NegativeIsSet, [bool]$ConfiguredValue)
    if ($PositiveIsSet) { return $true }
    if ($NegativeIsSet) { return $false }
    return $ConfiguredValue
}

function Get-RegistrySubKeyPath {
    param([string]$Path)
    if ($Path -match '^HKCU:\\(.+)$') {
        return $Matches[1]
    }
    throw "Invalid RegistryPath '$Path'. User PATH updates must remain under HKCU:\."
}

function Get-RegistryPathValue {
    param([string]$Path)
    $subKeyPath = Get-RegistrySubKeyPath -Path $Path
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subKeyPath, $false)
    if ($null -eq $key) { return '' }
    try {
        $raw = $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($null -eq $raw) { return '' }
        return [string]$raw
    } finally {
        $key.Dispose()
    }
}

function Set-RegistryPathValue {
    param([string]$Path, [string]$NewValue)
    $subKeyPath = Get-RegistrySubKeyPath -Path $Path
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($subKeyPath, $true)
    try {
        $valueKind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        if ($null -ne $key.GetValue('Path', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)) {
            $valueKind = $key.GetValueKind('Path')
        }
        $key.SetValue('Path', $NewValue, $valueKind)
    } finally {
        $key.Dispose()
    }
}

function Send-EnvironmentChangeBroadcast {
    param([string]$Path)
    if ($WhatIfPreference) { return }
    $normalizedRegPath = if ($null -eq $Path) { '' } else { $Path.Trim().TrimEnd('\') }
    if (-not [string]::Equals($normalizedRegPath, 'HKCU:\Environment', [System.StringComparison]::OrdinalIgnoreCase)) {
        return
    }
    try {
        if (-not ('ObsidianTools.NativeEnvBroadcast' -as [type])) {
            Add-Type -Namespace 'ObsidianTools' -Name 'NativeEnvBroadcast' -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Auto)]
public static extern System.IntPtr SendMessageTimeout(
    System.IntPtr hWnd,
    uint Msg,
    System.UIntPtr wParam,
    string lParam,
    uint fuFlags,
    uint uTimeout,
    out System.UIntPtr lpdwResult);
'@
        }
        [System.UIntPtr]$result = [System.UIntPtr]::Zero
        [void][ObsidianTools.NativeEnvBroadcast]::SendMessageTimeout(
            [System.IntPtr]0xffff,
            0x001A,
            [System.UIntPtr]::Zero,
            'Environment',
            0x0002,
            1000,
            [ref]$result
        )
    } catch {
        # Best-effort broadcast; new shells will still read the updated registry value.
    }
}

function Get-ShimDirectory {
    if (-not [string]::IsNullOrWhiteSpace($BinDir)) { return (Get-NormalizedLocalPath -Path $BinDir) }
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { throw 'LOCALAPPDATA is not available; supply -BinDir.' }
    return (Get-NormalizedLocalPath -Path (Join-Path $env:LOCALAPPDATA 'ObsidianTools\bin'))
}

function Assert-UserRegistryPath {
    if ([string]::IsNullOrWhiteSpace($RegistryPath) -or $RegistryPath -notmatch '^HKCU:\\') {
        throw "Invalid RegistryPath '$RegistryPath'. User PATH updates must remain under HKCU:\."
    }
}

function Invoke-InstallShim {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()
    Assert-UserRegistryPath
    $directory = Get-ShimDirectory
    $shimPath = Join-Path $directory 'otw.cmd'
    $cliPath = Join-Path $PSScriptRoot 'obsidian-tools.ps1'
    if ($cliPath -match '[\r\n"]') {
        throw "Invalid toolkit script path '$cliPath'. Quotes and newlines are not allowed in the otw shim."
    }
    $hasNonAscii = $false
    foreach ($ch in $cliPath.ToCharArray()) {
        if ([int]$ch -gt 127) { $hasNonAscii = $true; break }
    }
    $cmdCliPath = $cliPath.Replace('%', '%%')
    $headerLines = @('@echo off')
    if ($hasNonAscii) { $headerLines += 'chcp 65001 >nul' }
    $commandLines = $headerLines + @(
        'setlocal'
        'set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"'
        "set `"CLI_SCRIPT=$cmdCliPath`""
        'if not exist "%CLI_SCRIPT%" ('
        '    echo ERROR: obsidian-tools.ps1 was not found at "%CLI_SCRIPT%".'
        '    endlocal & exit /b 1'
        ')'
        '"%PS_EXE%" -NoProfile -ExecutionPolicy Bypass -File "%CLI_SCRIPT%" %*'
        'set "EXIT_CODE=%ERRORLEVEL%"'
        'endlocal & exit /b %EXIT_CODE%'
    )
    $commandText = $commandLines -join "`r`n"
    $encoding = if ($hasNonAscii) { New-Object System.Text.UTF8Encoding($false) } else { [System.Text.Encoding]::ASCII }
    $currentPath = Get-RegistryPathValue -Path $RegistryPath
    $pathEntries = @($currentPath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $alreadyPresent = $false
    foreach ($entry in $pathEntries) {
        $cleanEntry = $entry.Trim().Trim('"')
        if ([string]::Equals($cleanEntry.TrimEnd('\'), $directory.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            $alreadyPresent = $true
        }
    }
    $wroteShim = $false
    if ($PSCmdlet.ShouldProcess($shimPath, 'Write the opt-in otw command shim')) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            [void][System.IO.Directory]::CreateDirectory($directory)
        }
        [System.IO.File]::WriteAllText($shimPath, ($commandText + "`r`n"), $encoding)
        $wroteShim = $true
    }
    $addedPath = $false
    if (-not $alreadyPresent) {
        if ($PSCmdlet.ShouldProcess($RegistryPath, "Add '$directory' to the current user's PATH")) {
            $updatedEntries = @($pathEntries + $directory)
            Set-RegistryPathValue -Path $RegistryPath -NewValue ($updatedEntries -join ';')
            Send-EnvironmentChangeBroadcast -Path $RegistryPath
            $addedPath = $true
        }
    }
    if ($wroteShim) {
        Write-Output "otw shim: $shimPath"
    }
    if ($alreadyPresent) {
        Write-Output 'User PATH already contains the shim directory.'
    } elseif ($addedPath) {
        Write-Output "Added the shim directory to user PATH at $RegistryPath."
    }
}

function Invoke-UninstallShim {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()
    Assert-UserRegistryPath
    $directory = Get-ShimDirectory
    $shimPath = Join-Path $directory 'otw.cmd'
    $currentPath = Get-RegistryPathValue -Path $RegistryPath
    $remainingEntries = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in @($currentPath -split ';')) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $cleanEntry = $entry.Trim().Trim('"')
        if ([string]::Equals($cleanEntry.TrimEnd('\'), $directory.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $remainingEntries.Add($entry)
    }
    $didChange = $false
    if ($remainingEntries.Count -ne @($currentPath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count) {
        if ($PSCmdlet.ShouldProcess($RegistryPath, "Remove '$directory' from the current user's PATH")) {
            Set-RegistryPathValue -Path $RegistryPath -NewValue ($remainingEntries -join ';')
            Send-EnvironmentChangeBroadcast -Path $RegistryPath
            $didChange = $true
        }
    }
    if (Test-Path -LiteralPath $shimPath -PathType Leaf) {
        if ($PSCmdlet.ShouldProcess($shimPath, 'Remove the otw command shim')) {
            Remove-Item -LiteralPath $shimPath -Force
            $didChange = $true
        }
    }
    if (Test-Path -LiteralPath $directory -PathType Container) {
        $remainingFiles = @(Get-ChildItem -LiteralPath $directory -Force)
        if ($remainingFiles.Count -eq 0 -and $PSCmdlet.ShouldProcess($directory, 'Remove the empty otw shim directory')) {
            Remove-Item -LiteralPath $directory -Force
            $didChange = $true
        }
    }
    if ($didChange -or -not $WhatIfPreference) {
        Write-Output "Removed otw shim from $directory."
    }
}

try {
    $config = Get-EffectiveConfig
    switch ($Command.ToLowerInvariant()) {
        { $_ -in @('help', '-h', '--help', '/?') } {
            Write-CliHelp
        }
        'status' {
            $vaults = @(Get-DiscoveredVaults)
            $tasks = @(Get-InstalledSyncTasks)
            $gitExe = Find-Git
            $markItDownExe = Find-MarkItDown
            Write-Output "Git: $(if ($gitExe) { 'available' } else { 'not found' })"
            Write-Output "MarkItDown: $(if ($markItDownExe) { 'available' } else { 'not found' })"
            if ($tasks.Count -eq 0) {
                Write-Output 'Obsidian sync tasks: none found'
            } else {
                Write-Output "Obsidian sync tasks: $($tasks.Count) found"
                foreach ($task in $tasks) { Write-Output "  $($task.Name): $($task.State), $($task.LastResultText)" }
            }
            Write-Output "Discovered Obsidian vaults: $($vaults.Count)"
            foreach ($entry in $vaults) { Write-Output "  $($entry.Name) ($($entry.Path))" }
            if ($config.defaultVault) {
                try { Write-Output "Default vault: $(Resolve-VaultPath -Vault $null -ConfigPath $ConfigPath)" }
                catch { Write-Output "Default vault: $($config.defaultVault) (not found)" }
            }
        }
        'check' {
            $vaultPath = Get-EffectiveVault
            $arguments = @{ VaultPath = $vaultPath }
            $effectiveBackupDir = Get-EffectiveString -Explicit ($PSBoundParameters.ContainsKey('BackupDir')) -Value $BackupDir -ConfiguredValue ([string]$config.backupDir) -Fallback ''
            if ($effectiveBackupDir) { $arguments.BackupDir = $effectiveBackupDir }
            if ($PSBoundParameters.ContainsKey('MaxFileSizeMB')) {
                $arguments.MaxFileSizeMB = $MaxFileSizeMB
            } elseif ($null -ne $config.maxFileSizeMB) {
                $arguments.MaxFileSizeMB = [int]$config.maxFileSizeMB
            }
            if ($PSBoundParameters.ContainsKey('OutputFormat')) { $arguments.OutputFormat = $OutputFormat }
            if ($PSBoundParameters.ContainsKey('ReportPath')) { $arguments.ReportPath = $ReportPath }
            if ($SkipLinks) { $arguments.SkipLinks = $true }
            if ($SkipOrphans) { $arguments.SkipOrphans = $true }
            if ($SkipAttachments) { $arguments.SkipAttachments = $true }
            if ($SkipFrontmatter) { $arguments.SkipFrontmatter = $true }
            Invoke-ToolkitScript -RelativePath 'vault-health-check\Test-VaultHealth.ps1' -ScriptArguments $arguments -PropagateExitCode
        }
        'sync' {
            $vaultPath = Get-EffectiveVault
            $arguments = @{
                VaultPath = $vaultPath
                Branch    = (Get-EffectiveString -Explicit ($PSBoundParameters.ContainsKey('Branch')) -Value $Branch -ConfiguredValue $config.branch -Fallback 'main')
                Remote    = (Get-EffectiveString -Explicit ($PSBoundParameters.ContainsKey('Remote')) -Value $Remote -ConfiguredValue $config.remote -Fallback 'origin')
                LogPath   = if ($PSBoundParameters.ContainsKey('LogPath')) { $LogPath } else { Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\sync.log' }
            }
            if ($PSBoundParameters.ContainsKey('SyncStrategy')) { $arguments.SyncStrategy = $SyncStrategy }
            if ($PSBoundParameters.ContainsKey('MaxFileMB')) { $arguments.MaxFileMB = $MaxFileMB }
            if ($SkipSafetyGates) { $arguments.SkipSafetyGates = $true }
            if ($PSBoundParameters.ContainsKey('StatusPath') -and -not [string]::IsNullOrWhiteSpace($StatusPath)) { $arguments.StatusPath = $StatusPath }
            if (Get-EffectiveBoolean -PositiveIsSet ($PSBoundParameters.ContainsKey('NoFilenames')) -NegativeIsSet ($PSBoundParameters.ContainsKey('ShowFilenames')) -ConfiguredValue ([bool]$config.noFilenames)) { $arguments.NoFilenames = $true }
            if ($NoPopup) { $arguments.NoPopup = $true }
            Invoke-ToolkitScript -RelativePath 'obsidian-github-sync\sync-vault-github.ps1' -ScriptArguments $arguments
        }
        'convert' {
            if ([string]::IsNullOrWhiteSpace($InputPath)) { throw 'convert requires -InputPath.' }
            $arguments = @{
                InputPath       = $InputPath
                TimeoutSeconds  = if ($PSBoundParameters.ContainsKey('TimeoutSeconds')) { $TimeoutSeconds } else { [int]$config.timeoutSeconds }
            }
            if ($PSBoundParameters.ContainsKey('OutputDir')) {
                $arguments.OutputDir = $OutputDir
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$config.outputDir)) {
                $arguments.OutputDir = [string]$config.outputDir
            }
            $useFrontmatter = Get-EffectiveBoolean -PositiveIsSet ($PSBoundParameters.ContainsKey('Frontmatter')) -NegativeIsSet ($PSBoundParameters.ContainsKey('NoFrontmatter')) -ConfiguredValue ([bool]$config.frontmatter)
            if ($useFrontmatter) { $arguments.Frontmatter = $true }
            $useExtra = Get-EffectiveBoolean -PositiveIsSet ($PSBoundParameters.ContainsKey('IncludeExtraFormats')) -NegativeIsSet ($PSBoundParameters.ContainsKey('NoExtraFormats')) -ConfiguredValue ([bool]$config.includeExtraFormats)
            $arguments.Extensions = if ($useExtra) { @('.pdf', '.docx', '.pptx', '.xlsx', '.epub', '.html', '.htm', '.csv') } else { @('.pdf', '.docx', '.pptx', '.xlsx') }
            if (Get-EffectiveBoolean -PositiveIsSet ($PSBoundParameters.ContainsKey('Recursive')) -NegativeIsSet ($PSBoundParameters.ContainsKey('NoRecursive')) -ConfiguredValue ([bool]$config.recursive)) { $arguments.Recursive = $true }
            if ($NoPopup) { $arguments.NoPopup = $true }
            Invoke-ToolkitScript -RelativePath 'markitdown-explorer\convert-to-markdown.ps1' -ScriptArguments $arguments -PropagateExitCode
        }
        'init' {
            $vaultPath = Get-EffectiveVault
            $arguments = @{
                VaultPath = $vaultPath
                Branch    = (Get-EffectiveString -Explicit ($PSBoundParameters.ContainsKey('Branch')) -Value $Branch -ConfiguredValue $config.branch -Fallback 'main')
                Remote    = (Get-EffectiveString -Explicit ($PSBoundParameters.ContainsKey('Remote')) -Value $Remote -ConfiguredValue $config.remote -Fallback 'origin')
            }
            if (Get-EffectiveBoolean -PositiveIsSet ($PSBoundParameters.ContainsKey('NoFilenames')) -NegativeIsSet ($PSBoundParameters.ContainsKey('ShowFilenames')) -ConfiguredValue ([bool]$config.noFilenames)) { $arguments.NoFilenames = $true }
            if ($PSBoundParameters.ContainsKey('RemoteUrl')) { $arguments.RemoteUrl = $RemoteUrl }
            if ($PSBoundParameters.ContainsKey('UserName')) { $arguments.UserName = $UserName }
            if ($PSBoundParameters.ContainsKey('UserEmail')) { $arguments.UserEmail = $UserEmail }
            if ($PSBoundParameters.ContainsKey('LogPath')) { $arguments.LogPath = $LogPath }
            if ($NoPopup) { $arguments.NoPopup = $true }
            if ($NonInteractive) { $arguments.NonInteractive = $true }
            if ($SkipInitialSync) { $arguments.SkipInitialSync = $true }
            Invoke-ToolkitScript -RelativePath 'obsidian-github-sync\Initialize-VaultGit.ps1' -ScriptArguments $arguments
        }
        'setup' {
            Invoke-ToolkitScript -RelativePath 'setup.ps1'
        }
        'config' {
            $configuration = Get-EffectiveConfig
            if ($Action -ieq 'set') {
                $hasKeyParam = $PSBoundParameters.ContainsKey('Key')
                $hasValueParam = $PSBoundParameters.ContainsKey('Value')
                $positionalIndex = 0
                $propertyName = $null
                if ($hasKeyParam) {
                    $propertyName = $Key
                } elseif ($RemainingArgs.Count -gt $positionalIndex) {
                    $propertyName = $RemainingArgs[$positionalIndex]
                    $positionalIndex++
                }
                $hasValue = $false
                $propertyValue = $null
                if ($hasValueParam) {
                    $propertyValue = $Value
                    $hasValue = $true
                } elseif ($RemainingArgs.Count -gt $positionalIndex) {
                    $propertyValue = $RemainingArgs[$positionalIndex]
                    $hasValue = $true
                }
                if ([string]::IsNullOrWhiteSpace($propertyName) -or -not $hasValue) {
                    throw 'config set requires a key and value.'
                }
                if (-not $configuration.Contains($propertyName)) { throw "Unknown configuration key '$propertyName'." }
                $current = $configuration[$propertyName]
                if ($current -is [bool]) {
                    $parsedBoolean = $false
                    if (-not [bool]::TryParse($propertyValue, [ref]$parsedBoolean)) { throw "Configuration value '$propertyName' must be true or false." }
                    $configuration[$propertyName] = $parsedBoolean
                } elseif ($current -is [int]) {
                    $parsedNumber = 0
                    $minAllowed = if ($propertyName -eq 'maxFileSizeMB') { 0 } else { 1 }
                    $maxAllowed = if ($propertyName -eq 'maxFileSizeMB') { 1048576 } else { 3600 }
                    if (-not [int]::TryParse($propertyValue, [ref]$parsedNumber) -or $parsedNumber -lt $minAllowed -or $parsedNumber -gt $maxAllowed) {
                        throw "Configuration value '$propertyName' must be an integer between $minAllowed and $maxAllowed."
                    }
                    $configuration[$propertyName] = $parsedNumber
                } else {
                    $strVal = [string]$propertyValue
                    if (($propertyName -eq 'branch' -or $propertyName -eq 'remote') -and -not [string]::IsNullOrWhiteSpace($strVal)) {
                        [void](Assert-GitRefName -Name $strVal -Kind $propertyName)
                    }
                    $configuration[$propertyName] = $strVal
                }
                $savedPath = Save-ObsidianToolsConfig -Config $configuration -ConfigPath $ConfigPath
                Write-Output "Saved configuration: $savedPath"
            } elseif ($Action -ieq 'reset') {
                $savedPath = Save-ObsidianToolsConfig -Config (Get-ObsidianToolsConfigDefaults) -ConfigPath $ConfigPath
                Write-Output "Reset configuration: $savedPath"
            } elseif ($Action -eq '' -or $Action -ieq 'show') {
                Write-Output (ConvertTo-Json -InputObject $configuration -Depth 8)
            } else {
                throw "Unknown config action '$Action'. Use config, config show, config set <key> <value>, or config reset."
            }
        }
        'install-shim' {
            Invoke-InstallShim
        }
        'uninstall-shim' {
            Invoke-UninstallShim
        }
        default {
            Write-CliHelp
            throw "Unknown command '$Command'."
        }
    }
} catch {
    Write-Error $_.Exception.Message
    exit 1
}
