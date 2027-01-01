$ErrorActionPreference = 'Stop'

function Format-NormalizedPath {
    param([AllowNull()][string]$RawPath)
    if ($null -eq $RawPath) { return '' }
    $clean = $RawPath.Trim()
    if ($clean.Length -ge 2) {
        if (($clean.StartsWith('"', [System.StringComparison]::Ordinal) -and $clean.EndsWith('"', [System.StringComparison]::Ordinal)) -or
            ($clean.StartsWith("'", [System.StringComparison]::Ordinal) -and $clean.EndsWith("'", [System.StringComparison]::Ordinal))) {
            $clean = $clean.Substring(1, $clean.Length - 2).Trim()
        }
    }
    if ($clean -match '^([A-Za-z]:)"$') {
        return ($Matches[1] + '\')
    }
    $clean = $clean.Replace('/', '\')
    if ($clean -match '^[A-Za-z]:[/\\]*$') {
        return ($clean.Substring(0, 2) + '\')
    }
    return $clean.TrimEnd('\', '/')
}

function Get-NormalizedLocalPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $cleaned = Format-NormalizedPath -RawPath $Path
    if ([string]::IsNullOrWhiteSpace($cleaned)) { return '' }
    if ($cleaned -match '^[A-Za-z]:\\$') { return $cleaned }
    if ($cleaned.StartsWith('\', [System.StringComparison]::Ordinal) -and -not $cleaned.StartsWith('\\', [System.StringComparison]::Ordinal)) {
        $fsRoot = [System.IO.Path]::GetPathRoot((Get-Location -PSProvider FileSystem).ProviderPath)
        $cleaned = Join-Path $fsRoot $cleaned.TrimStart('\')
    } elseif (-not [System.IO.Path]::IsPathRooted($cleaned) -and $cleaned -notmatch '^[A-Za-z]:') {
        $baseDir = (Get-Location -PSProvider FileSystem).ProviderPath
        $cleaned = Join-Path $baseDir $cleaned
    }
    $normalized = [System.IO.Path]::GetFullPath($cleaned)
    $root = [System.IO.Path]::GetPathRoot($normalized)
    if (-not [string]::Equals($normalized, $root, [System.StringComparison]::OrdinalIgnoreCase)) {
        $normalized = $normalized.TrimEnd('\', '/')
    }
    return $normalized
}

function Find-Git {
    [CmdletBinding()]
    param([switch]$ThrowIfMissing)
    $candidates = @(
        'C:\Program Files\Git\cmd\git.exe',
        'C:\Program Files (x86)\Git\cmd\git.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    $command = Get-Command git -CommandType Application -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    if ($ThrowIfMissing) {
        throw 'Git not found. Install Git for Windows from https://git-scm.com/download/win'
    }
    return $null
}

function Find-MarkItDown {
    $command = Get-Command markitdown -CommandType Application -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $localExe = Join-Path $env:USERPROFILE '.local\bin\markitdown.exe'
        if (Test-Path -LiteralPath $localExe -PathType Leaf) { return $localExe }
    }
    return $null
}

function Invoke-GitCapture {
    param(
        [Parameter(Mandatory = $true)][string]$GitExe,
        [string[]]$GitArgs = @()
    )
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $capturedOutput = & $GitExe @GitArgs 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($null -eq $exitCode) {
        throw "Git did not return an exit code for: git $($GitArgs -join ' ')"
    }
    return [PSCustomObject]@{
        ExitCode = [int]$exitCode
        Output   = @($capturedOutput)
    }
}

function Invoke-GitCaptureWithUtf8OutputEncoding {
    param(
        [Parameter(Mandatory = $true)][string]$GitExe,
        [string[]]$GitArgs = @()
    )
    $previousOutputEncoding = $null
    try {
        try {
            $previousOutputEncoding = [Console]::OutputEncoding
            [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        } catch {
            $previousOutputEncoding = $null
        }
        return (Invoke-GitCapture -GitExe $GitExe -GitArgs $GitArgs)
    } finally {
        if ($null -ne $previousOutputEncoding) {
            try { [Console]::OutputEncoding = $previousOutputEncoding } catch {}
        }
    }
}

function Assert-GitRefName {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][ValidateSet('branch', 'remote')][string]$Kind
    )
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or
        $Name -match '\.\.' -or $Name.EndsWith('.') -or $Name.EndsWith('/')) {
        if ($Kind -eq 'branch') {
            throw "Invalid branch name '$Name'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
        }
        throw "Invalid remote name '$Name'. Allowed characters: letters, digits, ., _, /, - (must start with letter/digit, no '..', trailing '.' or '/')."
    }
    return $Name
}

function Assert-TaskName {
    param([Parameter(Mandatory = $true)][string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -notmatch '^[A-Za-z0-9._ -]+$') {
        throw "Invalid task name '$Name'. Allowed characters: letters, digits, spaces, ., _, - (no slashes)."
    }
    return $Name
}

function ConvertFrom-JsonElement {
    param([Parameter(Mandatory = $true)][object]$Element)
    switch ($Element.ValueKind.ToString()) {
        'Object' {
            $result = [ordered]@{}
            foreach ($property in $Element.EnumerateObject()) {
                $result[$property.Name] = ConvertFrom-JsonElement -Element $property.Value
            }
            return ,$result
        }
        'Array' {
            $items = New-Object 'System.Collections.Generic.List[object]'
            foreach ($item in $Element.EnumerateArray()) {
                $items.Add((ConvertFrom-JsonElement -Element $item))
            }
            return ,@($items.ToArray())
        }
        'String' { return $Element.GetString() }
        'True' { return $true }
        'False' { return $false }
        'Number' {
            $number = [int64]0
            if ($Element.TryGetInt64([ref]$number)) { return $number }
            return $Element.GetDouble()
        }
        default { return $null }
    }
}

function ConvertFrom-JsonCompat {
    param([Parameter(Mandatory = $true)][string]$JsonText)
    if ([string]::IsNullOrWhiteSpace($JsonText)) { throw 'JSON text cannot be empty.' }
    $jsonDocType = 'System.Text.Json.JsonDocument' -as [type]
    if ($null -eq $jsonDocType) {
        $jsonDocType = 'System.Text.Json.JsonDocument, System.Text.Json' -as [type]
    }
    if ($null -ne $jsonDocType) {
        $document = $null
        try {
            $document = $jsonDocType::Parse($JsonText)
            return (ConvertFrom-JsonElement -Element $document.RootElement)
        } finally {
            if ($null -ne $document) { $document.Dispose() }
        }
    }
    try {
        Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
        $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $serializer.MaxJsonLength = [int]::MaxValue
        return $serializer.DeserializeObject($JsonText)
    } catch {
        return (ConvertFrom-Json -InputObject $JsonText -ErrorAction Stop)
    }
}

$script:RxNonAscii = New-Object System.Text.RegularExpressions.Regex '[^\x00-\x7F]', ([System.Text.RegularExpressions.RegexOptions]::Compiled)

function ConvertTo-AsciiSafeJson {
    param(
        [AllowNull()][object]$InputObject,
        [int]$Depth = 6
    )
    $json = ConvertTo-Json -InputObject $InputObject -Depth $Depth
    if ([string]::IsNullOrEmpty($json) -or -not $script:RxNonAscii.IsMatch($json)) { return $json }
    $nonAsciiMatches = $script:RxNonAscii.Matches($json)
    $builder = New-Object System.Text.StringBuilder ($json.Length + ($nonAsciiMatches.Count * 5))
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $pos = 0
    foreach ($match in $nonAsciiMatches) {
        if ($match.Index -gt $pos) {
            [void]$builder.Append($json, $pos, $match.Index - $pos)
        }
        [void]$builder.Append('\u')
        [void]$builder.Append(([int]$json[$match.Index]).ToString('x4', $inv))
        $pos = $match.Index + 1
    }
    if ($pos -lt $json.Length) {
        [void]$builder.Append($json, $pos, $json.Length - $pos)
    }
    return $builder.ToString()
}

function Test-JsonText {
    param([AllowNull()][string]$RawText)
    if ([string]::IsNullOrWhiteSpace($RawText)) { return $false }
    $jsonDocType = 'System.Text.Json.JsonDocument' -as [type]
    if ($null -eq $jsonDocType) {
        $jsonDocType = 'System.Text.Json.JsonDocument, System.Text.Json' -as [type]
    }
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
        $null = ConvertFrom-JsonCompat -JsonText $RawText
        return $true
    } catch {
        return $false
    }
}

function Get-VaultDisplayName {
    param([Parameter(Mandatory = $true)][string]$VaultPath)
    $normalized = Format-NormalizedPath -RawPath $VaultPath
    if ($normalized -match '^[A-Za-z]:\\$') { return $normalized }
    $leaf = [System.IO.Path]::GetFileName($normalized.TrimEnd('\', '/'))
    if ([string]::IsNullOrWhiteSpace($leaf)) { return $normalized }
    return $leaf
}

function Get-ObsidianSettingsPath {
    param([string]$SettingsPath)
    if (-not [string]::IsNullOrWhiteSpace($SettingsPath)) { return (Get-NormalizedLocalPath -Path $SettingsPath) }
    if ([string]::IsNullOrWhiteSpace($env:APPDATA)) { return '' }
    return (Get-NormalizedLocalPath -Path (Join-Path $env:APPDATA 'Obsidian\obsidian.json'))
}

function Get-DiscoveredVaults {
    [CmdletBinding()]
    param([string]$SettingsPath)
    $settingsFile = Get-ObsidianSettingsPath -SettingsPath $SettingsPath
    if (-not $settingsFile -or -not (Test-Path -LiteralPath $settingsFile -PathType Leaf)) { return @() }
    try {
        $jsonText = [System.IO.File]::ReadAllText($settingsFile, [System.Text.Encoding]::UTF8)
        if (-not (Test-JsonText -RawText $jsonText)) { return @() }
        $parsed = ConvertFrom-JsonCompat -JsonText $jsonText
        $vaultMap = $null
        if ($parsed -is [System.Collections.IDictionary]) {
            $vaultMap = $parsed['vaults']
        } elseif ($null -ne $parsed.PSObject.Properties['vaults']) {
            $vaultMap = $parsed.vaults
        }
        $entries = New-Object 'System.Collections.Generic.List[object]'
        if ($vaultMap -is [System.Collections.IDictionary]) {
            foreach ($entry in $vaultMap.GetEnumerator()) {
                $item = $entry.Value
                $rawPath = if ($item -is [System.Collections.IDictionary]) { $item['path'] } elseif ($null -ne $item.PSObject.Properties['path']) { $item.path } else { $null }
                if (-not ($rawPath -is [string]) -or [string]::IsNullOrWhiteSpace($rawPath)) { continue }
                $path = Format-NormalizedPath -RawPath $rawPath
                $open = $false
                $timestamp = [int64]0
                if ($item -is [System.Collections.IDictionary]) {
                    if ($item['open'] -is [bool]) { $open = $item['open'] }
                    if ($null -ne $item['ts']) { [void][int64]::TryParse([string]$item['ts'], [ref]$timestamp) }
                } else {
                    if ($item.PSObject.Properties['open'] -and $item.open -is [bool]) { $open = $item.open }
                    if ($item.PSObject.Properties['ts'] -and $null -ne $item.ts) { [void][int64]::TryParse([string]$item.ts, [ref]$timestamp) }
                }
                $entries.Add([PSCustomObject]@{
                    Name      = Get-VaultDisplayName -VaultPath $path
                    Path      = $path
                    Open      = $open
                    Timestamp = $timestamp
                })
            }
        } elseif ($null -ne $vaultMap) {
            foreach ($item in @($vaultMap.PSObject.Properties | ForEach-Object { $_.Value })) {
                if ($null -eq $item -or -not $item.PSObject.Properties['path']) { continue }
                if (-not ($item.path -is [string]) -or [string]::IsNullOrWhiteSpace($item.path)) { continue }
                $path = Format-NormalizedPath -RawPath $item.path
                $open = ($item.PSObject.Properties['open'] -and $item.open -is [bool] -and $item.open)
                $timestamp = [int64]0
                if ($item.PSObject.Properties['ts'] -and $null -ne $item.ts) { [void][int64]::TryParse([string]$item.ts, [ref]$timestamp) }
                $entries.Add([PSCustomObject]@{ Name = (Get-VaultDisplayName -VaultPath $path); Path = $path; Open = $open; Timestamp = $timestamp })
            }
        }
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $existing = New-Object 'System.Collections.Generic.List[object]'
        foreach ($entry in $entries) {
            if (-not (Test-Path -LiteralPath $entry.Path -PathType Container)) { continue }
            if ($seen.Add($entry.Path.Replace('/', '\'))) { $existing.Add($entry) }
        }
        return @($existing | Sort-Object @{ Expression = 'Open'; Descending = $true }, @{ Expression = 'Timestamp'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
    } catch {
        return @()
    }
}

function Get-ObsidianToolsConfigPath {
    [CmdletBinding()]
    param([string]$ConfigPath)
    if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) { return (Get-NormalizedLocalPath -Path $ConfigPath) }
    if (-not [string]::IsNullOrWhiteSpace($env:OBSIDIAN_TOOLS_CONFIG)) { return (Get-NormalizedLocalPath -Path $env:OBSIDIAN_TOOLS_CONFIG) }
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        throw 'LOCALAPPDATA is not available; supply -ConfigPath or set OBSIDIAN_TOOLS_CONFIG.'
    }
    return (Get-NormalizedLocalPath -Path (Join-Path $env:LOCALAPPDATA 'ObsidianTools\config.json'))
}

function Get-ObsidianToolsConfigDefaults {
    return [ordered]@{
        defaultVault        = ''
        branch              = 'main'
        remote              = 'origin'
        outputDir           = ''
        backupDir           = ''
        maxFileSizeMB       = 10
        frontmatter         = $false
        includeExtraFormats = $false
        recursive           = $false
        noFilenames         = $false
        timeoutSeconds      = 120
    }
}

function Get-ObsidianToolsConfig {
    [CmdletBinding()]
    param([string]$ConfigPath)
    $resolvedPath = Get-ObsidianToolsConfigPath -ConfigPath $ConfigPath
    $defaults = Get-ObsidianToolsConfigDefaults
    if (-not (Test-Path -LiteralPath $resolvedPath -PathType Leaf)) { return $defaults }
    try {
        $loaded = ConvertFrom-JsonCompat -JsonText ([System.IO.File]::ReadAllText($resolvedPath, [System.Text.Encoding]::UTF8))
        if (-not ($loaded -is [System.Collections.IDictionary])) { throw 'Configuration root must be a JSON object.' }
        foreach ($key in @($defaults.Keys)) {
            if (@($loaded.Keys) -notcontains $key) { continue }
            $value = $loaded[$key]
            if ($key -in @('defaultVault', 'branch', 'remote', 'outputDir', 'backupDir')) {
                if (-not ($value -is [string])) { throw "Configuration value '$key' must be a string." }
                if (($key -eq 'branch' -or $key -eq 'remote') -and -not [string]::IsNullOrWhiteSpace($value)) {
                    [void](Assert-GitRefName -Name $value -Kind $key)
                }
                $defaults[$key] = $value
            } elseif ($key -in @('frontmatter', 'includeExtraFormats', 'recursive', 'noFilenames')) {
                if (-not ($value -is [bool])) { throw "Configuration value '$key' must be a boolean." }
                $defaults[$key] = $value
            } elseif ($key -eq 'timeoutSeconds') {
                $maximum = 3600
                if (-not ($value -is [int] -or $value -is [int64]) -or [int64]$value -lt 1 -or [int64]$value -gt $maximum) {
                    throw "Configuration value '$key' must be an integer between 1 and $maximum."
                }
                $defaults[$key] = [int]$value
            } elseif ($key -eq 'maxFileSizeMB') {
                $maximum = 1048576
                if (-not ($value -is [int] -or $value -is [int64]) -or [int64]$value -lt 0 -or [int64]$value -gt $maximum) {
                    throw "Configuration value '$key' must be an integer between 0 and $maximum."
                }
                $defaults[$key] = [int]$value
            }
        }
        return $defaults
    } catch {
        Write-Warning "Invalid Obsidian Tools configuration at '$resolvedPath': $($_.Exception.Message) Using built-in defaults."
        return (Get-ObsidianToolsConfigDefaults)
    }
}

function ConvertTo-NativeArgument {
    param([string]$Value)
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    if ($Value.IndexOfAny([char[]]@(' ', "`t", '"')) -lt 0) { return $Value }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $slashes++
        } elseif ($character -eq '"') {
            [void]$builder.Append('\', ($slashes * 2) + 1)
            [void]$builder.Append('"')
            $slashes = 0
        } else {
            if ($slashes -gt 0) {
                [void]$builder.Append('\', $slashes)
                $slashes = 0
            }
            [void]$builder.Append($character)
        }
    }
    if ($slashes -gt 0) { [void]$builder.Append('\', $slashes * 2) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Start-ProcessWithBomFreeStdin {
    param([Parameter(Mandatory = $true)][System.Diagnostics.ProcessStartInfo]$StartInfo)
    # .NET Framework constructs Process.StandardInput using Console.InputEncoding;
    # under CP65001/UTF-8 BOM consoles that prepends EF BB BF onto redirected stdin.
    $oldInputEncoding = $null
    try {
        try {
            $oldInputEncoding = [Console]::InputEncoding
            [Console]::InputEncoding = [System.Text.Encoding]::ASCII
        } catch {
            $oldInputEncoding = $null
        }
        $proc = [System.Diagnostics.Process]::Start($StartInfo)
        [void]$proc.StandardInput
        return $proc
    } finally {
        if ($null -ne $oldInputEncoding) {
            try { [Console]::InputEncoding = $oldInputEncoding } catch {}
        }
    }
}

function Save-ObsidianToolsConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Config,
        [string]$ConfigPath
    )
    $resolvedPath = Get-ObsidianToolsConfigPath -ConfigPath $ConfigPath
    $directory = Split-Path -Path $resolvedPath -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory -PathType Container)) {
        [void][System.IO.Directory]::CreateDirectory($directory)
    }
    $temporaryPath = "$resolvedPath.tmp.$([guid]::NewGuid().ToString('N'))"
    try {
        $jsonText = ConvertTo-Json -InputObject $Config -Depth 8
        [System.IO.File]::WriteAllText($temporaryPath, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $resolvedPath -PathType Leaf) {
            [System.IO.File]::Replace($temporaryPath, $resolvedPath, [NullString]::Value)
        } else {
            Move-Item -LiteralPath $temporaryPath -Destination $resolvedPath -Force
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
    }
    return $resolvedPath
}

function Resolve-VaultPath {
    [CmdletBinding()]
    param(
        [string]$Vault,
        [string]$ConfigPath,
        [object[]]$DiscoveredVaults
    )
    $vaults = if ($null -eq $DiscoveredVaults) { @(Get-DiscoveredVaults) } else { @($DiscoveredVaults) }
    $candidate = $Vault
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        $config = Get-ObsidianToolsConfig -ConfigPath $ConfigPath
        $candidate = [string]$config['defaultVault']
    }
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        throw 'No vault selected. Supply -Vault or set defaultVault in config.json.'
    }
    $cleanCandidate = Format-NormalizedPath -RawPath $candidate
    foreach ($entry in $vaults) {
        if ([string]::Equals([string]$entry.Name, $candidate.Trim(), [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals([string]$entry.Path, $cleanCandidate, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [string]$entry.Path
        }
    }
    if (Test-Path -LiteralPath $cleanCandidate -PathType Container) {
        return (Get-NormalizedLocalPath -Path (Resolve-Path -LiteralPath $cleanCandidate).ProviderPath)
    }
    throw "Vault not found by name or path: $candidate"
}

function Get-RootScheduledTask {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$TaskName)
    $schedule = New-Object -ComObject Schedule.Service
    $schedule.Connect()
    $rootFolder = $schedule.GetFolder('\')
    try {
        return $rootFolder.GetTask($TaskName)
    } catch {
        return $null
    }
}

function Get-InstalledSyncTasks {
    [CmdletBinding()]
    param()
    $tasks = New-Object 'System.Collections.Generic.List[object]'
    try {
        $schedule = New-Object -ComObject Schedule.Service
        $schedule.Connect()
        $rootFolder = $schedule.GetFolder('\')
        foreach ($task in $rootFolder.GetTasks(1)) {
        $isSyncTask = $false
        try {
            foreach ($action in $task.Definition.Actions) {
                if ([int]$action.Type -eq 0 -and ([string]$action.Arguments) -match '(?i)sync-vault-github\.ps1') {
                    $isSyncTask = $true
                    break
                }
            }
        } catch {}
        if (-not $isSyncTask -and $task.Name -notmatch '(?i)obsidian.*sync|sync.*obsidian') { continue }
        $stateNames = @{ 0 = 'Unknown'; 1 = 'Disabled'; 2 = 'Queued'; 3 = 'Ready'; 4 = 'Running' }
        $stateNumber = [int]$task.State
        $state = if ($stateNames.ContainsKey($stateNumber)) { $stateNames[$stateNumber] } else { $stateNumber.ToString() }
        $lastResult = $null
        try { $lastResult = [int64]$task.LastTaskResult } catch {}
        $lastResultText = if ($state -eq 'Disabled') {
            if ($null -ne $lastResult) { "Last result: $lastResult" } else { 'Last result: unknown' }
        } elseif ($null -ne $lastResult -and $lastResult -eq 267011) {
            'Has not run yet (267011)'
        } elseif ($null -ne $lastResult -and $lastResult -eq 0) {
            'Last result: 0 (OK)'
        } elseif ($null -ne $lastResult) {
            "Last result: $lastResult"
        } else {
            'Last result: unknown'
        }
            $tasks.Add([PSCustomObject]@{ Name = [string]$task.Name; Task = $task; State = $state; LastResult = $lastResult; LastResultText = $lastResultText })
        }
    } catch {
        Write-Warning "Scheduled task status unavailable: $($_.Exception.Message)"
    }
    return @($tasks | Sort-Object Name)
}

function Remove-RootScheduledTask {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory = $true)][string]$TaskName)
    $schedule = New-Object -ComObject Schedule.Service
    $schedule.Connect()
    $rootFolder = $schedule.GetFolder('\')
    $task = $null
    try { $task = $rootFolder.GetTask($TaskName) } catch { $task = $null }
    if ($null -eq $task) { return 'NotFound' }
    if ($PSCmdlet.ShouldProcess($TaskName, "Remove scheduled task '$TaskName'")) {
        $rootFolder.DeleteTask($TaskName, 0)
        return 'Removed'
    }
    return 'Skipped'
}

function Show-DesktopNotification {
    [CmdletBinding()]
    param(
        [string]$Title = 'MarkItDown Converter',
        [Parameter(Mandatory = $true)][string]$Message,
        [switch]$IsError,
        [switch]$NoPopup
    )
    if ($NoPopup) { return }
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        try {
            $toastMgrType = [System.Type]::GetType('Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime')
            $xmlDocType = [System.Type]::GetType('Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType=WindowsRuntime')
            $toastType = [System.Type]::GetType('Windows.UI.Notifications.ToastNotification, Windows.UI.Notifications, ContentType=WindowsRuntime')
            if ($null -ne $toastMgrType -and $null -ne $xmlDocType -and $null -ne $toastType) {
                $safeTitle = [System.Security.SecurityElement]::Escape($Title)
                $safeMessage = [System.Security.SecurityElement]::Escape($Message)
                $toastXml = "<toast><visual><binding template=`"ToastText02`"><text id=`"1`">$safeTitle</text><text id=`"2`">$safeMessage</text></binding></visual></toast>"
                $document = [System.Activator]::CreateInstance($xmlDocType)
                $document.LoadXml($toastXml)
                $toast = [System.Activator]::CreateInstance($toastType, @($document))
                $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
                $notifier = $toastMgrType::CreateToastNotifier($appId)
                $notifier.Show($toast)
                return
            }
        } catch {}
    }
    $notifyIcon = $null
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $notifyIcon = New-Object System.Windows.Forms.NotifyIcon
        $notifyIcon.Icon = if ($IsError) { [System.Drawing.SystemIcons]::Error } else { [System.Drawing.SystemIcons]::Information }
        $notifyIcon.BalloonTipIcon = if ($IsError) { [System.Windows.Forms.ToolTipIcon]::Error } else { [System.Windows.Forms.ToolTipIcon]::Info }
        $notifyIcon.BalloonTipTitle = $Title
        $notifyIcon.BalloonTipText = $Message
        $notifyIcon.Visible = $true
        $notifyIcon.ShowBalloonTip(4000)
        Start-Sleep -Milliseconds 1500
    } catch {
    } finally {
        if ($null -ne $notifyIcon) {
            try { $notifyIcon.Visible = $false } catch {}
            $notifyIcon.Dispose()
        }
    }
}

Export-ModuleMember -Function @(
    'Format-NormalizedPath',
    'Get-NormalizedLocalPath',
    'ConvertTo-NativeArgument',
    'Start-ProcessWithBomFreeStdin',
    'Find-Git',
    'Find-MarkItDown',
    'Invoke-GitCapture',
    'Invoke-GitCaptureWithUtf8OutputEncoding',
    'Assert-GitRefName',
    'Assert-TaskName',
    'Test-JsonText',
    'ConvertFrom-JsonCompat',
    'ConvertTo-AsciiSafeJson',
    'Get-VaultDisplayName',
    'Get-DiscoveredVaults',
    'Resolve-VaultPath',
    'Get-RootScheduledTask',
    'Get-InstalledSyncTasks',
    'Remove-RootScheduledTask',
    'Show-DesktopNotification',
    'Get-ObsidianToolsConfigPath',
    'Get-ObsidianToolsConfigDefaults',
    'Get-ObsidianToolsConfig',
    'Save-ObsidianToolsConfig'
)
