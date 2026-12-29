param(
    [Parameter(Mandatory = $true)]
    [string]$VaultPath,
    [string]$BackupDir = '',
    [string]$IndexFile = '',
    [ValidateRange(1, 1000000)]
    [int]$MaxIndexLines = 50,
    [ValidateRange(0, 1048576)]
    [int]$MaxFileSizeMB = 10,
    [switch]$SkipLinks,
    [switch]$SkipOrphans,
    [switch]$SkipAttachments,
    [switch]$SkipFrontmatter,
    [string[]]$TaskNames = @(),
    [string[]]$RequiredFiles = @(),
    [string]$Branch = 'main',
    [string]$Remote = 'origin',
    [string]$ReportPath = '',
    [string]$SyncStatusPath = '',
    [switch]$Force,
    [ValidateSet('Text', 'Json')]
    [string]$OutputFormat = 'Text'
)

$ErrorActionPreference = 'Continue'
$fails = 0
$warns = 0
$runTimestamp = Get-Date -Format 'dd-MM-yyyy HH:mm'
$invCulture = [System.Globalization.CultureInfo]::InvariantCulture
$ord = [System.StringComparison]::Ordinal
$ordIgnore = [System.StringComparer]::OrdinalIgnoreCase
$isJson = ($OutputFormat -eq 'Json')

function Write-TextLine {
    param([string]$Text)
    if (-not $isJson) {
        Write-Host $Text
    }
}

function Exit-WithEarlyError {
    param([string]$Message)
    if ($isJson) {
        $errObj = [ordered]@{
            timestamp = $runTimestamp
            vaultPath = $VaultPath
            overall   = 'ATTENTION'
            fails     = 1
            warnings  = 0
            error     = $Message
        }
        Write-Output ($errObj | ConvertTo-Json -Depth 4)
    } else {
        Write-Host "[FAIL] $Message"
    }
    exit 1
}

