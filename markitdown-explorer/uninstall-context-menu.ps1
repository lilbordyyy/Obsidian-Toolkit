[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string[]]$Extensions = @('.pdf', '.docx', '.pptx', '.xlsx', '.epub', '.html', '.htm', '.csv'),
    [string]$RegistryRoot = 'HKCU:\Software\Classes'
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force

if ([string]::IsNullOrWhiteSpace($RegistryRoot) -or $RegistryRoot -notmatch '^HKCU:\\') {
    throw "Invalid RegistryRoot '$RegistryRoot'. Uninstalls must remain strictly user-scoped under HKCU:\."
}
$cleanRegRoot = $RegistryRoot.TrimEnd('\')

$seenExt = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$normalizedExtensions = New-Object 'System.Collections.Generic.List[string]'
foreach ($rawEntry in $Extensions) {
    if ($null -eq $rawEntry) { continue }
    foreach ($piece in $rawEntry.Split(',')) {
        $ext = $piece.Trim()
        if (-not $ext) { continue }
        if (-not $ext.StartsWith('.')) { $ext = ".$ext" }
        if ($ext -notmatch '^\.[A-Za-z0-9_-]+$') {
            throw "Invalid file extension '$piece'. Extensions must contain only letters, digits, underscores, or hyphens."
        }
        if ($seenExt.Add($ext)) {
            $normalizedExtensions.Add($ext)
        }
    }
}

foreach ($ext in $normalizedExtensions) {
    $shellKey = "$cleanRegRoot\SystemFileAssociations\$ext\shell\MarkItDown"
    if (Test-Path -LiteralPath $shellKey) {
        if ($PSCmdlet.ShouldProcess($shellKey, "Remove MarkItDown context menu for $ext")) {
            Remove-Item -LiteralPath $shellKey -Recurse -Force
            Write-Output "Removed context menu for $ext"
        }
    }
}

$folderKeys = @(
    @{ Key = "$cleanRegRoot\Directory\shell\MarkItDownFolder"; Label = 'folder' },
    @{ Key = "$cleanRegRoot\Directory\Background\shell\MarkItDownFolder"; Label = 'folder background' }
)
foreach ($fk in $folderKeys) {
    if (Test-Path -LiteralPath $fk.Key) {
        if ($PSCmdlet.ShouldProcess($fk.Key, "Remove MarkItDown $($fk.Label) context menu")) {
            Remove-Item -LiteralPath $fk.Key -Recurse -Force
            Write-Output "Removed context menu for $($fk.Label)"
        }
    }
}

Write-Output 'Uninstall complete.'
