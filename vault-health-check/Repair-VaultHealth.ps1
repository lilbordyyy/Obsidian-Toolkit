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
$healthArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $healthScript, '-VaultPath', $vaultRoot, '-OutputFormat', 'Json', '-SkipOrphans', '-SkipObsidianJson', '-SkipGit')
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

$rxNone = [System.Text.RegularExpressions.RegexOptions]::None
$rxFenceOpen = [System.Text.RegularExpressions.Regex]::new('^---[ \t]*$', $rxNone)
$rxFenceClose = [System.Text.RegularExpressions.Regex]::new('^(?:---|\.\.\.)[ \t]*$', $rxNone)
$rxLeadingWs = [System.Text.RegularExpressions.Regex]::new('^[ \t]+', $rxNone)
$rxFencedBacktick = [System.Text.RegularExpressions.Regex]::new('(?ms)^[ \t>]*(`{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$', $rxNone)
$rxFencedTilde = [System.Text.RegularExpressions.Regex]::new('(?ms)^[ \t>]*(~{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$', $rxNone)
$rxObsidianComment = [System.Text.RegularExpressions.Regex]::new('(?s)%%.*?%%', $rxNone)
$rxHtmlComment = [System.Text.RegularExpressions.Regex]::new('(?s)<!--.*?-->', $rxNone)
$rxInlineMulti = [System.Text.RegularExpressions.Regex]::new('(`{2,})[\s\S]*?\1', $rxNone)
$rxInlineSingle = [System.Text.RegularExpressions.Regex]::new('`[^`\r\n]*`', $rxNone)
$rxNonNewline = [System.Text.RegularExpressions.Regex]::new('[^\r\n]', $rxNone)
$rxWikiLink = [System.Text.RegularExpressions.Regex]::new('\[\[([^\]\r\n]+)\]\]', $rxNone)
$rxMdLink = [System.Text.RegularExpressions.Regex]::new('(?<!\[)(!)?\[[^\[\]\r\n]*\]\((<[^>\r\n]+>|(?:[^()\r\n]|\([^()\r\n]*\))+)\)', $rxNone)
$rxMdTitleStrip = [System.Text.RegularExpressions.Regex]::new('\s+(?:"[^"]*"|''[^'']*'')$', $rxNone)
$crLfChars = [char[]]@("`r", "`n")
$utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)

function Get-RelativePath {
    param([string]$FullPath)
    return $FullPath.Substring($rootPrefix.Length).Replace('\', '/')
}

function Get-FileText {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, $utf8Strict)
}

function Split-FrontmatterPrefix {
    param([string]$Text)
    $items = [System.Collections.Generic.List[object]]::new(16)
    $len = $Text.Length
    if ($len -lt 3 -or -not $Text.StartsWith('---', [System.StringComparison]::Ordinal)) {
        return $null
    }
    $position = 0
    $closeIndex = -1
    while ($position -lt $len) {
        $lineStart = $position
        $nlIdx = $Text.IndexOfAny($crLfChars, $position)
        if ($nlIdx -lt 0) {
            $line = $Text.Substring($lineStart)
            $ending = ''
            $position = $len
        } else {
            $line = $Text.Substring($lineStart, $nlIdx - $lineStart)
            if ($Text[$nlIdx] -eq "`r" -and ($nlIdx + 1) -lt $len -and $Text[$nlIdx + 1] -eq "`n") {
                $ending = "`r`n"
                $position = $nlIdx + 2
            } else {
                $ending = [string]$Text[$nlIdx]
                $position = $nlIdx + 1
            }
        }
        $lineIdx = $items.Count
        if ($lineIdx -eq 0 -and -not $rxFenceOpen.IsMatch($line)) {
            return $null
        }
        $items.Add([PSCustomObject]@{ Text = $line; Ending = $ending })
        if ($lineIdx -gt 0 -and $rxFenceClose.IsMatch($line)) {
            $closeIndex = $lineIdx
            break
        }
    }
    if ($closeIndex -lt 0) {
        return $null
    }
    return [PSCustomObject]@{
        Lines      = $items
        CloseIndex = $closeIndex
        BodyStart  = $position
    }
}

