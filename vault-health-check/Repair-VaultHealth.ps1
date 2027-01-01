param(
    [Parameter(Mandatory = $true)]
    [string]$VaultPath,
    [switch]$Apply,
    [switch]$CleanAttachments,
    [switch]$FixFrontmatter,
    [switch]$FixLinks,
    [switch]$Interactive,
    [string]$BackupDir = (Join-Path $env:LOCALAPPDATA 'ObsidianTools\repair-backups'),
    [switch]$NoBackup,
    [ValidateSet('Text', 'Json')]
    [string]$OutputFormat = 'Text'
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\lib\ObsidianTools.Common.psm1') -Force
$invCulture = [System.Globalization.CultureInfo]::InvariantCulture

if (-not $CleanAttachments -and -not $FixFrontmatter -and -not $FixLinks) {
    $CleanAttachments = $true
    $FixFrontmatter = $true
    $FixLinks = $true
}

$cleanVault = Format-NormalizedPath -RawPath $VaultPath
if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
    throw "Vault path not found: $cleanVault"
}
$vaultRoot = Get-NormalizedLocalPath -Path (Resolve-Path -LiteralPath $cleanVault).ProviderPath
$rootPrefix = if ($vaultRoot.EndsWith('\')) { $vaultRoot } else { $vaultRoot + '\' }

if ([string]::IsNullOrWhiteSpace($BackupDir)) {
    throw 'BackupDir cannot be empty.'
}
$backupFullPath = Get-NormalizedLocalPath -Path $BackupDir
if ([string]::IsNullOrWhiteSpace($backupFullPath)) {
    throw 'BackupDir cannot be empty.'
}
$vaultFullWithSep = if ($vaultRoot.EndsWith('\')) { $vaultRoot } else { $vaultRoot + '\' }
if ($backupFullPath.Equals($vaultRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
    $backupFullPath.StartsWith($vaultFullWithSep, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'BackupDir must be outside the vault.'
}

$healthScript = Join-Path $PSScriptRoot 'Test-VaultHealth.ps1'
if (-not (Test-Path -LiteralPath $healthScript -PathType Leaf)) {
    throw "Vault health checker is missing: $healthScript"
}
$engineName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
$enginePath = Join-Path $PSHOME $engineName
if (-not (Test-Path -LiteralPath $enginePath -PathType Leaf)) {
    $enginePath = (Get-Process -Id $PID).Path
}
$healthArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $healthScript, '-VaultPath', $vaultRoot, '-OutputFormat', 'Json', '-SkipOrphans')
if (-not $CleanAttachments) { $healthArgs += '-SkipAttachments' }
if (-not $FixFrontmatter) { $healthArgs += '-SkipFrontmatter' }
if (-not $FixLinks) { $healthArgs += '-SkipLinks' }
$healthPsi = New-Object System.Diagnostics.ProcessStartInfo
$healthPsi.FileName = $enginePath
$healthPsi.Arguments = ($healthArgs | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
$healthPsi.UseShellExecute = $false
$healthPsi.CreateNoWindow = $true
$healthPsi.RedirectStandardOutput = $true
$healthPsi.RedirectStandardError = $true
$healthPsi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$healthPsi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
$healthProc = $null
$healthText = ''
$healthExitCode = 0
try {
    $healthProc = [System.Diagnostics.Process]::Start($healthPsi)
    $healthErrTask = $healthProc.StandardError.ReadToEndAsync()
    $healthText = $healthProc.StandardOutput.ReadToEnd()
    $healthProc.WaitForExit()
    [void]$healthErrTask.Result
    $healthExitCode = $healthProc.ExitCode
} finally {
    if ($null -ne $healthProc) { $healthProc.Dispose() }
}
if ($healthExitCode -lt 0 -or $healthExitCode -gt 1 -or [string]::IsNullOrWhiteSpace($healthText)) {
    throw "Test-VaultHealth.ps1 did not return valid JSON (exit code $healthExitCode)."
}
try {
    $health = ConvertFrom-JsonCompat -JsonText $healthText
} catch {
    throw "Test-VaultHealth.ps1 returned invalid JSON: $($_.Exception.Message) | Raw prefix: $($healthText.Substring(0, [Math]::Min(240, $healthText.Length)))"
}
if ($null -eq $health.checks) {
    throw 'Test-VaultHealth.ps1 JSON did not contain checks.'
}

function Get-RelativePath {
    param([string]$FullPath)
    return $FullPath.Substring($rootPrefix.Length).Replace('\', '/')
}

function Get-FileText {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false, $true)))
}

function Split-PreservedLines {
    param([string]$Text)
    $items = New-Object 'System.Collections.Generic.List[object]'
    $position = 0
    while ($position -lt $Text.Length) {
        $lineStart = $position
        while ($position -lt $Text.Length -and $Text[$position] -ne "`r" -and $Text[$position] -ne "`n") {
            $position++
        }
        $line = $Text.Substring($lineStart, $position - $lineStart)
        $ending = ''
        if ($position -lt $Text.Length) {
            if ($Text[$position] -eq "`r" -and ($position + 1) -lt $Text.Length -and $Text[$position + 1] -eq "`n") {
                $ending = "`r`n"
                $position += 2
            } else {
                $ending = [string]$Text[$position]
                $position++
            }
        }
        $items.Add([PSCustomObject]@{ Text = $line; Ending = $ending })
    }
    if ($Text.Length -eq 0) {
        $items.Add([PSCustomObject]@{ Text = ''; Ending = '' })
    }
    return ,$items
}

function Join-PreservedLines {
    param([System.Collections.Generic.List[object]]$Lines)
    $builder = New-Object System.Text.StringBuilder
    foreach ($line in $Lines) {
        [void]$builder.Append($line.Text)
        [void]$builder.Append($line.Ending)
    }
    return $builder.ToString()
}

function Test-IsSymlinkOrJunction {
    param([System.IO.FileSystemInfo]$Entry)
    if (($Entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
        return $false
    }
    $linkItem = Get-Item -LiteralPath $Entry.FullName -Force -ErrorAction SilentlyContinue
    if ($null -eq $linkItem) { return $true }
    return ($linkItem.LinkType -eq 'SymbolicLink' -or $linkItem.LinkType -eq 'Junction')
}

function Repair-WikilinkValue {
    param([string]$Line)
    $valueStart = -1
    $trimmedStart = 0
    while ($trimmedStart -lt $Line.Length -and ($Line[$trimmedStart] -eq ' ' -or $Line[$trimmedStart] -eq "`t")) {
        $trimmedStart++
    }
    if ($trimmedStart -ge $Line.Length -or $Line[$trimmedStart] -eq '#') { return $Line }
    if ($Line.Substring($trimmedStart).StartsWith('- ', [System.StringComparison]::Ordinal)) {
        $valueStart = $trimmedStart + 2
    } else {
        $colon = $Line.IndexOf(':', $trimmedStart)
        if ($colon -lt 0) { return $Line }
        $valueStart = $colon + 1
        while ($valueStart -lt $Line.Length -and ($Line[$valueStart] -eq ' ' -or $Line[$valueStart] -eq "`t")) {
            $valueStart++
        }
    }

    $builder = New-Object System.Text.StringBuilder
    $single = $false
    $double = $false
    $expectTokenStart = $true
    $i = 0
    while ($i -lt $Line.Length) {
        $ch = $Line[$i]
        if (-not $single -and -not $double -and $ch -eq '#' -and ($i -eq 0 -or [char]::IsWhiteSpace($Line[$i - 1]))) {
            [void]$builder.Append($Line.Substring($i))
            break
        }
        if ($double) {
            if ($ch -eq '\' -and ($i + 1) -lt $Line.Length) {
                [void]$builder.Append($ch)
                $i++
                [void]$builder.Append($Line[$i])
                $i++
                continue
            }
            if ($ch -eq '"') { $double = $false }
            [void]$builder.Append($ch)
            $i++
            continue
        }
        if ($single) {
            if ($ch -eq "'") {
                if (($i + 1) -lt $Line.Length -and $Line[$i + 1] -eq "'") {
                    [void]$builder.Append("''")
                    $i += 2
                    continue
                }
                $single = $false
            }
            [void]$builder.Append($ch)
            $i++
            continue
        }
        if ($ch -eq '"') {
            $double = $true
            if ($i -ge $valueStart) { $expectTokenStart = $false }
            [void]$builder.Append($ch)
            $i++
            continue
        }
        if ($ch -eq "'") {
            $single = $true
            if ($i -ge $valueStart) { $expectTokenStart = $false }
            [void]$builder.Append($ch)
            $i++
            continue
        }
        if ($i -lt $valueStart) {
            [void]$builder.Append($ch)
            $i++
            continue
        }
        if ($ch -eq ' ' -or $ch -eq "`t") {
            [void]$builder.Append($ch)
            $i++
            continue
        }
        if ($expectTokenStart -and $ch -eq '[' -and ($i + 1) -lt $Line.Length -and $Line[$i + 1] -eq '[') {
            if (($i + 2) -lt $Line.Length -and $Line[$i + 2] -eq '[') {
                [void]$builder.Append($ch)
                $i++
                continue
            }
            $j = $i + 2
            $innerLen = 0
            $foundEnd = -1
            while ($j -lt $Line.Length) {
                $c2 = $Line[$j]
                if ($c2 -eq ']') {
                    if ($innerLen -gt 0 -and ($j + 1) -lt $Line.Length -and $Line[$j + 1] -eq ']') {
                        $foundEnd = $j
                    }
                    break
                }
                if ($c2 -eq '[') { break }
                $innerLen++
                $j++
            }
            if ($foundEnd -gt ($i + 2)) {
                $rawWiki = $Line.Substring($i, $foundEnd + 2 - $i)
                $escapedWiki = $rawWiki.Replace('\', '\\').Replace('"', '\"')
                [void]$builder.Append('"')
                [void]$builder.Append($escapedWiki)
                [void]$builder.Append('"')
                $expectTokenStart = $false
                $i = $foundEnd + 2
                continue
            }
        }
        if ($ch -eq ',' -or $ch -eq '{' -or $ch -eq ':' -or ($ch -eq '[' -and $expectTokenStart)) {
            $expectTokenStart = $true
        } else {
            $expectTokenStart = $false
        }
        [void]$builder.Append($ch)
        $i++
    }
    return $builder.ToString()
}

function Get-MaskedText {
    param([string]$Text)
    $masked = $Text
    $patterns = @(
        '(?ms)^[ \t>]*(`{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$',
        '(?ms)^[ \t>]*(~{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$',
        '(?s)%%.*?%%',
        '(?s)<!--.*?-->',
        '(`{2,})[\s\S]*?\1',
        '`[^`\r\n]*`'
    )
    foreach ($pattern in $patterns) {
        $masked = [regex]::Replace($masked, $pattern, {
            param($match)
            return [regex]::Replace($match.Value, '[^\r\n]', ' ')
        })
    }
    return $masked
}

function Split-Wikilink {
    param([string]$Body)
    $pipe = $Body.IndexOf('|')
    $tail = ''
    $target = $Body
    if ($pipe -ge 0) {
        if ($pipe -gt 0 -and $Body[$pipe - 1] -eq '\') {
            $target = $Body.Substring(0, $pipe - 1)
            $tail = $Body.Substring($pipe - 1)
        } else {
            $target = $Body.Substring(0, $pipe)
            $tail = $Body.Substring($pipe)
        }
    }
    $hash = $target.IndexOf('#')
    $heading = ''
    if ($hash -ge 0) {
        $heading = $target.Substring($hash)
        $target = $target.Substring(0, $hash)
    }
    return [PSCustomObject]@{ Target = $target.Trim(); Heading = $heading; Tail = $tail }
}

function Get-UniqueNotePath {
    param([string]$Name)
    $normalized = $Name.Trim().Replace('\', '/')
    $lastSlash = $normalized.LastIndexOf('/')
    $leaf = if ($lastSlash -ge 0) { $normalized.Substring($lastSlash + 1) } else { $normalized }
    if ([string]::IsNullOrWhiteSpace($leaf)) { return $null }
    $lookup = if ($leaf.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) {
        $leaf.Substring(0, $leaf.Length - 3)
    } else {
        $leaf
    }
    $matched = $null
    if ($notesByBaseName.TryGetValue($lookup, [ref]$matched) -and $matched.Count -eq 1) {
        return $matched[0]
    }
    return $null
}

$plannedMoves = New-Object 'System.Collections.Generic.List[object]'
$plannedEdits = New-Object 'System.Collections.Generic.Dictionary[string, object]' ([System.StringComparer]::OrdinalIgnoreCase)
$fileStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
$fileStack.Push((New-Object System.IO.DirectoryInfo $vaultRoot))
$notes = New-Object 'System.Collections.Generic.List[object]'
$notesByBaseName = New-Object 'System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]' ([System.StringComparer]::OrdinalIgnoreCase)
$allRelPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$allFileNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$allRelSuffixes = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
if ($FixLinks) {
    $depthStack = New-Object 'System.Collections.Generic.Stack[int]'
    $depthStack.Push(0)
    while ($fileStack.Count -gt 0) {
        $directory = $fileStack.Pop()
        $curDepth = $depthStack.Pop()
        try {
            foreach ($file in $directory.EnumerateFiles()) {
                if (Test-IsSymlinkOrJunction -Entry $file) { continue }
                $rel = Get-RelativePath $file.FullName
                [void]$allRelPaths.Add($rel)
                [void]$allFileNames.Add($file.Name)
                $slashIdx = $rel.IndexOf('/')
                while ($slashIdx -ge 0) {
                    [void]$allRelSuffixes.Add($rel.Substring($slashIdx + 1))
                    $slashIdx = $rel.IndexOf('/', $slashIdx + 1)
                }
                if ($file.Extension -ieq '.md') {
                    $relNoExt = $rel.Substring(0, $rel.Length - 3)
                    [void]$allRelPaths.Add($relNoExt)
                    [void]$allFileNames.Add($file.BaseName)
                    $noExtSlash = $relNoExt.IndexOf('/')
                    while ($noExtSlash -ge 0) {
                        [void]$allRelSuffixes.Add($relNoExt.Substring($noExtSlash + 1))
                        $noExtSlash = $relNoExt.IndexOf('/', $noExtSlash + 1)
                    }
                    $notes.Add([PSCustomObject]@{
                        FullPath = $file.FullName
                        Relative = $rel
                        BaseName = $file.BaseName
                    })
                    $baseList = $null
                    if (-not $notesByBaseName.TryGetValue($file.BaseName, [ref]$baseList)) {
                        $baseList = New-Object 'System.Collections.Generic.List[string]'
                        $notesByBaseName[$file.BaseName] = $baseList
                    }
                    $baseList.Add($rel)
                }
            }
        } catch {}
        if ($curDepth -ge 64) { continue }
        try {
            foreach ($child in $directory.EnumerateDirectories()) {
                if ($child.Name -ieq '.git' -or $child.Name -ieq '.trash' -or $child.Name -ieq '.obsidian') { continue }
                if (Test-IsSymlinkOrJunction -Entry $child) { continue }
                $fileStack.Push($child)
                $depthStack.Push($curDepth + 1)
            }
        } catch {}
    }
}

if ($FixFrontmatter) {
    $issuesByPath = @{}
    foreach ($issue in @($health.checks.frontmatter.issues)) {
        if ($issue.reason -ne 'tab indentation' -and $issue.reason -ne 'unquoted bare wikilink value') { continue }
        $key = [string]$issue.path
        if (-not $issuesByPath.ContainsKey($key)) { $issuesByPath[$key] = @{} }
        $lineNum = [int]$issue.line
        if (-not $issuesByPath[$key].ContainsKey($lineNum)) {
            $issuesByPath[$key][$lineNum] = New-Object 'System.Collections.Generic.List[string]'
        }
        $issuesByPath[$key][$lineNum].Add([string]$issue.reason)
    }
    foreach ($relative in $issuesByPath.Keys) {
        $fullPath = Join-Path $vaultRoot ($relative.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { continue }
        $original = Get-FileText $fullPath
        $lines = Split-PreservedLines $original
        if ($lines.Count -lt 2 -or $lines[0].Text -notmatch '^---[ \t]*$') { continue }
        $close = -1
        for ($i = 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i].Text -match '^(?:---|\.\.\.)[ \t]*$') { $close = $i; break }
        }
        if ($close -lt 0) { continue }
        foreach ($lineNumber in $issuesByPath[$relative].Keys) {
            $lineIndex = [int]$lineNumber - 1
            if ($lineIndex -le 0 -or $lineIndex -ge $close) { continue }
            $line = [string]$lines[$lineIndex].Text
            $reasons = @($issuesByPath[$relative][$lineNumber])
            if ($reasons -contains 'tab indentation') {
                $line = [regex]::Replace($line, '^[ \t]+', {
                    param($match)
                    return $match.Value.Replace("`t", '  ')
                })
            }
            if ($reasons -contains 'unquoted bare wikilink value') {
                $line = Repair-WikilinkValue -Line $line
            }
            $lines[$lineIndex].Text = $line
        }
        $updated = Join-PreservedLines $lines
        if ($updated -cne $original) {
            $plannedEdits[$fullPath] = [PSCustomObject]@{ Relative = $relative; Original = $original; Updated = $updated; Kind = 'frontmatter' }
        }
    }
}

if ($FixLinks) {
    $brokenWikiBySource = @{}
    foreach ($item in @($health.checks.wikilinks.broken)) {
        $src = [string]$item.source
        if (-not $brokenWikiBySource.ContainsKey($src)) {
            $brokenWikiBySource[$src] = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        }
        [void]$brokenWikiBySource[$src].Add([string]$item.link)
    }
    $ambiguousBySource = @{}
    foreach ($item in @($health.checks.ambiguousWikilinks.items)) {
        $src = [string]$item.source
        if (-not $ambiguousBySource.ContainsKey($src)) {
            $ambiguousBySource[$src] = New-Object 'System.Collections.Generic.List[object]'
        }
        $ambiguousBySource[$src].Add($item)
    }
    $brokenMdBySource = @{}
    foreach ($item in @($health.checks.markdownLinks.broken)) {
        $src = [string]$item.source
        if (-not $brokenMdBySource.ContainsKey($src)) {
            $brokenMdBySource[$src] = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        }
        [void]$brokenMdBySource[$src].Add([string]$item.raw)
    }

    foreach ($note in $notes) {
        $relative = $note.Relative
        $hasWiki = $brokenWikiBySource.ContainsKey($relative) -or $ambiguousBySource.ContainsKey($relative)
        $hasMd = $brokenMdBySource.ContainsKey($relative)
        if (-not $hasWiki -and -not $hasMd) { continue }
        $fullPath = $note.FullPath
        $original = if ($plannedEdits.ContainsKey($fullPath)) { $plannedEdits[$fullPath].Updated } else { Get-FileText $fullPath }
        $masked = Get-MaskedText $original
        $replacements = New-Object 'System.Collections.Generic.List[object]'
        if ($hasWiki) {
            foreach ($match in [regex]::Matches($masked, '\[\[([^\]\r\n]+)\]\]')) {
                $body = $match.Groups[1].Value.Trim()
                $parts = Split-Wikilink $body
                $candidate = $null
                if ($brokenWikiBySource.ContainsKey($relative) -and $brokenWikiBySource[$relative].Contains($body)) {
                    if ($parts.Target.IndexOf('/') -ge 0 -or $parts.Target.IndexOf('\') -ge 0) {
                        $candidate = Get-UniqueNotePath -Name $parts.Target
                    }
                }
                if ($null -eq $candidate -and $Interactive -and $ambiguousBySource.ContainsKey($relative)) {
                    $ambiguous = @($ambiguousBySource[$relative] | Where-Object { [string]$_.link -eq $body } | Select-Object -First 1)
                    if ($ambiguous.Count -gt 0) {
                        $choices = @($ambiguous[0].matches)
                        if ($choices.Count -gt 1) {
                            if ($OutputFormat -eq 'Json') {
                                [Console]::Error.WriteLine("Ambiguous wikilink in $relative : [[$body]]")
                                for ($choiceIndex = 0; $choiceIndex -lt $choices.Count; $choiceIndex++) {
                                    [Console]::Error.WriteLine("[$($choiceIndex + 1)] $($choices[$choiceIndex])")
                                }
                                [Console]::Error.Write('Select a path (0 to skip): ')
                                $selection = [Console]::In.ReadLine()
                            } else {
                                Write-Host "Ambiguous wikilink in $relative : [[$body]]"
                                for ($choiceIndex = 0; $choiceIndex -lt $choices.Count; $choiceIndex++) {
                                    Write-Host "[$($choiceIndex + 1)] $($choices[$choiceIndex])"
                                }
                                $selection = Read-Host 'Select a path (0 to skip)'
                            }
                            $selectedNumber = 0
                            if ([int]::TryParse([string]$selection, [ref]$selectedNumber) -and $selectedNumber -gt 0 -and $selectedNumber -le $choices.Count) {
                                $candidate = [string]$choices[$selectedNumber - 1]
                            }
                        }
                    }
                }
                if ($null -eq $candidate) { continue }
                $keepExtension = $parts.Target.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)
                if (-not $keepExtension -and $candidate.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $candidate = $candidate.Substring(0, $candidate.Length - 3)
                }
                $newBody = $candidate + $parts.Heading + $parts.Tail
                if ($newBody -cne $body) {
                    $replacements.Add([PSCustomObject]@{
                        Index = $match.Index
                        Length = $match.Length
                        Value = '[[' + $newBody + ']]'
                    })
                }
            }
        }
        if ($hasMd) {
            $brokenRawSet = $brokenMdBySource[$relative]
            foreach ($match in [regex]::Matches($masked, '(?<!\[)(!)?\[[^\[\]\r\n]*\]\((<[^>\r\n]+>|(?:[^()\r\n]|\([^()\r\n]*\))+)\)')) {
                if (-not $brokenRawSet.Contains($match.Value)) { continue }
                $inner = $match.Groups[2].Value.Trim()
                if ($inner.StartsWith('<', [System.StringComparison]::Ordinal)) { continue }
                $destination = ($inner -replace '\s+(?:"[^"]*"|''[^'']*'')$', '').Trim()
                if ($destination.IndexOf(' ', [System.StringComparison]::Ordinal) -lt 0) { continue }
                $destPathOnly = $destination
                $fragIdx = $destPathOnly.IndexOf('#')
                if ($fragIdx -ge 0) {
                    $destPathOnly = $destPathOnly.Substring(0, $fragIdx)
                }
                if ([string]::IsNullOrWhiteSpace($destPathOnly)) { continue }
                try {
                    $decoded = [System.Uri]::UnescapeDataString($destPathOnly).Replace('\', '/')
                } catch {
                    $decoded = $destPathOnly.Replace('\', '/')
                }
                $parent = [System.IO.Path]::GetDirectoryName($fullPath)
                $targetCandidates = New-Object 'System.Collections.Generic.List[string]'
                if ($decoded.StartsWith('/', [System.StringComparison]::Ordinal)) {
                    $targetCandidates.Add((Join-Path $vaultRoot ($decoded.TrimStart('/').Replace('/', '\'))))
                } else {
                    $targetCandidates.Add((Join-Path $parent ($decoded.Replace('/', '\'))))
                    $targetCandidates.Add((Join-Path $vaultRoot ($decoded.Replace('/', '\'))))
                }
                $targetExists = $false
                foreach ($targetCandidate in $targetCandidates) {
                    $candidatePaths = if ($targetCandidate.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) {
                        @($targetCandidate)
                    } else {
                        @($targetCandidate, ($targetCandidate + '.md'))
                    }
                    foreach ($candidatePath in $candidatePaths) {
                        if (Test-Path -LiteralPath $candidatePath -PathType Leaf) {
                            $targetFull = [System.IO.Path]::GetFullPath($candidatePath)
                            if ($targetFull.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                                $targetExists = $true
                                break
                            }
                        }
                    }
                    if ($targetExists) { break }
                }
                if (-not $targetExists -and -not $decoded.StartsWith('/', [System.StringComparison]::Ordinal) -and -not $decoded.StartsWith('./', [System.StringComparison]::Ordinal) -and -not $decoded.StartsWith('../', [System.StringComparison]::Ordinal)) {
                    if ($allRelPaths.Contains($decoded) -or $allFileNames.Contains($decoded) -or $allRelSuffixes.Contains($decoded)) {
                        $targetExists = $true
                    }
                }
                if (-not $targetExists) { continue }
                $escapedDestination = $destination.Replace(' ', '%20')
                $origMatch = $original.Substring($match.Index, $match.Length)
                $openParen = $origMatch.IndexOf('](', [System.StringComparison]::Ordinal)
                if ($openParen -lt 0) { continue }
                $destOffset = $origMatch.IndexOf($destination, $openParen + 2, [System.StringComparison]::Ordinal)
                if ($destOffset -lt 0) { continue }
                $whole = $origMatch.Substring(0, $destOffset) + $escapedDestination + $origMatch.Substring($destOffset + $destination.Length)
                $replacements.Add([PSCustomObject]@{ Index = $match.Index; Length = $match.Length; Value = $whole })
            }
        }
        if ($replacements.Count -gt 0) {
            $updated = $original
            foreach ($replacement in @($replacements | Sort-Object -Property Index -Descending)) {
                $updated = $updated.Substring(0, $replacement.Index) + $replacement.Value + $updated.Substring($replacement.Index + $replacement.Length)
            }
            if ($updated -cne $original) {
                $kind = if ($plannedEdits.ContainsKey($fullPath)) { 'frontmatter and links' } else { 'links' }
                $plannedEdits[$fullPath] = [PSCustomObject]@{ Relative = $relative; Original = if ($plannedEdits.ContainsKey($fullPath)) { $plannedEdits[$fullPath].Original } else { $original }; Updated = $updated; Kind = $kind }
            }
        }
    }
}

if ($CleanAttachments) {
    $usedDestinations = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $trashRoot = Join-Path $vaultRoot '.trash'
    foreach ($attachment in @($health.checks.unusedAttachments.items)) {
        $relative = [string]$attachment.path
        $source = Join-Path $vaultRoot ($relative.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
        $destination = Join-Path $trashRoot ($relative.Replace('/', '\'))
        $parentDir = Split-Path -Parent $destination
        $fileName = [System.IO.Path]::GetFileName($destination)
        $extension = [System.IO.Path]::GetExtension($fileName)
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($fileName)
        $number = 0
        while ((Test-Path -LiteralPath $destination) -or $usedDestinations.Contains($destination)) {
            $number++
            $newName = if ($extension) { "$stem-$number$extension" } else { "$stem-$number" }
            $destination = Join-Path $parentDir $newName
        }
        [void]$usedDestinations.Add($destination)
        $plannedMoves.Add([PSCustomObject]@{
            Source = $source
            Relative = $relative
            Destination = $destination
            DestinationRelative = (Get-RelativePath $destination)
            Bytes = [int64]$attachment.bytes
        })
    }
}

function Write-LineDiff {
    param([string]$Relative, [string]$Before, [string]$After)
    $oldLines = @($Before -split "\r\n|\n|\r")
    $newLines = @($After -split "\r\n|\n|\r")
    $count = [Math]::Max($oldLines.Count, $newLines.Count)
    for ($index = 0; $index -lt $count; $index++) {
        $oldLine = if ($index -lt $oldLines.Count) { [string]$oldLines[$index] } else { $null }
        $newLine = if ($index -lt $newLines.Count) { [string]$newLines[$index] } else { $null }
        if ($oldLine -cne $newLine) {
            if ($null -ne $oldLine) { Write-Host "- $oldLine" }
            if ($null -ne $newLine) { Write-Host "+ $newLine" }
        }
    }
}

$reclaimBytes = [int64]0
foreach ($move in $plannedMoves) { $reclaimBytes += $move.Bytes }
$reclaimMB = [math]::Round($reclaimBytes / 1MB, 2)
$plannedCount = $plannedMoves.Count + $plannedEdits.Count
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmssfff'
$backupArchive = $null
$changeLogPath = $null

if ($OutputFormat -eq 'Text') {
    if ($Apply) { Write-Host '=== Vault Health Repair (apply) ===' } else { Write-Host '=== Vault Health Repair (dry run) ===' }
    foreach ($move in $plannedMoves) {
        Write-Host "MOVE $($move.Relative) -> $($move.DestinationRelative) ($($move.Bytes) bytes)"
    }
    foreach ($edit in $plannedEdits.Values) {
        Write-Host "EDIT $($edit.Relative) [$($edit.Kind)]"
        Write-LineDiff -Relative $edit.Relative -Before $edit.Original -After $edit.Updated
    }
    Write-Host ("Reclaimable: {0} MB" -f $reclaimMB.ToString('0.00', $invCulture))
}

if ($Apply -and $plannedCount -gt 0) {
    if (Test-Path -LiteralPath $backupFullPath -PathType Leaf) {
        throw "BackupDir is a file: $backupFullPath"
    }
    if (-not (Test-Path -LiteralPath $backupFullPath -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $backupFullPath | Out-Null
    }
    $baseName = "VaultHealth-Repair-$timestamp"
    $logBaseName = $baseName
    if (-not $NoBackup) {
        $backupArchive = Join-Path $backupFullPath ($baseName + '.zip')
        $suffix = 0
        while (Test-Path -LiteralPath $backupArchive) {
            $suffix++
            $logBaseName = "$baseName-$suffix"
            $backupArchive = Join-Path $backupFullPath ($logBaseName + '.zip')
        }
        $requiredBackupEntries = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($edit in $plannedEdits.Values) {
            [void]$requiredBackupEntries.Add([string]$edit.Relative)
        }
        foreach ($move in $plannedMoves) {
            [void]$requiredBackupEntries.Add([string]$move.Relative)
        }
        $backedUpEntries = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $skippedBackupFiles = New-Object 'System.Collections.Generic.List[string]'

        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = $null
        $backupSucceeded = $false
        try {
            $archive = [System.IO.Compression.ZipFile]::Open($backupArchive, [System.IO.Compression.ZipArchiveMode]::Create)
            $zipStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
            $zipDepthStack = New-Object 'System.Collections.Generic.Stack[int]'
            $zipStack.Push((New-Object System.IO.DirectoryInfo $vaultRoot))
            $zipDepthStack.Push(0)
            while ($zipStack.Count -gt 0) {
                $current = $zipStack.Pop()
                $zipDepth = $zipDepthStack.Pop()
                $dirFiles = @()
                try {
                    $dirFiles = @($current.EnumerateFiles())
                } catch {
                    $dirFiles = @()
                }
                foreach ($file in $dirFiles) {
                    if (Test-IsSymlinkOrJunction -Entry $file) { continue }
                    $entryName = $file.FullName.Substring($rootPrefix.Length).Replace('\', '/')
                    $srcStream = $null
                    $entryStream = $null
                    $zipEntry = $null
                    $entryCopied = $false
                    try {
                        $srcStream = [System.IO.File]::Open(
                            $file.FullName,
                            [System.IO.FileMode]::Open,
                            [System.IO.FileAccess]::Read,
                            [System.IO.FileShare]::ReadWrite
                        )
                        $zipEntry = $archive.CreateEntry($entryName, [System.IO.Compression.CompressionLevel]::Optimal)
                        try {
                            $zipEntry.LastWriteTime = New-Object System.DateTimeOffset($file.LastWriteTime)
                        } catch {}
                        $entryStream = $zipEntry.Open()
                        $srcStream.CopyTo($entryStream)
                        $entryCopied = $true
                        [void]$backedUpEntries.Add($entryName)
                    } catch {
                        if ($null -ne $entryStream) {
                            $entryStream.Dispose()
                            $entryStream = $null
                        }
                        if (-not $entryCopied -and $null -ne $zipEntry) {
                            try { $zipEntry.Delete() } catch {}
                        }
                        if ($requiredBackupEntries.Contains($entryName)) {
                            throw "Could not back up planned repair target '$entryName' before applying changes: $($_.Exception.Message)"
                        }
                        $skippedBackupFiles.Add("$entryName ($($_.Exception.Message))")
                    } finally {
                        if ($null -ne $entryStream) { $entryStream.Dispose() }
                        if ($null -ne $srcStream) { $srcStream.Dispose() }
                    }
                }
                if ($zipDepth -ge 64) { continue }
                try {
                    foreach ($child in $current.EnumerateDirectories()) {
                        if ($child.Name -ieq '.git') { continue }
                        if (Test-IsSymlinkOrJunction -Entry $child) { continue }
                        $zipStack.Push($child)
                        $zipDepthStack.Push($zipDepth + 1)
                    }
                } catch {}
            }
            foreach ($requiredEntry in $requiredBackupEntries) {
                if (-not $backedUpEntries.Contains($requiredEntry)) {
                    throw "Could not back up planned repair target '$requiredEntry' before applying changes."
                }
            }
            $backupSucceeded = $true
        } finally {
            if ($null -ne $archive) { $archive.Dispose() }
            if (-not $backupSucceeded -and (Test-Path -LiteralPath $backupArchive -PathType Leaf)) {
                Remove-Item -LiteralPath $backupArchive -Force -ErrorAction SilentlyContinue
            }
        }
        if ($skippedBackupFiles.Count -gt 0) {
            $sampleSkipped = ($skippedBackupFiles | Select-Object -First 5) -join '; '
            $extraSkipped = if ($skippedBackupFiles.Count -gt 5) { "; +$($skippedBackupFiles.Count - 5) more" } else { '' }
            $skipMsg = "Skipped $($skippedBackupFiles.Count) locked or unreadable file(s) during pre-repair backup: $sampleSkipped$extraSkipped"
            if ($OutputFormat -eq 'Json') {
                [Console]::Error.WriteLine("WARN: $skipMsg")
            } else {
                Write-Warning $skipMsg
            }
        }
    }
    $changeLogPath = Join-Path $backupFullPath ($logBaseName + '.json')
    $log = [ordered]@{
        createdAt = (Get-Date -Format 'dd-MM-yyyy HH:mm:ss')
        vaultPath = $vaultRoot
        backupArchive = if ($backupArchive) { [System.IO.Path]::GetFileName($backupArchive) } else { $null }
        rollback = [ordered]@{
            moves = @($plannedMoves | ForEach-Object { [ordered]@{ from = $_.DestinationRelative; to = $_.Relative } })
            fileEdits = @($plannedEdits.Values | ForEach-Object { [ordered]@{ path = $_.Relative; restoreText = $_.Original } })
        }
        changes = [ordered]@{
            moves = @($plannedMoves | ForEach-Object { [ordered]@{ from = $_.Relative; to = $_.DestinationRelative; bytes = $_.Bytes } })
            files = @($plannedEdits.Values | ForEach-Object { [ordered]@{ path = $_.Relative; kind = $_.Kind } })
        }
    }
    [System.IO.File]::WriteAllText($changeLogPath, ($log | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
}

if ($Apply) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    foreach ($edit in $plannedEdits.Values) {
        [System.IO.File]::WriteAllText((Join-Path $vaultRoot ($edit.Relative.Replace('/', '\'))), $edit.Updated, $utf8NoBom)
    }
    foreach ($move in $plannedMoves) {
        $destinationParent = Split-Path -Parent $move.Destination
        if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $destinationParent | Out-Null
        }
        Move-Item -LiteralPath $move.Source -Destination $move.Destination
    }
}

if ($OutputFormat -eq 'Json') {
    $result = [ordered]@{
        applied = [bool]$Apply
        plannedChanges = $plannedCount
        movedAttachments = @($plannedMoves | ForEach-Object { [ordered]@{ from = $_.Relative; to = $_.DestinationRelative; bytes = $_.Bytes } })
        editedFiles = @($plannedEdits.Values | ForEach-Object { [ordered]@{ path = $_.Relative; kind = $_.Kind } })
        reclaimableBytes = $reclaimBytes
        reclaimableMB = $reclaimMB
        backupArchive = $backupArchive
        changeLog = $changeLogPath
    }
    [Console]::Out.WriteLine((ConvertTo-AsciiSafeJson -InputObject $result -Depth 8))
    return
} else {
    if ($Apply -and $plannedCount -gt 0) {
        if ($NoBackup) { Write-Host 'Backup skipped by -NoBackup.' }
        else { Write-Host "Backup: $backupArchive"; Write-Host "Change log: $changeLogPath" }
        Write-Host "Applied $plannedCount planned change(s)."
    } elseif ($Apply) {
        Write-Host 'No changes were needed.'
    } else {
        Write-Host "Dry run only. Use -Apply to make these changes. Planned changes: $plannedCount."
    }
    return
}
