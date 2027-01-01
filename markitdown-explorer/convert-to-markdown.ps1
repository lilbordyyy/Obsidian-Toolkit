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
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force

function Format-YamlDoubleQuoted {
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    $escaped = $Value.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
    return "`"$escaped`""
}

function Show-ErrorPopup {
    param([string]$Message)
    if ($NoPopup) {
        Write-Error $Message
        return
    }
    try {
        Show-DesktopNotification -Title 'MarkItDown Converter' -Message $Message -IsError -NoPopup:$NoPopup
    } catch {
        Write-Error $Message
    }
}

function Reserve-OutputMarkdownPath {
    param(
        [Parameter(Mandatory = $true)][string]$ParentDir,
        [Parameter(Mandatory = $true)][string]$BaseName
    )
    # Atomically reserve a unique output filename so concurrent runs never overwrite
    $counter = 0
    while ($true) {
        $candidatePath = if ($counter -eq 0) {
            Join-Path $ParentDir "$BaseName.md"
        } else {
            Join-Path $ParentDir "$BaseName-$counter.md"
        }
        try {
            $fs = [System.IO.File]::Open(
                $candidatePath,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None
            )
            $fs.Dispose()
            return $candidatePath
        } catch [System.IO.IOException] {
            if (Test-Path -LiteralPath $candidatePath -PathType Leaf) {
                $counter++
            } else {
                throw
            }
        }
    }
}

function New-MarkItDownStartInfo {
    param(
        [Parameter(Mandatory = $true)][string]$MarkItDownExe,
        [Parameter(Mandatory = $true)][string]$ResolvedSource,
        [Parameter(Mandatory = $true)][string]$OutputPath
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($MarkItDownExe.EndsWith('.cmd', [System.StringComparison]::OrdinalIgnoreCase) -or $MarkItDownExe.EndsWith('.bat', [System.StringComparison]::OrdinalIgnoreCase)) {
        $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $psi.Arguments = '/d /c ""%MID_EXE%" "%MID_IN%" -o "%MID_OUT%""'
        $psi.EnvironmentVariables['MID_EXE'] = $MarkItDownExe
        $psi.EnvironmentVariables['MID_IN'] = $ResolvedSource
        $psi.EnvironmentVariables['MID_OUT'] = $OutputPath
    } else {
        $psi.FileName = $MarkItDownExe
        $psi.Arguments = "`"$ResolvedSource`" -o `"$OutputPath`""
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true
    $psi.EnvironmentVariables['PYTHONUTF8'] = '1'
    return $psi
}

function Stop-ProcessTree {
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process)
    try {
        $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
        $killProc = Start-Process -FilePath $taskkill -ArgumentList @('/PID', $Process.Id, '/T', '/F') -NoNewWindow -Wait -PassThru -ErrorAction Stop
        if ($killProc.ExitCode -ne 0) {
            $Process.Kill()
        }
    } catch {
        try { $Process.Kill() } catch {}
    }
    try { [void]$Process.WaitForExit(2000) } catch {}
}

