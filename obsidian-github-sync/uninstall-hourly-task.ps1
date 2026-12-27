[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TaskName = 'ObsidianVaultGitSync'
)

$ErrorActionPreference = 'Stop'

$sched = New-Object -ComObject Schedule.Service
$sched.Connect()
$folder = $sched.GetFolder('\')
$task = $null
try {
    $task = $folder.GetTask($TaskName)
} catch {
    $task = $null
}
if ($null -ne $task) {
    if ($PSCmdlet.ShouldProcess($TaskName, "Remove scheduled task '$TaskName'")) {
        $folder.DeleteTask($TaskName, 0)
        Write-Output "Removed scheduled task '$TaskName'."
    }
} else {
    Write-Output "Scheduled task '$TaskName' not found."
}
