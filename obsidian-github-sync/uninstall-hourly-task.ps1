[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TaskName = 'ObsidianVaultGitSync'
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force

[void](Assert-TaskName -Name $TaskName)
$status = Remove-RootScheduledTask -TaskName $TaskName -WhatIf:$WhatIfPreference -Confirm:$ConfirmPreference
if ($status -eq 'Removed') {
    Write-Output "Removed scheduled task '$TaskName'."
} elseif ($status -eq 'NotFound') {
    Write-Output "Scheduled task '$TaskName' not found."
}
