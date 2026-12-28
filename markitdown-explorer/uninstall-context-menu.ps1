[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string[]]$Extensions = @('.pdf', '.docx', '.pptx', '.xlsx')
)

$ErrorActionPreference = 'Stop'

foreach ($rawExt in $Extensions) {
    $ext = $rawExt.Trim()
    if (-not $ext) { continue }
    if (-not $ext.StartsWith('.')) { $ext = ".$ext" }
    if ($ext -notmatch '^\.[A-Za-z0-9_-]+$') {
        throw "Invalid file extension '$rawExt'. Extensions must contain only letters, digits, underscores, or hyphens."
    }
    $shellKey = "HKCU:\Software\Classes\SystemFileAssociations\$ext\shell\MarkItDown"
    if (Test-Path -LiteralPath $shellKey) {
        if ($PSCmdlet.ShouldProcess($shellKey, "Remove MarkItDown context menu for $ext")) {
            Remove-Item -LiteralPath $shellKey -Recurse -Force
            Write-Output "Removed context menu for $ext"
        }
    }
}

Write-Output 'Uninstall complete.'