function Find-Git {
    $candidates = @(
        'C:\Program Files\Git\cmd\git.exe',
        'C:\Program Files (x86)\Git\cmd\git.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$script:JsonDocType = 'System.Text.Json.JsonDocument' -as [type]
if ($null -eq $script:JsonDocType) {
    $script:JsonDocType = 'System.Text.Json.JsonDocument, System.Text.Json' -as [type]
}

function Test-JsonText {
    param([string]$RawText)
    if ([string]::IsNullOrWhiteSpace($RawText)) { return $false }
    $jsonDocType = $script:JsonDocType
    if ($null -ne $jsonDocType) {
        $doc = $null
        try {
            $doc = $jsonDocType::Parse($RawText)
            return $true
        } catch {
            return $false
        } finally {
            if ($null -ne $doc) { $doc.Dispose() }
        }
    }
    try {
        ConvertFrom-Json -InputObject $RawText -ErrorAction Stop | Out-Null
        return $true
    } catch {
        # Fallback for Windows PowerShell 5.1 default 2 MB limit and case-differing keys
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
            $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
            $serializer.MaxJsonLength = [int]::MaxValue
            $null = $serializer.DeserializeObject($RawText)
            return $true
        } catch {
            return $false
        }
    }
}

function Get-CanvasNodeContent {
    param([string]$RawText)
    $files = New-Object 'System.Collections.Generic.List[string]'
    $texts = New-Object 'System.Collections.Generic.List[string]'
    if ([string]::IsNullOrWhiteSpace($RawText)) {
        return [PSCustomObject]@{ Files = $files; Texts = $texts }
    }

    $jsonDocType = $script:JsonDocType
    if ($null -ne $jsonDocType) {
        $doc = $null
        try {
            $doc = $jsonDocType::Parse($RawText)
            $root = $doc.RootElement
            if ($root.ValueKind.ToString() -eq 'Object') {
                foreach ($rootProp in $root.EnumerateObject()) {
                    if ($rootProp.Name -ceq 'nodes' -and $rootProp.Value.ValueKind.ToString() -eq 'Array') {
                        foreach ($node in $rootProp.Value.EnumerateArray()) {
                            if ($node.ValueKind.ToString() -ne 'Object') { continue }
                            foreach ($np in $node.EnumerateObject()) {
                                if ($np.Value.ValueKind.ToString() -ne 'String') { continue }
                                $val = $np.Value.GetString()
                                if ([string]::IsNullOrWhiteSpace($val)) { continue }
                                if ($np.Name -ceq 'file' -or $np.Name -ceq 'background') {
                                    $files.Add($val)
                                } elseif ($np.Name -ceq 'text') {
                                    $texts.Add($val)
                                }
                            }
                        }
                    }
                }
            }
        } catch {
            # Ignore invalid canvas JSON during attachment reference scan
        } finally {
            if ($null -ne $doc) { $doc.Dispose() }
        }
        return [PSCustomObject]@{ Files = $files; Texts = $texts }
    }

    try {
        Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
        $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $serializer.MaxJsonLength = [int]::MaxValue
        $parsed = $serializer.DeserializeObject($RawText)
        if ($parsed -is [System.Collections.IDictionary] -and $parsed.Contains('nodes')) {
            $nodes = $parsed['nodes']
            if ($nodes -is [System.Collections.IEnumerable]) {
                foreach ($node in $nodes) {
                    if (-not ($node -is [System.Collections.IDictionary])) { continue }
                    foreach ($fk in @('file', 'background')) {
                        if ($node.Contains($fk) -and $node[$fk] -is [string] -and -not [string]::IsNullOrWhiteSpace($node[$fk])) {
                            $files.Add($node[$fk])
                        }
                    }
                    if ($node.Contains('text') -and $node['text'] -is [string] -and -not [string]::IsNullOrWhiteSpace($node['text'])) {
                        $texts.Add($node['text'])
                    }
                }
            }
        }
    } catch {
        # Fallback to ConvertFrom-Json if System.Web.Extensions is unavailable
        try {
            $obj = ConvertFrom-Json -InputObject $RawText -ErrorAction Stop
            if ($null -ne $obj -and $null -ne $obj.nodes) {
                foreach ($node in $obj.nodes) {
                    if ($node.PSObject.Properties['file'] -and $node.file -is [string] -and -not [string]::IsNullOrWhiteSpace($node.file)) {
                        $files.Add($node.file)
                    }
                    if ($node.PSObject.Properties['background'] -and $node.background -is [string] -and -not [string]::IsNullOrWhiteSpace($node.background)) {
                        $files.Add($node.background)
                    }
                    if ($node.PSObject.Properties['text'] -and $node.text -is [string] -and -not [string]::IsNullOrWhiteSpace($node.text)) {
                        $texts.Add($node.text)
                    }
                }
            }
        } catch {
            # Ignore invalid canvas JSON during attachment reference scan
        }
    }
    return [PSCustomObject]@{ Files = $files; Texts = $texts }
}

function Resolve-RelativeVaultPath {
    param(
        [string[]]$ParentParts,
        [string]$Target
    )
    if ([string]::IsNullOrEmpty($Target) -or $Target.EndsWith('/', [System.StringComparison]::Ordinal)) {
        return $null
    }
    $parts = New-Object 'System.Collections.Generic.List[string]'
    if (-not $Target.StartsWith('/', [System.StringComparison]::Ordinal)) {
        foreach ($pp in $ParentParts) {
            $parts.Add($pp)
        }
    }
    foreach ($seg in $Target.Split('/')) {
        if ($seg.Length -eq 0 -or $seg -eq '.') {
            continue
        }
        if ($seg -eq '..') {
            if ($parts.Count -eq 0) {
                return $null
            }
            $parts.RemoveAt($parts.Count - 1)
        } else {
            $parts.Add($seg)
        }
    }
    if ($parts.Count -eq 0) { return $null }
    return [string]::Join('/', $parts.ToArray())
}

function Test-HasUnquotedBareWikilink {
    param([string]$ValueText)
    if ([string]::IsNullOrEmpty($ValueText) -or $ValueText.IndexOf('[[', [System.StringComparison]::Ordinal) -lt 0) {
        return $false
    }
    $inSingle = $false
    $inDouble = $false
    $expectTokenStart = $true
    $len = $ValueText.Length
    for ($i = 0; $i -lt $len; $i++) {
        $ch = $ValueText[$i]
        if ($inDouble) {
            if ($ch -eq '\' -and ($i + 1) -lt $len) {
                $i++
            } elseif ($ch -eq '"') {
                $inDouble = $false
            }
            continue
        }
        if ($inSingle) {
            if ($ch -eq "'") {
                if (($i + 1) -lt $len -and $ValueText[$i + 1] -eq "'") {
                    $i++
                } else {
                    $inSingle = $false
                }
            }
            continue
        }
        if ($ch -eq '#' -and ($i -eq 0 -or $ValueText[$i - 1] -eq ' ' -or $ValueText[$i - 1] -eq "`t")) {
            break
        }
        if ($ch -eq '"') {
            $inDouble = $true
            $expectTokenStart = $false
            continue
        }
        if ($ch -eq "'") {
            $inSingle = $true
            $expectTokenStart = $false
            continue
        }
        if ($ch -eq ' ' -or $ch -eq "`t") {
            continue
        }
        if ($ch -eq '[' -and ($i + 1) -lt $len -and $ValueText[$i + 1] -eq '[' -and $expectTokenStart) {
            if (($i + 2) -lt $len -and $ValueText[$i + 2] -eq '[') {
                continue
            }
            $j = $i + 2
            $innerLen = 0
            while ($j -lt $len) {
                $c2 = $ValueText[$j]
                if ($c2 -eq ']') {
                    if ($innerLen -gt 0 -and ($j + 1) -lt $len -and $ValueText[$j + 1] -eq ']') {
                        return $true
                    }
                    break
                }
                if ($c2 -eq '[') {
                    break
                }
                $innerLen++
                $j++
            }
            $expectTokenStart = $false
            continue
        }
        if ($ch -eq '[' -or $ch -eq ',' -or $ch -eq '{' -or $ch -eq ':') {
            $expectTokenStart = $true
            continue
        }
        $expectTokenStart = $false
    }
    return $false
}

function Test-YamlFrontmatter {
    param(
        [string]$RawText,
        [string]$RelPath,
        [System.Collections.Generic.List[object]]$Issues
    )
    if ([string]::IsNullOrEmpty($RawText) -or -not $RawText.StartsWith('---', [System.StringComparison]::Ordinal)) {
        return $false
    }
    $lines = $RawText -split "\r?\n"
    if ($lines.Length -eq 0 -or $lines[0] -notmatch '^---[ \t]*$') {
        return $false
    }

    $closeIdx = -1
    for ($i = 1; $i -lt $lines.Length; $i++) {
        if ($lines[$i] -match '^(?:---|\.\.\.)[ \t]*$') {
            $closeIdx = $i
            break
        }
    }
    if ($closeIdx -lt 0) {
        $Issues.Add([PSCustomObject]@{
            Path   = $RelPath
            Line   = 1
            Reason = 'unclosed frontmatter fence'
        })
        return $true
    }

    $topKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $inBlockScalar = $false
    $blockParentIndent = -1
    $blockContentIndent = -1

    for ($i = 1; $i -lt $closeIdx; $i++) {
        $line = $lines[$i]
        $lineNum = $i + 1
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        $leadingSpaces = 0
        $hasLeadingTab = $false
        for ($c = 0; $c -lt $line.Length; $c++) {
            if ($line[$c] -eq ' ') {
                $leadingSpaces++
            } elseif ($line[$c] -eq "`t") {
                if (-not $inBlockScalar -or $blockContentIndent -lt 0 -or $leadingSpaces -lt $blockContentIndent) {
                    $hasLeadingTab = $true
                }
                break
            } else {
                break
            }
        }

        if ($inBlockScalar) {
            if ($hasLeadingTab) {
                $Issues.Add([PSCustomObject]@{
                    Path   = $RelPath
                    Line   = $lineNum
                    Reason = 'tab indentation'
                })
                continue
            }
            if ($leadingSpaces -gt $blockParentIndent) {
                if ($blockContentIndent -lt 0) {
                    $blockContentIndent = $leadingSpaces
                }
                continue
            } else {
                $inBlockScalar = $false
                $blockParentIndent = -1
                $blockContentIndent = -1
            }
        }

        if ($hasLeadingTab) {
            $Issues.Add([PSCustomObject]@{
                Path   = $RelPath
                Line   = $lineNum
                Reason = 'tab indentation'
            })
        }

        $trimmed = $line.TrimStart([char[]]@(' ', "`t"))
        if ($trimmed.StartsWith('#', [System.StringComparison]::Ordinal)) {
            continue
        }

        if ($leadingSpaces -eq 0 -and -not $hasLeadingTab -and -not $trimmed.StartsWith('-', [System.StringComparison]::Ordinal)) {
            if ($trimmed -match '^(?:"([^"]+)"|''([^'']+)''|([^\s:#][^:#]*?))\s*:(?:\s+(.*)|\s*)$') {
                $keyName = if ($Matches[1]) {
                    $Matches[1]
                } elseif ($Matches[2]) {
                    $Matches[2]
                } else {
                    $Matches[3].Trim()
                }
                $valPart = if ($Matches[4]) { $Matches[4] } else { '' }

                if (-not $topKeys.Add($keyName)) {
                    $Issues.Add([PSCustomObject]@{
                        Path   = $RelPath
                        Line   = $lineNum
                        Reason = "duplicate top-level key '$keyName'"
                    })
                }
                if ($valPart -match '^[|>][+-]?\d*(?:\s+#.*)?$') {
                    $inBlockScalar = $true
                    $blockParentIndent = 0
                    $blockContentIndent = -1
                    continue
                }
                if (Test-HasUnquotedBareWikilink -ValueText $valPart) {
                    $Issues.Add([PSCustomObject]@{
                        Path   = $RelPath
                        Line   = $lineNum
                        Reason = 'unquoted bare wikilink value'
                    })
                }
            }
            continue
        }

        $itemVal = ''
        if ($trimmed -match '^-\s+(.*)$') {
            $itemVal = $Matches[1]
            if ($itemVal -match '^[|>][+-]?\d*(?:\s+#.*)?$') {
                $inBlockScalar = $true
                $blockParentIndent = $leadingSpaces
                $blockContentIndent = -1
                continue
            }
            if ($itemVal -match '^(?:"[^"]+"|''[^'']+''|[^\s:#][^:#]*?)\s*:\s+(.*)$') {
                $itemVal = $Matches[1]
                if ($itemVal -match '^[|>][+-]?\d*(?:\s+#.*)?$') {
                    $inBlockScalar = $true
                    $blockParentIndent = $leadingSpaces + 2
                    $blockContentIndent = -1
                    continue
                }
            }
        } elseif ($trimmed -match '^(?:"[^"]+"|''[^'']+''|[^\s:#][^:#]*?)\s*:(?:\s+(.*)|\s*)$') {
            if ($Matches[1]) { $itemVal = $Matches[1] }
            if ($itemVal -match '^[|>][+-]?\d*(?:\s+#.*)?$') {
                $inBlockScalar = $true
                $blockParentIndent = $leadingSpaces
                $blockContentIndent = -1
                continue
            }
        } else {
            $itemVal = $trimmed
        }

        if (Test-HasUnquotedBareWikilink -ValueText $itemVal) {
            $Issues.Add([PSCustomObject]@{
                Path   = $RelPath
                Line   = $lineNum
                Reason = 'unquoted bare wikilink value'
            })
        }
    }
    return $true
}

function Format-ObsidianLink {
    param([string]$RelPath)
    if ($RelPath.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) {
        return "[[$($RelPath.Substring(0, $RelPath.Length - 3))]]"
    }
    return "[[$RelPath]]"
}

if ($Branch -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Branch -match '\.\.' -or $Branch.EndsWith('.') -or $Branch.EndsWith('/')) {
    Exit-WithEarlyError "Invalid branch name '$Branch'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
}
if ($Remote -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Remote -match '\.\.' -or $Remote.EndsWith('.') -or $Remote.EndsWith('/')) {
    Exit-WithEarlyError "Invalid remote name '$Remote'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
}

$cleanVault = $VaultPath.Trim().Trim('"', "'")
if ($cleanVault -match '^[A-Za-z]:[/\\]*$') {
    $cleanVault = $cleanVault.Substring(0, 2) + '\'
} else {
    $cleanVault = $cleanVault.TrimEnd('\', '/')
}
if ($BackupDir) {
    $BackupDir = $BackupDir.Trim().Trim('"', "'")
}
if (-not (Test-Path -LiteralPath $cleanVault -PathType Container)) {
    Exit-WithEarlyError "Vault path not found: $cleanVault"
}

$resolvedReportPath = $null
if ($ReportPath) {
    $cleanReport = $ReportPath.Trim().Trim('"', "'")
    if ([string]::IsNullOrWhiteSpace($cleanReport)) {
        Exit-WithEarlyError 'Report path cannot be empty.'
    }
    if ([System.IO.Path]::IsPathRooted($cleanReport)) {
        $resolvedReportPath = [System.IO.Path]::GetFullPath($cleanReport)
    } else {
        $resolvedReportPath = [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $cleanReport))
    }
    if (Test-Path -LiteralPath $resolvedReportPath -PathType Container) {
        Exit-WithEarlyError "Report path is a directory: $resolvedReportPath"
    }
    if ((Test-Path -LiteralPath $resolvedReportPath -PathType Leaf) -and (-not $Force)) {
        Exit-WithEarlyError "Report file already exists (use -Force to overwrite): $resolvedReportPath"
    }
}

$vaultRoot = (Resolve-Path -LiteralPath $cleanVault).ProviderPath
if ($vaultRoot -notmatch '^[A-Za-z]:\\$') { $vaultRoot = $vaultRoot.TrimEnd('\', '/') }
$rootPrefixLen = if ($vaultRoot.EndsWith('\')) { $vaultRoot.Length } else { $vaultRoot.Length + 1 }

Write-TextLine "=== Vault Health Check ($runTimestamp) ==="
$syncHealth = $null
$syncStatusIsExplicit = -not [string]::IsNullOrWhiteSpace($SyncStatusPath)
if ($syncStatusIsExplicit) {
    $resolvedSyncStatusPath = $SyncStatusPath
} elseif (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $resolvedSyncStatusPath = Join-Path $env:LOCALAPPDATA 'ObsidianVaultGitSync\status.json'
} else {
    $resolvedSyncStatusPath = ''
}
if ($resolvedSyncStatusPath -and (Test-Path -LiteralPath $resolvedSyncStatusPath -PathType Leaf)) {
    try {
        $candidateSyncStatus = Get-Content -LiteralPath $resolvedSyncStatusPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $syncVaultPath = [string]$candidateSyncStatus.vaultPath
        if ($syncStatusIsExplicit -or [string]::Equals($syncVaultPath.TrimEnd('\', '/'), $vaultRoot.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
            $syncHealth = $candidateSyncStatus
            $syncOutcome = if ($syncHealth.outcome) { $syncHealth.outcome } else { 'Unknown' }
            $syncTag = if ($syncOutcome -in @('Failed', 'Blocked') -or [int]$syncHealth.consecutiveFailures -gt 0) {
                $warns++
                'WARN'
            } elseif ($syncOutcome -in @('Success', 'NoChanges')) {
                'PASS'
            } else {
                'INFO'
            }
            $syncLine = "[$syncTag] Vault sync: $syncOutcome"
            if ([int]$syncHealth.consecutiveFailures -gt 0) {
                $syncLine += " ($($syncHealth.consecutiveFailures) consecutive failure(s))"
            }
            if ($syncHealth.lastErrorReason) { $syncLine += " - $($syncHealth.lastErrorReason)" }
            Write-TextLine $syncLine
        }
    } catch {
        Write-TextLine "[WARN] Vault sync status could not be read: $($_.Exception.Message)"
    }
}

# Single pruned directory walk (never descends into .git or .trash)
$limitBytes = [int64]$MaxFileSizeMB * 1MB
$obsidianJsonFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$allVaultFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$mdFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$canvasFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$attachmentFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
$largeFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'

$dirStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
$obsStack = New-Object 'System.Collections.Generic.Stack[bool]'
$dotStack = New-Object 'System.Collections.Generic.Stack[bool]'
$depthStack = New-Object 'System.Collections.Generic.Stack[int]'
$dirStack.Push((New-Object System.IO.DirectoryInfo $vaultRoot))
$obsStack.Push($false)
$dotStack.Push($false)
$depthStack.Push(0)

while ($dirStack.Count -gt 0) {
    $curDir = $dirStack.Pop()
    $inObsidian = $obsStack.Pop()
    $inDotDir = $dotStack.Pop()
    $curDepth = $depthStack.Pop()
    $isRoot = ($curDepth -eq 0)
    try {
        foreach ($f in $curDir.EnumerateFiles()) {
            if ($f.Length -gt $limitBytes) {
                $largeFiles.Add($f)
            }
            if ($inObsidian) {
                if ($f.Extension -ieq '.json') {
                    $obsidianJsonFiles.Add($f)
                }
            } else {
                $allVaultFiles.Add($f)
                if ($f.Extension -ieq '.md') {
                    $mdFiles.Add($f)
                } elseif ($f.Extension -ieq '.canvas') {
                    $canvasFiles.Add($f)
                } elseif (-not $inDotDir -and -not $f.Name.StartsWith('.', $ord)) {
                    $attachmentFiles.Add($f)
                }
            }
        }
    } catch {
        # Skip unreadable directories/files
    }
    if ($curDepth -ge 64) {
        continue
    }
    try {
        foreach ($sub in $curDir.EnumerateDirectories()) {
            if ($sub.Name -ieq '.git' -or $sub.Name -ieq '.trash') {
                continue
            }
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $linkType = (Get-Item -LiteralPath $sub.FullName -Force -ErrorAction SilentlyContinue).LinkType
                if ($linkType -eq 'SymbolicLink' -or $linkType -eq 'Junction') {
                    continue
                }
            }
            $dirStack.Push($sub)
            $obsStack.Push(($inObsidian -or ($isRoot -and $sub.Name -ieq '.obsidian')))
            $dotStack.Push(($inDotDir -or $sub.Name.StartsWith('.', $ord)))
            $depthStack.Push($curDepth + 1)
        }
    } catch {
        # Skip unreadable directories
    }
}

# 1. Obsidian JSON validity
$obsidianDir = Join-Path $vaultRoot '.obsidian'
$badJson = New-Object 'System.Collections.Generic.List[string]'
$obsJsonCheck = $null
if (Test-Path -LiteralPath $obsidianDir -PathType Container) {
    foreach ($jf in $obsidianJsonFiles) {
        $raw = $null
        try {
            $raw = [System.IO.File]::ReadAllText($jf.FullName, [System.Text.Encoding]::UTF8)
        } catch {
            $raw = $null
        }
        if ($null -eq $raw -or -not (Test-JsonText -RawText $raw)) {
            $badJson.Add($jf.FullName.Substring($rootPrefixLen).Replace('\', '/'))
        }
    }
    if ($badJson.Count -eq 0) {
        Write-TextLine "[PASS] Obsidian JSONs valid: $($obsidianJsonFiles.Count)/$($obsidianJsonFiles.Count)"
        $obsJsonCheck = [ordered]@{
            status  = 'PASS'
            total   = $obsidianJsonFiles.Count
            valid   = $obsidianJsonFiles.Count
            invalid = @()
        }
    } else {
        $fails++
        Write-TextLine "[FAIL] Invalid Obsidian JSONs: $($badJson -join ', ')"
        $obsJsonCheck = [ordered]@{
            status  = 'FAIL'
            total   = $obsidianJsonFiles.Count
            valid   = ($obsidianJsonFiles.Count - $badJson.Count)
            invalid = @($badJson.ToArray())
        }
    }
} else {
    Write-TextLine '[SKIP] No .obsidian folder found'
    $obsJsonCheck = [ordered]@{
        status  = 'SKIP'
        total   = 0
        valid   = 0
        invalid = @()
    }
}

# 2. Links (wikilinks + Markdown links + ambiguous bare wikilinks), 3. Orphans,
#    Unused attachments (across .md and .canvas), and YAML frontmatter
$needContentScan = (-not $SkipLinks) -or (-not $SkipOrphans) -or (-not $SkipAttachments) -or (-not $SkipFrontmatter)
$needLinkScan = (-not $SkipLinks) -or (-not $SkipOrphans) -or (-not $SkipAttachments)

$checkedLinks = 0
$checkedMdLinks = 0
$frontmatterChecked = 0
$brokenLinks = New-Object 'System.Collections.Generic.List[object]'
$brokenMdLinks = New-Object 'System.Collections.Generic.List[object]'
$ambiguousLinks = New-Object 'System.Collections.Generic.List[object]'
$orphans = New-Object 'System.Collections.Generic.List[string]'
$unusedAttachments = New-Object 'System.Collections.Generic.List[object]'
$unusedAttachBytes = [int64]0
$frontmatterIssues = New-Object 'System.Collections.Generic.List[object]'

$wikilinkCheck = [ordered]@{ status = 'SKIP'; checked = 0; broken = @() }
$mdLinkCheck = [ordered]@{ status = 'SKIP'; checked = 0; broken = @() }
$ambiguousCheck = [ordered]@{ status = 'SKIP'; items = @() }
$orphanCheck = [ordered]@{ status = 'SKIP'; items = @() }
$attachmentCheck = [ordered]@{ status = 'SKIP'; count = 0; reclaimableBytes = [int64]0; reclaimableMB = 0.0; items = @() }
$frontmatterCheck = [ordered]@{ status = 'SKIP'; checked = 0; issues = @() }

if ($needContentScan) {
    $validTargets = [System.Collections.Generic.HashSet[string]]::new($ordIgnore)
    $exactVaultTargets = [System.Collections.Generic.HashSet[string]]::new($ordIgnore)
    $incoming = [System.Collections.Generic.Dictionary[string, int]]::new($ordIgnore)
    $noteMeta = [System.Collections.Generic.List[object]]::new($mdFiles.Count)
    $baseToKeys = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new($ordIgnore)
    $baseToRelPaths = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new($ordIgnore)
    $suffixToKeys = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new($ordIgnore)

    $attachmentByRel = [System.Collections.Generic.Dictionary[string, System.IO.FileInfo]]::new($ordIgnore)
    $attachSuffixToRels = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new($ordIgnore)
    $attachNameToRels = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new($ordIgnore)
    $referencedAttachments = [System.Collections.Generic.HashSet[string]]::new($ordIgnore)

    $buildLinkIndexes = $needLinkScan
    $buildAttachmentIndex = (-not $SkipAttachments)

    if ($buildAttachmentIndex) {
        foreach ($af in $attachmentFiles) {
            $aRel = $af.FullName.Substring($rootPrefixLen).Replace('\', '/')
            $attachmentByRel[$aRel] = $af

            $nameList = $null
            if (-not $attachNameToRels.TryGetValue($af.Name, [ref]$nameList)) {
                $nameList = [System.Collections.Generic.List[string]]::new()
                $attachNameToRels[$af.Name] = $nameList
            }
            $nameList.Add($aRel)

            $slashIdx = $aRel.IndexOf('/')
            while ($slashIdx -ge 0) {
                $suf = $aRel.Substring($slashIdx + 1)
                $aSufList = $null
                if (-not $attachSuffixToRels.TryGetValue($suf, [ref]$aSufList)) {
                    $aSufList = [System.Collections.Generic.List[string]]::new()
                    $attachSuffixToRels[$suf] = $aSufList
                }
                $aSufList.Add($aRel)
                $slashIdx = $aRel.IndexOf('/', $slashIdx + 1)
            }
        }
    }

    foreach ($vf in $allVaultFiles) {
        $relPath = $vf.FullName.Substring($rootPrefixLen).Replace('\', '/')
        if ($buildLinkIndexes) {
            [void]$validTargets.Add($relPath)
            [void]$exactVaultTargets.Add($relPath)
            [void]$validTargets.Add($vf.Name)
        }

        if ($vf.Extension -ieq '.md') {
            $relNoExt = $relPath.Substring(0, $relPath.Length - 3)
            $relNoExtKey = $relNoExt.ToLowerInvariant()
            $baseName = $vf.BaseName
            $lastSlash = $relPath.LastIndexOf('/')
            $parentParts = if ($lastSlash -gt 0) { $relPath.Substring(0, $lastSlash).Split('/') } else { @() }

            $noteMeta.Add([PSCustomObject]@{
                File        = $vf
                RelPath     = $relPath
                RelNoExt    = $relNoExtKey
                ParentParts = $parentParts
            })

            if ($buildLinkIndexes) {
                [void]$validTargets.Add($relNoExt)
                [void]$exactVaultTargets.Add($relNoExt)
                [void]$validTargets.Add($baseName)
                $incoming[$relNoExtKey] = 0

                $baseList = $null
                if (-not $baseToKeys.TryGetValue($baseName, [ref]$baseList)) {
                    $baseList = [System.Collections.Generic.List[string]]::new()
                    $baseToKeys[$baseName] = $baseList
                }
                $baseList.Add($relNoExtKey)

                $baseRelList = $null
                if (-not $baseToRelPaths.TryGetValue($baseName, [ref]$baseRelList)) {
                    $baseRelList = [System.Collections.Generic.List[string]]::new()
                    $baseToRelPaths[$baseName] = $baseRelList
                }
                $baseRelList.Add($relPath)

                $slashIdx = $relNoExt.IndexOf('/')
                while ($slashIdx -ge 0) {
                    $suffixNoExt = $relNoExt.Substring($slashIdx + 1)
                    [void]$validTargets.Add($suffixNoExt)
                    [void]$validTargets.Add($suffixNoExt + '.md')
                    $sufList = $null
                    if (-not $suffixToKeys.TryGetValue($suffixNoExt, [ref]$sufList)) {
                        $sufList = [System.Collections.Generic.List[string]]::new()
                        $suffixToKeys[$suffixNoExt] = $sufList
                    }
                    $sufList.Add($relNoExtKey)
                    $slashIdx = $relNoExt.IndexOf('/', $slashIdx + 1)
                }
            }
        } elseif ($buildLinkIndexes) {
            $slashIdx = $relPath.IndexOf('/')
            while ($slashIdx -ge 0) {
                [void]$validTargets.Add($relPath.Substring($slashIdx + 1))
                $slashIdx = $relPath.IndexOf('/', $slashIdx + 1)
            }
        }
    }

    $rxOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled
    $rxFencedBacktick = New-Object System.Text.RegularExpressions.Regex '(?ms)^[ \t>]*(`{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$', $rxOpts
    $rxFencedTilde = New-Object System.Text.RegularExpressions.Regex '(?ms)^[ \t>]*(~{3,})[^\r\n]*\r?\n.*?^[ \t>]*\1\s*$', $rxOpts
    $rxObsidianComment = New-Object System.Text.RegularExpressions.Regex '(?s)%%.*?%%', $rxOpts
    $rxHtmlComment = New-Object System.Text.RegularExpressions.Regex '(?s)<!--.*?-->', $rxOpts
    $rxInlineMulti = New-Object System.Text.RegularExpressions.Regex '(`{2,})[\s\S]*?\1', $rxOpts
    $rxInlineSingle = New-Object System.Text.RegularExpressions.Regex '`[^`\r\n]*`', $rxOpts
    $rxLink = New-Object System.Text.RegularExpressions.Regex '\[\[([^\]\r\n]+)\]\]', $rxOpts
    $rxMdLink = New-Object System.Text.RegularExpressions.Regex '(?<!\[)(!)?\[[^\[\]\r\n]*\]\((<[^>\r\n]+>|(?:[^()\r\n]|\([^()\r\n]*\))+)\)', $rxOpts
    $rxExternalScheme = New-Object System.Text.RegularExpressions.Regex '^[A-Za-z][A-Za-z0-9+.-]+:', $rxOpts

    function Register-AttachmentRef {
        param(
            [string]$Target,
            [bool]$ExactOnly
        )
        if (-not $buildAttachmentIndex -or [string]::IsNullOrEmpty($Target)) { return }
        if ($attachmentByRel.ContainsKey($Target)) {
            [void]$referencedAttachments.Add($Target)
            return
        }
        if ($ExactOnly) { return }
        $list = $null
        if ($attachSuffixToRels.TryGetValue($Target, [ref]$list)) {
            foreach ($ar in $list) { [void]$referencedAttachments.Add($ar) }
        } elseif ($attachNameToRels.TryGetValue($Target, [ref]$list)) {
            foreach ($ar in $list) { [void]$referencedAttachments.Add($ar) }
        }
    }

    function Register-NoteRef {
        param(
            [string]$Target,
            [string]$SourceRelNoExt,
            [bool]$ExactOnly
        )
        if ($SkipOrphans -or [string]::IsNullOrEmpty($Target)) { return }
        $tLower = $Target.ToLowerInvariant()
        $tNoExt = if ($tLower.EndsWith('.md')) {
            $tLower.Substring(0, $tLower.Length - 3)
        } else { $tLower }

        if ($incoming.ContainsKey($tNoExt)) {
            if ($tNoExt -ne $SourceRelNoExt) { $incoming[$tNoExt]++ }
            return
        }
        if ($ExactOnly) { return }
        $keys = $null
        if ($suffixToKeys.TryGetValue($tNoExt, [ref]$keys)) {
            foreach ($k in $keys) {
                if ($k -ne $SourceRelNoExt) { $incoming[$k]++ }
            }
        } elseif ($baseToKeys.TryGetValue($tNoExt, [ref]$keys)) {
            foreach ($k in $keys) {
                if ($k -ne $SourceRelNoExt) { $incoming[$k]++ }
            }
        }
    }

    function Strip-IgnoredMarkdown {
        param([string]$Text)
        $cleaned = $Text
        if ($cleaned.IndexOf('```', $ord) -ge 0) { $cleaned = $rxFencedBacktick.Replace($cleaned, '') }
        if ($cleaned.IndexOf('~~~', $ord) -ge 0) { $cleaned = $rxFencedTilde.Replace($cleaned, '') }
        if ($cleaned.IndexOf('%%', $ord) -ge 0) { $cleaned = $rxObsidianComment.Replace($cleaned, '') }
        if ($cleaned.IndexOf('<!--', $ord) -ge 0) { $cleaned = $rxHtmlComment.Replace($cleaned, '') }
        if ($cleaned.IndexOf('``', $ord) -ge 0) { $cleaned = $rxInlineMulti.Replace($cleaned, '') }
        if ($cleaned.IndexOf('`', $ord) -ge 0) { $cleaned = $rxInlineSingle.Replace($cleaned, '') }
        return $cleaned
    }

    function Scan-TextLinks {
        param(
            [string]$RawText,
            [string]$SourceRelPath,
            [string]$SourceRelNoExt,
            [string[]]$ParentParts,
            [bool]$RecordLinkFindings,
            [bool]$TrackNotes
        )
        $hasWiki = ($RawText.IndexOf('[[', $ord) -ge 0)
        $hasMd = ($RawText.IndexOf('](', $ord) -ge 0)
        if (-not $hasWiki -and -not $hasMd) { return }

        $cleaned = Strip-IgnoredMarkdown -Text $RawText

        if ($hasWiki -and $cleaned.IndexOf('[[', $ord) -ge 0) {
            foreach ($m in $rxLink.Matches($cleaned)) {
                $rawLink = $m.Groups[1].Value.Trim()
                # Handle escaped pipes inside Markdown tables ([[Note\|Alias]])
                $target = $rawLink
                $pipeIdx = $target.IndexOf('|')
                if ($pipeIdx -ge 0) {
                    $target = $target.Substring(0, $pipeIdx).TrimEnd('\')
                }
                $hashIdx = $target.IndexOf('#')
                if ($hashIdx -ge 0) {
                    $target = $target.Substring(0, $hashIdx)
                }
                $target = $target.Trim().Replace('\', '/')
                if ($target.Length -eq 0) { continue }
                if ($target.StartsWith('http://', [System.StringComparison]::OrdinalIgnoreCase) -or $target.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                $openBrace = $target.IndexOf('{{', $ord)
                if ($openBrace -ge 0 -and $target.IndexOf('}}', $openBrace + 2, $ord) -ge 0) { continue }
                $openTemplater = $target.IndexOf('<%', $ord)
                if ($openTemplater -ge 0 -and $target.IndexOf('%>', $openTemplater + 2, $ord) -ge 0) { continue }

                $isRelative = ($target -eq '.') -or ($target -eq '..') -or
                    $target.StartsWith('./', $ord) -or $target.StartsWith('../', $ord) -or
                    ($target.IndexOf('/./', $ord) -ge 0) -or ($target.IndexOf('/../', $ord) -ge 0) -or
                    $target.EndsWith('/.', $ord) -or $target.EndsWith('/..', $ord)

                if ($isRelative) {
                    if ($RecordLinkFindings) { $script:checkedLinks++ }
                    $resolvedTarget = Resolve-RelativeVaultPath -ParentParts $ParentParts -Target $target
                    $exists = ($null -ne $resolvedTarget) -and $exactVaultTargets.Contains($resolvedTarget)
                    if (-not $exists) {
                        if ($RecordLinkFindings) {
                            $brokenLinks.Add([PSCustomObject]@{
                                Source  = $SourceRelPath
                                RawLink = $rawLink
                                Display = "$SourceRelPath -> [[$rawLink]]"
                            })
                        }
                    } else {
                        if ($TrackNotes) {
                            Register-NoteRef -Target $resolvedTarget -SourceRelNoExt $SourceRelNoExt -ExactOnly $true
                        }
                        Register-AttachmentRef -Target $resolvedTarget -ExactOnly $true
                    }
                    continue
                }

                $hadLeadingSlash = $target.StartsWith('/', $ord)
                $target = $target.TrimStart('/')
                if ($target.Length -eq 0) { continue }

                if ($RecordLinkFindings) { $script:checkedLinks++ }
                $targetLower = $target.ToLowerInvariant()
                $targetNoExt = if ($targetLower.EndsWith('.md')) {
                    $targetLower.Substring(0, $targetLower.Length - 3)
                } else { $targetLower }

                $exists = if ($hadLeadingSlash) {
                    $exactVaultTargets.Contains($target)
                } else {
                    $validTargets.Contains($target)
                }

                if (-not $exists) {
                    if ($RecordLinkFindings) {
                        $brokenLinks.Add([PSCustomObject]@{
                            Source  = $SourceRelPath
                            RawLink = $rawLink
                            Display = "$SourceRelPath -> [[$rawLink]]"
                        })
                    }
                } else {
                    if ($RecordLinkFindings -and -not $hadLeadingSlash -and $target.IndexOf('/', $ord) -lt 0) {
                        $matchesRel = $null
                        if ($baseToRelPaths.TryGetValue($targetNoExt, [ref]$matchesRel) -and $matchesRel.Count -gt 1) {
                            $ambiguousLinks.Add([PSCustomObject]@{
                                Source  = $SourceRelPath
                                Link    = $rawLink
                                Matches = @($matchesRel.ToArray())
                                Display = "$SourceRelPath -> [[$rawLink]] ($($matchesRel.Count) matches)"
                            })
                        }
                    }
                    if ($TrackNotes) {
                        Register-NoteRef -Target $target -SourceRelNoExt $SourceRelNoExt -ExactOnly $hadLeadingSlash
                    }
                    Register-AttachmentRef -Target $target -ExactOnly $hadLeadingSlash
                }
            }
        }

        if ($hasMd -and $cleaned.IndexOf('](', $ord) -ge 0) {
            foreach ($m in $rxMdLink.Matches($cleaned)) {
                $rawFull = $m.Value
                $rawInner = $m.Groups[2].Value.Trim()
                if ($rawInner.Length -eq 0) { continue }

                $rawDest = ''
                if ($rawInner.StartsWith('<', $ord)) {
                    $gtIdx = $rawInner.IndexOf('>', $ord)
                    if ($gtIdx -le 1) { continue }
                    $rawDest = $rawInner.Substring(1, $gtIdx - 1).Trim()
                } else {
                    $rawDest = ($rawInner -replace '\s+(?:"[^"]*"|''[^'']*'')$', '').Trim()
                }
                if ($rawDest.Length -eq 0) { continue }
                if ($rawDest.StartsWith('#', $ord)) { continue }
                if ($rxExternalScheme.IsMatch($rawDest)) { continue }
                $hasUnencodedSpaces = (-not $rawInner.StartsWith('<', $ord)) -and ($rawDest.IndexOf(' ', $ord) -ge 0)

                $openBrace = $rawDest.IndexOf('{{', $ord)
                if ($openBrace -ge 0 -and $rawDest.IndexOf('}}', $openBrace + 2, $ord) -ge 0) { continue }
                $openTemplater = $rawDest.IndexOf('<%', $ord)
                if ($openTemplater -ge 0 -and $rawDest.IndexOf('%>', $openTemplater + 2, $ord) -ge 0) { continue }

                $target = $rawDest
                $hashIdx = $target.IndexOf('#')
                if ($hashIdx -ge 0) {
                    $target = $target.Substring(0, $hashIdx)
                }
                $target = $target.Trim()
                if ($target.Length -eq 0) { continue }
                try {
                    $target = [System.Uri]::UnescapeDataString($target)
                } catch {
                    # Keep raw target if percent-decoding fails
                }
                $target = $target.Trim().Replace('\', '/')
                if ($target.Length -eq 0) { continue }

                if ($RecordLinkFindings) { $script:checkedMdLinks++ }

                $isExplicitRelative = ($target -eq '.') -or ($target -eq '..') -or
                    $target.StartsWith('./', $ord) -or $target.StartsWith('../', $ord) -or
                    ($target.IndexOf('/./', $ord) -ge 0) -or ($target.IndexOf('/../', $ord) -ge 0) -or
                    $target.EndsWith('/.', $ord) -or $target.EndsWith('/..', $ord)
                $isVaultRooted = $target.StartsWith('/', $ord)

                if ($isExplicitRelative -or $isVaultRooted) {
                    $resolvedTarget = Resolve-RelativeVaultPath -ParentParts $ParentParts -Target $target
                    $exists = ($null -ne $resolvedTarget) -and $exactVaultTargets.Contains($resolvedTarget)
                    if (-not $exists) {
                        if ($RecordLinkFindings) {
                            $brokenMdLinks.Add([PSCustomObject]@{
                                Source  = $SourceRelPath
                                Target  = $rawDest
                                RawLink = $rawFull
                                Display = "$SourceRelPath -> $rawFull"
                            })
                        }
                    } else {
                        if ($RecordLinkFindings -and $hasUnencodedSpaces) {
                            $brokenMdLinks.Add([PSCustomObject]@{
                                Source  = $SourceRelPath
                                Target  = $rawDest
                                RawLink = $rawFull
                                Display = "$SourceRelPath -> $rawFull"
                            })
                        }
                        if ($TrackNotes) {
                            Register-NoteRef -Target $resolvedTarget -SourceRelNoExt $SourceRelNoExt -ExactOnly $true
                        }
                        Register-AttachmentRef -Target $resolvedTarget -ExactOnly $true
                    }
                    continue
                }

                # Plain relative path: check relative to current folder first, then vault root, then shortest-path
                $relCandidate = Resolve-RelativeVaultPath -ParentParts $ParentParts -Target $target
                if ($null -ne $relCandidate -and $exactVaultTargets.Contains($relCandidate)) {
                    if ($RecordLinkFindings -and $hasUnencodedSpaces) {
                        $brokenMdLinks.Add([PSCustomObject]@{
                            Source  = $SourceRelPath
                            Target  = $rawDest
                            RawLink = $rawFull
                            Display = "$SourceRelPath -> $rawFull"
                        })
                    }
                    if ($TrackNotes) {
                        Register-NoteRef -Target $relCandidate -SourceRelNoExt $SourceRelNoExt -ExactOnly $true
                    }
                    Register-AttachmentRef -Target $relCandidate -ExactOnly $true
                } elseif ($exactVaultTargets.Contains($target)) {
                    if ($RecordLinkFindings -and $hasUnencodedSpaces) {
                        $brokenMdLinks.Add([PSCustomObject]@{
                            Source  = $SourceRelPath
                            Target  = $rawDest
                            RawLink = $rawFull
                            Display = "$SourceRelPath -> $rawFull"
                        })
                    }
                    if ($TrackNotes) {
                        Register-NoteRef -Target $target -SourceRelNoExt $SourceRelNoExt -ExactOnly $true
                    }
                    Register-AttachmentRef -Target $target -ExactOnly $true
                } elseif ($validTargets.Contains($target)) {
                    if ($RecordLinkFindings -and $hasUnencodedSpaces) {
                        $brokenMdLinks.Add([PSCustomObject]@{
                            Source  = $SourceRelPath
                            Target  = $rawDest
                            RawLink = $rawFull
                            Display = "$SourceRelPath -> $rawFull"
                        })
                    }
                    if ($TrackNotes) {
                        Register-NoteRef -Target $target -SourceRelNoExt $SourceRelNoExt -ExactOnly $false
                    }
                    Register-AttachmentRef -Target $target -ExactOnly $false
                } elseif ($RecordLinkFindings) {
                    $brokenMdLinks.Add([PSCustomObject]@{
                        Source  = $SourceRelPath
                        Target  = $rawDest
                        RawLink = $rawFull
                        Display = "$SourceRelPath -> $rawFull"
                    })
                }
            }
        }
    }

    foreach ($n in $noteMeta) {
        $rawText = $null
        try {
            $rawText = [System.IO.File]::ReadAllText($n.File.FullName, [System.Text.Encoding]::UTF8)
        } catch {
            continue
        }
        if ([string]::IsNullOrEmpty($rawText)) { continue }

        if (-not $SkipFrontmatter) {
            if (Test-YamlFrontmatter -RawText $rawText -RelPath $n.RelPath -Issues $frontmatterIssues) {
                $frontmatterChecked++
            }
        }

        if ($needLinkScan) {
            Scan-TextLinks -RawText $rawText -SourceRelPath $n.RelPath -SourceRelNoExt $n.RelNoExt -ParentParts $n.ParentParts -RecordLinkFindings (-not $SkipLinks) -TrackNotes (-not $SkipOrphans)
        }
    }

    # Scan .canvas files for attachment references
    if (-not $SkipAttachments -and $canvasFiles.Count -gt 0) {
        foreach ($cf in $canvasFiles) {
            $rawCanvas = $null
            try {
                $rawCanvas = [System.IO.File]::ReadAllText($cf.FullName, [System.Text.Encoding]::UTF8)
            } catch {
                continue
            }
            if ([string]::IsNullOrWhiteSpace($rawCanvas)) { continue }
            $cRel = $cf.FullName.Substring($rootPrefixLen).Replace('\', '/')
            $cLastSlash = $cRel.LastIndexOf('/')
            $cParentParts = if ($cLastSlash -gt 0) { $cRel.Substring(0, $cLastSlash).Split('/') } else { @() }

            $canvasContent = Get-CanvasNodeContent -RawText $rawCanvas
            foreach ($fileRef in $canvasContent.Files) {
                $normRef = $fileRef.Trim().Replace('\', '/').TrimStart('/')
                if ($normRef.Length -gt 0) {
                    Register-AttachmentRef -Target $normRef -ExactOnly $false
                }
            }
            foreach ($textRef in $canvasContent.Texts) {
                Scan-TextLinks -RawText $textRef -SourceRelPath $cRel -SourceRelNoExt '' -ParentParts $cParentParts -RecordLinkFindings $false -TrackNotes $false
            }
        }
    }

    if (-not $SkipLinks) {
        if ($brokenLinks.Count -eq 0) {
            Write-TextLine "[PASS] Wikilinks: $checkedLinks checked, 0 broken"
            $wikilinkCheck = [ordered]@{ status = 'PASS'; checked = $checkedLinks; broken = @() }
        } else {
            $warns++
            $sample = ($brokenLinks | Select-Object -First 5 | ForEach-Object { $_.Display }) -join ', '
            $extra = if ($brokenLinks.Count -gt 5) { ", +$($brokenLinks.Count - 5) more" } else { '' }
            Write-TextLine "[WARN] Broken wikilinks: $($brokenLinks.Count) ($sample$extra)"
            $wikilinkCheck = [ordered]@{
                status  = 'WARN'
                checked = $checkedLinks
                broken  = @($brokenLinks | ForEach-Object { [ordered]@{ source = $_.Source; link = $_.RawLink } })
            }
        }

        if ($brokenMdLinks.Count -eq 0) {
            Write-TextLine "[PASS] Markdown links: $checkedMdLinks checked, 0 broken"
            $mdLinkCheck = [ordered]@{ status = 'PASS'; checked = $checkedMdLinks; broken = @() }
        } else {
            $warns++
            $sample = ($brokenMdLinks | Select-Object -First 5 | ForEach-Object { $_.Display }) -join ', '
            $extra = if ($brokenMdLinks.Count -gt 5) { ", +$($brokenMdLinks.Count - 5) more" } else { '' }
            Write-TextLine "[WARN] Broken Markdown links: $($brokenMdLinks.Count) ($sample$extra)"
            $mdLinkCheck = [ordered]@{
                status  = 'WARN'
                checked = $checkedMdLinks
                broken  = @($brokenMdLinks | ForEach-Object { [ordered]@{ source = $_.Source; target = $_.Target; raw = $_.RawLink } })
            }
        }

        if ($ambiguousLinks.Count -eq 0) {
            Write-TextLine '[PASS] Ambiguous wikilinks: 0'
            $ambiguousCheck = [ordered]@{ status = 'PASS'; items = @() }
        } else {
            $warns++
            $sample = ($ambiguousLinks | Select-Object -First 5 | ForEach-Object { $_.Display }) -join ', '
            $extra = if ($ambiguousLinks.Count -gt 5) { ", +$($ambiguousLinks.Count - 5) more" } else { '' }
            Write-TextLine "[WARN] Ambiguous wikilinks: $($ambiguousLinks.Count) ($sample$extra)"
            $ambiguousCheck = [ordered]@{
                status = 'WARN'
                items  = @($ambiguousLinks | ForEach-Object { [ordered]@{ source = $_.Source; link = $_.Link; matches = @($_.Matches) } })
            }
        }
    }

    if (-not $SkipOrphans) {
        $excludeRoot = @('readme.md', 'index.md', 'home.md')
        if ($IndexFile) {
            $normIdx = ($IndexFile.Replace('\', '/') -replace '^(\./)+', '').TrimStart('/').ToLowerInvariant()
            if (-not $normIdx.EndsWith('.md')) { $normIdx += '.md' }
            $excludeRoot += $normIdx
        }
        foreach ($n in $noteMeta) {
            if ($excludeRoot -contains $n.RelPath.ToLowerInvariant()) { continue }
            if ($incoming[$n.RelNoExt] -eq 0) {
                $orphans.Add($n.RelPath)
            }
        }
        if ($orphans.Count -eq 0) {
            Write-TextLine '[PASS] Orphan notes: 0'
            $orphanCheck = [ordered]@{ status = 'PASS'; items = @() }
        } else {
            $sample = ($orphans | Select-Object -First 5) -join ', '
            $extra = if ($orphans.Count -gt 5) { ", +$($orphans.Count - 5) more" } else { '' }
            Write-TextLine "[INFO] Orphan notes: $($orphans.Count) ($sample$extra)"
            $orphanCheck = [ordered]@{ status = 'INFO'; items = @($orphans.ToArray()) }
        }
    }

    if (-not $SkipAttachments) {
        foreach ($af in $attachmentFiles) {
            $aRel = $af.FullName.Substring($rootPrefixLen).Replace('\', '/')
            if (-not $referencedAttachments.Contains($aRel)) {
                $unusedAttachBytes += $af.Length
                $unusedAttachments.Add([PSCustomObject]@{
                    RelPath = $aRel
                    Bytes   = [int64]$af.Length
                    SizeMB  = [math]::Round($af.Length / 1MB, 2)
                })
            }
        }
        $reclaimMBNum = [math]::Round($unusedAttachBytes / 1MB, 2)
        $reclaimMBText = $reclaimMBNum.ToString('0.00', $invCulture)
        if ($unusedAttachments.Count -eq 0) {
            Write-TextLine "[PASS] Unused attachments: 0 ($reclaimMBText MB)"
            $attachmentCheck = [ordered]@{
                status           = 'PASS'
                count            = 0
                reclaimableBytes = [int64]0
                reclaimableMB    = 0.0
                items            = @()
            }
        } else {
            $warns++
            $sample = ($unusedAttachments | Select-Object -First 5 | ForEach-Object { $_.RelPath }) -join ', '
            $extra = if ($unusedAttachments.Count -gt 5) { ", +$($unusedAttachments.Count - 5) more" } else { '' }
            Write-TextLine "[WARN] Unused attachments: $($unusedAttachments.Count) ($reclaimMBText MB) ($sample$extra)"
            $attachmentCheck = [ordered]@{
                status           = 'WARN'
                count            = $unusedAttachments.Count
                reclaimableBytes = $unusedAttachBytes
                reclaimableMB    = $reclaimMBNum
                items            = @($unusedAttachments | ForEach-Object {
                    [ordered]@{ path = $_.RelPath; bytes = $_.Bytes; sizeMB = $_.SizeMB }
                })
            }
        }
    }

    if (-not $SkipFrontmatter) {
        if ($frontmatterIssues.Count -eq 0) {
            Write-TextLine "[PASS] YAML frontmatter: $frontmatterChecked checked, 0 malformed"
            $frontmatterCheck = [ordered]@{ status = 'PASS'; checked = $frontmatterChecked; issues = @() }
        } else {
            $warns++
            $sample = ($frontmatterIssues | Select-Object -First 5 | ForEach-Object {
                "$($_.Path) (line $($_.Line)): $($_.Reason)"
            }) -join ', '
            $extra = if ($frontmatterIssues.Count -gt 5) { ", +$($frontmatterIssues.Count - 5) more" } else { '' }
            Write-TextLine "[WARN] Malformed YAML frontmatter: $($frontmatterIssues.Count) ($sample$extra)"
            $frontmatterCheck = [ordered]@{
                status  = 'WARN'
                checked = $frontmatterChecked
                issues  = @($frontmatterIssues | ForEach-Object {
                    [ordered]@{ path = $_.Path; line = $_.Line; reason = $_.Reason }
                })
            }
        }
    }
}

# 4. Large files (>$MaxFileSizeMB MB, excluding .git and .trash)
$largeFileItems = New-Object 'System.Collections.Generic.List[object]'
foreach ($lf in $largeFiles) {
    $lfRel = $lf.FullName.Substring($rootPrefixLen).Replace('\', '/')
    $largeFileItems.Add([PSCustomObject]@{
        Name    = $lf.Name
        RelPath = $lfRel
        Bytes   = [int64]$lf.Length
        SizeMB  = [math]::Round($lf.Length / 1MB, 1)
    })
}
if ($largeFileItems.Count -eq 0) {
    Write-TextLine "[PASS] Large files (>$MaxFileSizeMB MB): 0"
    $largeFileCheck = [ordered]@{ status = 'PASS'; thresholdMB = $MaxFileSizeMB; items = @() }
} else {
    $warns++
    $sample = ($largeFileItems | Select-Object -First 5 | ForEach-Object {
        "$($_.Name) ($($_.SizeMB.ToString('0.0', $invCulture)) MB)"
    }) -join ', '
    $extra = if ($largeFileItems.Count -gt 5) { ", +$($largeFileItems.Count - 5) more" } else { '' }
    Write-TextLine "[WARN] Large files (>$MaxFileSizeMB MB): $($largeFileItems.Count) ($sample$extra)"
    $largeFileCheck = [ordered]@{
        status      = 'WARN'
        thresholdMB = $MaxFileSizeMB
        items       = @($largeFileItems | ForEach-Object {
            [ordered]@{ path = $_.RelPath; name = $_.Name; bytes = $_.Bytes; sizeMB = $_.SizeMB }
        })
    }
}

# 5. Optional index line count
$indexCheck = $null
if ($IndexFile) {
    $normIdxPath = ($IndexFile.Replace('\', '/') -replace '^(\./)+', '').TrimStart('/')
    if (-not $normIdxPath.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) { $normIdxPath += '.md' }
    $idxPath = Join-Path $vaultRoot $normIdxPath
    if (Test-Path -LiteralPath $idxPath -PathType Leaf) {
        $lines = [System.IO.File]::ReadAllLines($idxPath, [System.Text.Encoding]::UTF8).Length
        $status = if ($lines -lt $MaxIndexLines) { 'PASS' } else { $fails++; 'FAIL' }
        Write-TextLine "[$status] $normIdxPath lines: $lines (cap <$MaxIndexLines)"
        $indexCheck = [ordered]@{ status = $status; path = $normIdxPath; lines = $lines; maxLines = $MaxIndexLines }
    } else {
        $fails++
        Write-TextLine "[FAIL] $normIdxPath missing"
        $indexCheck = [ordered]@{ status = 'FAIL'; path = $normIdxPath; lines = $null; maxLines = $MaxIndexLines; missing = $true }
    }
}

# 6. Optional Scheduled Tasks (exact name match, root folder; Schedule.Service COM)
$taskChecks = New-Object 'System.Collections.Generic.List[object]'
if ($TaskNames.Count -gt 0) {
    $schedFolder = $null
    try {
        $sched = New-Object -ComObject Schedule.Service
        $sched.Connect()
        $schedFolder = $sched.GetFolder('\')
    } catch {
        $schedFolder = $null
    }
    $stateNames = @{
        0 = 'Unknown'
        1 = 'Disabled'
        2 = 'Queued'
        3 = 'Ready'
        4 = 'Running'
    }
    foreach ($tn in $TaskNames) {
        $t = $null
        if ($null -ne $schedFolder) {
            try {
                $t = $schedFolder.GetTask($tn)
            } catch {
                $t = $null
            }
        }
        if ($null -ne $t) {
            $stateInt = [int]$t.State
            $stateText = if ($stateNames.ContainsKey($stateInt)) { $stateNames[$stateInt] } else { $stateInt.ToString() }
            $lastResult = $null
            try {
                $lastResult = [int64]$t.LastTaskResult
            } catch {
                $lastResult = $null
            }
            $nextRun = $t.NextRunTime
            if ($stateText -eq 'Disabled') {
                $warns++
                Write-TextLine "[WARN] Task $tn : State=Disabled"
                $taskChecks.Add([ordered]@{ name = $tn; status = 'WARN'; state = $stateText; lastResult = $lastResult; nextRun = "$nextRun" })
            } elseif ($stateText -eq 'Running') {
                Write-TextLine "[INFO] Task $tn : State=Running, Next=$nextRun"
                $taskChecks.Add([ordered]@{ name = $tn; status = 'INFO'; state = $stateText; lastResult = $lastResult; nextRun = "$nextRun" })
            } elseif ($null -ne $lastResult -and $lastResult -eq 267011) {
                Write-TextLine "[INFO] Task $tn : State=$stateText, has not run yet, Next=$nextRun"
                $taskChecks.Add([ordered]@{ name = $tn; status = 'INFO'; state = $stateText; lastResult = $lastResult; nextRun = "$nextRun" })
            } elseif ($stateText -eq 'Ready' -and $null -ne $lastResult -and $lastResult -eq 0) {
                Write-TextLine "[PASS] Task $tn : State=$stateText, LastResult=0, Next=$nextRun"
                $taskChecks.Add([ordered]@{ name = $tn; status = 'PASS'; state = $stateText; lastResult = $lastResult; nextRun = "$nextRun" })
            } else {
                $warns++
                $lrText = if ($null -ne $lastResult) { $lastResult } else { 'unknown' }
                Write-TextLine "[WARN] Task $tn : State=$stateText, LastResult=$lrText, Next=$nextRun"
                $taskChecks.Add([ordered]@{ name = $tn; status = 'WARN'; state = $stateText; lastResult = $lastResult; nextRun = "$nextRun" })
            }
        } else {
            $fails++
            Write-TextLine "[FAIL] Task $tn missing"
            $taskChecks.Add([ordered]@{ name = $tn; status = 'FAIL'; state = 'Missing'; lastResult = $null; nextRun = $null })
        }
    }
}

# 7. Optional Latest Backup ZIP age
$backupCheck = $null
if ($BackupDir) {
    if (Test-Path -LiteralPath $BackupDir -PathType Container) {
        $latest = Get-ChildItem -LiteralPath $BackupDir -Filter '*.zip' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) {
            $ageH = [math]::Round(((Get-Date) - $latest.LastWriteTime).TotalHours, 1)
            $sizeKB = [math]::Round($latest.Length / 1KB, 1)
            $status = if ($ageH -le 36) { 'PASS' } else { $warns++; 'WARN' }
            Write-TextLine "[$status] Latest backup ZIP: $($latest.Name) ($($sizeKB.ToString('0.0', $invCulture)) KB, $($ageH.ToString('0.0', $invCulture))h old)"
            $backupCheck = [ordered]@{ status = $status; file = $latest.Name; sizeKB = $sizeKB; ageHours = $ageH }
        } else {
            $fails++
            Write-TextLine "[FAIL] No ZIP backup found in $BackupDir"
            $backupCheck = [ordered]@{ status = 'FAIL'; file = $null; error = "No ZIP backup found in $BackupDir" }
        }
    } else {
        $fails++
        Write-TextLine "[FAIL] Backup directory not reachable: $BackupDir"
        $backupCheck = [ordered]@{ status = 'FAIL'; file = $null; error = "Backup directory not reachable: $BackupDir" }
    }
}

# 8. Optional Required files
$requiredCheck = $null
if ($RequiredFiles.Count -gt 0) {
    $missing = New-Object 'System.Collections.Generic.List[string]'
    foreach ($rel in $RequiredFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $vaultRoot $rel))) { $missing.Add($rel) }
    }
    if ($missing.Count -eq 0) {
        Write-TextLine "[PASS] Required files: $($RequiredFiles.Count)/$($RequiredFiles.Count) present"
        $requiredCheck = [ordered]@{ status = 'PASS'; total = $RequiredFiles.Count; missing = @() }
    } else {
        $fails++
        Write-TextLine "[FAIL] Missing required files: $($missing -join ', ')"
        $requiredCheck = [ordered]@{ status = 'FAIL'; total = $RequiredFiles.Count; missing = @($missing.ToArray()) }
    }
}

# 9. Git branch, dirty tree, and remote sync
$gitCheck = $null
if (Test-Path -LiteralPath (Join-Path $vaultRoot '.git')) {
    $git = Find-Git
    if (-not $git) {
        Write-TextLine '[WARN] Git repository detected, but git executable was not found'
        $warns++
        $gitCheck = [ordered]@{ status = 'WARN'; isRepo = $true; error = 'git executable not found' }
    } else {
        Push-Location -LiteralPath $vaultRoot
        try {
            $statusOut = & $git status --porcelain=v2 --branch 2>&1
            $statusExit = $LASTEXITCODE
            $curBranch = ''
            $upstream = ''
            $abRaw = ''
            $abExit = 1
            $dirtyCount = 0

            if ($statusExit -eq 0) {
                $targetRef = "$Remote/$Branch"
                foreach ($line in $statusOut) {
                    $s = if ($null -ne $line) { $line.ToString() } else { '' }
                    if (-not $s) { continue }
                    if ($s.StartsWith('# branch.head ', $ord)) {
                        $curBranch = $s.Substring(14).Trim()
                    } elseif ($s.StartsWith('# branch.upstream ', $ord)) {
                        $upstream = $s.Substring(18).Trim()
                    } elseif ($s.StartsWith('# branch.ab ', $ord)) {
                        $abLine = $s.Substring(12).Trim()
                        if ($abLine -match '^\+(\d+)\s+-(\d+)$') {
                            $abRaw = "$($Matches[1]) $($Matches[2])"
                        }
                    } elseif (-not $s.StartsWith('# ', $ord)) {
                        if ($s.Trim()) { $dirtyCount++ }
                    }
                }
                if (-not $curBranch -or $curBranch -eq '(detached)') { $curBranch = '(detached)' }
                if ($upstream -eq $targetRef -and $abRaw) {
                    $abExit = 0
                } else {
                    $abRaw = (& $git rev-list --left-right --count "HEAD...$targetRef" 2>$null | Out-String).Trim()
                    $abExit = $LASTEXITCODE
                }
            } else {
                $errJoined = (($statusOut | ForEach-Object { $_.ToString() }) -join ' ').Trim()
                if ($errJoined -match 'not a git repository') {
                    $statusOut = @('Folder contains .git, but is not a valid Git working tree.')
                }
            }
        } finally {
            Pop-Location
        }
        if ($statusExit -ne 0) {
            $warns++
            $errMsg = (($statusOut | ForEach-Object { $_.ToString() }) -join ' ').Trim()
            Write-TextLine "[WARN] Git status failed: $errMsg"
            $gitCheck = [ordered]@{ status = 'WARN'; isRepo = $true; error = $errMsg }
        } else {
            $aheadCount = $null
            $behindCount = $null
            $abText = if ($abExit -eq 0 -and $abRaw -match '^(\d+)\s+(\d+)$') {
                $aheadCount = [int]$Matches[1]
                $behindCount = [int]$Matches[2]
                "ahead $aheadCount / behind $behindCount"
            } else {
                'no upstream'
            }
            $bStatus = if ($curBranch -eq $Branch) { 'PASS' } else { $warns++; 'WARN' }
            Write-TextLine "[$bStatus] Git branch: $curBranch | Uncommitted: $dirtyCount | vs $Remote/$Branch : $abText"
            $gitCheck = [ordered]@{
                status      = $bStatus
                isRepo      = $true
                branch      = $curBranch
                expected    = $Branch
                remote      = $Remote
                uncommitted = $dirtyCount
                ahead       = $aheadCount
                behind      = $behindCount
            }
        }
    }
} else {
    Write-TextLine '[INFO] Git: not a Git repository'
    $gitCheck = [ordered]@{ status = 'INFO'; isRepo = $false }
}

$overallStatus = if ($fails -eq 0) { 'PASS' } else { 'ATTENTION' }

# Optional Markdown checklist report export
if ($null -ne $resolvedReportPath) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# Vault Health Report')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("- **Generated:** $runTimestamp")
    [void]$sb.AppendLine("- **Overall:** $overallStatus ($fails fail(s), $warns warning(s))")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Summary')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| Check | Status | Details |')
    [void]$sb.AppendLine('| :--- | :--- | :--- |')
    [void]$sb.AppendLine("| Obsidian JSON | $($obsJsonCheck.status) | $($obsJsonCheck.valid)/$($obsJsonCheck.total) valid |")
    [void]$sb.AppendLine("| Wikilinks | $($wikilinkCheck.status) | $($wikilinkCheck.checked) checked, $($brokenLinks.Count) broken |")
    [void]$sb.AppendLine("| Markdown links | $($mdLinkCheck.status) | $($mdLinkCheck.checked) checked, $($brokenMdLinks.Count) broken |")
    [void]$sb.AppendLine("| Ambiguous wikilinks | $($ambiguousCheck.status) | $($ambiguousLinks.Count) ambiguous |")
    [void]$sb.AppendLine("| Orphan notes | $($orphanCheck.status) | $($orphans.Count) orphan(s) |")
    [void]$sb.AppendLine("| Unused attachments | $($attachmentCheck.status) | $($unusedAttachments.Count) file(s) ($($attachmentCheck.reclaimableMB.ToString('0.00', $invCulture)) MB) |")
    [void]$sb.AppendLine("| YAML frontmatter | $($frontmatterCheck.status) | $($frontmatterCheck.checked) checked, $($frontmatterIssues.Count) issue(s) |")
    [void]$sb.AppendLine("| Large files (>$MaxFileSizeMB MB) | $($largeFileCheck.status) | $($largeFileItems.Count) file(s) |")

    if ($badJson.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Invalid Obsidian JSONs')
        [void]$sb.AppendLine('')
        foreach ($bj in $badJson) {
            [void]$sb.AppendLine("- [ ] ``$bj``")
        }
    }

    if ($brokenLinks.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Broken Wikilinks')
        [void]$sb.AppendLine('')
        foreach ($bl in $brokenLinks) {
            $srcLink = Format-ObsidianLink -RelPath $bl.Source
            [void]$sb.AppendLine("- [ ] $srcLink -> ``[[$($bl.RawLink)]]``")
        }
    }

    if ($brokenMdLinks.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Broken Markdown Links')
        [void]$sb.AppendLine('')
        foreach ($bml in $brokenMdLinks) {
            $srcLink = Format-ObsidianLink -RelPath $bml.Source
            [void]$sb.AppendLine("- [ ] $srcLink -> ``$($bml.RawLink)``")
        }
    }

    if ($ambiguousLinks.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Ambiguous Wikilinks')
        [void]$sb.AppendLine('')
        foreach ($al in $ambiguousLinks) {
            $srcLink = Format-ObsidianLink -RelPath $al.Source
            $candLinks = ($al.Matches | ForEach-Object { Format-ObsidianLink -RelPath $_ }) -join ', '
            [void]$sb.AppendLine("- [ ] $srcLink -> ``[[$($al.Link)]]`` (matches: $candLinks)")
        }
    }

    if ($frontmatterIssues.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Malformed YAML Frontmatter')
        [void]$sb.AppendLine('')
        foreach ($fi in $frontmatterIssues) {
            $srcLink = Format-ObsidianLink -RelPath $fi.Path
            [void]$sb.AppendLine("- [ ] $srcLink (line $($fi.Line)): $($fi.Reason)")
        }
    }

    if ($unusedAttachments.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("## Unused Attachments ($($attachmentCheck.reclaimableMB.ToString('0.00', $invCulture)) MB reclaimable)")
        [void]$sb.AppendLine('')
        foreach ($ua in $unusedAttachments) {
            $attLink = Format-ObsidianLink -RelPath $ua.RelPath
            [void]$sb.AppendLine("- [ ] $attLink ($($ua.SizeMB.ToString('0.00', $invCulture)) MB)")
        }
    }

    if ($orphans.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Orphan Notes')
        [void]$sb.AppendLine('')
        foreach ($orp in $orphans) {
            $orpLink = Format-ObsidianLink -RelPath $orp
            [void]$sb.AppendLine("- [ ] $orpLink")
        }
    }

    if ($largeFileItems.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("## Large Files (>$MaxFileSizeMB MB)")
        [void]$sb.AppendLine('')
        foreach ($lf in $largeFileItems) {
            $lfLink = Format-ObsidianLink -RelPath $lf.RelPath
            [void]$sb.AppendLine("- [ ] $lfLink ($($lf.SizeMB.ToString('0.0', $invCulture)) MB)")
        }
    }

    $optionalIssues = New-Object 'System.Collections.Generic.List[string]'
    if ($null -ne $indexCheck -and $indexCheck.status -eq 'FAIL') {
        if ($indexCheck.Contains('missing') -and $indexCheck.missing) {
            $optionalIssues.Add("Index file missing: ``$($indexCheck.path)``")
        } else {
            $idxLink = Format-ObsidianLink -RelPath $indexCheck.path
            $optionalIssues.Add("Index file exceeds line cap: $idxLink ($($indexCheck.lines) lines, cap <$($indexCheck.maxLines))")
        }
    }
    foreach ($tc in $taskChecks) {
        if ($tc.status -eq 'FAIL' -or $tc.status -eq 'WARN') {
            $optionalIssues.Add("Scheduled task ``$($tc.name)``: $($tc.status) (State=$($tc.state))")
        }
    }
    if ($null -ne $backupCheck -and ($backupCheck.status -eq 'FAIL' -or $backupCheck.status -eq 'WARN')) {
        if ($backupCheck.Contains('error') -and $backupCheck.error) {
            $optionalIssues.Add("Backup check: $($backupCheck.error)")
        } else {
            $optionalIssues.Add("Latest backup ZIP ``$($backupCheck.file)`` is $($backupCheck.ageHours.ToString('0.0', $invCulture))h old")
        }
    }
    if ($null -ne $requiredCheck -and $requiredCheck.status -eq 'FAIL') {
        foreach ($mf in $requiredCheck.missing) {
            $optionalIssues.Add("Missing required file: ``$mf``")
        }
    }
    if ($null -ne $gitCheck -and $gitCheck.status -eq 'WARN') {
        if ($gitCheck.Contains('error') -and $gitCheck.error) {
            $optionalIssues.Add("Git check: $($gitCheck.error)")
        } else {
            $optionalIssues.Add("Git branch ``$($gitCheck.branch)`` differs from expected ``$($gitCheck.expected)``")
        }
    }
    if ($optionalIssues.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('## Other Findings')
        [void]$sb.AppendLine('')
        foreach ($oi in $optionalIssues) {
            [void]$sb.AppendLine("- [ ] $oi")
        }
    }

    try {
        $reportDir = Split-Path -Path $resolvedReportPath -Parent
        if ($reportDir -and -not (Test-Path -LiteralPath $reportDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
        }
        $fileMode = if ($Force) { [System.IO.FileMode]::Create } else { [System.IO.FileMode]::CreateNew }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $fs = $null
        $sw = $null
        try {
            $fs = [System.IO.File]::Open($resolvedReportPath, $fileMode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $sw = New-Object System.IO.StreamWriter($fs, $utf8NoBom)
            $sw.Write($sb.ToString())
        } finally {
            if ($null -ne $sw) { $sw.Dispose() }
            elseif ($null -ne $fs) { $fs.Dispose() }
        }
        Write-TextLine "[PASS] Report written: $resolvedReportPath"
    } catch {
        $fails++
        $overallStatus = 'ATTENTION'
        Write-TextLine "[FAIL] Could not write report to $resolvedReportPath : $($_.Exception.Message)"
        $resolvedReportPath = $null
    }
}

if ($isJson) {
    $resultObj = [ordered]@{
        timestamp  = $runTimestamp
        vaultPath  = $vaultRoot
        overall    = $overallStatus
        fails      = $fails
        warnings   = $warns
        reportPath = $resolvedReportPath
        checks     = [ordered]@{
            obsidianJson       = $obsJsonCheck
            wikilinks          = $wikilinkCheck
            markdownLinks      = $mdLinkCheck
            ambiguousWikilinks = $ambiguousCheck
            orphans            = $orphanCheck
            unusedAttachments  = $attachmentCheck
            frontmatter        = $frontmatterCheck
            largeFiles         = $largeFileCheck
            indexFile          = $indexCheck
            scheduledTasks     = @($taskChecks.ToArray())
            backup             = $backupCheck
            requiredFiles      = $requiredCheck
            git                = $gitCheck
            sync               = $syncHealth
        }
    }
    Write-Output ($resultObj | ConvertTo-Json -Depth 6)
} else {
    if ($fails -eq 0) {
        Write-Host "=== OVERALL: PASS (0 fails, $warns warning(s)) ==="
    } else {
        Write-Host "=== OVERALL: ATTENTION ($fails fail(s), $warns warning(s)) ==="
    }
}

if ($fails -eq 0) { exit 0 } else { exit 1 }
