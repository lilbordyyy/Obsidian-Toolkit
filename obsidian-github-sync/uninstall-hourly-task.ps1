[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TaskName = 'ObsidianVaultGitSync',
    [string]$MatchingScriptPath = ''
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force

if (-not [string]::IsNullOrWhiteSpace($MatchingScriptPath)) {
    $normalizedTarget = (Get-NormalizedLocalPath -Path $MatchingScriptPath).ToLowerInvariant()
    $matchedTasks = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in @(Get-InstalledSyncTasks)) {
        if ($null -eq $entry -or $null -eq $entry.Task) { continue }
        $matchesScript = $false
        try {
            foreach ($action in $entry.Task.Definition.Actions) {
                $argsText = [string]$action.Arguments
                if ($argsText -and $argsText.Replace('/', '\').ToLowerInvariant().Contains($normalizedTarget)) {
                    $matchesScript = $true
                    break
                }
            }
        } catch {}
        if ($matchesScript) {
            $matchedTasks.Add([string]$entry.Name)
        }
    }
    if ($matchedTasks.Count -eq 0) {
        Write-Output "No scheduled tasks matching '$MatchingScriptPath' found."
    } else {
        foreach ($matchedName in $matchedTasks) {
            $status = Remove-RootScheduledTask -TaskName $matchedName -WhatIf:$WhatIfPreference -Confirm:$ConfirmPreference
            if ($status -eq 'Removed') {
                Write-Output "Removed scheduled task '$matchedName'."
            } elseif ($status -eq 'NotFound') {
                Write-Output "Scheduled task '$matchedName' not found."
            }
        }
    }
    return
}

[void](Assert-TaskName -Name $TaskName)
$status = Remove-RootScheduledTask -TaskName $TaskName -WhatIf:$WhatIfPreference -Confirm:$ConfirmPreference
if ($status -eq 'Removed') {
    Write-Output "Removed scheduled task '$TaskName'."
} elseif ($status -eq 'NotFound') {
    Write-Output "Scheduled task '$TaskName' not found."
}
