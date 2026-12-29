[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$VaultPath,
    [string]$TaskName = 'ObsidianVaultGitSync',
    [ValidateRange(1, 168)]
    [int]$IntervalHours = 1,
    [string]$Branch = 'main',
    [string]$Remote = 'origin',
    [switch]$NoFilenames,
    [ValidateSet('FastForwardOnly', 'Rebase', 'ConflictCopy')]
    [string]$SyncStrategy = 'FastForwardOnly',
    [ValidateRange(0, 1048576)]
    [int]$MaxFileMB = 95,
    [switch]$SkipSafetyGates,
    [switch]$NoPopup
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force

$syncScript = Join-Path $PSScriptRoot 'sync-vault-github.ps1'
if (-not (Test-Path -LiteralPath $syncScript)) {
    throw "sync-vault-github.ps1 not found at $syncScript"
}
[void](Assert-TaskName -Name $TaskName)
[void](Assert-GitRefName -Name $Branch -Kind branch)
[void](Assert-GitRefName -Name $Remote -Kind remote)

$cleanVault = Format-NormalizedPath -RawPath $VaultPath
if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
    throw "Vault folder not found: $cleanVault"
}
$resolvedVault = Get-NormalizedLocalPath -Path (Resolve-Path -LiteralPath $cleanVault).ProviderPath
if (-not (Test-Path -LiteralPath (Join-Path $resolvedVault '.git'))) {
    throw "Git repository not found at: $resolvedVault. Run 'git init -b main' and add an 'origin' remote first."
}

$git = Find-Git -ThrowIfMissing
$remoteResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'remote', 'get-url', '--', $Remote)
$remoteUrl = if ($remoteResult.ExitCode -eq 0) { ($remoteResult.Output | Out-String).Trim() } else { '' }
$nameResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'config', 'user.name')
$userName = if ($nameResult.ExitCode -eq 0) { ($nameResult.Output | Out-String).Trim() } else { '' }
$emailResult = Invoke-GitCapture -GitExe $git -GitArgs @('-C', $resolvedVault, 'config', 'user.email')
$userEmail = if ($emailResult.ExitCode -eq 0) { ($emailResult.Output | Out-String).Trim() } else { '' }

if (-not $remoteUrl) {
    throw "No '$Remote' remote configured in $resolvedVault. Add one with: git remote add $Remote <repo-url>"
}
if (-not (Test-Path -LiteralPath (Join-Path $resolvedVault '.gitignore') -PathType Leaf)) {
    Write-Warning "No .gitignore found in $resolvedVault. Add one before syncing so plugin data.json / .env / .trash/ are not pushed to GitHub."
}
if (-not $userName -or -not $userEmail) {
    Write-Warning "Git identity is missing (user.name/user.email). Commits will fail until you run:`n  git config --global user.name `"Your Name`"`n  git config --global user.email `"you@users.noreply.github.com`""
}

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$extraFlag = if ($NoFilenames) { ' -NoFilenames' } else { '' }
$safetyFlag = if ($SkipSafetyGates) { ' -SkipSafetyGates' } else { '' }
$popupFlag = if ($NoPopup) { ' -NoPopup' } else { '' }
# Escape trailing backslash (e.g. drive root D:\) so it does not escape the closing quote in powershell.exe args
$cliVault = if ($resolvedVault.EndsWith('\')) { "$resolvedVault\" } else { $resolvedVault }
$argLine = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$syncScript`" -VaultPath `"$cliVault`" -Branch `"$Branch`" -Remote `"$Remote`" -SyncStrategy `"$SyncStrategy`" -MaxFileMB $MaxFileMB$extraFlag$safetyFlag$popupFlag"
if ($PSCmdlet.ShouldProcess($TaskName, "Register scheduled task to sync '$resolvedVault' every $IntervalHours hour(s)")) {
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $argLine
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Hours $IntervalHours)
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
    Write-Output "Registered '$TaskName' to sync '$resolvedVault' every $IntervalHours hour(s)."
    Write-Output "Logs: $env:LOCALAPPDATA\ObsidianVaultGitSync\sync.log"
    Write-Output 'Note: Do not move or delete this folder after installing, or run uninstall-hourly-task.ps1 first.'
}
