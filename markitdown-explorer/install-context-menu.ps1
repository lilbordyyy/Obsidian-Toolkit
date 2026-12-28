[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string[]]$Extensions = @('.pdf', '.docx', '.pptx', '.xlsx'),
    [switch]$IncludeExtraFormats,
    [string]$OutputDir = '',
    [switch]$Frontmatter,
    [switch]$Recursive,
    [switch]$AutoInstall,
    [string]$RegistryRoot = 'HKCU:\Software\Classes'
)

$ErrorActionPreference = 'Stop'

$convertScript = Join-Path $PSScriptRoot 'convert-to-markdown.ps1'
if (-not (Test-Path -LiteralPath $convertScript)) {
    throw "convert-to-markdown.ps1 not found at $convertScript"
}

if ([string]::IsNullOrWhiteSpace($RegistryRoot) -or $RegistryRoot -notmatch '^HKCU:\\') {
    throw "Invalid RegistryRoot '$RegistryRoot'. Installs must remain strictly user-scoped under HKCU:\."
}
$cleanRegRoot = $RegistryRoot.TrimEnd('\')

$resolvedOutputDir = ''
if (-not [string]::IsNullOrWhiteSpace($OutputDir)) {
    if ($OutputDir -match '[\r\n]') {
        throw 'Invalid OutputDir: control characters are not allowed.'
    }
    $trimmedOut = $OutputDir.Trim()
    if ($trimmedOut.StartsWith('"') -and $trimmedOut.EndsWith('"') -and $trimmedOut.Length -ge 2) {
        $trimmedOut = $trimmedOut.Substring(1, $trimmedOut.Length - 2)
    } elseif ($trimmedOut.StartsWith("'") -and $trimmedOut.EndsWith("'") -and $trimmedOut.Length -ge 2) {
        $trimmedOut = $trimmedOut.Substring(1, $trimmedOut.Length - 2)
    }
    if ($trimmedOut.IndexOf('"') -ge 0) {
        throw "Invalid OutputDir '$OutputDir'. Double quotes are not allowed inside the path."
    }
    if ($trimmedOut -match '^[A-Za-z]:[/\\]*$') {
        $trimmedOut = $trimmedOut.Substring(0, 2) + '\'
    } else {
        $trimmedOut = $trimmedOut.TrimEnd('\', '/')
    }
    if (-not (Test-Path -LiteralPath $trimmedOut -PathType Container)) {
        throw "OutputDir folder not found: $trimmedOut"
    }
    $resolvedOutputDir = (Resolve-Path -LiteralPath $trimmedOut).ProviderPath
    if ($resolvedOutputDir -notmatch '^[A-Za-z]:\\$') {
        $resolvedOutputDir = $resolvedOutputDir.TrimEnd('\', '/')
    }
}

$rawExtList = New-Object 'System.Collections.Generic.List[string]'
foreach ($rawExt in $Extensions) {
    if ($null -eq $rawExt) { continue }
    foreach ($piece in $rawExt.Split(',')) {
        $rawExtList.Add($piece)
    }
}
if ($IncludeExtraFormats) {
    foreach ($extraExt in @('.epub', '.html', '.htm', '.csv')) {
        $rawExtList.Add($extraExt)
    }
}

$seenExt = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$normalizedExtensions = New-Object 'System.Collections.Generic.List[string]'
foreach ($rawExt in $rawExtList) {
    $ext = $rawExt.Trim()
    if (-not $ext) { continue }
    if (-not $ext.StartsWith('.')) { $ext = ".$ext" }
    if ($ext -notmatch '^\.[A-Za-z0-9_-]+$') {
        throw "Invalid file extension '$rawExt'. Extensions must contain only letters, digits, underscores, or hyphens."
    }
    if ($seenExt.Add($ext)) {
        $normalizedExtensions.Add($ext)
    }
}

function Find-MarkItDown {
    $cmd = Get-Command markitdown -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $localExe = Join-Path $env:USERPROFILE '.local\bin\markitdown.exe'
    if (Test-Path -LiteralPath $localExe) { return $localExe }
    return $null
}

function Find-Uv {
    $candidates = @(
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\uv.exe",
        "$env:USERPROFILE\.local\bin\uv.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $cmd = Get-Command uv -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Invoke-ExternalTool {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,
        [string[]]$Arguments = @()
    )
    $prevErr = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        & $FilePath @Arguments
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevErr
    }
}

if (-not (Find-MarkItDown)) {
    if ($WhatIfPreference -or -not $PSCmdlet.ShouldProcess('MarkItDown CLI', 'Check or install MarkItDown CLI via winget + uv')) {
        Write-Warning 'MarkItDown CLI is not installed yet. Install skipped due to -WhatIf or user cancellation.'
    } else {
        $doInstall = $AutoInstall.IsPresent
        if (-not $doInstall) {
            $reply = Read-Host 'MarkItDown CLI not found. Install automatically via winget + uv? (y/N)'
            $doInstall = ($reply -match '^[Yy]')
        }
        if ($doInstall) {
            $uvExe = Find-Uv
            if (-not $uvExe) {
                $wingetCmd = Get-Command winget -CommandType Application -ErrorAction SilentlyContinue
                if ($wingetCmd) {
                    Write-Output 'Installing uv via winget...'
                    $wingetExit = Invoke-ExternalTool -FilePath $wingetCmd.Source -Arguments @('install', '--id=astral-sh.uv', '-e', '--accept-package-agreements', '--accept-source-agreements')
                    if ($wingetExit -ne 0) {
                        Write-Warning "winget exited with code $wingetExit. Install uv manually from https://docs.astral.sh/uv/"
                    }
                    # Refresh PATH from Machine + User registry so newly installed uv is found
                    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
                    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
                    $env:Path = "$machinePath;$userPath"
                    $uvExe = Find-Uv
                } else {
                    Write-Warning 'winget not found. Install uv manually from https://docs.astral.sh/uv/ and then run: uv tool install "markitdown[pdf,docx,pptx,xlsx]"'
                }
            }
            if ($uvExe) {
                Write-Output 'Installing MarkItDown CLI with PDF/Office extras via uv...'
                $uvInstallExit = Invoke-ExternalTool -FilePath $uvExe -Arguments @('tool', 'install', 'markitdown[pdf,docx,pptx,xlsx]')
                if ($uvInstallExit -ne 0) {
                    Write-Warning "uv tool install failed with exit code $uvInstallExit."
                } else {
                    $uvShellExit = Invoke-ExternalTool -FilePath $uvExe -Arguments @('tool', 'update-shell')
                    if ($uvShellExit -ne 0) {
                        Write-Warning "uv tool update-shell exited with code $uvShellExit."
                    }
                }
            }
        }
        if (-not (Find-MarkItDown)) {
            Write-Warning 'MarkItDown CLI is not installed yet. Install it later with: uv tool install "markitdown[pdf,docx,pptx,xlsx]"'
        }
    }
}

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$commonFlags = ''
if ($resolvedOutputDir) {
    # Escape trailing backslash (e.g. drive root D:\) so it does not escape the closing quote in powershell.exe args
    $cliOutputDir = if ($resolvedOutputDir.EndsWith('\')) { "$resolvedOutputDir\" } else { $resolvedOutputDir }
    $commonFlags += " -OutputDir `"$cliOutputDir`""
}
if ($Frontmatter) {
    $commonFlags += ' -Frontmatter'
}

# Place -InputPath last so drive-root %1/%V trailing backslashes cannot swallow subsequent flags
$fileCmdValue = "`"$psExe`" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$convertScript`"$commonFlags -InputPath `"%1`""

foreach ($ext in $normalizedExtensions) {
    $shellKey = "$cleanRegRoot\SystemFileAssociations\$ext\shell\MarkItDown"
    $cmdKey = "$shellKey\command"
    if ($PSCmdlet.ShouldProcess($shellKey, "Register MarkItDown context menu for $ext")) {
        New-Item -Path $cmdKey -Force | Out-Null
        Set-ItemProperty -LiteralPath $shellKey -Name '(Default)' -Value 'Convert to Markdown (MarkItDown)'
        Set-ItemProperty -LiteralPath $cmdKey -Name '(Default)' -Value $fileCmdValue
        Write-Output "Registered context menu for $ext"
    }
}

if ($normalizedExtensions.Count -gt 0) {
    $extCsv = $normalizedExtensions -join ','
    $folderFlags = $commonFlags
    if ($Recursive) {
        $folderFlags += ' -Recursive'
    }
    $folderFlags += " -Extensions `"$extCsv`""

    $dirTargets = @(
        @{ Key = "$cleanRegRoot\Directory\shell\MarkItDownFolder"; Arg = '%1'; Label = 'folder' },
        @{ Key = "$cleanRegRoot\Directory\Background\shell\MarkItDownFolder"; Arg = '%V'; Label = 'folder background' }
    )
    foreach ($dt in $dirTargets) {
        $shellKey = $dt.Key
        $cmdKey = "$shellKey\command"
        $folderCmdValue = "`"$psExe`" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$convertScript`"$folderFlags -InputPath `"$($dt.Arg)`""
        if ($PSCmdlet.ShouldProcess($shellKey, "Register MarkItDown $($dt.Label) context menu")) {
            New-Item -Path $cmdKey -Force | Out-Null
            Set-ItemProperty -LiteralPath $shellKey -Name '(Default)' -Value 'Convert folder to Markdown (MarkItDown)'
            Set-ItemProperty -LiteralPath $cmdKey -Name '(Default)' -Value $folderCmdValue
            Write-Output "Registered context menu for $($dt.Label)"
        }
    }
}

Write-Output 'Done. Right-click (or Shift+Right-click on Windows 11) a supported file or folder to convert it.'
Write-Output 'Note: Do not move or delete this folder after installing, or run uninstall-context-menu.ps1 first.'