function Complete-ConvertedOutput {
    param(
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [string]$StderrText,
        [string]$StdoutText,
        [Parameter(Mandatory = $true)][string]$SourceFile,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][string]$BaseName,
        [Parameter(Mandatory = $true)][string]$SourceFileName,
        [bool]$AddFrontmatter = $false
    )
    $detail = ($StderrText + "`n" + $StdoutText).Trim()
    if ($ExitCode -ne 0) {
        throw "markitdown failed (exit code $ExitCode).`n$detail"
    }
    if (-not (Test-Path -LiteralPath $OutputPath -PathType Leaf) -or (Get-Item -LiteralPath $OutputPath).Length -eq 0) {
        throw "markitdown produced no output (empty file) for: $SourceFile"
    }
    if ($AddFrontmatter) {
        $convertedDate = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        $yamlTitle = Format-YamlDoubleQuoted -Value $BaseName
        $yamlSource = Format-YamlDoubleQuoted -Value $SourceFileName
        $body = [System.IO.File]::ReadAllText($OutputPath, [System.Text.Encoding]::UTF8)
        $header = "---`r`ntitle: $yamlTitle`r`nsource: $yamlSource`r`nconverted: $convertedDate`r`ntags:`r`n  - markitdown`r`n---`r`n`r`n"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($OutputPath, ($header + $body), $utf8NoBom)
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
    $outputPath = Reserve-OutputMarkdownPath -ParentDir $parentDir -BaseName $baseName
    $reserved = $true

    $proc = $null
    $succeeded = $false
    try {
        $psi = New-MarkItDownStartInfo -MarkItDownExe $MarkItDownExe -ResolvedSource $resolved -OutputPath $outputPath
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()

        $finished = $proc.WaitForExit($PerFileTimeout * 1000)
        if (-not $finished) {
            Stop-ProcessTree -Process $proc
            throw "markitdown timed out after ${PerFileTimeout}s and was stopped."
        }
        $proc.WaitForExit()
        Complete-ConvertedOutput -ExitCode $proc.ExitCode -StderrText $stderrTask.Result -StdoutText $stdoutTask.Result -SourceFile $SourceFile -OutputPath $outputPath -BaseName $baseName -SourceFileName $sourceFileName -AddFrontmatter $AddFrontmatter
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
    $markitdown = Find-MarkItDown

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
        $cleanOutputDir = Get-NormalizedLocalPath -Path $OutputDir
        if ([string]::IsNullOrWhiteSpace($cleanOutputDir)) {
            throw 'OutputDir cannot be empty.'
        }
        if (Test-Path -LiteralPath $cleanOutputDir -PathType Leaf) {
            throw "OutputDir is a file, expected a directory: $cleanOutputDir"
        }
        if (-not (Test-Path -LiteralPath $cleanOutputDir -PathType Container)) {
            [void][System.IO.Directory]::CreateDirectory($cleanOutputDir)
        }
        $resolvedOutputDir = Get-NormalizedLocalPath -Path (Resolve-Path -LiteralPath $cleanOutputDir).ProviderPath
    }

    if ($isFile) {
        $outFile = Convert-SingleFile -MarkItDownExe $markitdown -SourceFile $cleanInput -TargetDir $resolvedOutputDir -PerFileTimeout $TimeoutSeconds -AddFrontmatter $Frontmatter.IsPresent
        $outName = [System.IO.Path]::GetFileName($outFile)
        Show-DesktopNotification -Message "Converted $outName" -NoPopup:$NoPopup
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
        Show-DesktopNotification -Message $emptyMsg -NoPopup:$NoPopup
        exit 0
    }

    $sortedFiles = @($filesToConvert | Sort-Object -Property FullName)
    $totalCount = $sortedFiles.Count
    $succeededCount = 0
    $failedDetails = New-Object 'System.Collections.Generic.List[string]'
    $maxParallel = [Math]::Min(4, [Math]::Max(1, [Environment]::ProcessorCount))

    if ($totalCount -eq 1 -or $maxParallel -le 1) {
        foreach ($sf in $sortedFiles) {
            try {
                [void](Convert-SingleFile -MarkItDownExe $markitdown -SourceFile $sf.FullName -TargetDir $resolvedOutputDir -PerFileTimeout $TimeoutSeconds -AddFrontmatter $Frontmatter.IsPresent)
                $succeededCount++
            } catch {
                $failedDetails.Add("$($sf.Name): $($_.Exception.Message)")
            }
        }
    } else {
        $activeJobs = New-Object 'System.Collections.Generic.List[object]'
        $failedByIndex = New-Object 'System.Collections.Generic.SortedDictionary[int, string]'
        $nextIdx = 0
        $addFm = $Frontmatter.IsPresent
        try {
            while ($nextIdx -lt $totalCount -or $activeJobs.Count -gt 0) {
                while ($activeJobs.Count -lt $maxParallel -and $nextIdx -lt $totalCount) {
                    $idx = $nextIdx
                    $sf = $sortedFiles[$idx]
                    $nextIdx++
                    $outputPath = $null
                    $proc = $null
                    try {
                        $resolved = (Resolve-Path -LiteralPath $sf.FullName).ProviderPath
                        $parentDir = if ($resolvedOutputDir) { $resolvedOutputDir } else { Split-Path -Path $resolved -Parent }
                        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($resolved)
                        $sourceFileName = [System.IO.Path]::GetFileName($resolved)
                        $outputPath = Reserve-OutputMarkdownPath -ParentDir $parentDir -BaseName $baseName
                        $psi = New-MarkItDownStartInfo -MarkItDownExe $markitdown -ResolvedSource $resolved -OutputPath $outputPath
                        $proc = [System.Diagnostics.Process]::Start($psi)
                        $activeJobs.Add([PSCustomObject]@{
                            Index          = $idx
                            SourceFile     = $sf.FullName
                            FileName       = $sf.Name
                            OutputPath     = $outputPath
                            BaseName       = $baseName
                            SourceFileName = $sourceFileName
                            Process        = $proc
                            StderrTask     = $proc.StandardError.ReadToEndAsync()
                            StdoutTask     = $proc.StandardOutput.ReadToEndAsync()
                            Stopwatch      = [System.Diagnostics.Stopwatch]::StartNew()
                        })
                    } catch {
                        if ($null -ne $proc) { $proc.Dispose() }
                        if ($outputPath -and (Test-Path -LiteralPath $outputPath -PathType Leaf)) {
                            Remove-Item -LiteralPath $outputPath -Force -ErrorAction SilentlyContinue
                        }
                        $failedByIndex[$idx] = "$($sf.Name): $($_.Exception.Message)"
                    }
                }

                if ($activeJobs.Count -gt 0) {
                    [void]$activeJobs[0].Process.WaitForExit(20)
                }

                for ($j = $activeJobs.Count - 1; $j -ge 0; $j--) {
                    $job = $activeJobs[$j]
                    if ($job.Process.HasExited) {
                        $job.Process.WaitForExit()
                        $jobSucceeded = $false
                        try {
                            Complete-ConvertedOutput -ExitCode $job.Process.ExitCode -StderrText $job.StderrTask.Result -StdoutText $job.StdoutTask.Result -SourceFile $job.SourceFile -OutputPath $job.OutputPath -BaseName $job.BaseName -SourceFileName $job.SourceFileName -AddFrontmatter $addFm
                            $jobSucceeded = $true
                            $succeededCount++
                        } catch {
                            $failedByIndex[$job.Index] = "$($job.FileName): $($_.Exception.Message)"
                        } finally {
                            $job.Process.Dispose()
                            if (-not $jobSucceeded -and (Test-Path -LiteralPath $job.OutputPath -PathType Leaf)) {
                                Remove-Item -LiteralPath $job.OutputPath -Force -ErrorAction SilentlyContinue
                            }
                            $activeJobs.RemoveAt($j)
                        }
                    } elseif ($job.Stopwatch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                        try {
                            Stop-ProcessTree -Process $job.Process
                        } finally {
                            $job.Process.Dispose()
                            if (Test-Path -LiteralPath $job.OutputPath -PathType Leaf) {
                                Remove-Item -LiteralPath $job.OutputPath -Force -ErrorAction SilentlyContinue
                            }
                            $failedByIndex[$job.Index] = "$($job.FileName): markitdown timed out after ${TimeoutSeconds}s and was stopped."
                            $activeJobs.RemoveAt($j)
                        }
                    }
                }
            }
        } finally {
            foreach ($job in $activeJobs) {
                try {
                    if ($null -ne $job.Process -and -not $job.Process.HasExited) {
                        Stop-ProcessTree -Process $job.Process
                    }
                } catch {}
                if ($null -ne $job.Process) { try { $job.Process.Dispose() } catch {} }
                if ($job.OutputPath -and (Test-Path -LiteralPath $job.OutputPath -PathType Leaf)) {
                    Remove-Item -LiteralPath $job.OutputPath -Force -ErrorAction SilentlyContinue
                }
            }
        }
        foreach ($entry in $failedByIndex.Values) {
            $failedDetails.Add($entry)
        }
    }

    $failedCount = $failedDetails.Count
    if ($failedCount -eq 0) {
        $unit = if ($totalCount -eq 1) { 'file' } else { 'files' }
        $summary = "Converted $succeededCount/$totalCount $unit"
        Write-Output $summary
        Show-DesktopNotification -Message $summary -NoPopup:$NoPopup
        exit 0
    }

    $failSummary = "$succeededCount succeeded, $failedCount failed"
    Show-DesktopNotification -Message $failSummary -IsError -NoPopup:$NoPopup
    Write-Error ($failSummary + "`n" + ($failedDetails -join "`n"))
    exit 1
} catch {
    Show-ErrorPopup $_.Exception.Message
    exit 1
}
