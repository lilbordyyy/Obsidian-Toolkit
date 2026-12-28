param(
    [Parameter(Mandatory = $true)]
    [string]$InputPath,
    [ValidateRange(1, 3600)]
    [int]$TimeoutSeconds = 120,
    [string]$OutputDir = '',
    [switch]$Frontmatter,
    [switch]$Recursive,
    [string[]]$Extensions = @('.pdf', '.docx', '.pptx', '.xlsx', '.epub', '.html', '.htm', '.csv'),
    [switch]$NoPopup
)

$ErrorActionPreference = 'Stop'

function Format-NormalizedPath {
    param([string]$RawPath)
    if ($null -eq $RawPath) { return '' }
    $clean = $RawPath.Trim().Trim('"', "'")
    if ($clean -match '^[A-Za-z]:[/\\]*$') {
        return ($clean.Substring(0, 2) + '\')
    }
    return $clean.TrimEnd('\', '/')
}

function Format-YamlDoubleQuoted {
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    $escaped = $Value.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
    return "`"$escaped`""
}

function Show-DesktopNotification {
    param(
        [string]$Title = 'MarkItDown Converter',
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [switch]$IsError
    )
    if ($NoPopup) { return }

    # Prefer zero-dependency WinRT Toast on Windows PowerShell 5.1 Desktop (non-blocking)
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        try {
            $toastMgrType = [System.Type]::GetType('Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime')
            $xmlDocType = [System.Type]::GetType('Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType=WindowsRuntime')
            $toastType = [System.Type]::GetType('Windows.UI.Notifications.ToastNotification, Windows.UI.Notifications, ContentType=WindowsRuntime')
            if ($null -ne $toastMgrType -and $null -ne $xmlDocType -and $null -ne $toastType) {
                $safeTitle = [System.Security.SecurityElement]::Escape($Title)
                $safeMsg = [System.Security.SecurityElement]::Escape($Message)
                $toastXml = "<toast><visual><binding template=`"ToastText02`"><text id=`"1`">$safeTitle</text><text id=`"2`">$safeMsg</text></binding></visual></toast>"
                $doc = [System.Activator]::CreateInstance($xmlDocType)
                $doc.LoadXml($toastXml)
                $toast = [System.Activator]::CreateInstance($toastType, @($doc))
                $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
                $notifier = $toastMgrType::CreateToastNotifier($appId)
                $notifier.Show($toast)
                return
            }
        } catch {
            # Fall through to NotifyIcon balloon fallback
        }
    }

    # Fallback: System.Windows.Forms.NotifyIcon balloon (works on PowerShell 7+ and Windows)
    $notifyIcon = $null
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $notifyIcon = New-Object System.Windows.Forms.NotifyIcon
        $notifyIcon.Icon = if ($IsError) {
            [System.Drawing.SystemIcons]::Error
        } else {
            [System.Drawing.SystemIcons]::Information
        }
        $notifyIcon.BalloonTipIcon = if ($IsError) {
            [System.Windows.Forms.ToolTipIcon]::Error
        } else {
            [System.Windows.Forms.ToolTipIcon]::Info
        }
        $notifyIcon.BalloonTipTitle = $Title
        $notifyIcon.BalloonTipText = $Message
        $notifyIcon.Visible = $true
        $notifyIcon.ShowBalloonTip(4000)
        Start-Sleep -Milliseconds 1500
    } catch {
        # Ignore notification failures in headless sessions
    } finally {
        if ($null -ne $notifyIcon) {
            try { $notifyIcon.Visible = $false } catch {}
            $notifyIcon.Dispose()
        }
    }
}

function Show-ErrorPopup {
    param([string]$Message)
    if ($NoPopup) {
        Write-Error $Message
        return
    }
    try {
        Show-DesktopNotification -Title 'MarkItDown Converter' -Message $Message -IsError
    } catch {
        Write-Error $Message
    }
}

function Convert-SingleFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$MarkItDownExe,
        [Parameter(Mandatory = $true)]
        [string]$SourceFile,
        [string]$TargetDir = '',
        [int]$PerFileTimeout = 120,
        [bool]$AddFrontmatter = $false
    )
    $resolved = (Resolve-Path -LiteralPath $SourceFile).ProviderPath
    $parentDir = if ($TargetDir) { $TargetDir } else { Split-Path -Path $resolved -Parent }
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($resolved)
    $sourceFileName = [System.IO.Path]::GetFileName($resolved)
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
    $succeeded = $false
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        if ($MarkItDownExe.EndsWith('.cmd', [System.StringComparison]::OrdinalIgnoreCase) -or $MarkItDownExe.EndsWith('.bat', [System.StringComparison]::OrdinalIgnoreCase)) {
            $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
            $psi.Arguments = '/d /c ""%MID_EXE%" "%MID_IN%" -o "%MID_OUT%""'
            $psi.EnvironmentVariables['MID_EXE'] = $MarkItDownExe
            $psi.EnvironmentVariables['MID_IN'] = $resolved
            $psi.EnvironmentVariables['MID_OUT'] = $outputPath
        } else {
            $psi.FileName = $MarkItDownExe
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

        $finished = $proc.WaitForExit($PerFileTimeout * 1000)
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
            throw "markitdown timed out after ${PerFileTimeout}s and was stopped."
        }
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
        $detail = ($stderrTask.Result + "`n" + $stdoutTask.Result).Trim()
        if ($exitCode -ne 0) {
            throw "markitdown failed (exit code $exitCode).`n$detail"
        }
        if (-not (Test-Path -LiteralPath $outputPath -PathType Leaf) -or (Get-Item -LiteralPath $outputPath).Length -eq 0) {
            throw "markitdown produced no output (empty file) for: $SourceFile"
        }

        if ($AddFrontmatter) {
            $convertedDate = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
            $yamlTitle = Format-YamlDoubleQuoted -Value $baseName
            $yamlSource = Format-YamlDoubleQuoted -Value $sourceFileName
            $body = [System.IO.File]::ReadAllText($outputPath, [System.Text.Encoding]::UTF8)
            $header = "---`r`ntitle: $yamlTitle`r`nsource: $yamlSource`r`nconverted: $convertedDate`r`ntags:`r`n  - markitdown`r`n---`r`n`r`n"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($outputPath, ($header + $body), $utf8NoBom)
        }

        $succeeded = $true
        return $outputPath
    } finally {
        if ($null -ne $proc) { $proc.Dispose() }
        if ($reserved -and -not $succeeded -and (Test-Path -LiteralPath $outputPath -PathType Leaf)) {
            Remove-Item -LiteralPath $outputPath -Force -ErrorAction SilentlyContinue
        }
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

    $cleanInput = Format-NormalizedPath -RawPath $InputPath
    if ([string]::IsNullOrWhiteSpace($cleanInput)) {
        throw 'Input path cannot be empty.'
    }

    $isFile = Test-Path -LiteralPath $cleanInput -PathType Leaf
    $isDir = (-not $isFile) -and (Test-Path -LiteralPath $cleanInput -PathType Container)
    if (-not $isFile -and -not $isDir) {
        throw "Input path not found: $InputPath"
    }

    $resolvedOutputDir = ''
    if (-not [string]::IsNullOrWhiteSpace($OutputDir)) {
        $cleanOutputDir = Format-NormalizedPath -RawPath $OutputDir
        if ([string]::IsNullOrWhiteSpace($cleanOutputDir)) {
            throw 'OutputDir cannot be empty.'
        }
        if (-not [System.IO.Path]::IsPathRooted($cleanOutputDir)) {
            $cleanOutputDir = [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $cleanOutputDir))
        }
        if (Test-Path -LiteralPath $cleanOutputDir -PathType Leaf) {
            throw "OutputDir is a file, expected a directory: $cleanOutputDir"
        }
        if (-not (Test-Path -LiteralPath $cleanOutputDir -PathType Container)) {
            [void][System.IO.Directory]::CreateDirectory($cleanOutputDir)
        }
        $resolvedOutputDir = (Resolve-Path -LiteralPath $cleanOutputDir).ProviderPath
        if ($resolvedOutputDir -notmatch '^[A-Za-z]:\\$') {
            $resolvedOutputDir = $resolvedOutputDir.TrimEnd('\', '/')
        }
    }

    if ($isFile) {
        $outFile = Convert-SingleFile -MarkItDownExe $markitdown -SourceFile $cleanInput -TargetDir $resolvedOutputDir -PerFileTimeout $TimeoutSeconds -AddFrontmatter $Frontmatter.IsPresent
        $outName = [System.IO.Path]::GetFileName($outFile)
        Show-DesktopNotification -Message "Converted $outName"
        exit 0
    }

    # Folder batch conversion
    $extSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rawEntry in $Extensions) {
        if ($null -eq $rawEntry) { continue }
        foreach ($piece in $rawEntry.Split(',')) {
            $ext = $piece.Trim()
            if (-not $ext) { continue }
            if (-not $ext.StartsWith('.')) { $ext = ".$ext" }
            if ($ext -notmatch '^\.[A-Za-z0-9_-]+$') {
                throw "Invalid file extension '$piece'. Extensions must contain only letters, digits, underscores, or hyphens."
            }
            [void]$extSet.Add($ext)
        }
    }
    if ($extSet.Count -eq 0) {
        throw 'No valid file extensions specified for folder conversion.'
    }

    $resolvedDir = (Resolve-Path -LiteralPath $cleanInput).ProviderPath
    $filesToConvert = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'

    $dirStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $depthStack = New-Object 'System.Collections.Generic.Stack[int]'
    $dirStack.Push((New-Object System.IO.DirectoryInfo $resolvedDir))
    $depthStack.Push(0)

    while ($dirStack.Count -gt 0) {
        $curDir = $dirStack.Pop()
        $curDepth = $depthStack.Pop()
        try {
            foreach ($f in $curDir.EnumerateFiles()) {
                if ($extSet.Contains($f.Extension)) {
                    $filesToConvert.Add($f)
                }
            }
        } catch {
            # Skip unreadable directories
        }
        if (-not $Recursive -or $curDepth -ge 64) {
            continue
        }
        try {
            foreach ($sub in $curDir.EnumerateDirectories()) {
                if ($sub.Name -ieq '.git' -or $sub.Name -ieq '.trash' -or $sub.Name -ieq '.obsidian') {
                    continue
                }
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $linkType = (Get-Item -LiteralPath $sub.FullName -Force -ErrorAction SilentlyContinue).LinkType
                    if ($linkType -eq 'SymbolicLink' -or $linkType -eq 'Junction') {
                        continue
                    }
                }
                $dirStack.Push($sub)
                $depthStack.Push($curDepth + 1)
            }
        } catch {
            # Skip unreadable directories
        }
    }

    if ($filesToConvert.Count -eq 0) {
        $folderLabel = Split-Path -Path $resolvedDir -Leaf
        if (-not $folderLabel) { $folderLabel = $resolvedDir }
        $emptyMsg = "No matching files found in $folderLabel"
        Write-Output $emptyMsg
        Show-DesktopNotification -Message $emptyMsg
        exit 0
    }

    $sortedFiles = @($filesToConvert | Sort-Object -Property FullName)
    $totalCount = $sortedFiles.Count
    $succeededCount = 0
    $failedDetails = New-Object 'System.Collections.Generic.List[string]'

    foreach ($sf in $sortedFiles) {
        try {
            [void](Convert-SingleFile -MarkItDownExe $markitdown -SourceFile $sf.FullName -TargetDir $resolvedOutputDir -PerFileTimeout $TimeoutSeconds -AddFrontmatter $Frontmatter.IsPresent)
            $succeededCount++
        } catch {
            $failedDetails.Add("$($sf.Name): $($_.Exception.Message)")
        }
    }

    $failedCount = $failedDetails.Count
    if ($failedCount -eq 0) {
        $unit = if ($totalCount -eq 1) { 'file' } else { 'files' }
        $summary = "Converted $succeededCount/$totalCount $unit"
        Write-Output $summary
        Show-DesktopNotification -Message $summary
        exit 0
    }

    $failSummary = "$succeededCount succeeded, $failedCount failed"
    Show-DesktopNotification -Message $failSummary -IsError
    Write-Error ($failSummary + "`n" + ($failedDetails -join "`n"))
    exit 1
} catch {
    Show-ErrorPopup $_.Exception.Message
    exit 1
}