function Join-PreservedLines {
    param(
        [System.Collections.Generic.List[object]]$Lines,
        [string]$Tail = ''
    )
    $builder = [System.Text.StringBuilder]::new($Tail.Length + 256)
    foreach ($line in $Lines) {
        [void]$builder.Append($line.Text)
        [void]$builder.Append($line.Ending)
    }
    if ($Tail.Length -gt 0) {
        [void]$builder.Append($Tail)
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

    $builder = [System.Text.StringBuilder]::new($Line.Length + 8)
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

function Invoke-MaskPattern {
    param(
        [string]$Text,
        [System.Text.RegularExpressions.Regex]$Regex,
        [bool]$SingleLine
    )
    $rxMatches = $Regex.Matches($Text)
    if ($rxMatches.Count -eq 0) { return $Text }
    $sb = [System.Text.StringBuilder]::new($Text.Length)
    $pos = 0
    foreach ($m in $rxMatches) {
        if ($m.Index -gt $pos) {
            [void]$sb.Append($Text, $pos, $m.Index - $pos)
        }
        if ($SingleLine -or $m.Value.IndexOfAny($crLfChars) -lt 0) {
            [void]$sb.Append(' ', $m.Length)
        } else {
            [void]$sb.Append($rxNonNewline.Replace($m.Value, ' '))
        }
        $pos = $m.Index + $m.Length
    }
    if ($pos -lt $Text.Length) {
        [void]$sb.Append($Text, $pos, $Text.Length - $pos)
    }
    return $sb.ToString()
}

function Invoke-MaskInlineSingleOnLinkLines {
    param([string]$Text)
    $ord = [System.StringComparison]::Ordinal
    $len = $Text.Length
    $spans = [System.Collections.Generic.List[int]]::new(8)
    $searchPos = 0
    while ($searchPos -lt $len) {
        $wIdx = $Text.IndexOf('[[', $searchPos, $ord)
        $mIdx = $Text.IndexOf('](', $searchPos, $ord)
        $hit = -1
        if ($wIdx -ge 0 -and ($mIdx -lt 0 -or $wIdx -lt $mIdx)) { $hit = $wIdx }
        elseif ($mIdx -ge 0) { $hit = $mIdx }
        if ($hit -lt 0) { break }

        $lineStart = $Text.LastIndexOfAny($crLfChars, $hit)
        $lineStart = if ($lineStart -lt 0) { 0 } else { $lineStart + 1 }
        $lineEnd = $Text.IndexOfAny($crLfChars, $hit)
        if ($lineEnd -lt 0) { $lineEnd = $len }

        if ($Text.IndexOf('`', $lineStart, $lineEnd - $lineStart) -ge 0) {
            $spans.Add($lineStart)
            $spans.Add($lineEnd)
        }
        $searchPos = $lineEnd
    }
    if ($spans.Count -eq 0) { return $Text }
    $sb = [System.Text.StringBuilder]::new($len)
    $pos = 0
    for ($s = 0; $s -lt $spans.Count; $s += 2) {
        $lStart = $spans[$s]
        $lEnd = $spans[$s + 1]
        if ($lStart -gt $pos) {
            [void]$sb.Append($Text, $pos, $lStart - $pos)
        }
        $lineSlice = $Text.Substring($lStart, $lEnd - $lStart)
        [void]$sb.Append((Invoke-MaskPattern -Text $lineSlice -Regex $rxInlineSingle -SingleLine $true))
        $pos = $lEnd
    }
    if ($pos -lt $len) {
        [void]$sb.Append($Text, $pos, $len - $pos)
    }
    return $sb.ToString()
}

function Get-MaskedText {
    param([string]$Text)
    $ord = [System.StringComparison]::Ordinal
    $masked = $Text
    $hasTick = ($masked.IndexOf('`', $ord) -ge 0)
    if ($hasTick -and $masked.IndexOf('```', $ord) -ge 0) { $masked = Invoke-MaskPattern -Text $masked -Regex $rxFencedBacktick -SingleLine $false }
    if ($masked.IndexOf('~~~', $ord) -ge 0) { $masked = Invoke-MaskPattern -Text $masked -Regex $rxFencedTilde -SingleLine $false }
    if ($masked.IndexOf('%%', $ord) -ge 0) { $masked = Invoke-MaskPattern -Text $masked -Regex $rxObsidianComment -SingleLine $false }
    if ($masked.IndexOf('<!--', $ord) -ge 0) { $masked = Invoke-MaskPattern -Text $masked -Regex $rxHtmlComment -SingleLine $false }
    if ($hasTick) {
        if ($masked.IndexOf('``', $ord) -ge 0) { $masked = Invoke-MaskPattern -Text $masked -Regex $rxInlineMulti -SingleLine $false }
        if ($masked.IndexOf('`', $ord) -ge 0) { $masked = Invoke-MaskInlineSingleOnLinkLines -Text $masked }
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
    $matched = ''
    if ($notesByBaseName.TryGetValue($lookup, [ref]$matched) -and -not [string]::IsNullOrEmpty($matched)) {
        return $matched
    }
    return $null
}

$plannedMoves = [System.Collections.Generic.List[object]]::new()
$plannedEdits = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$notesByBaseName = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$allRelPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$allFileNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$allRelSuffixes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

$brokenWikiBySource = @{}
$ambiguousBySource = @{}
$brokenMdBySource = @{}
$affectedLinkSources = New-Object 'System.Collections.Generic.List[string]'
$affectedLinkSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
if ($FixLinks) {
    foreach ($item in @($health.checks.wikilinks.broken)) {
        $src = [string]$item.source
        if (-not $brokenWikiBySource.ContainsKey($src)) {
            $brokenWikiBySource[$src] = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        }
        [void]$brokenWikiBySource[$src].Add([string]$item.link)
        if ($affectedLinkSet.Add($src)) { $affectedLinkSources.Add($src) }
    }
    foreach ($item in @($health.checks.ambiguousWikilinks.items)) {
        $src = [string]$item.source
        if (-not $ambiguousBySource.ContainsKey($src)) {
            $ambiguousBySource[$src] = New-Object 'System.Collections.Generic.List[object]'
        }
        $ambiguousBySource[$src].Add($item)
        if ($affectedLinkSet.Add($src)) { $affectedLinkSources.Add($src) }
    }
    foreach ($item in @($health.checks.markdownLinks.broken)) {
        $src = [string]$item.source
        if (-not $brokenMdBySource.ContainsKey($src)) {
            $brokenMdBySource[$src] = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        }
        [void]$brokenMdBySource[$src].Add([string]$item.raw)
        if ($affectedLinkSet.Add($src)) { $affectedLinkSources.Add($src) }
    }

    $needWikiIndex = ($brokenWikiBySource.Count -gt 0)
    $script:mdFallbackIndexBuilt = $false
    function Initialize-MdFallbackIndex {
        if ($script:mdFallbackIndexBuilt) { return }
        $script:mdFallbackIndexBuilt = $true
        $fStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
        $dStack = New-Object 'System.Collections.Generic.Stack[int]'
        $fStack.Push((New-Object System.IO.DirectoryInfo $vaultRoot))
        $dStack.Push(0)
        $repAttr = [System.IO.FileAttributes]::ReparsePoint
        $pLen = $rootPrefix.Length
        while ($fStack.Count -gt 0) {
            $dir = $fStack.Pop()
            $dep = $dStack.Pop()
            try {
                foreach ($file in $dir.EnumerateFiles()) {
                    if (($file.Attributes -band $repAttr) -ne 0 -and (Test-IsSymlinkOrJunction -Entry $file)) { continue }
                    $rel = $file.FullName.Substring($pLen).Replace('\', '/')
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
                    }
                }
            } catch {}
            if ($dep -ge 64) { continue }
            try {
                foreach ($child in $dir.EnumerateDirectories()) {
                    if ($child.Name -ieq '.git' -or $child.Name -ieq '.trash' -or $child.Name -ieq '.obsidian') { continue }
                    if (($child.Attributes -band $repAttr) -ne 0 -and (Test-IsSymlinkOrJunction -Entry $child)) { continue }
                    $fStack.Push($child)
                    $dStack.Push($dep + 1)
                }
            } catch {}
        }
    }

    if ($needWikiIndex) {
        $fileStack = [System.Collections.Generic.Stack[System.IO.DirectoryInfo]]::new()
        $depthStack = [System.Collections.Generic.Stack[int]]::new()
        $fileStack.Push([System.IO.DirectoryInfo]::new($vaultRoot))
        $depthStack.Push(0)
        $reparseAttr = [System.IO.FileAttributes]::ReparsePoint
        $prefixLen = $rootPrefix.Length
        while ($fileStack.Count -gt 0) {
            $directory = $fileStack.Pop()
            $curDepth = $depthStack.Pop()
            try {
                foreach ($file in $directory.EnumerateFiles('*.md')) {
                    if (($file.Attributes -band $reparseAttr) -ne 0 -and (Test-IsSymlinkOrJunction -Entry $file)) { continue }
                    $baseName = $file.BaseName
                    if ($notesByBaseName.ContainsKey($baseName)) {
                        $notesByBaseName[$baseName] = ''
                    } else {
                        $notesByBaseName[$baseName] = $file.FullName.Substring($prefixLen).Replace('\', '/')
                    }
                }
            } catch {}
            if ($curDepth -ge 64) { continue }
            try {
                foreach ($child in $directory.EnumerateDirectories()) {
                    if ($child.Name -ieq '.git' -or $child.Name -ieq '.trash' -or $child.Name -ieq '.obsidian') { continue }
                    if (($child.Attributes -band $reparseAttr) -ne 0 -and (Test-IsSymlinkOrJunction -Entry $child)) { continue }
                    $fileStack.Push($child)
                    $depthStack.Push($curDepth + 1)
                }
            } catch {}
        }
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
        $fullPath = $rootPrefix + $relative.Replace('/', '\')
        if (-not [System.IO.File]::Exists($fullPath)) { continue }
        $original = Get-FileText $fullPath
        $fmData = Split-FrontmatterPrefix $original
        if ($null -eq $fmData) { continue }
        $lines = $fmData.Lines
        $close = $fmData.CloseIndex
        foreach ($lineNumber in $issuesByPath[$relative].Keys) {
            $lineIndex = [int]$lineNumber - 1
            if ($lineIndex -le 0 -or $lineIndex -ge $close) { continue }
            $line = [string]$lines[$lineIndex].Text
            $reasons = @($issuesByPath[$relative][$lineNumber])
            if ($reasons -contains 'tab indentation') {
                $wsMatch = $rxLeadingWs.Match($line)
                if ($wsMatch.Success -and $wsMatch.Value.IndexOf("`t") -ge 0) {
                    $line = $wsMatch.Value.Replace("`t", '  ') + $line.Substring($wsMatch.Length)
                }
            }
            if ($reasons -contains 'unquoted bare wikilink value') {
                $line = Repair-WikilinkValue -Line $line
            }
            $lines[$lineIndex].Text = $line
        }
        $tail = if ($fmData.BodyStart -lt $original.Length) { $original.Substring($fmData.BodyStart) } else { '' }
        $updated = Join-PreservedLines -Lines $lines -Tail $tail
        if ($updated -cne $original) {
            $plannedEdits[$fullPath] = [PSCustomObject]@{ Relative = $relative; Original = $original; Updated = $updated; Kind = 'frontmatter' }
        }
    }
}

if ($FixLinks -and $affectedLinkSources.Count -gt 0) {
    $reparseAttr = [System.IO.FileAttributes]::ReparsePoint
    foreach ($relative in $affectedLinkSources) {
        $hasWiki = $brokenWikiBySource.ContainsKey($relative) -or $ambiguousBySource.ContainsKey($relative)
        $hasMd = $brokenMdBySource.ContainsKey($relative)
        if (-not $hasWiki -and -not $hasMd) { continue }
        $fullPath = $rootPrefix + $relative.Replace('/', '\')
        if (-not [System.IO.File]::Exists($fullPath)) { continue }
        $fileInfo = [System.IO.FileInfo]::new($fullPath)
        if (($fileInfo.Attributes -band $reparseAttr) -ne 0 -and (Test-IsSymlinkOrJunction -Entry $fileInfo)) { continue }
        $original = if ($plannedEdits.ContainsKey($fullPath)) { $plannedEdits[$fullPath].Updated } else { Get-FileText $fullPath }
        $masked = Get-MaskedText $original
        $replacements = [System.Collections.Generic.List[object]]::new()
        if ($hasWiki) {
            foreach ($match in $rxWikiLink.Matches($masked)) {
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
            foreach ($match in $rxMdLink.Matches($masked)) {
                if (-not $brokenRawSet.Contains($match.Value)) { continue }
                $inner = $match.Groups[2].Value.Trim()
                if ($inner.StartsWith('<', [System.StringComparison]::Ordinal)) { continue }
                $destination = if ($inner.IndexOf('"') -ge 0 -or $inner.IndexOf("'") -ge 0) {
                    $rxMdTitleStrip.Replace($inner, '').Trim()
                } else {
                    $inner
                }
                if ($destination.IndexOf(' ', [System.StringComparison]::Ordinal) -lt 0) { continue }
                $destPathOnly = $destination
                $fragIdx = $destPathOnly.IndexOf('#')
                if ($fragIdx -ge 0) {
                    $destPathOnly = $destPathOnly.Substring(0, $fragIdx)
                }
                if ([string]::IsNullOrWhiteSpace($destPathOnly)) { continue }
                if ($destPathOnly.IndexOf('%') -ge 0) {
                    try {
                        $decoded = [System.Uri]::UnescapeDataString($destPathOnly).Replace('\', '/')
                    } catch {
                        $decoded = $destPathOnly.Replace('\', '/')
                    }
                } else {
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
                        if ([System.IO.File]::Exists($candidatePath)) {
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
                    Initialize-MdFallbackIndex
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
    if ($Before -ceq $After) { return }
    $bLen = $Before.Length
    $aLen = $After.Length
    $minLen = [Math]::Min($bLen, $aLen)
    $diffStart = 0
    while (($diffStart + 256) -le $minLen -and [string]::CompareOrdinal($Before, $diffStart, $After, $diffStart, 256) -eq 0) {
        $diffStart += 256
    }
    while ($diffStart -lt $minLen -and $Before[$diffStart] -eq $After[$diffStart]) {
        $diffStart++
    }
    if ($diffStart -gt 0 -and $diffStart -lt $bLen -and $Before[$diffStart - 1] -eq "`r" -and $Before[$diffStart] -eq "`n") {
        $diffStart--
    }
    while ($diffStart -gt 0 -and $Before[$diffStart - 1] -ne "`n" -and $Before[$diffStart - 1] -ne "`r") {
        $diffStart--
    }

    $bEnd = $bLen
    $aEnd = $aLen
    while (($bEnd - $diffStart) -ge 256 -and ($aEnd - $diffStart) -ge 256 -and [string]::CompareOrdinal($Before, $bEnd - 256, $After, $aEnd - 256, 256) -eq 0) {
        $bEnd -= 256
        $aEnd -= 256
    }
    while ($bEnd -gt $diffStart -and $aEnd -gt $diffStart -and $Before[$bEnd - 1] -eq $After[$aEnd - 1]) {
        $bEnd--
        $aEnd--
    }
    if ($bEnd -gt $diffStart -and $bEnd -lt $bLen -and $Before[$bEnd - 1] -eq "`r" -and $Before[$bEnd] -eq "`n") {
        $bEnd--
    }
    if ($aEnd -gt $diffStart -and $aEnd -lt $aLen -and $After[$aEnd - 1] -eq "`r" -and $After[$aEnd] -eq "`n") {
        $aEnd--
    }
    while ($bEnd -lt $bLen -and $Before[$bEnd] -ne "`r" -and $Before[$bEnd] -ne "`n") {
        $bEnd++
    }
    while ($aEnd -lt $aLen -and $After[$aEnd] -ne "`r" -and $After[$aEnd] -ne "`n") {
        $aEnd++
    }

    $oldLines = @($Before.Substring($diffStart, $bEnd - $diffStart) -split "\r\n|\n|\r")
    $newLines = @($After.Substring($diffStart, $aEnd - $diffStart) -split "\r\n|\n|\r")
    $count = [Math]::Max($oldLines.Count, $newLines.Count)
    $diffBuf = [System.Text.StringBuilder]::new()
    for ($index = 0; $index -lt $count; $index++) {
        $oldLine = if ($index -lt $oldLines.Count) { [string]$oldLines[$index] } else { $null }
        $newLine = if ($index -lt $newLines.Count) { [string]$newLines[$index] } else { $null }
        if ($oldLine -cne $newLine) {
            if ($null -ne $oldLine) {
                if ($diffBuf.Length -gt 0) { [void]$diffBuf.AppendLine() }
                [void]$diffBuf.Append('- ')
                [void]$diffBuf.Append($oldLine)
            }
            if ($null -ne $newLine) {
                if ($diffBuf.Length -gt 0) { [void]$diffBuf.AppendLine() }
                [void]$diffBuf.Append('+ ')
                [void]$diffBuf.Append($newLine)
            }
        }
    }
    if ($diffBuf.Length -gt 0) { Write-Host $diffBuf.ToString() }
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
            $zipReparseAttr = [System.IO.FileAttributes]::ReparsePoint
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
                    if (($file.Attributes -band $zipReparseAttr) -ne 0 -and (Test-IsSymlinkOrJunction -Entry $file)) { continue }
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
                        if (($child.Attributes -band $zipReparseAttr) -ne 0 -and (Test-IsSymlinkOrJunction -Entry $child)) { continue }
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
