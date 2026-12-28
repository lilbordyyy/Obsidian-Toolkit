param(
    [Parameter(Mandatory = $true)]
    [string]$InputPath,
    [ValidateRange(1, 3600)]
    [int]$TimeoutSeconds = 120,
    [switch]$NoPopup
)

$ErrorActionPreference = 'Stop'

function Show-ErrorPopup {
    param([string]$Message)
    if ($NoPopup) {
        Write-Error $Message
        return
    }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show(
            $Message,
            'MarkItDown Converter',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        )
    } catch {
        Write-Error $Message
    }
}

try {
    $cmd = Get-Command markitdown -CommandType Application -ErrorAction SilentlyContinue
    $localBin = Join-Path $env:USERPROFILE '.local\bin\markitdown.exe'
    $markitdown = if ($cmd) {
        $cmd.Source
    } elseif (Test-Path -LiteralPath $localBin) {
        $localBin
    } else {
        $null
    }

    if (-not $markitdown) {
        throw 'markitdown not found. Install it with: uv tool install "markitdown[pdf,docx,pptx,xlsx]"'
    }

    if (-not (Test-Path -LiteralPath $InputPath -PathType Leaf)) {
        throw "Input file not found: $InputPath"
    }

    $resolved = (Resolve-Path -LiteralPath $InputPath).ProviderPath
    $parentDir = Split-Path -Path $resolved -Parent
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($resolved)
    $outputPath = Join-Path $parentDir "$baseName.md"

    # Atomically reserve a unique output filename so concurrent runs never overwrite
    $counter = 0
    $reserved = $false
    while (-not $reserved) {
        $outputPath = if ($counter -eq 0) {
            Join-Path $parentDir "$baseName.md"
        } else {
            Join-Path $parentDir "$baseName-$counter.md"
        }
        try {
            $fs = [System.IO.File]::Open(
                $outputPath,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None
            )
            $fs.Dispose()
            $reserved = $true
        } catch [System.IO.IOException] {
            if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
                $counter++
            } else {
                throw
            }
        }
    }

    $proc = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        if ($markitdown.EndsWith('.cmd', [System.StringComparison]::OrdinalIgnoreCase) -or $markitdown.EndsWith('.bat', [System.StringComparison]::OrdinalIgnoreCase)) {
            $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
            $psi.Arguments = '/d /c ""%MID_EXE%" "%MID_IN%" -o "%MID_OUT%""'
            $psi.EnvironmentVariables['MID_EXE'] = $markitdown
            $psi.EnvironmentVariables['MID_IN'] = $resolved
            $psi.EnvironmentVariables['MID_OUT'] = $outputPath
        } else {
            $psi.FileName = $markitdown
            $psi.Arguments = "`"$resolved`" -o `"$outputPath`""
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardError = $true
        $psi.RedirectStandardOutput = $true
        $psi.EnvironmentVariables['PYTHONUTF8'] = '1'

        $proc = [System.Diagnostics.Process]::Start($psi)
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()

        $finished = $proc.WaitForExit($TimeoutSeconds * 1000)
        if (-not $finished) {
            try {
                $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                $killProc = Start-Process -FilePath $taskkill -ArgumentList @('/PID', $proc.Id, '/T', '/F') -NoNewWindow -Wait -PassThru -ErrorAction Stop
                if ($killProc.ExitCode -ne 0) {
                    $proc.Kill()
                }
            } catch {
                try { $proc.Kill() } catch {}
            }
            if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
                Remove-Item -LiteralPath $outputPath -Force -ErrorAction SilentlyContinue
            }
            throw "markitdown timed out after ${TimeoutSeconds}s and was stopped."
        }
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
        $detail = ($stderrTask.Result + "`n" + $stdoutTask.Result).Trim()
    } finally {
        if ($null -ne $proc) { $proc.Dispose() }
    }
    if ($exitCode -ne 0) {
        if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
            Remove-Item -LiteralPath $outputPath -Force -ErrorAction SilentlyContinue
        }
        throw "markitdown failed (exit code $exitCode).`n$detail"
    }
    if (-not (Test-Path -LiteralPath $outputPath -PathType Leaf) -or (Get-Item -LiteralPath $outputPath).Length -eq 0) {
        if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
            Remove-Item -LiteralPath $outputPath -Force -ErrorAction SilentlyContinue
        }
        throw "markitdown produced no output (empty file) for: $InputPath"
    }
} catch {
    Show-ErrorPopup $_.Exception.Message
    exit 1
}
