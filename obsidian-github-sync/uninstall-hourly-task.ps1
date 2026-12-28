[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TaskName = 'ObsidianVaultGitSync'
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($TaskName) -or $TaskName -notmatch '^[A-Za-z0-9._ -]+$') {
    throw "Invalid task name '$TaskName'. Allowed characters: letters, digits, spaces, ., _, - (no slashes)."
}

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
