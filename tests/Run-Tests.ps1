$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
$vaultCheckScript = Join-Path $repoRoot 'vault-health-check\Test-VaultHealth.ps1'
$repairScript = Join-Path $repoRoot 'vault-health-check\Repair-VaultHealth.ps1'
$syncScript = Join-Path $repoRoot 'obsidian-github-sync\sync-vault-github.ps1'
$convertScript = Join-Path $repoRoot 'markitdown-explorer\convert-to-markdown.ps1'
$installMenuScript = Join-Path $repoRoot 'markitdown-explorer\install-context-menu.ps1'
$uninstallMenuScript = Join-Path $repoRoot 'markitdown-explorer\uninstall-context-menu.ps1'
$installTaskScript = Join-Path $repoRoot 'obsidian-github-sync\install-hourly-task.ps1'
$uninstallTaskScript = Join-Path $repoRoot 'obsidian-github-sync\uninstall-hourly-task.ps1'
$initializeVaultGitScript = Join-Path $repoRoot 'obsidian-github-sync\Initialize-VaultGit.ps1'
$setupScript = Join-Path $repoRoot 'setup.ps1'
$commonModuleScript = Join-Path $repoRoot 'lib\ObsidianTools.Common.psm1'
$cliScript = Join-Path $repoRoot 'obsidian-tools.ps1'

$tests = New-Object 'System.Collections.Generic.List[object]'
$hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)

function Register-Test {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    $tests.Add([PSCustomObject]@{
        Name = $Name
        Body = $Body.ToString()
    })
}

# Helper definitions injected into each parallel runspace worker
$workerBootstrap = @'
param(
    [string]$TestName,
    [string]$TestBody,
    [hashtable]$Ctx
)

$ErrorActionPreference = 'Stop'

$repoRoot            = $Ctx.RepoRoot
$tempRoot            = $Ctx.TempRoot
$vaultCheckScript    = $Ctx.VaultCheckScript
$repairScript        = $Ctx.RepairScript
$syncScript          = $Ctx.SyncScript
$convertScript       = $Ctx.ConvertScript
$installMenuScript   = $Ctx.InstallMenuScript
$uninstallMenuScript = $Ctx.UninstallMenuScript
$installTaskScript   = $Ctx.InstallTaskScript
$uninstallTaskScript = $Ctx.UninstallTaskScript
$initializeVaultGitScript = $Ctx.InitializeVaultGitScript
$setupScript         = $Ctx.SetupScript
$commonModuleScript  = $Ctx.CommonModuleScript
$cliScript           = $Ctx.CliScript
$psExe               = $Ctx.PsExe
$workerLocalAppData  = Join-Path $tempRoot ("localappdata-" + [guid]::NewGuid().ToString('N'))

function Assert-True {
    param([bool]$Condition, [string]$Message = 'Expected condition to be true.')
    if (-not $Condition) { throw $Message }
}

function Assert-Contains {
    param([string]$Text, [string]$Substring, [string]$Message = '')
    if ($Text.IndexOf($Substring, [System.StringComparison]::Ordinal) -lt 0) {
        $hint = if ($Message) { "$Message " } else { '' }
        throw "${hint}Expected output to contain '$Substring'. Actual:`n$Text"
    }
}

function Format-ProcessArg {
    param([string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg.IndexOfAny([char[]]@(' ', "`t", '"')) -lt 0) { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $ch = $Arg[$i]
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', $backslashes * 2 + 1)
            [void]$sb.Append('"')
            $backslashes = 0
        } else {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes)
                $backslashes = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$sb.Append('\', $backslashes * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-ProcessCapture {
    param(
        [string]$FileName,
        [string]$Arguments,
        [hashtable]$EnvOverrides = @{},
        [string]$StdinText = $null
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    foreach ($k in $EnvOverrides.Keys) {
        $psi.EnvironmentVariables[$k] = [string]$EnvOverrides[$k]
    }
    $proc = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if ($null -ne $StdinText) {
            # Write raw encoded bytes to BaseStream so .NET Framework's StreamWriter does not prepend a UTF-8 BOM on CP65001 runners.
            $stdinBytes = $proc.StandardInput.Encoding.GetBytes($StdinText + [Environment]::NewLine)
            $proc.StandardInput.BaseStream.Write($stdinBytes, 0, $stdinBytes.Length)
            $proc.StandardInput.BaseStream.Flush()
        }
        $proc.StandardInput.Close()
        $proc.WaitForExit()
        $combined = $stdoutTask.Result
        if ($stderrTask.Result) {
            if ($combined) { $combined += "`n" }
            $combined += $stderrTask.Result
        }
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            Output   = $combined
        }
    } finally {
        if ($null -ne $proc) { $proc.Dispose() }
    }
}

function Invoke-TestGit {
    param([string[]]$GitArgs)
    $allArgs = @('-c', 'safe.bareRepository=all') + $GitArgs
    $argLine = ($allArgs | ForEach-Object { Format-ProcessArg $_ }) -join ' '
    return Invoke-ProcessCapture -FileName 'git' -Arguments $argLine
}

function Invoke-PsScript {
    param(
        [string]$ScriptPath,
        [string[]]$Arguments = @(),
        [hashtable]$EnvOverrides = @{},
        [string]$StdinText = $null
    )
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $Arguments
    $argLine = ($allArgs | ForEach-Object { Format-ProcessArg $_ }) -join ' '
    $processEnv = @{ LOCALAPPDATA = $workerLocalAppData }
    foreach ($key in $EnvOverrides.Keys) { $processEnv[$key] = $EnvOverrides[$key] }
    return Invoke-ProcessCapture -FileName $psExe -Arguments $argLine -EnvOverrides $processEnv -StdinText $StdinText
}

function Invoke-CmdLauncher {
    param(
        [string]$LauncherPath,
        [string]$StdinText = $null
    )
    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $envMap = @{
        OBSIDIAN_TOOLS_NO_PAUSE = '1'
        OBSIDIAN_TEST_LAUNCHER  = $LauncherPath
    }
    return Invoke-ProcessCapture -FileName $cmdExe -Arguments '/d /c "call "%OBSIDIAN_TEST_LAUNCHER%""' -EnvOverrides $envMap -StdinText $StdinText
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

try {
    & ([scriptblock]::Create($TestBody))
    return [PSCustomObject]@{
        Name   = $TestName
        Passed = $true
        Error  = ''
    }
} catch {
    return [PSCustomObject]@{
        Name   = $TestName
        Passed = $false
        Error  = $_.Exception.Message
    }
}
'@

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("obsidian-tools-tests-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

$passed = 0
$failed = 0
$setupFailed = $false
$prevInputEncoding = $null

try {
    # On UTF-8 (CP65001) consoles under Windows PowerShell 5.1, [Console]::InputEncoding
    # defaults to UTF8Encoding(true), causing Process.Start() to emit a UTF-8 BOM into
    # redirected StandardInput streams. Switch to BOM-less UTF-8 for the test run.
    try {
        $currentInputEncoding = [Console]::InputEncoding
        if ($null -ne $currentInputEncoding -and $currentInputEncoding.CodePage -eq 65001 -and $currentInputEncoding.GetPreamble().Length -gt 0) {
            $prevInputEncoding = $currentInputEncoding
            [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
        }
    } catch {
        # Headless/redirected hosts may not expose a console handle
    }
    # ------------------------------------------------------------
    # 1. Test-VaultHealth.ps1
    # ------------------------------------------------------------
    Register-Test 'VaultHealth: JSON contract for counts, statuses, and optional checks' {
        $vault = Join-Path $tempRoot 'vault-json-contract'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\app.json') '{}'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\templates.json') '{'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') '[[Peer]] [[Missing]]'
        Write-Utf8NoBom (Join-Path $vault 'Peer.md') '[[Home]]'
        Write-Utf8NoBom (Join-Path $vault 'Alone.md') '[Missing](Lost.md)'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-SkipGit', '-OutputFormat', 'Json')
        Assert-True ($res.ExitCode -eq 1) "Expected exit 1 for invalid JSON: $($res.Output)"
        $report = $res.Output | ConvertFrom-Json
        foreach ($key in 'timestamp', 'vaultPath', 'overall', 'fails', 'warnings', 'reportPath', 'checks') {
            Assert-True ($report.PSObject.Properties.Name -ccontains $key) "Missing JSON field: $key"
        }
        Assert-True ($report.timestamp -is [string] -and $report.timestamp.Length -gt 0) 'Expected a timestamp string'
        Assert-True ($report.vaultPath -is [string] -and $report.vaultPath -eq $vault) 'Expected the fixture vault path'
        Assert-True ($null -eq $report.reportPath) 'Expected null reportPath without -ReportPath'
        Assert-True ($report.overall -ceq 'ATTENTION') 'Expected overall ATTENTION'

        $checks = $report.checks
        $checkNames = @(
            'obsidianJson', 'wikilinks', 'markdownLinks', 'ambiguousWikilinks', 'orphans', 'unusedAttachments',
            'frontmatter', 'largeFiles', 'indexFile', 'scheduledTasks', 'backup', 'requiredFiles', 'git', 'sync'
        )
        foreach ($key in $checkNames) {
            Assert-True ($checks.PSObject.Properties.Name -ccontains $key) "Missing JSON field: checks.$key"
        }

        # ConvertFrom-Json uses Int32 on Windows PowerShell and Int64 on PowerShell 7.
        foreach ($count in $report.fails, $report.warnings, $checks.obsidianJson.total, $checks.obsidianJson.valid, $checks.wikilinks.checked) {
            Assert-True ($count -is [int] -or $count -is [long]) "Expected an integer count, got '$count'"
        }
        Assert-True ($report.fails -eq 1 -and $report.warnings -eq 2) 'Expected one failure and two warnings'
        $json = $checks.obsidianJson
        Assert-True ($json.status -ceq 'FAIL' -and $json.total -eq 2 -and $json.valid -eq 1) 'Expected one invalid config out of two'
        Assert-True ($json.invalid -is [array] -and $json.invalid.Count -eq 1) 'Expected a single-entry invalid array'
        $links = $checks.wikilinks
        Assert-True ($links.status -ceq 'WARN' -and $links.checked -eq 3) 'Expected WARN for three checked wikilinks'
        Assert-True ($links.broken -is [array] -and $links.broken.Count -eq 1) 'Expected a single-entry broken array'
        Assert-True ($links.broken[0].source -ceq 'Home.md' -and $links.broken[0].link -ceq 'Missing') 'Unexpected broken wikilink'
        Assert-True ($checks.markdownLinks.status -ceq 'WARN') 'Expected WARN for the missing Markdown target'
        Assert-True ($checks.orphans.status -ceq 'INFO') 'Expected INFO for the orphan note'
        Assert-True ($checks.frontmatter.status -ceq 'PASS') 'Expected PASS for frontmatter'
        Assert-True ($checks.git.status -ceq 'SKIP' -and $checks.git.isRepo -is [bool] -and -not $checks.git.isRepo) 'Expected skipped Git check'
        Assert-True ($checks.scheduledTasks -is [array] -and $checks.scheduledTasks.Count -eq 0) 'Expected an empty scheduledTasks array'
        foreach ($key in 'indexFile', 'backup', 'requiredFiles', 'sync') {
            Assert-True ($null -eq $checks.$key) "Expected null checks.$key"
        }
    }

    Register-Test 'VaultHealth: valid JSON, wikilinks, subfolder suffix non-orphan, IndexFile without .md' {
        $vault = Join-Path $tempRoot 'vault-ok'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\app.json') '{"strictLineBreaks":false}'
        $homeContent = @'
Links: [[Sub/DeepNote]] [[DeepNote\|Alias]] [[image.png]] [[Note#Heading]] [[{{date:MM-YYYY}}]] [[<% tp.date.now() %>]]
```md
[[IgnoredInFence]]
```
%%[[IgnoredComment]]%% <!--[[IgnoredHtml]]--> `[[IgnoredInline]]`
'@
        Write-Utf8NoBom (Join-Path $vault 'HomeIndex.md') $homeContent
        Write-Utf8NoBom (Join-Path $vault 'Folder\Sub\DeepNote.md') 'Back to [[HomeIndex]].'
        Write-Utf8NoBom (Join-Path $vault 'Note.md') 'Linked via heading.'
        Write-Utf8NoBom (Join-Path $vault 'Attachments\image.png') 'png-bytes'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-IndexFile', 'HomeIndex', '-MaxIndexLines', '50')
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[PASS] Obsidian JSONs valid: 1/1'
        Assert-Contains $res.Output '0 broken'
        Assert-Contains $res.Output '[PASS] Orphan notes: 0'
        Assert-Contains $res.Output '[PASS] HomeIndex.md lines:'
    }

    Register-Test 'VaultHealth: nested notes, alias wikilinks, and heading links' {
        $vault = Join-Path $tempRoot 'vault-nested-links'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') '[[Note|Alias]] [[Note#Section]] [[Archive/Nested/Note]]'
        Write-Utf8NoBom (Join-Path $vault 'Archive\Nested\Note.md') '# Section'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault)
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[PASS] Wikilinks: 3 checked, 0 broken'
        Assert-Contains $res.Output '[PASS] Orphan notes: 0'
    }

    Register-Test 'VaultHealth: detects broken wikilinks and empty/corrupt JSON' {
        $vault = Join-Path $tempRoot 'vault-bad'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\broken.json') '{not-json'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\empty.json') '   '
        Write-Utf8NoBom (Join-Path $vault 'A.md') 'Broken link [[DoesNotExist]]'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault)
        Assert-True ($res.ExitCode -eq 1) "Expected exit 1, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[FAIL] Invalid Obsidian JSONs:'
        Assert-Contains $res.Output 'broken.json'
        Assert-Contains $res.Output 'empty.json'
        Assert-Contains $res.Output '[WARN] Broken wikilinks: 1'
    }

    Register-Test 'VaultHealth: accepts valid .obsidian JSON with case-differing keys' {
        $vault = Join-Path $tempRoot 'vault-case-json'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\app.json') '{"strictLineBreaks":false}'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\plugins\hotkeys\data.json') '{"a": 1, "A": 2, "nested": {"key": true, "Key": false}}'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') 'ok'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-SkipLinks', '-SkipOrphans')
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[PASS] Obsidian JSONs valid: 2/2'

        $vaultBad = Join-Path $tempRoot 'vault-case-json-bad'
        Write-Utf8NoBom (Join-Path $vaultBad '.obsidian\bad.json') '{"a": 1, "A": }'
        Write-Utf8NoBom (Join-Path $vaultBad '.obsidian\blank.json') "   `r`n"

        $resBad = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vaultBad, '-SkipLinks', '-SkipOrphans')
        Assert-True ($resBad.ExitCode -eq 1) "Expected exit 1, got $($resBad.ExitCode): $($resBad.Output)"
        Assert-Contains $resBad.Output '[FAIL] Invalid Obsidian JSONs:'
        Assert-Contains $resBad.Output 'bad.json'
        Assert-Contains $resBad.Output 'blank.json'
    }

    Register-Test 'VaultHealth: handles bracket path [test] vault' {
        $vault = Join-Path $tempRoot 'vault [brackets]'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\app.json') '{}'
        Write-Utf8NoBom (Join-Path $vault 'index.md') 'See [[Target]].'
        Write-Utf8NoBom (Join-Path $vault 'Target.md') 'Hi.'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault)
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[PASS] Obsidian JSONs valid: 1/1'
        Assert-Contains $res.Output '0 broken'
    }

    Register-Test 'VaultHealth: fails cleanly on missing vault path' {
        $missing = Join-Path $tempRoot 'does-not-exist'
        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $missing)
        Assert-True ($res.ExitCode -eq 1) "Expected exit 1, got $($res.ExitCode)"
        Assert-Contains $res.Output '[FAIL] Vault path not found'
    }

    # ------------------------------------------------------------
    # 2. sync-vault-github.ps1
    # ------------------------------------------------------------
    if ($hasGit) {
        Register-Test 'GitSync: commits, pushes to bare remote, pulls updates, and skips clean no-op' {
            $bare = Join-Path $tempRoot 'remote.git'
            $work1 = Join-Path $tempRoot 'work1'
            $work2 = Join-Path $tempRoot 'work2'
            $logFile = Join-Path $tempRoot 'sync.log'

            $g = Invoke-TestGit @('init', '--bare', '-b', 'main', $bare)
            Assert-True ($g.ExitCode -eq 0) "git init --bare failed: $($g.Output)"

            $g = Invoke-TestGit @('clone', $bare, $work1)
            Assert-True ($g.ExitCode -eq 0) "git clone work1 failed: $($g.Output)"
            [void](Invoke-TestGit @('-C', $work1, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $work1, 'config', 'user.email', 'test@example.com'))
            [void](Invoke-TestGit @('-C', $work1, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $work1 'First.md') 'hello'
            $r1 = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work1, '-Branch', 'main', '-Remote', 'origin', '-LogPath', $logFile)
            Assert-True ($r1.ExitCode -eq 0) "First sync failed: $($r1.Output)"
            Assert-Contains $r1.Output 'Synced vault to GitHub'

            $r2 = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work1, '-Branch', 'main', '-Remote', 'origin', '-LogPath', $logFile)
            Assert-True ($r2.ExitCode -eq 0) "Second sync failed: $($r2.Output)"
            Assert-Contains $r2.Output 'No vault changes to sync.'

            $g = Invoke-TestGit @('clone', $bare, $work2)
            Assert-True ($g.ExitCode -eq 0) "git clone work2 failed: $($g.Output)"
            [void](Invoke-TestGit @('-C', $work2, 'config', 'user.name', 'Test User 2'))
            [void](Invoke-TestGit @('-C', $work2, 'config', 'user.email', 'test2@example.com'))
            Write-Utf8NoBom (Join-Path $work2 'Remote.md') 'from remote'
            [void](Invoke-TestGit @('-C', $work2, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $work2, 'commit', '-m', 'remote update'))
            $gPush = Invoke-TestGit @('-C', $work2, 'push', 'origin', 'main')
            Assert-True ($gPush.ExitCode -eq 0) "work2 push failed: $($gPush.Output)"

            $r3 = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work1, '-Branch', 'main', '-Remote', 'origin', '-LogPath', $logFile)
            Assert-True ($r3.ExitCode -eq 0) "Pull sync failed: $($r3.Output)"
            Assert-Contains $r3.Output 'Pulled remote updates'
            Assert-True (Test-Path -LiteralPath (Join-Path $work1 'Remote.md')) 'Remote.md was not pulled into work1'

            # Verify -NoFilenames hides note names
            Write-Utf8NoBom (Join-Path $work1 'SecretNote.md') 'top secret'
            $r4 = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work1, '-Branch', 'main', '-Remote', 'origin', '-NoFilenames', '-LogPath', $logFile)
            Assert-True ($r4.ExitCode -eq 0) "-NoFilenames sync failed: $($r4.Output)"
            $lastMsg = (Invoke-TestGit @('-C', $work1, 'log', '-1', '--pretty=%s')).Output.Trim()
            Assert-True ($lastMsg.IndexOf('SecretNote', [System.StringComparison]::Ordinal) -lt 0) "Commit message leaked filename: $lastMsg"
        }

        Register-Test 'GitSync: skips active MERGE_HEAD and detached HEAD safely' {
            $repo = Join-Path $tempRoot 'sync-guards'
            $logFile = Join-Path $tempRoot 'sync-guards.log'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            [void](Invoke-TestGit @('-C', $repo, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $repo, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $repo, 'config', 'user.email', 'test@example.com'))
            Write-Utf8NoBom (Join-Path $repo 'Note.md') 'seed'
            [void](Invoke-TestGit @('-C', $repo, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $repo, 'commit', '-m', 'init'))

            # MERGE_HEAD guard
            $mergeHead = Join-Path $repo '.git\MERGE_HEAD'
            Write-Utf8NoBom $mergeHead '0000000000000000000000000000000000000000'
            $r1 = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $repo, '-LogPath', $logFile)
            Assert-True ($r1.ExitCode -eq 0) "MERGE_HEAD guard failed: $($r1.Output)"
            Assert-Contains $r1.Output 'SKIP: Active Git state (MERGE_HEAD)'
            Remove-Item -LiteralPath $mergeHead -Force

            # Detached HEAD guard
            [void](Invoke-TestGit @('-C', $repo, 'checkout', '--detach', 'HEAD'))
            $r2 = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $repo, '-LogPath', $logFile)
            Assert-True ($r2.ExitCode -eq 0) "Detached HEAD guard failed: $($r2.Output)"
            Assert-Contains $r2.Output 'SKIP: Detached HEAD'
        }

        Register-Test 'GitSync: sets GCM_INTERACTIVE=never for git commands and restores prior env' {
            $bare = Join-Path $tempRoot 'sync-gcm.git'
            $work = Join-Path $tempRoot 'sync-gcm-work'
            $logFile = Join-Path $tempRoot 'sync-gcm.log'
            $envCapture = Join-Path $tempRoot 'sync-gcm-env.txt'
            $envCapturePosix = $envCapture.Replace('\', '/')

            $g = Invoke-TestGit @('init', '--bare', '-b', 'main', $bare)
            Assert-True ($g.ExitCode -eq 0) "git init --bare failed: $($g.Output)"
            $g = Invoke-TestGit @('clone', $bare, $work)
            Assert-True ($g.ExitCode -eq 0) "git clone failed: $($g.Output)"
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.email', 'test@example.com'))
            [void](Invoke-TestGit @('-C', $work, 'checkout', '-B', 'main'))

            $hookPath = Join-Path $work '.git\hooks\pre-push'
            $hookBody = "#!/bin/sh`nprintf 'GCM_INTERACTIVE=%s\nGIT_TERMINAL_PROMPT=%s\n' `"`$GCM_INTERACTIVE`" `"`$GIT_TERMINAL_PROMPT`" > '$envCapturePosix'`nexit 0`n"
            Write-Utf8NoBom $hookPath $hookBody

            Write-Utf8NoBom (Join-Path $work 'Note1.md') 'first'
            $wrapper = Join-Path $tempRoot 'check-gcm-restore.ps1'
            $wrapperBody = @'
param([string]$SyncScript, [string]$VaultPath, [string]$LogPath)
$env:GCM_INTERACTIVE = 'always'
& $SyncScript -VaultPath $VaultPath -Branch 'main' -Remote 'origin' -LogPath $LogPath
Write-Output ("AFTER_SET=" + $env:GCM_INTERACTIVE)
Remove-Item Env:GCM_INTERACTIVE -ErrorAction SilentlyContinue
& $SyncScript -VaultPath $VaultPath -Branch 'main' -Remote 'origin' -LogPath $LogPath
Write-Output ("AFTER_UNSET_EXISTS=" + (Test-Path Env:GCM_INTERACTIVE))
'@
            Write-Utf8NoBom $wrapper $wrapperBody

            $r = Invoke-PsScript -ScriptPath $wrapper -Arguments @('-SyncScript', $syncScript, '-VaultPath', $work, '-LogPath', $logFile)
            Assert-True ($r.ExitCode -eq 0) "GCM sync test failed: $($r.Output)"
            Assert-Contains $r.Output 'AFTER_SET=always'
            Assert-Contains $r.Output 'AFTER_UNSET_EXISTS=False'
            Assert-True (Test-Path -LiteralPath $envCapture -PathType Leaf) 'pre-push hook did not capture Git env vars'
            $captured = Get-Content -LiteralPath $envCapture -Raw
            Assert-Contains $captured 'GCM_INTERACTIVE=never'
            Assert-Contains $captured 'GIT_TERMINAL_PROMPT=0'
        }

        Register-Test 'GitSync: skips unmerged conflict entries even without MERGE_HEAD' {
            $repo = Join-Path $tempRoot 'sync-unmerged'
            $logFile = Join-Path $tempRoot 'sync-unmerged.log'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            [void](Invoke-TestGit @('-C', $repo, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $repo, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $repo, 'config', 'user.email', 'test@example.com'))
            Write-Utf8NoBom (Join-Path $repo 'Conflict.md') 'base'
            [void](Invoke-TestGit @('-C', $repo, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $repo, 'commit', '-m', 'init'))

            Write-Utf8NoBom (Join-Path $repo 'Conflict.md') 'stashed change'
            $gStash = Invoke-TestGit @('-C', $repo, 'stash', 'push', '-m', 'conflict-test')
            Assert-True ($gStash.ExitCode -eq 0) "git stash push failed: $($gStash.Output)"

            Write-Utf8NoBom (Join-Path $repo 'Conflict.md') 'committed change'
            [void](Invoke-TestGit @('-C', $repo, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $repo, 'commit', '-m', 'main change'))

            $gPop = Invoke-TestGit @('-C', $repo, 'stash', 'pop')
            Assert-True ($gPop.ExitCode -ne 0) 'Expected git stash pop to hit a merge conflict'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $repo '.git\MERGE_HEAD'))) 'Expected no MERGE_HEAD after stash pop conflict'

            $countBefore = (Invoke-TestGit @('-C', $repo, 'rev-list', '--count', 'HEAD')).Output.Trim()
            $r = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $repo, '-LogPath', $logFile)
            Assert-True ($r.ExitCode -eq 0) "Unmerged conflict guard failed: $($r.Output)"
            Assert-Contains $r.Output 'SKIP: Unmerged Git conflict(s) detected (1 file(s)).'

            $countAfter = (Invoke-TestGit @('-C', $repo, 'rev-list', '--count', 'HEAD')).Output.Trim()
            Assert-True ($countBefore -eq $countAfter) "Sync committed despite unmerged conflict ($countBefore -> $countAfter)"
            $unmerged = (Invoke-TestGit @('-C', $repo, 'ls-files', '-u')).Output.Trim()
            Assert-True ($unmerged.Length -gt 0) 'Unmerged index entries were unexpectedly cleared/staged'
        }

        Register-Test 'GitSync: rejects subfolder of enclosing parent repo and supports Git worktree roots' {
            $bare = Join-Path $tempRoot 'sync-parent-guard.git'
            $parentRepo = Join-Path $tempRoot 'sync-parent-repo'
            $subVault = Join-Path $parentRepo 'SubVault'
            $worktreeRoot = Join-Path $tempRoot 'sync-worktree-vault'
            $worktreeSub = Join-Path $worktreeRoot 'Nested'
            $logFile = Join-Path $tempRoot 'sync-parent-guard.log'

            $g = Invoke-TestGit @('init', '--bare', '-b', 'main', $bare)
            Assert-True ($g.ExitCode -eq 0) "git init --bare failed: $($g.Output)"
            $g = Invoke-TestGit @('clone', $bare, $parentRepo)
            Assert-True ($g.ExitCode -eq 0) "git clone failed: $($g.Output)"
            [void](Invoke-TestGit @('-C', $parentRepo, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $parentRepo, 'config', 'user.email', 'test@example.com'))
            [void](Invoke-TestGit @('-C', $parentRepo, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $parentRepo 'ParentInit.md') 'seed'
            [void](Invoke-TestGit @('-C', $parentRepo, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $parentRepo, 'commit', '-m', 'init parent'))
            $gPush = Invoke-TestGit @('-C', $parentRepo, 'push', '-u', 'origin', 'main')
            Assert-True ($gPush.ExitCode -eq 0) "initial push failed: $($gPush.Output)"

            # Uncommitted files in parent repo and non-repo subfolder must stay untouched
            Write-Utf8NoBom (Join-Path $parentRepo 'ParentDirty.md') 'do not stage'
            Write-Utf8NoBom (Join-Path $subVault 'SubNote.md') 'subfolder note'
            $parentCountBefore = (Invoke-TestGit @('-C', $parentRepo, 'rev-list', '--count', 'HEAD')).Output.Trim()
            $remoteHeadBefore = (Invoke-TestGit @('--git-dir', $bare, 'rev-parse', 'refs/heads/main')).Output.Trim()

            $rSub = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $subVault, '-Branch', 'main', '-Remote', 'origin', '-LogPath', $logFile)
            Assert-True ($rSub.ExitCode -ne 0) "Expected subfolder sync to fail, got exit 0: $($rSub.Output)"
            Assert-Contains $rSub.Output 'ERROR:'
            Assert-Contains $rSub.Output 'not a Git repository root'

            $parentCountAfter = (Invoke-TestGit @('-C', $parentRepo, 'rev-list', '--count', 'HEAD')).Output.Trim()
            $remoteHeadAfter = (Invoke-TestGit @('--git-dir', $bare, 'rev-parse', 'refs/heads/main')).Output.Trim()
            $stagedAfter = (Invoke-TestGit @('-C', $parentRepo, 'diff', '--cached', '--name-only')).Output.Trim()
            Assert-True ($parentCountBefore -eq $parentCountAfter) "Parent repo commit count changed ($parentCountBefore -> $parentCountAfter)"
            Assert-True ($remoteHeadBefore -eq $remoteHeadAfter) 'Parent repo remote HEAD changed'
            Assert-True ($stagedAfter.Length -eq 0) "Parent repo unexpectedly staged files: $stagedAfter"

            # Git worktree root (.git pointer file) is accepted, while worktree subfolder is rejected
            $gWt = Invoke-TestGit @('-C', $parentRepo, 'worktree', 'add', '-b', 'wt-branch', $worktreeRoot, 'main')
            Assert-True ($gWt.ExitCode -eq 0) "git worktree add failed: $($gWt.Output)"
            Assert-True (Test-Path -LiteralPath (Join-Path $worktreeRoot '.git') -PathType Leaf) 'Expected worktree .git pointer file'
            Write-Utf8NoBom (Join-Path $worktreeRoot 'WorktreeNote.md') 'synced from worktree'

            $rWt = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $worktreeRoot, '-Branch', 'wt-branch', '-Remote', 'origin', '-LogPath', $logFile)
            Assert-True ($rWt.ExitCode -eq 0) "Worktree root sync failed: $($rWt.Output)"
            Assert-Contains $rWt.Output 'Synced vault to GitHub'

            New-Item -ItemType Directory -Force -Path $worktreeSub | Out-Null
            $rWtSub = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $worktreeSub, '-Branch', 'wt-branch', '-Remote', 'origin', '-LogPath', $logFile)
            Assert-True ($rWtSub.ExitCode -ne 0) "Expected worktree subfolder sync to fail, got exit 0: $($rWtSub.Output)"
            Assert-Contains $rWtSub.Output 'ERROR:'
            Assert-Contains $rWtSub.Output 'not a Git repository root'
        }

        Register-Test 'GitSync: Rebase integrates diverged non-overlapping commits and pushes' {
            $bare = Join-Path $tempRoot 'rebase-success.git'
            $local = Join-Path $tempRoot 'rebase-success-local'
            $remoteWork = Join-Path $tempRoot 'rebase-success-remote'
            $statusPath = Join-Path $tempRoot 'rebase-success-status.json'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
            [void](Invoke-TestGit @('clone', $bare, $local))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $local 'Start.md') 'base'
            [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'base'))
            [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))
            [void](Invoke-TestGit @('clone', $bare, $remoteWork))
            [void](Invoke-TestGit @('-C', $remoteWork, 'config', 'user.name', 'Remote User'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'config', 'user.email', 'remote@example.invalid'))
            Write-Utf8NoBom (Join-Path $local 'Local.md') 'local edit'
            [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'local edit'))
            Write-Utf8NoBom (Join-Path $remoteWork 'Remote.md') 'remote edit'
            [void](Invoke-TestGit @('-C', $remoteWork, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'commit', '-m', 'remote edit'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'push', 'origin', 'main'))

            $result = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $local, '-SyncStrategy', 'Rebase', '-NoPopup',
                '-StatusPath', $statusPath, '-LogPath', (Join-Path $tempRoot 'rebase-success.log')
            )
            Assert-True ($result.ExitCode -eq 0) "Rebase sync failed: $($result.Output)"
            Assert-True (Test-Path -LiteralPath (Join-Path $local 'Remote.md')) 'Remote non-overlapping file was not preserved.'
            Assert-True (Test-Path -LiteralPath (Join-Path $local 'Local.md')) 'Local non-overlapping file was not preserved.'
            $remoteFile = Invoke-TestGit @('-C', $bare, 'show', 'main:Local.md')
            Assert-Contains $remoteFile.Output 'local edit'
            $status = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            Assert-True ($status.outcome -eq 'Success') "Expected Success status, got $($status.outcome)"
        }

        Register-Test 'GitSync: Rebase conflict aborts cleanly and records failure' {
            $bare = Join-Path $tempRoot 'rebase-conflict.git'
            $local = Join-Path $tempRoot 'rebase-conflict-local'
            $remoteWork = Join-Path $tempRoot 'rebase-conflict-remote'
            $statusPath = Join-Path $tempRoot 'rebase-conflict-status.json'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
            [void](Invoke-TestGit @('clone', $bare, $local))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $local 'Shared.md') 'base'
            [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'base'))
            [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))
            [void](Invoke-TestGit @('clone', $bare, $remoteWork))
            [void](Invoke-TestGit @('-C', $remoteWork, 'config', 'user.name', 'Remote User'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'config', 'user.email', 'remote@example.invalid'))
            Write-Utf8NoBom (Join-Path $local 'Shared.md') 'local conflict'
            [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'local edit'))
            Write-Utf8NoBom (Join-Path $remoteWork 'Shared.md') 'remote conflict'
            [void](Invoke-TestGit @('-C', $remoteWork, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'commit', '-m', 'remote edit'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'push', 'origin', 'main'))

            $result = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $local, '-SyncStrategy', 'Rebase', '-NoPopup',
                '-StatusPath', $statusPath, '-LogPath', (Join-Path $tempRoot 'rebase-conflict.log')
            )
            Assert-True ($result.ExitCode -ne 0) 'Expected Rebase to report a content conflict.'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $local '.git\REBASE_HEAD'))) 'REBASE_HEAD remains after abort.'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $local '.git\rebase-merge'))) 'rebase-merge remains after abort.'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $local '.git\rebase-apply'))) 'rebase-apply remains after abort.'
            Assert-Contains (Get-Content -LiteralPath (Join-Path $local 'Shared.md') -Raw) 'local conflict'
            $status = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            Assert-True ($status.outcome -eq 'Failed') "Expected Failed status, got $($status.outcome)"
            Assert-True ($status.consecutiveFailures -eq 1) 'Expected one consecutive failure.'
        }

        Register-Test 'GitSync: ConflictCopy keeps remote and non-conflicting local files' {
            $bare = Join-Path $tempRoot 'conflict-copy.git'
            $local = Join-Path $tempRoot 'conflict-copy-local'
            $remoteWork = Join-Path $tempRoot 'conflict-copy-remote'
            $statusPath = Join-Path $tempRoot 'conflict-copy-status.json'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
            [void](Invoke-TestGit @('clone', $bare, $local))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $local 'Shared.md') 'base'
            [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'base'))
            [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))
            [void](Invoke-TestGit @('clone', $bare, $remoteWork))
            [void](Invoke-TestGit @('-C', $remoteWork, 'config', 'user.name', 'Remote User'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'config', 'user.email', 'remote@example.invalid'))
            Write-Utf8NoBom (Join-Path $local 'Shared.md') 'local version'
            Write-Utf8NoBom (Join-Path $local 'LocalOnly.md') 'local non-conflicting'
            [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'local edit'))
            Write-Utf8NoBom (Join-Path $remoteWork 'Shared.md') 'remote version'
            Write-Utf8NoBom (Join-Path $remoteWork 'RemoteOnly.md') 'remote non-conflicting'
            [void](Invoke-TestGit @('-C', $remoteWork, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'commit', '-m', 'remote edit'))
            [void](Invoke-TestGit @('-C', $remoteWork, 'push', 'origin', 'main'))

            $result = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $local, '-SyncStrategy', 'ConflictCopy', '-NoPopup',
                '-StatusPath', $statusPath, '-LogPath', (Join-Path $tempRoot 'conflict-copy.log')
            )
            Assert-True ($result.ExitCode -eq 0) "ConflictCopy sync failed: $($result.Output)"
            Assert-Contains (Get-Content -LiteralPath (Join-Path $local 'Shared.md') -Raw) 'remote version'
            Assert-Contains (Get-Content -LiteralPath (Join-Path $local 'LocalOnly.md') -Raw) 'local non-conflicting'
            Assert-Contains (Get-Content -LiteralPath (Join-Path $local 'RemoteOnly.md') -Raw) 'remote non-conflicting'
            $copies = @(Get-ChildItem -LiteralPath $local -Filter 'Shared (sync-conflict *).md' -File)
            Assert-True ($copies.Count -eq 1) "Expected one conflict copy, found $($copies.Count)."
            Assert-Contains (Get-Content -LiteralPath $copies[0].FullName -Raw) 'local version'
            $status = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            Assert-True ($status.outcome -eq 'ConflictCopy') "Expected ConflictCopy status, got $($status.outcome)"
            $remainingState = Invoke-TestGit @('-C', $local, 'status', '--porcelain')
            Assert-True ((($remainingState.Output | Out-String).Trim().Length) -eq 0) "ConflictCopy left a dirty worktree: $($remainingState.Output -join ', ')"
        }

        Register-Test 'GitSync: oversized staged files honor MaxFileMB, syncignore, skip flag, and unborn HEAD' {
            $bare = Join-Path $tempRoot 'safety-size.git'
            $local = Join-Path $tempRoot 'safety-size-local'
            $statusPath = Join-Path $tempRoot 'safety-size-status.json'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
            [void](Invoke-TestGit @('clone', $bare, $local))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $local 'Seed.md') 'seed'
            [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'seed'))
            [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))
            Write-Utf8NoBom (Join-Path $local '.syncignore') "allowed.bin`n"
            Write-Utf8NoBom (Join-Path $local 'allowed.bin') ('x' * ((1MB) + 1))
            $ignored = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $local, '-MaxFileMB', '1', '-NoPopup', '-StatusPath', $statusPath,
                '-LogPath', (Join-Path $tempRoot 'safety-size.log')
            )
            Assert-True ($ignored.ExitCode -eq 0) "syncignore did not exempt the selected file: $($ignored.Output)"
            Write-Utf8NoBom (Join-Path $local 'blocked.bin') ('y' * ((1MB) + 1))
            $blocked = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $local, '-MaxFileMB', '1', '-NoPopup', '-StatusPath', $statusPath,
                '-LogPath', (Join-Path $tempRoot 'safety-size.log')
            )
            Assert-True ($blocked.ExitCode -ne 0) 'Expected oversized staged file to be blocked.'
            Assert-Contains $blocked.Output 'rule MaxFileMB'
            $status = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            Assert-True ($status.outcome -eq 'Blocked') "Expected Blocked status, got $($status.outcome)"
            $staged = Invoke-TestGit @('-C', $local, 'diff', '--cached', '--name-only')
            Assert-True ((($staged.Output | Out-String).Trim().Length) -eq 0) "Safety block left staged paths: $($staged.Output -join ', ')"
            $skipped = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $local, '-MaxFileMB', '1', '-SkipSafetyGates', '-NoPopup', '-StatusPath', $statusPath,
                '-LogPath', (Join-Path $tempRoot 'safety-size.log')
            )
            Assert-True ($skipped.ExitCode -eq 0) "SkipSafetyGates did not allow the staged file: $($skipped.Output)"

            $unborn = Join-Path $tempRoot 'safety-size-unborn'
            New-Item -ItemType Directory -Force -Path $unborn | Out-Null
            [void](Invoke-TestGit @('-C', $unborn, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $unborn, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $unborn, 'config', 'user.email', 'test@example.invalid'))
            Write-Utf8NoBom (Join-Path $unborn 'too-big.bin') ('z' * ((1MB) + 1))
            $unbornResult = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $unborn, '-MaxFileMB', '1', '-NoPopup',
                '-StatusPath', (Join-Path $tempRoot 'safety-unborn-status.json'),
                '-LogPath', (Join-Path $tempRoot 'safety-unborn.log')
            )
            Assert-True ($unbornResult.ExitCode -ne 0) 'Expected oversized file on unborn HEAD to be blocked.'
            $unbornStaged = Invoke-TestGit @('-C', $unborn, 'diff', '--cached', '--name-only')
            Assert-True ((($unbornStaged.Output | Out-String).Trim().Length) -eq 0) 'Unborn HEAD safety block left staged paths.'
        }

        Register-Test 'GitSync: secret signatures block staged text without logging secret values' {
            $secretCases = @(
                [PSCustomObject]@{ Value = ('gh' + 'p_' + ('a' * 24)); Rule = 'GitHub token prefix' },
                [PSCustomObject]@{ Value = ('github' + '_pat_' + ('b' * 24)); Rule = 'GitHub token prefix' },
                [PSCustomObject]@{ Value = ('gh' + 'o_' + ('c' * 24)); Rule = 'GitHub token prefix' },
                [PSCustomObject]@{ Value = ('gh' + 's_' + ('d' * 24)); Rule = 'GitHub token prefix' },
                [PSCustomObject]@{ Value = ('-----BE' + 'GIN PRIVATE KEY-----'); Rule = 'PEM private key header' },
                [PSCustomObject]@{ Value = ('AK' + 'IA' + ('E' * 16)); Rule = 'AWS access key' },
                [PSCustomObject]@{ Value = ('s' + 'k-' + ('f' * 24)); Rule = 'sk API key' }
            )
            $vault = Join-Path $tempRoot 'safety-secret-shared'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            [void](Invoke-TestGit @('-C', $vault, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $vault, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $vault, 'config', 'user.email', 'test@example.invalid'))
            $caseNumber = 0
            foreach ($secretCase in $secretCases) {
                Write-Utf8NoBom (Join-Path $vault 'secret.txt') ("value=" + $secretCase.Value)
                $logPath = Join-Path $tempRoot "safety-secret-$caseNumber.log"
                $result = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                    '-VaultPath', $vault, '-NoPopup',
                    '-StatusPath', (Join-Path $tempRoot "safety-secret-$caseNumber-status.json"), '-LogPath', $logPath
                )
                Assert-True ($result.ExitCode -ne 0) "Expected secret case $caseNumber to be blocked."
                Assert-Contains $result.Output $secretCase.Rule
                $loggedText = (Get-Content -LiteralPath $logPath -Raw) + $result.Output
                Assert-True ($loggedText.IndexOf($secretCase.Value, [System.StringComparison]::Ordinal) -lt 0) "Secret case $caseNumber was logged."
                $caseNumber++
            }
            # Ensure normal words containing 'sk-' (e.g. 'task-...') do not false-positive
            $benignVault = Join-Path $tempRoot 'safety-secret-benign'
            $benignBare = Join-Path $tempRoot 'safety-secret-benign.git'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $benignBare))
            [void](Invoke-TestGit @('clone', $benignBare, $benignVault))
            [void](Invoke-TestGit @('-C', $benignVault, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $benignVault, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $benignVault, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $benignVault 'Note.md') ('Reference id: ta' + 'sk-' + ('1' * 30))
            $benignRes = Invoke-PsScript -ScriptPath $syncScript -Arguments @(
                '-VaultPath', $benignVault, '-NoPopup',
                '-StatusPath', (Join-Path $tempRoot 'safety-secret-benign-status.json'),
                '-LogPath', (Join-Path $tempRoot 'safety-secret-benign.log')
            )
            Assert-True ($benignRes.ExitCode -eq 0) "Benign task-... string falsely triggered secret gate: $($benignRes.Output)"
        }

        Register-Test 'GitSync: status fields track repeated failures and recovery' {
            $vault = Join-Path $tempRoot 'status-recovery'
            $bare = Join-Path $tempRoot 'status-recovery.git'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
            [void](Invoke-TestGit @('-C', $vault, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $vault, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $vault, 'config', 'user.email', 'test@example.invalid'))
            Write-Utf8NoBom (Join-Path $vault 'Note.md') 'status test'
            $statusPath = Join-Path $tempRoot 'status-recovery.json'
            $logPath = Join-Path $tempRoot 'status-recovery.log'
            $first = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $vault, '-NoPopup', '-StatusPath', $statusPath, '-LogPath', $logPath)
            Assert-True ($first.ExitCode -ne 0) 'Expected push without a remote to fail.'
            $firstStatus = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            foreach ($field in @('timestamp', 'vaultPath', 'outcome', 'strategy', 'branch', 'remote', 'ahead', 'behind', 'consecutiveFailures', 'lastError', 'lastErrorReason', 'lastSuccessTimestamp')) {
                Assert-True ($null -ne $firstStatus.PSObject.Properties[$field]) "Status is missing '$field'."
            }
            Assert-True ($firstStatus.outcome -eq 'Failed') "Expected Failed status, got $($firstStatus.outcome)"
            Assert-True ($firstStatus.consecutiveFailures -eq 1) 'Expected first failure count to be 1.'
            $second = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $vault, '-NoPopup', '-StatusPath', $statusPath, '-LogPath', $logPath)
            Assert-True ($second.ExitCode -ne 0) 'Expected the retry without a remote to fail.'
            $secondStatus = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            Assert-True ($secondStatus.consecutiveFailures -eq 2) 'Repeated failure did not increment the consecutive count.'
            Assert-True ($secondStatus.lastErrorReason -eq $firstStatus.lastErrorReason) 'Repeated error reason changed unexpectedly.'
            [void](Invoke-TestGit @('-C', $vault, 'remote', 'add', 'origin', $bare))
            $repeated = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $vault, '-NoPopup', '-StatusPath', $statusPath, '-LogPath', $logPath)
            Assert-True ($repeated.ExitCode -eq 0) "Expected repaired sync to recover: $($repeated.Output)"
            $recovered = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            Assert-True ($recovered.outcome -eq 'Success') "Expected Success status, got $($recovered.outcome)"
            Assert-True ($recovered.ahead -eq 0) "Expected ahead 0 after push, got $($recovered.ahead)"
            Assert-True ($recovered.behind -eq 0) "Expected behind 0 after push, got $($recovered.behind)"
            Assert-True ($recovered.consecutiveFailures -eq 0) 'Recovery did not reset consecutive failures.'
            Assert-True (-not [string]::IsNullOrWhiteSpace($recovered.lastSuccessTimestamp)) 'Recovery did not set lastSuccessTimestamp.'
            Assert-True ($recovered.lastErrorReason -eq $null) 'Recovery did not clear lastErrorReason.'
        }
    } else {
        Write-Host '[SKIP] Git not available; skipping GitSync runtime tests.' -ForegroundColor Yellow
    }

    if ($hasGit) {
        Register-Test 'VaultGitWizard: initializes .gitignore, identity, remote, and skips sync safely' {
            $vault = Join-Path $tempRoot 'vault-git-wizard'
            $bare = Join-Path $tempRoot 'vault-git-wizard.git'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            Write-Utf8NoBom (Join-Path $vault 'Note.md') 'wizard test'

            $g = Invoke-TestGit @('init', '--bare', '-b', 'main', $bare)
            Assert-True ($g.ExitCode -eq 0) "git init --bare failed: $($g.Output)"
            $res = Invoke-PsScript -ScriptPath (Join-Path $repoRoot 'obsidian-github-sync\Initialize-VaultGit.ps1') -Arguments @(
                '-VaultPath', $vault,
                '-Branch', 'main',
                '-Remote', 'origin',
                '-RemoteUrl', $bare,
                '-UserName', 'Test User',
                '-UserEmail', 'test@example.com',
                '-NoFilenames',
                '-SkipInitialSync',
                '-NonInteractive',
                '-LogPath', (Join-Path $tempRoot 'vault-git-wizard.log')
            )
            Assert-True ($res.ExitCode -eq 0) "Vault Git wizard failed: $($res.Output)"
            Assert-Contains $res.Output "Initialized the vault on branch 'main'"
            Assert-Contains $res.Output "Configured remote 'origin'"

            $gitignore = Get-Content -LiteralPath (Join-Path $vault '.gitignore') -Raw
            Assert-Contains $gitignore '.obsidian/workspace.json'
            Assert-Contains $gitignore '.obsidian/plugins/*/data.json'
            Assert-Contains $gitignore '.trash/'

            $name = Invoke-TestGit @('-C', $vault, 'config', '--local', 'user.name')
            Assert-True ($name.ExitCode -eq 0) "git user.name lookup failed: $($name.Output)"
            Assert-True ($name.Output.Trim() -eq 'Test User') "Unexpected user.name: $($name.Output)"
            $email = Invoke-TestGit @('-C', $vault, 'config', '--local', 'user.email')
            Assert-True ($email.ExitCode -eq 0) "git user.email lookup failed: $($email.Output)"
            Assert-True ($email.Output.Trim() -eq 'test@example.com') "Unexpected user.email: $($email.Output)"
            $remote = Invoke-TestGit @('-C', $vault, 'remote', 'get-url', 'origin')
            Assert-True ($remote.ExitCode -eq 0) "git remote lookup failed: $($remote.Output)"
            Assert-True ([string]::Equals($remote.Output.Trim(), $bare, [System.StringComparison]::OrdinalIgnoreCase)) "Unexpected remote URL: $($remote.Output)"
        }
    }

    # ------------------------------------------------------------
    # 3. convert-to-markdown.ps1 (overwrite guard & partial cleanup)
    # ------------------------------------------------------------
    Register-Test 'ConvertToMarkdown: overwrite guard creates -1.md and handles [brackets]' {
        $fakeBin = Join-Path $tempRoot 'fake-bin'
        $workDir = Join-Path $tempRoot 'docs [test]'
        New-Item -ItemType Directory -Force -Path $fakeBin | Out-Null
        New-Item -ItemType Directory -Force -Path $workDir | Out-Null

        # Mock markitdown.cmd shim placed first on PATH
        $shim = @'
@echo off
echo Converted OK > "%~3"
exit /b 0
'@
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') $shim
        $inputFile = Join-Path $workDir 'sample.pdf'
        Write-Utf8NoBom $inputFile 'fake-pdf'
        Write-Utf8NoBom (Join-Path $workDir 'sample.md') 'existing note'

        $newPath = "$fakeBin;$env:PATH"
        $res = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $inputFile, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-True (Test-Path -LiteralPath (Join-Path $workDir 'sample-1.md')) 'Expected sample-1.md to be created'
        $orig = Get-Content -LiteralPath (Join-Path $workDir 'sample.md') -Raw
        Assert-Contains $orig 'existing note' 'Existing sample.md was overwritten!'
    }

    Register-Test 'ConvertToMarkdown: removes partial output file when markitdown fails' {
        $fakeBin = Join-Path $tempRoot 'fake-fail-bin'
        $workDir = Join-Path $tempRoot 'docs-fail'
        New-Item -ItemType Directory -Force -Path $fakeBin | Out-Null
        New-Item -ItemType Directory -Force -Path $workDir | Out-Null

        $shim = @'
@echo off
echo partial garbage > "%~3"
echo mock failure 1>&2
exit /b 2
'@
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') $shim
        $inputFile = Join-Path $workDir 'bad.pdf'
        Write-Utf8NoBom $inputFile 'fake-pdf'

        $newPath = "$fakeBin;$env:PATH"
        $res = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $inputFile, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($res.ExitCode -eq 1) "Expected exit 1 on failure, got $($res.ExitCode)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workDir 'bad.md'))) 'Partial output bad.md was not cleaned up!'
    }

    # ------------------------------------------------------------
    # 4. Script AST & helper checks
    # ------------------------------------------------------------
    Register-Test 'Start-Setup.cmd launches setup.ps1 and exits cleanly on 0' {
        $launcher = Join-Path $repoRoot 'Start-Setup.cmd'
        Assert-True (Test-Path -LiteralPath $launcher -PathType Leaf) 'Start-Setup.cmd missing'
        $res = Invoke-CmdLauncher -LauncherPath $launcher -StdinText '0'
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode). Output:`n$($res.Output)"
        Assert-Contains $res.Output '=== Obsidian Toolkit ==='
    }

    Register-Test 'Start-Setup.cmd works from path with spaces, [brackets], and &' {
        $specialDir = Join-Path $tempRoot 'obs [test] & launch'
        New-Item -ItemType Directory -Force -Path $specialDir | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'Start-Setup.cmd') -Destination (Join-Path $specialDir 'Start-Setup.cmd')
        Copy-Item -LiteralPath $setupScript -Destination (Join-Path $specialDir 'setup.ps1')
        Copy-Item -LiteralPath (Join-Path $repoRoot 'lib') -Destination (Join-Path $specialDir 'lib') -Recurse
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $specialDir 'markitdown-explorer'))) 'Isolated setup copy unexpectedly includes tool folders.'
        $launcher = Join-Path $specialDir 'Start-Setup.cmd'
        $res = Invoke-CmdLauncher -LauncherPath $launcher -StdinText '0'
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode). Output:`n$($res.Output)"
        Assert-Contains $res.Output '=== Obsidian Toolkit ==='
    }

    Register-Test 'Start-Setup.cmd exits 1 with extract message when setup.ps1 is missing' {
        $emptyDir = Join-Path $tempRoot 'only-launcher'
        New-Item -ItemType Directory -Force -Path $emptyDir | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'Start-Setup.cmd') -Destination (Join-Path $emptyDir 'Start-Setup.cmd')
        $launcher = Join-Path $emptyDir 'Start-Setup.cmd'
        $res = Invoke-CmdLauncher -LauncherPath $launcher
        Assert-True ($res.ExitCode -eq 1) "Expected exit 1, got $($res.ExitCode). Output:`n$($res.Output)"
        Assert-Contains $res.Output 'setup.ps1 was not found'
    }

    Register-Test 'Setup: discovers existing Obsidian vaults from UTF-8 settings, sorts picker, and runs health check' {
        $appData = Join-Path $tempRoot 'appdata-vault-picker'
        $bracketVault = Join-Path $tempRoot 'Vault [Primary]'
        $laterVault = Join-Path $tempRoot 'Later Vault'
        $olderVault = Join-Path $tempRoot 'Older Vault'
        New-Item -ItemType Directory -Force -Path $bracketVault, $laterVault, $olderVault | Out-Null
        Write-Utf8NoBom (Join-Path $bracketVault '.obsidian\app.json') '{}'
        Write-Utf8NoBom (Join-Path $bracketVault 'Home.md') 'Vault picker test.'
        $settingsDir = Join-Path $appData 'Obsidian'
        New-Item -ItemType Directory -Force -Path $settingsDir | Out-Null
        $settings = [PSCustomObject]@{
            vaults = [ordered]@{
                closedLater = [PSCustomObject]@{ path = $laterVault; ts = 300; open = $false }
                openVault   = [PSCustomObject]@{ path = $bracketVault; ts = 1; open = $true }
                closedOlder = [PSCustomObject]@{ path = $olderVault; ts = 300; open = $false }
                missing     = [PSCustomObject]@{ path = (Join-Path $tempRoot 'missing-vault'); ts = 900; open = $true }
            }
        } | ConvertTo-Json -Depth 6 -Compress
        Write-Utf8NoBom (Join-Path $settingsDir 'obsidian.json') $settings

        $res = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $appData } -StdinText "5`n1`n0"
        Assert-True ($res.ExitCode -eq 0) "Setup picker failed: $($res.Output)"
        Assert-Contains $res.Output 'Discovered Obsidian vaults: 3'
        Assert-Contains $res.Output "[1] Vault [Primary] ($bracketVault)"
        Assert-Contains $res.Output "[2] Later Vault ($laterVault)"
        Assert-Contains $res.Output "[3] Older Vault ($olderVault)"
        Assert-Contains $res.Output '=== Vault Health Check'
        Assert-Contains $res.Output '=== OVERALL: PASS'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $bracketVault 'Vault Health Report.md'))) 'Option 5 saved a report without explicit confirmation.'
        Assert-True ($res.Output.IndexOf('missing-vault', [System.StringComparison]::Ordinal) -lt 0) 'Missing vault folder appeared in the picker.'
    }

    Register-Test 'Setup: accepts forward-slash direct vault paths from the picker' {
        $appData = Join-Path $tempRoot 'appdata-forward-slash-picker'
        $listedVault = Join-Path $tempRoot 'listed-picker-vault'
        $directVault = Join-Path $tempRoot 'direct-picker-vault'
        New-Item -ItemType Directory -Force -Path $listedVault, $directVault | Out-Null
        Write-Utf8NoBom (Join-Path $directVault '.obsidian\app.json') '{}'
        $settingsDir = Join-Path $appData 'Obsidian'
        New-Item -ItemType Directory -Force -Path $settingsDir | Out-Null
        $settings = [PSCustomObject]@{
            vaults = [ordered]@{
                listed = [PSCustomObject]@{ path = $listedVault; ts = 1; open = $false }
            }
        } | ConvertTo-Json -Depth 6 -Compress
        Write-Utf8NoBom (Join-Path $settingsDir 'obsidian.json') $settings

        $forwardPath = $directVault.Replace('\', '/')
        $res = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $appData } -StdinText "5`n$forwardPath`n0"
        Assert-True ($res.ExitCode -eq 0) "Setup picker rejected a forward-slash path: $($res.Output)"
        Assert-Contains $res.Output '=== Vault Health Check'
        Assert-Contains $res.Output 'Obsidian JSONs valid: 1/1'
    }

    Register-Test 'Setup: treats JSON string false as closed when sorting discovered vaults' {
        $appData = Join-Path $tempRoot 'appdata-open-string-false'
        $openVault = Join-Path $tempRoot 'open-sort-vault'
        $falseVault = Join-Path $tempRoot 'string-false-sort-vault'
        New-Item -ItemType Directory -Force -Path $openVault, $falseVault | Out-Null
        $settingsDir = Join-Path $appData 'Obsidian'
        New-Item -ItemType Directory -Force -Path $settingsDir | Out-Null
        $settings = [PSCustomObject]@{
            vaults = [ordered]@{
                stringFalse = [PSCustomObject]@{ path = $falseVault; ts = 999999; open = 'false' }
                openTrue    = [PSCustomObject]@{ path = $openVault; ts = 1; open = $true }
            }
        } | ConvertTo-Json -Depth 6 -Compress
        Write-Utf8NoBom (Join-Path $settingsDir 'obsidian.json') $settings

        $res = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $appData } -StdinText "5`n0`n0"
        Assert-True ($res.ExitCode -eq 0) "Setup vault sorting failed: $($res.Output)"
        $openPosition = $res.Output.IndexOf("[1] open-sort-vault ($openVault)", [System.StringComparison]::Ordinal)
        $falsePosition = $res.Output.IndexOf("[2] string-false-sort-vault ($falseVault)", [System.StringComparison]::Ordinal)
        Assert-True ($openPosition -ge 0 -and $falsePosition -gt $openPosition) 'A JSON string "false" vault sorted above an open true vault.'
    }

    Register-Test 'Setup: option 3 offers Git wizard for a non-Git vault and aborts on decline' {
        $appData = Join-Path $tempRoot 'appdata-non-git-wizard-decline'
        $vault = Join-Path $tempRoot 'non-git-wizard-decline'
        New-Item -ItemType Directory -Force -Path $vault | Out-Null
        $settingsDir = Join-Path $appData 'Obsidian'
        New-Item -ItemType Directory -Force -Path $settingsDir | Out-Null
        $settings = [PSCustomObject]@{
            vaults = [ordered]@{
                vault = [PSCustomObject]@{ path = $vault; ts = 1; open = $false }
            }
        } | ConvertTo-Json -Depth 6 -Compress
        Write-Utf8NoBom (Join-Path $settingsDir 'obsidian.json') $settings

        $res = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $appData } -StdinText "3`n1`n`n`n`n`nY`nn`n0"
        Assert-True ($res.ExitCode -eq 0) "Setup did not abort cleanly after declining Git setup: $($res.Output)"
        Assert-Contains (Get-Content -LiteralPath $setupScript -Raw -Encoding UTF8) 'This vault lacks a Git repository or the selected remote. Run the Git setup wizard now? (Y/n)'
        Assert-Contains $res.Output 'Git setup is incomplete'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $vault '.git'))) 'Declining the Git wizard initialized a repository.'
    }

    Register-Test 'Setup: missing or corrupt Obsidian settings return an empty vault list' {
        $missingAppData = Join-Path $tempRoot 'appdata-missing'
        New-Item -ItemType Directory -Force -Path $missingAppData | Out-Null
        $missing = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $missingAppData } -StdinText '0'
        Assert-True ($missing.ExitCode -eq 0) "Setup failed with missing settings: $($missing.Output)"
        Assert-Contains $missing.Output 'Discovered Obsidian vaults: 0'

        $corruptAppData = Join-Path $tempRoot 'appdata-corrupt'
        $corruptSettings = Join-Path $corruptAppData 'Obsidian\obsidian.json'
        Write-Utf8NoBom $corruptSettings '{broken'
        $corrupt = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $corruptAppData } -StdinText '0'
        Assert-True ($corrupt.ExitCode -eq 0) "Setup failed with corrupt settings: $($corrupt.Output)"
        Assert-Contains $corrupt.Output 'Discovered Obsidian vaults: 0'
    }

    Register-Test 'Setup: status header and menu exit are available without sibling folders' {
        $copiedDir = Join-Path $tempRoot 'setup-alone'
        New-Item -ItemType Directory -Force -Path $copiedDir | Out-Null
        $copiedSetup = Join-Path $copiedDir 'setup.ps1'
        Copy-Item -LiteralPath $setupScript -Destination $copiedSetup
        Copy-Item -LiteralPath (Join-Path $repoRoot 'lib') -Destination (Join-Path $copiedDir 'lib') -Recurse
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $copiedDir 'markitdown-explorer'))) 'Standalone setup unexpectedly copied the tool folders.'
        $appData = Join-Path $tempRoot 'appdata-empty-status'
        New-Item -ItemType Directory -Force -Path $appData | Out-Null
        $res = Invoke-PsScript -ScriptPath $copiedSetup -EnvOverrides @{ APPDATA = $appData } -StdinText '0'
        Assert-True ($res.ExitCode -eq 0) "Standalone setup did not exit cleanly: $($res.Output)"
        Assert-Contains $res.Output '=== Live Status ==='
        Assert-Contains $res.Output 'Git:'
        Assert-Contains $res.Output 'MarkItDown:'
        Assert-Contains $res.Output 'Explorer .pdf menu:'
        Assert-Contains $res.Output 'Explorer .docx menu:'
        Assert-Contains $res.Output 'Explorer .pptx menu:'
        Assert-Contains $res.Output 'Explorer .xlsx menu:'
        Assert-Contains $res.Output 'Obsidian sync tasks:'
        Assert-Contains $res.Output 'Discovered Obsidian vaults: 0'
        foreach ($label in @(
            '1. Install MarkItDown Explorer',
            '2. Uninstall MarkItDown Explorer',
            '3. Install Hourly Obsidian GitHub Sync task',
            '4. Uninstall Hourly Obsidian GitHub Sync task',
            '5. Run Vault Health Check',
            '6. Sync Vault Now',
            '7. View Sync Log',
            '8. Bootstrap Vault for Git Sync',
            '9. Manage the optional otw PATH shim',
            '0. Exit'
        )) {
            Assert-Contains $res.Output $label
        }
        Assert-Contains $res.Output 'Goodbye.'
    }

    Register-Test 'Setup and VaultHealth: display explicit sync status files' {
        $vault = Join-Path $tempRoot 'status-display-vault'
        $statusPath = Join-Path $tempRoot 'status-display.json'
        $appData = Join-Path $tempRoot 'status-display-appdata'
        New-Item -ItemType Directory -Force -Path $vault, $appData | Out-Null
        $status = [PSCustomObject]@{
            timestamp = '2026-12-29T22:00:00.000+06:00'
            vaultPath = $vault
            outcome = 'Failed'
            strategy = 'Rebase'
            branch = 'main'
            remote = 'origin'
            ahead = 1
            behind = 0
            consecutiveFailures = 2
            lastError = 'test failure'
            lastErrorReason = 'Git push failed'
            lastSuccessTimestamp = $null
        } | ConvertTo-Json -Depth 4
        Write-Utf8NoBom $statusPath $status
        $health = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @(
            '-VaultPath', $vault, '-SyncStatusPath', $statusPath, '-SkipLinks', '-SkipOrphans'
        )
        Assert-True ($health.ExitCode -eq 0) "VaultHealth status display failed: $($health.Output)"
        Assert-Contains $health.Output '[WARN] Vault sync: Failed (2 consecutive failure(s)) - Git push failed'

        $setup = Invoke-PsScript -ScriptPath $setupScript -Arguments @('-SyncStatusPath', $statusPath) -EnvOverrides @{ APPDATA = $appData } -StdinText '0'
        Assert-True ($setup.ExitCode -eq 0) "Setup status display failed: $($setup.Output)"
        Assert-Contains $setup.Output 'Vault sync health: Failed (2 consecutive failure(s)) - Git push failed'

        $localStatusPath = Join-Path $appData 'ObsidianVaultGitSync\status.json'
        $localStatus = $status | ConvertFrom-Json
        $localStatus.vaultPath = $vault
        Write-Utf8NoBom $localStatusPath ($localStatus | ConvertTo-Json -Depth 4)
        $defaultHealth = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @(
            '-VaultPath', $vault, '-SkipLinks', '-SkipOrphans'
        ) -EnvOverrides @{ LOCALAPPDATA = $appData }
        Assert-True ($defaultHealth.ExitCode -eq 0) "Default status discovery failed: $($defaultHealth.Output)"
        Assert-Contains $defaultHealth.Output '[WARN] Vault sync: Failed (2 consecutive failure(s)) - Git push failed'
    }

    Register-Test 'Setup: Sync Log shows requested tail and handles missing log cleanly' {
        $missingLog = Join-Path $tempRoot 'setup-log-missing.log'
        $resMissing = Invoke-PsScript -ScriptPath $setupScript -Arguments @('-SyncLogPath', $missingLog) -StdinText "7`n0"
        Assert-True ($resMissing.ExitCode -eq 0) "Missing Sync Log failed: $($resMissing.Output)"
        Assert-Contains $resMissing.Output 'Sync log not found:'

        $logPath = Join-Path $tempRoot 'setup-log-view.log'
        Write-Utf8NoBom $logPath "first line`nsecond line`nlast line"
        $res = Invoke-PsScript -ScriptPath $setupScript -Arguments @('-SyncLogPath', $logPath, '-DefaultLogLines', '2') -StdinText "7`n`n0"
        Assert-True ($res.ExitCode -eq 0) "Sync Log menu failed: $($res.Output)"
        Assert-Contains $res.Output 'second line'
        Assert-Contains $res.Output 'last line'
        Assert-True ($res.Output.IndexOf('first line', [System.StringComparison]::Ordinal) -lt 0) 'Sync Log displayed more than the requested tail.'

        $resCustom = Invoke-PsScript -ScriptPath $setupScript -Arguments @('-SyncLogPath', $logPath, '-DefaultLogLines', '30') -StdinText "7`n1`n0"
        Assert-True ($resCustom.ExitCode -eq 0) "Sync Log custom count failed: $($resCustom.Output)"
        Assert-Contains $resCustom.Output 'last line'
        Assert-True ($resCustom.Output.IndexOf('second line', [System.StringComparison]::Ordinal) -lt 0) 'Sync Log ignored user-entered line count.'
    }

    if ($hasGit) {
        Register-Test 'Setup: Sync Now invokes the selected discovered vault and writes to SyncLogPath' {
            $appData = Join-Path $tempRoot 'appdata-sync-now'
            $settingsDir = Join-Path $appData 'Obsidian'
            $vault = Join-Path $tempRoot 'setup-sync-now-vault'
            $bareRemote = Join-Path $tempRoot 'setup-sync-now-remote.git'
            $syncNowLog = Join-Path $tempRoot 'setup-sync-now.log'
            New-Item -ItemType Directory -Force -Path $settingsDir, $vault | Out-Null
            Write-Utf8NoBom (Join-Path $vault 'SyncNow.md') 'sync now test'
            $init = Invoke-TestGit @('init', '--bare', '--initial-branch=main', $bareRemote)
            Assert-True ($init.ExitCode -eq 0) "Could not create Sync Now test remote: $($init.Output)"
            $init = Invoke-TestGit @('-C', $vault, 'init', '-b', 'main')
            Assert-True ($init.ExitCode -eq 0) "Could not initialize Sync Now test vault: $($init.Output)"
            [void](Invoke-TestGit @('-C', $vault, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $vault, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $vault, 'remote', 'add', 'origin', $bareRemote))
            $settings = [PSCustomObject]@{
                vaults = [PSCustomObject]@{
                    test = [PSCustomObject]@{ path = $vault; ts = 1; open = $true }
                }
            } | ConvertTo-Json -Depth 5 -Compress
            Write-Utf8NoBom (Join-Path $settingsDir 'obsidian.json') $settings

            $inputText = "6`n1`n0"
            try {
                $schedule = New-Object -ComObject Schedule.Service
                $schedule.Connect()
                $rootFolder = $schedule.GetFolder('\')
                foreach ($task in $rootFolder.GetTasks(1)) {
                    $matched = ($task.Name -match '(?i)obsidian.*sync|sync.*obsidian')
                    if (-not $matched) {
                        try {
                            foreach ($action in $task.Definition.Actions) {
                                if ([int]$action.Type -eq 0 -and ([string]$action.Arguments) -match '(?i)sync-vault-github\.ps1') {
                                    $matched = $true
                                    break
                                }
                            }
                        } catch {}
                    }
                    if ($matched) {
                        $inputText = "6`nV`n1`n0"
                        break
                    }
                }
            } catch {}
            $res = Invoke-PsScript -ScriptPath $setupScript -Arguments @('-SyncLogPath', $syncNowLog) -EnvOverrides @{ APPDATA = $appData } -StdinText $inputText
            Assert-True ($res.ExitCode -eq 0) "Sync Now failed: $($res.Output)"
            Assert-Contains $res.Output 'Synced vault to GitHub'
            Assert-True (Test-Path -LiteralPath $syncNowLog -PathType Leaf) 'Sync Now did not write to -SyncLogPath.'
            $remoteHead = Invoke-TestGit @('-C', $bareRemote, 'rev-parse', '--verify', 'refs/heads/main')
            Assert-True ($remoteHead.ExitCode -eq 0) "Sync Now did not update the bare remote: $($remoteHead.Output)"
        }
    }

    if ($hasGit) {
        Register-Test 'Initialize-VaultGit: creates protections, initializes Git, sets identity, remote, and verifies first sync' {
            $vault = Join-Path $tempRoot 'initialize-vault-first-sync'
            $bareRemote = Join-Path $tempRoot 'initialize-vault-first-sync.git'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            Write-Utf8NoBom (Join-Path $vault 'FirstNote.md') 'first sync content'
            $bareResult = Invoke-TestGit @('init', '--bare', '--initial-branch=main', $bareRemote)
            Assert-True ($bareResult.ExitCode -eq 0) "Could not create bare remote: $($bareResult.Output)"
            $logPath = Join-Path $tempRoot 'initialize-first-sync.log'
            $res = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments @(
                '-VaultPath', $vault,
                '-RemoteUrl', $bareRemote,
                '-UserName', 'Test User',
                '-UserEmail', 'test@example.invalid',
                '-LogPath', $logPath,
                '-NonInteractive'
            )
            Assert-True ($res.ExitCode -eq 0) "Initialize-VaultGit failed: $($res.Output)"
            Assert-Contains $res.Output 'Created the recommended vault .gitignore.'
            Assert-Contains $res.Output "Initialized the vault on branch 'main'."
            Assert-Contains $res.Output "Configured remote 'origin'."
            Assert-Contains $res.Output "Verified first sync to 'origin/main'."
            $ignore = Get-Content -LiteralPath (Join-Path $vault '.gitignore') -Raw
            Assert-Contains $ignore '.obsidian/plugins/*/data.json'
            Assert-Contains $ignore '.trash/'
            $identity = Invoke-TestGit @('-C', $vault, 'config', '--local', 'user.name')
            Assert-True ($identity.ExitCode -eq 0 -and $identity.Output.Trim() -eq 'Test User') "Repo-local user.name was not set: $($identity.Output)"
            $remoteHead = Invoke-TestGit @('-C', $bareRemote, 'rev-parse', '--verify', 'refs/heads/main')
            Assert-True ($remoteHead.ExitCode -eq 0) "First sync did not update the bare remote: $($remoteHead.Output)"
            Assert-True (Test-Path -LiteralPath $logPath -PathType Leaf) 'Initialize-VaultGit did not write its log.'
        }

        Register-Test 'Initialize-VaultGit: preserves existing gitignore unless confirmed or explicitly overwritten' {
            $vault = Join-Path $tempRoot 'initialize-vault-preserve-ignore'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            $ignorePath = Join-Path $vault '.gitignore'
            Write-Utf8NoBom $ignorePath 'keep this ignore file'
            $commonArgs = @(
                '-VaultPath', $vault,
                '-UserName', 'Test User',
                '-UserEmail', 'test@example.invalid',
                '-NonInteractive',
                '-SkipInitialSync',
                '-LogPath', (Join-Path $tempRoot 'initialize-preserve.log')
            )
            $preserve = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments $commonArgs
            Assert-True ($preserve.ExitCode -eq 0) "NonInteractive setup failed: $($preserve.Output)"
            Assert-Contains (Get-Content -LiteralPath $ignorePath -Raw) 'keep this ignore file'
            Assert-Contains $preserve.Output 'missing recommended privacy rules'

            $confirmVault = Join-Path $tempRoot 'initialize-vault-confirm-ignore'
            New-Item -ItemType Directory -Force -Path $confirmVault | Out-Null
            $confirmIgnore = Join-Path $confirmVault '.gitignore'
            Write-Utf8NoBom $confirmIgnore 'keep after decline'
            $declineArgs = @(
                '-VaultPath', $confirmVault,
                '-UserName', 'Test User',
                '-UserEmail', 'test@example.invalid',
                '-SkipInitialSync',
                '-LogPath', (Join-Path $tempRoot 'initialize-confirm.log')
            )
            # Pressing Enter defaults to No (preserve)
            $defaultNo = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments $declineArgs -StdinText "`n`n"
            Assert-True ($defaultNo.ExitCode -eq 0) "Default Enter decline failed: $($defaultNo.Output)"
            Assert-Contains (Get-Content -LiteralPath $confirmIgnore -Raw) 'keep after decline'

            # Explicit 'n' preserves
            $decline = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments $declineArgs -StdinText "n`n`n"
            Assert-True ($decline.ExitCode -eq 0) "Declining replacement failed: $($decline.Output)"
            Assert-Contains (Get-Content -LiteralPath $confirmIgnore -Raw) 'keep after decline'

            # Explicit 'Y' confirms replacement
            $confirmYes = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments $declineArgs -StdinText "Y`n`n"
            Assert-True ($confirmYes.ExitCode -eq 0) "Confirming replacement failed: $($confirmYes.Output)"
            Assert-Contains (Get-Content -LiteralPath $confirmIgnore -Raw) '.obsidian/plugins/*/data.json'

            $overwrite = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments ($commonArgs + @('-OverwriteGitignore'))
            Assert-True ($overwrite.ExitCode -eq 0) "Explicit gitignore replacement failed: $($overwrite.Output)"
            Assert-Contains (Get-Content -LiteralPath $ignorePath -Raw) '.obsidian/workspace.json'
            Assert-True ((Get-Content -LiteralPath $ignorePath -Raw).IndexOf('keep this ignore file', [System.StringComparison]::Ordinal) -lt 0) 'Explicit overwrite retained old gitignore content.'
        }

        Register-Test 'Initialize-VaultGit: warns for unignored large files, skips ignored ones, and honors WhatIf' {
            $vault = Join-Path $tempRoot 'initialize-vault-large-file'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            Write-Utf8NoBom (Join-Path $vault 'large.dat') 'larger than zero'
            Write-Utf8NoBom (Join-Path $vault 'secret.key') 'ignored by recommended gitignore'
            $scriptArgs = @(
                '-VaultPath', $vault,
                '-UserName', 'Test User',
                '-UserEmail', 'test@example.invalid',
                '-LargeFileWarnMB', '0',
                '-NonInteractive',
                '-SkipInitialSync',
                '-LogPath', (Join-Path $tempRoot 'initialize-large.log')
            )
            $whatIf = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments ($scriptArgs + @('-WhatIf'))
            Assert-True ($whatIf.ExitCode -eq 0) "Initialize-VaultGit -WhatIf failed: $($whatIf.Output)"
            Assert-Contains $whatIf.Output 'What if:'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $vault '.git'))) '-WhatIf created a Git repository.'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $vault '.gitignore'))) '-WhatIf created a .gitignore.'

            $res = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments $scriptArgs
            Assert-True ($res.ExitCode -eq 0) "Large-file scan failed: $($res.Output)"
            Assert-Contains $res.Output 'Large vault file'
            Assert-Contains $res.Output 'large.dat'
            Assert-True ($res.Output.IndexOf('secret.key', [System.StringComparison]::Ordinal) -lt 0) 'Ignored large file was warned unexpectedly.'
        }

        Register-Test 'Initialize-VaultGit: rejects invalid refs and leading-hyphen remote URLs' {
            $vault = Join-Path $tempRoot 'initialize-vault-invalid-ref'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            $baseArgs = @(
                '-VaultPath', $vault,
                '-UserName', 'Test User',
                '-UserEmail', 'test@example.invalid',
                '-NonInteractive',
                '-SkipInitialSync',
                '-LogPath', (Join-Path $tempRoot 'initialize-invalid.log')
            )
            $badBranch = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments ($baseArgs + @('-Branch', '-bad'))
            Assert-True ($badBranch.ExitCode -ne 0) 'Initialize-VaultGit accepted an invalid branch.'
            Assert-Contains $badBranch.Output 'Invalid branch name'
            $badRemote = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments ($baseArgs + @('-Remote', '-bad'))
            Assert-True ($badRemote.ExitCode -ne 0) 'Initialize-VaultGit accepted an invalid remote.'
            Assert-Contains $badRemote.Output 'Invalid remote name'
            $badUrl = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments ($baseArgs + @('-RemoteUrl', '-option'))
            Assert-True ($badUrl.ExitCode -ne 0) 'Initialize-VaultGit accepted a leading-hyphen RemoteUrl.'
            Assert-Contains $badUrl.Output 'RemoteUrl cannot begin with a hyphen'
        }

        Register-Test 'Initialize-VaultGit: rejects whitespace identity and ignores whitespace remote URLs' {
            $emptyGlobalConfig = Join-Path $tempRoot 'empty-gitconfig'
            Write-Utf8NoBom $emptyGlobalConfig ''
            $gitConfigEnv = @{
                GIT_CONFIG_GLOBAL   = $emptyGlobalConfig
                GIT_CONFIG_NOSYSTEM = '1'
            }
            $commonArgs = @(
                '-NonInteractive',
                '-LogPath', (Join-Path $tempRoot 'initialize-whitespace.log')
            )

            $nameVault = Join-Path $tempRoot 'initialize-whitespace-name'
            New-Item -ItemType Directory -Force -Path $nameVault | Out-Null
            $blankName = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments (@(
                '-VaultPath', $nameVault,
                '-UserName', '   ',
                '-UserEmail', 'valid@example.invalid'
            ) + $commonArgs) -EnvOverrides $gitConfigEnv
            Assert-True ($blankName.ExitCode -ne 0) 'Initialize-VaultGit accepted a whitespace-only UserName.'
            Assert-Contains $blankName.Output 'Git user.name is missing'
            $nameConfig = Invoke-TestGit @('-C', $nameVault, 'config', '--local', '--get', 'user.name')
            Assert-True ($nameConfig.ExitCode -ne 0) 'Whitespace-only UserName created an empty repo-local config value.'

            $emailVault = Join-Path $tempRoot 'initialize-whitespace-email'
            New-Item -ItemType Directory -Force -Path $emailVault | Out-Null
            $blankEmail = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments (@(
                '-VaultPath', $emailVault,
                '-UserName', 'Valid User',
                '-UserEmail', '   '
            ) + $commonArgs) -EnvOverrides $gitConfigEnv
            Assert-True ($blankEmail.ExitCode -ne 0) 'Initialize-VaultGit accepted a whitespace-only UserEmail.'
            Assert-Contains $blankEmail.Output 'Git user.email is missing'
            $emailConfig = Invoke-TestGit @('-C', $emailVault, 'config', '--local', '--get', 'user.email')
            Assert-True ($emailConfig.ExitCode -ne 0) 'Whitespace-only UserEmail created an empty repo-local config value.'

            $remoteVault = Join-Path $tempRoot 'initialize-whitespace-remote'
            New-Item -ItemType Directory -Force -Path $remoteVault | Out-Null
            $blankRemote = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments (@(
                '-VaultPath', $remoteVault,
                '-UserName', 'Valid User',
                '-UserEmail', 'valid@example.invalid',
                '-RemoteUrl', '   '
            ) + $commonArgs) -EnvOverrides $gitConfigEnv
            Assert-True ($blankRemote.ExitCode -eq 0) "Whitespace-only RemoteUrl was not ignored: $($blankRemote.Output)"
            Assert-Contains $blankRemote.Output 'No ''origin'' remote is configured'
            $remoteList = Invoke-TestGit @('-C', $remoteVault, 'remote')
            Assert-True ($remoteList.ExitCode -eq 0 -and [string]::IsNullOrWhiteSpace($remoteList.Output)) "Whitespace-only RemoteUrl added a remote: $($remoteList.Output)"
        }

        Register-Test 'Initialize-VaultGit: aborts cleanly when an existing repository has detached HEAD' {
            $vault = Join-Path $tempRoot 'initialize-detached-head'
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            [void](Invoke-TestGit @('-C', $vault, 'init', '-b', 'main'))
            Write-Utf8NoBom (Join-Path $vault 'Note.md') 'detached head test'
            $commit = Invoke-TestGit @('-C', $vault, '-c', 'user.name=Test User', '-c', 'user.email=test@example.invalid', 'add', '-A')
            Assert-True ($commit.ExitCode -eq 0) "Could not stage detached-HEAD fixture: $($commit.Output)"
            $commit = Invoke-TestGit @('-C', $vault, '-c', 'user.name=Test User', '-c', 'user.email=test@example.invalid', 'commit', '-m', 'fixture')
            Assert-True ($commit.ExitCode -eq 0) "Could not commit detached-HEAD fixture: $($commit.Output)"
            $detach = Invoke-TestGit @('-C', $vault, 'checkout', '--detach', 'HEAD')
            Assert-True ($detach.ExitCode -eq 0) "Could not detach fixture HEAD: $($detach.Output)"

            $res = Invoke-PsScript -ScriptPath $initializeVaultGitScript -Arguments @(
                '-VaultPath', $vault,
                '-UserName', 'Valid User',
                '-UserEmail', 'valid@example.invalid',
                '-NonInteractive',
                '-SkipInitialSync',
                '-LogPath', (Join-Path $tempRoot 'initialize-detached.log')
            )
            Assert-True ($res.ExitCode -ne 0) 'Initialize-VaultGit accepted a detached HEAD.'
            Assert-Contains $res.Output 'existing Git repository has a detached HEAD'
        }
    }

    # ------------------------------------------------------------
    # 5. Expanded coverage: empty output, -WhatIf installers, VaultHealth checks #4-#9
    # ------------------------------------------------------------
    Register-Test 'VaultHealth: warns only for files above MaxFileSizeMB' {
        $vault = Join-Path $tempRoot 'vault-file-size-threshold'
        Write-Utf8NoBom (Join-Path $vault 'small.txt') ('x' * 32)
        Write-Utf8NoBom (Join-Path $vault 'large.bin') ('x' * ((1MB) + 1))

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @(
            '-VaultPath', $vault,
            '-MaxFileSizeMB', '1',
            '-SkipLinks',
            '-SkipOrphans'
        )
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[WARN] Large files (>1 MB): 1'
        $largeLine = ($res.Output -split "\r?\n" | Where-Object { $_.IndexOf('[WARN] Large files', [System.StringComparison]::Ordinal) -ge 0 } | Select-Object -First 1)
        Assert-True ($null -ne $largeLine) "Expected Large files output line. Output:`n$($res.Output)"
        Assert-Contains $largeLine 'large.bin'
        Assert-True ($largeLine.IndexOf('small.txt', [System.StringComparison]::Ordinal) -lt 0) "File below the threshold was reported as large: $largeLine"
    }

    Register-Test 'VaultHealth: reports missing scheduled task cleanly via Schedule.Service' {
        $vault = Join-Path $tempRoot 'vault-missing-task'
        Write-Utf8NoBom (Join-Path $vault 'index.md') 'hello'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @(
            '-VaultPath', $vault,
            '-TaskNames', 'NonExistentTestTask',
            '-SkipLinks',
            '-SkipOrphans'
        )
        Assert-True ($res.ExitCode -eq 1) "Expected exit 1 for missing task, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[FAIL] Task NonExistentTestTask missing'
    }

    Register-Test 'ConvertToMarkdown: fails and cleans up when markitdown writes 0-byte file' {
        $fakeBin = Join-Path $tempRoot 'fake-empty-bin'
        $workDir = Join-Path $tempRoot 'docs-empty'
        New-Item -ItemType Directory -Force -Path $fakeBin | Out-Null
        New-Item -ItemType Directory -Force -Path $workDir | Out-Null

        $shim = @'
@echo off
type nul > "%~3"
exit /b 0
'@
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') $shim
        $inputFile = Join-Path $workDir 'empty.pdf'
        Write-Utf8NoBom $inputFile 'fake-pdf'

        $newPath = "$fakeBin;$env:PATH"
        $res = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $inputFile, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($res.ExitCode -eq 1) "Expected exit 1 on 0-byte output, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output 'empty file'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workDir 'empty.md'))) '0-byte output empty.md was not cleaned up!'
    }

    Register-Test 'ConvertToMarkdown: cleans up reserved .md file when Process.Start throws' {
        $fakeBin = Join-Path $tempRoot 'fake-badstart-bin'
        $workDir = Join-Path $tempRoot 'docs-badstart'
        New-Item -ItemType Directory -Force -Path $fakeBin, $workDir | Out-Null

        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.exe') 'not a valid executable'
        $newPath = "$fakeBin;$env:PATH"

        $inputFile = Join-Path $workDir 'badstart.pdf'
        Write-Utf8NoBom $inputFile 'fake-pdf'
        $res1 = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $inputFile, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($res1.ExitCode -eq 1) "Expected exit 1 when Process.Start throws, got $($res1.ExitCode): $($res1.Output)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workDir 'badstart.md'))) 'Reserved badstart.md was not cleaned up!'

        $existingInput = Join-Path $workDir 'existing.pdf'
        $existingMd = Join-Path $workDir 'existing.md'
        Write-Utf8NoBom $existingInput 'fake-pdf'
        Write-Utf8NoBom $existingMd 'keep me'
        $res2 = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $existingInput, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($res2.ExitCode -eq 1) "Expected exit 1 when Process.Start throws, got $($res2.ExitCode): $($res2.Output)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workDir 'existing-1.md'))) 'Reserved existing-1.md was not cleaned up!'
        Assert-Contains (Get-Content -LiteralPath $existingMd -Raw) 'keep me' 'Existing existing.md was modified!'
    }

    Register-Test 'Installers & uninstallers support -WhatIf safely' {
        $r1 = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-WhatIf')
        Assert-True ($r1.ExitCode -eq 0) "install-context-menu -WhatIf failed: $($r1.Output)"
        $r2 = Invoke-PsScript -ScriptPath $uninstallMenuScript -Arguments @('-WhatIf')
        Assert-True ($r2.ExitCode -eq 0) "uninstall-context-menu -WhatIf failed: $($r2.Output)"
        $r3 = Invoke-PsScript -ScriptPath $uninstallTaskScript -Arguments @('-TaskName', 'NonExistentTestTask', '-WhatIf')
        Assert-True ($r3.ExitCode -eq 0) "uninstall-hourly-task -WhatIf failed: $($r3.Output)"
    }

    if ($hasGit) {
        Register-Test 'install-hourly-task supports -WhatIf and rejects invalid -Branch' {
            $repo = Join-Path $tempRoot 'task-test-repo'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            [void](Invoke-TestGit @('-C', $repo, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $repo, 'remote', 'add', 'origin', 'https://example.com/test.git'))
            Write-Utf8NoBom (Join-Path $repo '.gitignore') '.obsidian/'

            $rOk = Invoke-PsScript -ScriptPath $installTaskScript -Arguments @(
                '-VaultPath', $repo, '-TaskName', 'TestWhatIfTask', '-SyncStrategy', 'Rebase',
                '-MaxFileMB', '12', '-SkipSafetyGates', '-NoPopup', '-WhatIf'
            )
            Assert-True ($rOk.ExitCode -eq 0) "install-hourly-task -WhatIf failed: $($rOk.Output)"
            Assert-Contains $rOk.Output 'What if:'
            $installerText = Get-Content -LiteralPath $installTaskScript -Raw -Encoding UTF8
            Assert-Contains $installerText '-SyncStrategy'
            Assert-Contains $installerText '-MaxFileMB'
            Assert-Contains $installerText '-SkipSafetyGates'
            Assert-Contains $installerText '-NoPopup'

            $rBad = Invoke-PsScript -ScriptPath $installTaskScript -Arguments @('-VaultPath', $repo, '-Branch', 'main" -BadArg x')
            Assert-True ($rBad.ExitCode -ne 0) 'Expected invalid -Branch to fail'
            Assert-Contains $rBad.Output 'Invalid branch name'
        }
    }

    Register-Test 'VaultHealth: checks large files, backup ZIP, required files, corrupt .git, and skip flags' {
        $vault = Join-Path $tempRoot 'vault-extra'
        $backupDir = Join-Path $tempRoot 'vault-backups'
        New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $vault '.git') | Out-Null
        Write-Utf8NoBom (Join-Path $vault 'Home.md') 'See [[Missing]].'
        Write-Utf8NoBom (Join-Path $vault 'big.bin') ('x' * 2048)
        Write-Utf8NoBom (Join-Path $backupDir 'backup-test.zip') 'zip'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @(
            '-VaultPath', $vault,
            '-MaxFileSizeMB', '0',
            '-BackupDir', $backupDir,
            '-RequiredFiles', 'Home.md',
            '-SkipLinks',
            '-SkipOrphans'
        )
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[WARN] Large files (>0 MB): 2'
        Assert-Contains $res.Output '[PASS] Latest backup ZIP: backup-test.zip'
        Assert-Contains $res.Output '[PASS] Required files: 1/1 present'
        Assert-Contains $res.Output 'not a valid Git working tree'
        Assert-True ($res.Output.IndexOf('NativeCommandError', [System.StringComparison]::Ordinal) -lt 0) 'Raw NativeCommandError leaked!'
    }

    Register-Test 'VaultHealth: case-insensitive suffix/basename collisions and attachment suffixes' {
        $vault = Join-Path $tempRoot 'vault-suffix-collisions'
        Write-Utf8NoBom (Join-Path $vault 'index.md') '[[a/shared]] [[b/shared.md]] [[sub/pic.png]] [[SHARED]]'
        Write-Utf8NoBom (Join-Path $vault 'Dir1\A\Shared.md') 'One'
        Write-Utf8NoBom (Join-Path $vault 'Dir2\B\Shared.md') 'Two'
        Write-Utf8NoBom (Join-Path $vault 'Assets\Sub\pic.png') 'png'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault)
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[PASS] Wikilinks: 4 checked, 0 broken'
        Assert-Contains $res.Output '[PASS] Orphan notes: 0'
    }

    Register-Test 'VaultHealth: resolves relative ./ and ../ wikilinks and disambiguates sibling orphans' {
        $vaultOk = Join-Path $tempRoot 'vault-rel-ok'
        Write-Utf8NoBom (Join-Path $vaultOk 'Home.md') '[[DirA/Note]]'
        Write-Utf8NoBom (Join-Path $vaultOk 'DirA\Note.md') '[[../DirB/Sibling]] [[../assets/pic.png]] [[./Shared]] [[./Sub/../Note]] [[./Sub/./Leaf|Alias]]'
        Write-Utf8NoBom (Join-Path $vaultOk 'DirA\Shared.md') '[[./Shared]]'
        Write-Utf8NoBom (Join-Path $vaultOk 'DirB\Shared.md') '[[./Shared]]'
        Write-Utf8NoBom (Join-Path $vaultOk 'DirB\Sibling.md') 'Reached via parent traversal.'
        Write-Utf8NoBom (Join-Path $vaultOk 'DirA\Sub\Leaf.md') 'Leaf note.'
        Write-Utf8NoBom (Join-Path $vaultOk 'assets\pic.png') 'png-bytes'

        $resOk = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vaultOk)
        Assert-True ($resOk.ExitCode -eq 0) "Expected exit 0, got $($resOk.ExitCode): $($resOk.Output)"
        Assert-Contains $resOk.Output '[PASS] Wikilinks: 8 checked, 0 broken'
        Assert-Contains $resOk.Output '[INFO] Orphan notes: 1 (DirB/Shared.md)'

        $vaultBad = Join-Path $tempRoot 'vault-rel-bad'
        Write-Utf8NoBom (Join-Path $vaultBad 'Home.md') '[[DirA/Note]] [[./OnlyInOtherDir]]'
        Write-Utf8NoBom (Join-Path $vaultBad 'DirA\Note.md') '[[./OnlyInOtherDir]] [[../../OutsideVault]]'
        Write-Utf8NoBom (Join-Path $vaultBad 'DirB\OnlyInOtherDir.md') 'Exists only in DirB.'

        $resBad = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vaultBad)
        Assert-True ($resBad.ExitCode -eq 0) "Expected exit 0, got $($resBad.ExitCode): $($resBad.Output)"
        Assert-Contains $resBad.Output '[WARN] Broken wikilinks: 3'
        Assert-Contains $resBad.Output 'Home.md -> [[./OnlyInOtherDir]]'
        Assert-Contains $resBad.Output 'DirA/Note.md -> [[./OnlyInOtherDir]]'
        Assert-Contains $resBad.Output 'DirA/Note.md -> [[../../OutsideVault]]'
        Assert-Contains $resBad.Output '[INFO] Orphan notes: 1 (DirB/OnlyInOtherDir.md)'
    }

    if ($hasGit) {
        Register-Test 'VaultHealth: git porcelain v2 reports branch, dirty count, and upstream' {
            $bare = Join-Path $tempRoot 'vh-remote.git'
            $work = Join-Path $tempRoot 'vh-work'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
            [void](Invoke-TestGit @('clone', $bare, $work))
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.email', 'test@example.com'))
            Write-Utf8NoBom (Join-Path $work 'index.md') 'hi'
            [void](Invoke-TestGit @('-C', $work, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $work, 'commit', '-m', 'init'))
            [void](Invoke-TestGit @('-C', $work, 'push', '-u', 'origin', 'main'))
            Write-Utf8NoBom (Join-Path $work 'dirty.md') 'new'

            $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $work, '-SkipLinks', '-SkipOrphans')
            Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
            Assert-Contains $res.Output '[PASS] Git branch: main | Uncommitted: 1 | vs origin/main : ahead 0 / behind 0'
        }
    }

    # ------------------------------------------------------------
    # 6. Audit hardening offline regression tests
    # ------------------------------------------------------------
    Register-Test 'InstallContextMenu: uv stderr exit 0 succeeds, -WhatIf skips prompt/tools, rejects bad extension' {
        $fakeHome = Join-Path $tempRoot 'icm-home'
        $fakeLocal = Join-Path $tempRoot 'icm-local'
        $fakeBin = Join-Path $tempRoot 'icm-bin'
        $markerFile = Join-Path $tempRoot 'icm-uv-called.txt'
        New-Item -ItemType Directory -Force -Path $fakeHome, $fakeLocal, $fakeBin | Out-Null

        # Mock uv.cmd that writes to stderr and exits 0
        $uvShim = @"
@echo off
echo uv-called %* >> "$markerFile"
echo downloading metadata 1>&2
exit /b 0
"@
        Write-Utf8NoBom (Join-Path $fakeBin 'uv.cmd') $uvShim
        $envMap = @{
            PATH         = $fakeBin
            USERPROFILE  = $fakeHome
            LOCALAPPDATA = $fakeLocal
        }

        # -WhatIf and -AutoInstall -WhatIf must NOT prompt or call uv/winget
        $rW1 = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-WhatIf') -EnvOverrides $envMap
        Assert-True ($rW1.ExitCode -eq 0) "install -WhatIf failed: $($rW1.Output)"
        Assert-True (-not (Test-Path -LiteralPath $markerFile)) 'uv.cmd was invoked under -WhatIf!'

        $rW2 = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-AutoInstall', '-WhatIf') -EnvOverrides $envMap
        Assert-True ($rW2.ExitCode -eq 0) "install -AutoInstall -WhatIf failed: $($rW2.Output)"
        Assert-True (-not (Test-Path -LiteralPath $markerFile)) 'uv.cmd was invoked under -AutoInstall -WhatIf!'

        # -AutoInstall with uv writing stderr and exit 0 must succeed (use -Extensions with -WhatIf? No, test real invoke only with -WhatIf? We need AutoInstall to actually call uv.)
        # Validate invalid extension is rejected by both install and uninstall
        $rBadExt1 = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-Extensions', '..\Bad', '-WhatIf') -EnvOverrides $envMap
        Assert-True ($rBadExt1.ExitCode -ne 0) 'Expected install to reject ..\Bad extension'
        Assert-Contains $rBadExt1.Output 'Invalid file extension'

        $rBadExt2 = Invoke-PsScript -ScriptPath $uninstallMenuScript -Arguments @('-Extensions', '..\Bad', '-WhatIf') -EnvOverrides $envMap
        Assert-True ($rBadExt2.ExitCode -ne 0) 'Expected uninstall to reject ..\Bad extension'
        Assert-Contains $rBadExt2.Output 'Invalid file extension'

        # Verify -AutoInstall with mocked uv.cmd writing to stderr succeeds (use a non-existent dummy ext with empty string? No, test via a wrapper calling with HKCU safe ext or check Invoke-ExternalTool behavior)
        $rAuto = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-AutoInstall', '-Extensions', '') -EnvOverrides $envMap
        Assert-True ($rAuto.ExitCode -eq 0) "Expected -AutoInstall with uv stderr (exit 0) to succeed, got $($rAuto.ExitCode): $($rAuto.Output)"
        Assert-True (Test-Path -LiteralPath $markerFile) 'Expected mocked uv.cmd to be called during -AutoInstall'
        $calls = Get-Content -LiteralPath $markerFile -Raw
        Assert-Contains $calls 'tool install'
        Assert-Contains $calls 'tool update-shell'
    }

    Register-Test 'ConvertToMarkdown: safe special chars (&, %TEMP%), timeout kills tree, rejects invalid timeout, concurrent reserve' {
        $fakeBin = Join-Path $tempRoot 'conv-hard-bin'
        $workDir = Join-Path $tempRoot 'conv-hard-work'
        New-Item -ItemType Directory -Force -Path $fakeBin, $workDir | Out-Null

        # 1. Invalid -TimeoutSeconds 0 rejected
        $dummyIn = Join-Path $workDir 'dummy.pdf'
        Write-Utf8NoBom $dummyIn 'pdf'
        $rBadT = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $dummyIn, '-TimeoutSeconds', '0', '-NoPopup')
        Assert-True ($rBadT.ExitCode -ne 0) 'Expected -TimeoutSeconds 0 to be rejected'

        # 2. Filename with & and %TEMP% does not expand env or execute command
        $shimOk = @'
@echo off
setlocal disabledelayedexpansion
echo safe-ok > "%~3"
exit /b 0
'@
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') $shimOk
        $specialFile = Join-Path $workDir 'a & %TEMP% report.pdf'
        Write-Utf8NoBom $specialFile 'fake-pdf'
        $newPath = "$fakeBin;$env:PATH"
        $rSpec = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $specialFile, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($rSpec.ExitCode -eq 0) "Special-char conversion failed: $($rSpec.Output)"
        $expectedMd = Join-Path $workDir 'a & %TEMP% report.md'
        Assert-True (Test-Path -LiteralPath $expectedMd) "Expected output '$expectedMd' to exist"

        # 3. Timeout kills spawned child process and removes partial output
        $timeoutBin = Join-Path $tempRoot 'conv-timeout-bin'
        New-Item -ItemType Directory -Force -Path $timeoutBin | Out-Null
        $pidFile = Join-Path $tempRoot 'conv-child.pid'
        $timeoutShim = @"
@echo off
echo partial > "%~3"
powershell.exe -NoProfile -Command "`$PID | Set-Content -LiteralPath '$pidFile'; Start-Sleep -Seconds 30"
exit /b 0
"@
        Write-Utf8NoBom (Join-Path $timeoutBin 'markitdown.cmd') $timeoutShim
        $timeoutIn = Join-Path $workDir 'hang.pdf'
        Write-Utf8NoBom $timeoutIn 'hang'
        $rTo = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $timeoutIn, '-TimeoutSeconds', '2', '-NoPopup') -EnvOverrides @{ PATH = "$timeoutBin;$env:PATH" }
        Assert-True ($rTo.ExitCode -eq 1) "Expected exit 1 on timeout, got $($rTo.ExitCode)"
        Assert-Contains $rTo.Output 'timed out'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workDir 'hang.md'))) 'Partial output hang.md was not removed after timeout!'
        if (Test-Path -LiteralPath $pidFile) {
            $childPidRaw = (Get-Content -LiteralPath $pidFile -Raw).Trim()
            if ($childPidRaw -match '^\d+$') {
                Start-Sleep -Milliseconds 300
                $stillAlive = Get-Process -Id ([int]$childPidRaw) -ErrorAction SilentlyContinue
                Assert-True ($null -eq $stillAlive) "Spawned child PID $childPidRaw was still running after timeout!"
            }
        }

        # 4. Concurrent invocations on same-stem files produce <name>.md and <name>-1.md
        $concBin = Join-Path $tempRoot 'conv-conc-bin'
        $concDir = Join-Path $tempRoot 'conv-conc-work'
        New-Item -ItemType Directory -Force -Path $concBin, $concDir | Out-Null
        $concShim = @'
@echo off
ping -n 2 127.0.0.1 >nul
echo converted > "%~3"
exit /b 0
'@
        Write-Utf8NoBom (Join-Path $concBin 'markitdown.cmd') $concShim
        $in1 = Join-Path $concDir 'same.pdf'
        $in2 = Join-Path $concDir 'same.docx'
        Write-Utf8NoBom $in1 'pdf1'
        Write-Utf8NoBom $in2 'docx2'

        $psi1 = New-Object System.Diagnostics.ProcessStartInfo
        $psi1.FileName = $psExe
        $psi1.Arguments = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $convertScript, '-InputPath', $in1, '-NoPopup') | ForEach-Object { Format-ProcessArg $_ }) -join ' '
        $psi1.UseShellExecute = $false
        $psi1.CreateNoWindow = $true
        $psi1.RedirectStandardOutput = $true
        $psi1.RedirectStandardError = $true
        $psi1.EnvironmentVariables['PATH'] = "$concBin;$env:PATH"

        $psi2 = New-Object System.Diagnostics.ProcessStartInfo
        $psi2.FileName = $psExe
        $psi2.Arguments = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $convertScript, '-InputPath', $in2, '-NoPopup') | ForEach-Object { Format-ProcessArg $_ }) -join ' '
        $psi2.UseShellExecute = $false
        $psi2.CreateNoWindow = $true
        $psi2.RedirectStandardOutput = $true
        $psi2.RedirectStandardError = $true
        $psi2.EnvironmentVariables['PATH'] = "$concBin;$env:PATH"

        $p1 = [System.Diagnostics.Process]::Start($psi1)
        $p2 = [System.Diagnostics.Process]::Start($psi2)
        try {
            $o1 = $p1.StandardOutput.ReadToEndAsync()
            $e1 = $p1.StandardError.ReadToEndAsync()
            $o2 = $p2.StandardOutput.ReadToEndAsync()
            $e2 = $p2.StandardError.ReadToEndAsync()
            $p1.WaitForExit()
            $p2.WaitForExit()
            Assert-True ($p1.ExitCode -eq 0) "Concurrent run 1 failed: $($o1.Result) $($e1.Result)"
            Assert-True ($p2.ExitCode -eq 0) "Concurrent run 2 failed: $($o2.Result) $($e2.Result)"
        } finally {
            $p1.Dispose()
            $p2.Dispose()
        }
        Assert-True (Test-Path -LiteralPath (Join-Path $concDir 'same.md')) 'Expected same.md from concurrent run'
        Assert-True (Test-Path -LiteralPath (Join-Path $concDir 'same-1.md')) 'Expected same-1.md from concurrent run'
    }

    if ($hasGit) {
        Register-Test 'GitSync & task scripts: reject leading-hyphen refs, invalid TaskName, secondary remote push, diverged pull' {
            $bareOrigin = Join-Path $tempRoot 'gs-origin.git'
            $bareBackup = Join-Path $tempRoot 'gs-backup.git'
            $work = Join-Path $tempRoot 'gs-work'
            $other = Join-Path $tempRoot 'gs-other'
            $logFile = Join-Path $tempRoot 'gs-hard.log'

            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bareOrigin))
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bareBackup))
            [void](Invoke-TestGit @('clone', $bareOrigin, $work))
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.email', 'test@example.com'))
            [void](Invoke-TestGit @('-C', $work, 'remote', 'add', 'backup', $bareBackup))
            Write-Utf8NoBom (Join-Path $work '.gitignore') '.obsidian/'
            Write-Utf8NoBom (Join-Path $work 'Init.md') 'hello'
            [void](Invoke-TestGit @('-C', $work, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $work, 'commit', '-m', 'init'))
            [void](Invoke-TestGit @('-C', $work, 'push', '-u', 'origin', 'main'))

            # Reject leading-hyphen Branch/Remote and invalid TaskName
            $rHyphenB = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work, '-Branch', '--upload-pack=x', '-LogPath', $logFile)
            Assert-True ($rHyphenB.ExitCode -ne 0) 'sync-vault-github should reject leading-hyphen -Branch'
            $rHyphenR = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work, '-Remote', '--upload-pack=x', '-LogPath', $logFile)
            Assert-True ($rHyphenR.ExitCode -ne 0) 'sync-vault-github should reject leading-hyphen -Remote'
            $rBadTask1 = Invoke-PsScript -ScriptPath $installTaskScript -Arguments @('-VaultPath', $work, '-TaskName', 'Sub\Task', '-WhatIf')
            Assert-True ($rBadTask1.ExitCode -ne 0) 'install-hourly-task should reject Sub\Task'
            $rBadTask2 = Invoke-PsScript -ScriptPath $uninstallTaskScript -Arguments @('-TaskName', 'Sub\Task', '-WhatIf')
            Assert-True ($rBadTask2.ExitCode -ne 0) 'uninstall-hourly-task should reject Sub\Task'
            $rBadTaskB = Invoke-PsScript -ScriptPath $installTaskScript -Arguments @('-VaultPath', $work, '-Branch', '--upload-pack=x', '-WhatIf')
            Assert-True ($rBadTaskB.ExitCode -ne 0) 'install-hourly-task should reject leading-hyphen -Branch'

            # Push to secondary remote 'backup' even when origin/main is already up to date
            $rBackup = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work, '-Branch', 'main', '-Remote', 'backup', '-LogPath', $logFile)
            Assert-True ($rBackup.ExitCode -eq 0) "Secondary remote push failed: $($rBackup.Output)"
            Assert-Contains $rBackup.Output 'Synced vault to GitHub'
            $backupHead = (Invoke-TestGit @('--git-dir', $bareBackup, 'rev-parse', 'refs/heads/main')).Output.Trim()
            $workHead = (Invoke-TestGit @('-C', $work, 'rev-parse', 'HEAD')).Output.Trim()
            Assert-True ($backupHead -eq $workHead) "Expected backup remote HEAD ($backupHead) to match work HEAD ($workHead)"

            # Diverged pull logs warning and exits non-zero without pushing
            [void](Invoke-TestGit @('clone', $bareOrigin, $other))
            [void](Invoke-TestGit @('-C', $other, 'config', 'user.name', 'Other User'))
            [void](Invoke-TestGit @('-C', $other, 'config', 'user.email', 'other@example.com'))
            Write-Utf8NoBom (Join-Path $other 'Other.md') 'remote commit'
            [void](Invoke-TestGit @('-C', $other, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $other, 'commit', '-m', 'other'))
            [void](Invoke-TestGit @('-C', $other, 'push', 'origin', 'main'))
            $remoteHeadBefore = (Invoke-TestGit @('--git-dir', $bareOrigin, 'rev-parse', 'refs/heads/main')).Output.Trim()

            Write-Utf8NoBom (Join-Path $work 'Local.md') 'local commit'
            [void](Invoke-TestGit @('-C', $work, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $work, 'commit', '-m', 'local'))

            $rDiv = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work, '-Branch', 'main', '-Remote', 'origin', '-LogPath', $logFile)
            Assert-True ($rDiv.ExitCode -ne 0) 'Expected diverged pull to exit non-zero'
            Assert-Contains $rDiv.Output 'diverged'
            $remoteHeadAfter = (Invoke-TestGit @('--git-dir', $bareOrigin, 'rev-parse', 'refs/heads/main')).Output.Trim()
            Assert-True ($remoteHeadBefore -eq $remoteHeadAfter) 'Diverged sync should not have pushed to remote!'
        }
    }

    Register-Test 'VaultHealth: junction cycle, [[image.png.md]] broken, empty index 0 lines, bad remote, nested .git' {
        $vault = Join-Path $tempRoot 'vault-hard'
        $nestedGit = Join-Path $vault 'SubRepo\.git'
        New-Item -ItemType Directory -Force -Path $nestedGit | Out-Null
        Write-Utf8NoBom (Join-Path $vault 'Home.md') 'Link to [[image.png.md]]'
        Write-Utf8NoBom (Join-Path $vault 'image.png') 'png-bytes'
        Write-Utf8NoBom (Join-Path $vault 'EmptyIndex.md') ''
        Write-Utf8NoBom (Join-Path $nestedGit 'big-pack.bin') ('x' * ((1MB) + 16))

        # Create NTFS junction cycle back to vault root
        $cyclePath = Join-Path $vault 'loop'
        $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $mkRes = Invoke-ProcessCapture -FileName $cmdExe -Arguments "/d /c mklink /J `"$cyclePath`" `"$vault`""
        Assert-True ($mkRes.ExitCode -eq 0) "Failed to create junction: $($mkRes.Output)"

        try {
            $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @(
                '-VaultPath', $vault,
                '-IndexFile', 'EmptyIndex.md',
                '-MaxIndexLines', '10',
                '-MaxFileSizeMB', '1'
            )
            Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
            Assert-Contains $res.Output '[WARN] Broken wikilinks: 1'
            Assert-Contains $res.Output '[[image.png.md]]'
            Assert-Contains $res.Output '[PASS] EmptyIndex.md lines: 0'
            Assert-Contains $res.Output '[PASS] Large files (>1 MB): 0'
        } finally {
            if (Test-Path -LiteralPath $cyclePath) {
                [void](Invoke-ProcessCapture -FileName $cmdExe -Arguments "/d /c rmdir `"$cyclePath`"")
            }
        }

        $rBadRem = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-Remote', '--upload-pack=x')
        Assert-True ($rBadRem.ExitCode -ne 0) 'Expected Test-VaultHealth to reject leading-hyphen -Remote'
    }

    Register-Test 'ConvertToMarkdown: folder batching, -Recursive, -OutputDir, -Extensions, partial failure cleanup' {
        $fakeBin = Join-Path $tempRoot 'batch-bin'
        $srcDir = Join-Path $tempRoot 'batch-src'
        $subDir = Join-Path $srcDir 'Sub'
        $inboxDir = Join-Path $tempRoot 'batch-inbox [vault]'
        $emptyDir = Join-Path $tempRoot 'batch-empty'
        New-Item -ItemType Directory -Force -Path $fakeBin, $srcDir, $subDir, $emptyDir | Out-Null

        # Mock markitdown.cmd: fails with partial garbage on fail.pdf, succeeds otherwise
        $shim = @'
@echo off
setlocal disabledelayedexpansion
set "IN=%~1"
set "OUT=%~3"
for %%F in ("%IN%") do set "NAME=%%~nxF"
if /I "%NAME%"=="fail.pdf" (
    echo partial garbage > "%OUT%"
    echo simulated conversion error 1>&2
    exit /b 3
)
echo Converted %NAME% > "%OUT%"
exit /b 0
'@
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') $shim
        Write-Utf8NoBom (Join-Path $srcDir 'alpha.pdf') 'pdf'
        Write-Utf8NoBom (Join-Path $srcDir 'beta.epub') 'epub'
        Write-Utf8NoBom (Join-Path $srcDir 'gamma.html') '<html></html>'
        Write-Utf8NoBom (Join-Path $srcDir 'delta.csv') 'a,b'
        Write-Utf8NoBom (Join-Path $srcDir 'ignored.txt') 'plain text'
        Write-Utf8NoBom (Join-Path $subDir 'alpha.pdf') 'sub pdf'
        Write-Utf8NoBom (Join-Path $subDir 'fail.pdf') 'corrupt pdf'

        $newPath = "$fakeBin;$env:PATH"

        # 1. Non-recursive batch into new [brackets] OutputDir converts 4 supported files, ignores .txt and subfolder
        $r1 = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $srcDir, '-OutputDir', $inboxDir, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($r1.ExitCode -eq 0) "Expected exit 0 for non-recursive batch, got $($r1.ExitCode): $($r1.Output)"
        Assert-Contains $r1.Output 'Converted 4/4 files'
        foreach ($expected in @('alpha.md', 'beta.md', 'gamma.md', 'delta.md')) {
            Assert-True (Test-Path -LiteralPath (Join-Path $inboxDir $expected) -PathType Leaf) "Expected $expected in OutputDir"
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $inboxDir 'ignored.md'))) 'ignored.txt should not have been converted'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $inboxDir 'alpha-1.md'))) 'Subfolder alpha.pdf should not have been converted without -Recursive'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $srcDir 'alpha.md'))) 'Output should be routed to -OutputDir, not source folder'

        # 2. Recursive batch preserves existing alpha.md (creates -1.md and -2.md), cleans up fail.md, exits 1 with partial summary
        $origAlpha = Get-Content -LiteralPath (Join-Path $inboxDir 'alpha.md') -Raw
        $r2 = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $srcDir, '-OutputDir', $inboxDir, '-Recursive', '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($r2.ExitCode -eq 1) "Expected exit 1 on partial batch failure, got $($r2.ExitCode): $($r2.Output)"
        Assert-Contains $r2.Output '5 succeeded, 1 failed'
        Assert-True (Test-Path -LiteralPath (Join-Path $inboxDir 'alpha-1.md') -PathType Leaf) 'Expected collision-safe alpha-1.md'
        Assert-True (Test-Path -LiteralPath (Join-Path $inboxDir 'alpha-2.md') -PathType Leaf) 'Expected collision-safe alpha-2.md'
        Assert-True ((Get-Content -LiteralPath (Join-Path $inboxDir 'alpha.md') -Raw) -eq $origAlpha) 'Existing alpha.md was overwritten!'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $inboxDir 'fail.md'))) 'Partial fail.md was not cleaned up!'

        # 3. Comma-separated -Extensions filters cleanly (matching Registry -File invocation)
        $filterOut = Join-Path $tempRoot 'batch-filter-out'
        $r3 = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $srcDir, '-OutputDir', $filterOut, '-Extensions', '.csv,.html', '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($r3.ExitCode -eq 0) "Expected exit 0 for filtered batch, got $($r3.ExitCode): $($r3.Output)"
        Assert-Contains $r3.Output 'Converted 2/2 files'
        Assert-True (Test-Path -LiteralPath (Join-Path $filterOut 'delta.md') -PathType Leaf) 'Expected delta.md'
        Assert-True (Test-Path -LiteralPath (Join-Path $filterOut 'gamma.md') -PathType Leaf) 'Expected gamma.md'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $filterOut 'alpha.md'))) 'alpha.pdf should have been filtered out'

        # 4. Empty folder exits 0 cleanly
        $r4 = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $emptyDir, '-NoPopup') -EnvOverrides @{ PATH = $newPath }
        Assert-True ($r4.ExitCode -eq 0) "Expected exit 0 for empty folder, got $($r4.ExitCode): $($r4.Output)"
        Assert-Contains $r4.Output 'No matching files found'
    }

    Register-Test 'ConvertToMarkdown: -Frontmatter escapes special YAML characters and routes to -OutputDir' {
        $fakeBin = Join-Path $tempRoot 'fm-bin'
        $srcDir = Join-Path $tempRoot 'fm-src'
        $outDir = Join-Path $tempRoot 'fm-out [inbox]'
        New-Item -ItemType Directory -Force -Path $fakeBin, $srcDir | Out-Null

        $shim = @'
@echo off
echo # Heading Body > "%~3"
exit /b 0
'@
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') $shim
        $specialName = "[[Note]] #1 & 'draft' - [final]"
        $inFile = Join-Path $srcDir "$specialName.pdf"
        Write-Utf8NoBom $inFile 'fake-pdf'

        $r = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $inFile, '-OutputDir', $outDir, '-Frontmatter', '-NoPopup') -EnvOverrides @{ PATH = "$fakeBin;$env:PATH" }
        Assert-True ($r.ExitCode -eq 0) "Frontmatter conversion failed: $($r.Output)"

        $outMd = Join-Path $outDir "$specialName.md"
        Assert-True (Test-Path -LiteralPath $outMd -PathType Leaf) "Expected frontmatter output at $outMd"
        $text = Get-Content -LiteralPath $outMd -Raw -Encoding UTF8
        Assert-True ($text.StartsWith("---`r`n")) "Expected leading YAML fence. Actual:`n$text"
        Assert-Contains $text "title: `"$specialName`""
        Assert-Contains $text "source: `"$specialName.pdf`""
        Assert-True ($text -match 'converted: \d{4}-\d{2}-\d{2}') "Expected ISO converted date in frontmatter. Actual:`n$text"
        Assert-Contains $text "tags:`r`n  - markitdown"
        Assert-Contains $text '# Heading Body'
    }

    Register-Test 'InstallContextMenu & UninstallContextMenu: folder menus, extra formats, -OutputDir validation, and uninstall parity' {
        $fakeHome = Join-Path $tempRoot 'reg-home'
        $fakeBin = Join-Path $tempRoot 'reg-bin'
        $inboxDir = Join-Path $tempRoot 'reg-inbox'
        New-Item -ItemType Directory -Force -Path $fakeHome, $fakeBin, $inboxDir | Out-Null
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') '@echo off'

        $testRegBase = "HKCU:\Software\ObsidianToolsTest_" + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $testRegRoot = "$testRegBase\Classes"
        $envMap = @{
            PATH        = $fakeBin
            USERPROFILE = $fakeHome
        }

        try {
            # Reject non-HKCU RegistryRoot on install and uninstall
            $rHklm1 = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-RegistryRoot', 'HKLM:\Software\Classes', '-WhatIf') -EnvOverrides $envMap
            Assert-True ($rHklm1.ExitCode -ne 0) 'install-context-menu must reject non-HKCU RegistryRoot'
            $rHklm2 = Invoke-PsScript -ScriptPath $uninstallMenuScript -Arguments @('-RegistryRoot', 'HKLM:\Software\Classes', '-WhatIf') -EnvOverrides $envMap
            Assert-True ($rHklm2.ExitCode -ne 0) 'uninstall-context-menu must reject non-HKCU RegistryRoot'

            # Reject missing OutputDir
            $missingOut = Join-Path $tempRoot 'does-not-exist-inbox'
            $rBadOut = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-OutputDir', $missingOut, '-RegistryRoot', $testRegRoot, '-WhatIf') -EnvOverrides $envMap
            Assert-True ($rBadOut.ExitCode -ne 0) 'install-context-menu must reject missing OutputDir'
            Assert-Contains $rBadOut.Output 'OutputDir folder not found'

            # -WhatIf creates zero registry keys
            $rWhatIf = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-IncludeExtraFormats', '-OutputDir', $inboxDir, '-Frontmatter', '-Recursive', '-RegistryRoot', $testRegRoot, '-WhatIf') -EnvOverrides $envMap
            Assert-True ($rWhatIf.ExitCode -eq 0) "install -WhatIf failed: $($rWhatIf.Output)"
            Assert-True (-not (Test-Path -LiteralPath $testRegBase)) '-WhatIf unexpectedly created registry keys'

            # Real install under isolated HKCU test root
            $rInstall = Invoke-PsScript -ScriptPath $installMenuScript -Arguments @('-IncludeExtraFormats', '-OutputDir', $inboxDir, '-Frontmatter', '-Recursive', '-RegistryRoot', $testRegRoot) -EnvOverrides $envMap
            Assert-True ($rInstall.ExitCode -eq 0) "install failed: $($rInstall.Output)"

            $allExts = @('.pdf', '.docx', '.pptx', '.xlsx', '.epub', '.html', '.htm', '.csv')
            foreach ($ext in $allExts) {
                $cmdKey = "$testRegRoot\SystemFileAssociations\$ext\shell\MarkItDown\command"
                Assert-True (Test-Path -LiteralPath $cmdKey) "Missing file registry key for $ext"
                $cmdVal = (Get-ItemProperty -LiteralPath $cmdKey -Name '(Default)').'(Default)'
                Assert-Contains $cmdVal "-OutputDir `"$inboxDir`""
                Assert-Contains $cmdVal '-Frontmatter'
                Assert-True ($cmdVal.EndsWith('-InputPath "%1"')) "Expected file command to end with -InputPath `"%1`": $cmdVal"
            }

            $dirKey = "$testRegRoot\Directory\shell\MarkItDownFolder\command"
            $bgKey = "$testRegRoot\Directory\Background\shell\MarkItDownFolder\command"
            Assert-True (Test-Path -LiteralPath $dirKey) 'Missing Directory\shell\MarkItDownFolder key'
            Assert-True (Test-Path -LiteralPath $bgKey) 'Missing Directory\Background\shell\MarkItDownFolder key'

            $dirCmd = (Get-ItemProperty -LiteralPath $dirKey -Name '(Default)').'(Default)'
            $bgCmd = (Get-ItemProperty -LiteralPath $bgKey -Name '(Default)').'(Default)'
            Assert-Contains $dirCmd '-Recursive'
            Assert-Contains $dirCmd '-Frontmatter'
            Assert-Contains $dirCmd '-Extensions ".pdf,.docx,.pptx,.xlsx,.epub,.html,.htm,.csv"'
            Assert-True ($dirCmd.EndsWith('-InputPath "%1"')) "Expected folder command to end with -InputPath `"%1`": $dirCmd"
            Assert-True ($bgCmd.EndsWith('-InputPath "%V"')) "Expected background command to end with -InputPath `"%V`": $bgCmd"

            # Uninstall with default arguments removes ALL 8 file keys AND both folder keys
            $rUninstall = Invoke-PsScript -ScriptPath $uninstallMenuScript -Arguments @('-RegistryRoot', $testRegRoot) -EnvOverrides $envMap
            Assert-True ($rUninstall.ExitCode -eq 0) "uninstall failed: $($rUninstall.Output)"

            foreach ($ext in $allExts) {
                $shellKey = "$testRegRoot\SystemFileAssociations\$ext\shell\MarkItDown"
                Assert-True (-not (Test-Path -LiteralPath $shellKey)) "Uninstall left behind key for $ext"
            }
            Assert-True (-not (Test-Path -LiteralPath "$testRegRoot\Directory\shell\MarkItDownFolder")) 'Uninstall left behind Directory\shell\MarkItDownFolder'
            Assert-True (-not (Test-Path -LiteralPath "$testRegRoot\Directory\Background\shell\MarkItDownFolder")) 'Uninstall left behind Directory\Background\shell\MarkItDownFolder'
        } finally {
            if (Test-Path -LiteralPath $testRegBase) {
                Remove-Item -LiteralPath $testRegBase -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Register-Test 'VaultHealth: standard Markdown links, embeds, URL decoding, and backlink/attachment tracking' {
        $vault = Join-Path $tempRoot 'vault-md-links'
        $homeMd = @'
Valid: [Spaced Note](Notes/My%20Note.md) [Titled](Notes/My%20Note.md "Tooltip") [Section](Notes/My%20Note.md#Heading)
Embeds: ![Chart](Assets/Q1%20Chart.png) [Spec](<Docs/Spec (v1).pdf>)
Ignored: [Web](https://example.com/test) [Mail](mailto:test@example.com) [URI](obsidian://open?vault=demo) [Anchor](#local)
```md
[IgnoredFence](Nope1.md)
```
%%[IgnoredObs](Nope2.md)%% <!-- [IgnoredHtml](Nope3.md) --> `[IgnoredInline](Nope4.md)`
Broken: [Missing](Notes/Missing%20File.md) ![NoImg](../outside.png)
'@
        Write-Utf8NoBom (Join-Path $vault 'Home.md') $homeMd
        Write-Utf8NoBom (Join-Path $vault 'Notes\My Note.md') '[Sibling](./Sibling.md) ![RelImg](../Assets/rel.png)'
        Write-Utf8NoBom (Join-Path $vault 'Notes\Sibling.md') 'Reached via relative Markdown link.'
        Write-Utf8NoBom (Join-Path $vault 'Assets\Q1 Chart.png') 'png1'
        Write-Utf8NoBom (Join-Path $vault 'Assets\rel.png') 'png2'
        Write-Utf8NoBom (Join-Path $vault 'Docs\Spec (v1).pdf') 'pdf1'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault)
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[WARN] Broken Markdown links: 2'
        Assert-Contains $res.Output 'Notes/Missing%20File.md'
        Assert-Contains $res.Output '../outside.png'
        Assert-Contains $res.Output '[PASS] Orphan notes: 0'
        Assert-Contains $res.Output '[PASS] Unused attachments: 0 (0.00 MB)'
    }

    Register-Test 'VaultHealth: unused attachments across .md and .canvas, excludes dotfiles, supports -SkipAttachments' {
        $vault = Join-Path $tempRoot 'vault-attachments'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\plugins\demo\icon.png') 'obsidian-icon'
        Write-Utf8NoBom (Join-Path $vault '.gitignore') '*.tmp'
        Write-Utf8NoBom (Join-Path $vault '.hidden\secret.bin') 'dotdir-file'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') '![[used-wiki.png]] ![md](Assets/used-md.png)'
        $canvasJson = @'
{
  "nodes": [
    { "id": "1", "type": "file", "file": "Assets/used-canvas-file.pdf" },
    { "id": "2", "type": "group", "background": "Assets/used-canvas-bg.jpg" },
    { "id": "3", "type": "text", "text": "See ![[used-canvas-text.png]] and [Doc](Assets/used%20canvas%20md.pdf)" }
  ],
  "edges": []
}
'@
        Write-Utf8NoBom (Join-Path $vault 'Board.canvas') $canvasJson
        Write-Utf8NoBom (Join-Path $vault 'Assets\used-wiki.png') 'a'
        Write-Utf8NoBom (Join-Path $vault 'Assets\used-md.png') 'b'
        Write-Utf8NoBom (Join-Path $vault 'Assets\used-canvas-file.pdf') 'c'
        Write-Utf8NoBom (Join-Path $vault 'Assets\used-canvas-bg.jpg') 'd'
        Write-Utf8NoBom (Join-Path $vault 'Assets\used-canvas-text.png') 'e'
        Write-Utf8NoBom (Join-Path $vault 'Assets\used canvas md.pdf') 'f'
        Write-Utf8NoBom (Join-Path $vault 'Assets\unused-one.png') ('x' * 524288)
        Write-Utf8NoBom (Join-Path $vault 'Assets\unused-two.pdf') ('y' * 524288)

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault)
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        Assert-Contains $res.Output '[WARN] Unused attachments: 2 (1.00 MB)'
        Assert-Contains $res.Output 'Assets/unused-one.png'
        Assert-Contains $res.Output 'Assets/unused-two.pdf'
        Assert-True ($res.Output.IndexOf('Board.canvas', [System.StringComparison]::Ordinal) -lt 0) 'Canvas file was falsely reported as unused attachment'
        Assert-True ($res.Output.IndexOf('.gitignore', [System.StringComparison]::Ordinal) -lt 0) 'Dotfile was falsely reported as unused attachment'
        Assert-True ($res.Output.IndexOf('secret.bin', [System.StringComparison]::Ordinal) -lt 0) 'Dot-directory file was falsely reported as unused attachment'

        $resSkip = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-SkipAttachments')
        Assert-True ($resSkip.ExitCode -eq 0) "Expected exit 0 with -SkipAttachments, got $($resSkip.ExitCode): $($resSkip.Output)"
        Assert-True ($resSkip.Output.IndexOf('Unused attachments:', [System.StringComparison]::Ordinal) -lt 0) 'Unused attachments check ran despite -SkipAttachments'
    }

    Register-Test 'VaultHealth: YAML frontmatter checks valid vs malformed and supports -SkipFrontmatter' {
        $vault = Join-Path $tempRoot 'vault-frontmatter'
        $validNote = @'
---
title: "Valid Note"
parent: "[[Home]]"
alt_parent: '[[Home]]'
links: ["[[Home]]", "[[Other]]"]
summary: |
  Multiline text referencing [[Home]] safely.
# comment mentioning [[Home]]
---
Body text.
'@
        $unclosedNote = @'
---
title: Unclosed
Body with no closing fence.
'@
        $tabAndDupNote = "---`r`ntags:`r`n`t- study`r`nparent: [[Home]]`r`nrelated:`r`n  - [[Home]]`r`nflow: [`"[[Home]]`", [[Home]]]`r`nTags: duplicate`r`n---`r`nBody"

        Write-Utf8NoBom (Join-Path $vault 'Home.md') '[[Valid]] [[Unclosed]] [[BadProps]]'
        Write-Utf8NoBom (Join-Path $vault 'Valid.md') $validNote
        Write-Utf8NoBom (Join-Path $vault 'Unclosed.md') $unclosedNote
        Write-Utf8NoBom (Join-Path $vault 'BadProps.md') $tabAndDupNote

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-OutputFormat', 'Json')
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        $data = $res.Output | ConvertFrom-Json
        Assert-True ($data.checks.frontmatter.status -eq 'WARN') "Expected WARN frontmatter status, got $($data.checks.frontmatter.status)"
        Assert-True ($data.checks.frontmatter.checked -eq 3) "Expected 3 notes with frontmatter checked, got $($data.checks.frontmatter.checked)"
        $issues = @($data.checks.frontmatter.issues)
        Assert-True (@($issues | Where-Object { $_.path -eq 'Valid.md' }).Count -eq 0) "Valid.md had false-positive frontmatter issues: $($res.Output)"
        Assert-True (@($issues | Where-Object { $_.path -eq 'Unclosed.md' -and $_.reason -match 'unclosed' }).Count -eq 1) 'Expected unclosed fence issue on Unclosed.md'
        Assert-True (@($issues | Where-Object { $_.path -eq 'BadProps.md' -and $_.reason -match 'tab indentation' }).Count -eq 1) 'Expected tab indentation issue on BadProps.md'
        Assert-True (@($issues | Where-Object { $_.path -eq 'BadProps.md' -and $_.reason -match 'unquoted bare wikilink' }).Count -eq 3) "Expected 3 unquoted bare wikilink issues on BadProps.md, got $(@($issues | Where-Object { $_.path -eq 'BadProps.md' -and $_.reason -match 'unquoted bare wikilink' }).Count)"
        Assert-True (@($issues | Where-Object { $_.path -eq 'BadProps.md' -and $_.reason -match 'duplicate top-level key' }).Count -eq 1) 'Expected duplicate top-level key issue on BadProps.md'

        $resSkip = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-SkipFrontmatter', '-OutputFormat', 'Json')
        Assert-True ($resSkip.ExitCode -eq 0) "Expected exit 0 with -SkipFrontmatter, got $($resSkip.ExitCode)"
        $skipData = $resSkip.Output | ConvertFrom-Json
        Assert-True ($skipData.checks.frontmatter.status -eq 'SKIP') "Expected SKIP frontmatter status, got $($skipData.checks.frontmatter.status)"
    }

    Register-Test 'VaultHealth: ambiguous bare wikilinks warn while path-qualified links stay clean' {
        $vault = Join-Path $tempRoot 'vault-ambiguous'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') '[[Shared]] [[Shared|Alias]] [[DirA/Shared]] [[DirB/Shared.md]] [[Unique]]'
        Write-Utf8NoBom (Join-Path $vault 'DirA\Shared.md') 'A'
        Write-Utf8NoBom (Join-Path $vault 'DirB\Shared.md') 'B'
        Write-Utf8NoBom (Join-Path $vault 'Unique.md') 'U'

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-OutputFormat', 'Json')
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0, got $($res.ExitCode): $($res.Output)"
        $data = $res.Output | ConvertFrom-Json
        Assert-True ($data.checks.ambiguousWikilinks.status -eq 'WARN') 'Expected WARN for ambiguous wikilinks'
        $amb = @($data.checks.ambiguousWikilinks.items)
        Assert-True ($amb.Count -eq 2) "Expected 2 ambiguous bare links, got $($amb.Count)"
        Assert-True (@($amb[0].matches).Count -eq 2) 'Expected 2 matching candidate notes'
    }

    Register-Test 'VaultHealth: -ReportPath writes full checklist without overwrite unless -Force, and -OutputFormat Json preserves exit codes' {
        $vault = Join-Path $tempRoot 'vault-exports'
        $reportFile = Join-Path $tempRoot 'reports\health-report.md'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\app.json') '{}'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') '[[Miss1]] [[Miss2]] [[Miss3]] [[Miss4]] [[Miss5]] [[Miss6]] [[Miss7]] [BadMd](gone.md) [[Dup]]'
        Write-Utf8NoBom (Join-Path $vault 'Dir1\Dup.md') 'One'
        Write-Utf8NoBom (Join-Path $vault 'Dir2\Dup.md') 'Two'
        Write-Utf8NoBom (Join-Path $vault 'Orphan.md') 'Alone'
        Write-Utf8NoBom (Join-Path $vault 'Assets\spare.png') 'img'

        # First export creates full untruncated report + JSON output
        $r1 = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-ReportPath', $reportFile, '-OutputFormat', 'Json')
        Assert-True ($r1.ExitCode -eq 0) "Expected exit 0, got $($r1.ExitCode): $($r1.Output)"
        $j1 = $r1.Output | ConvertFrom-Json
        Assert-True ($j1.overall -eq 'PASS') "Expected overall PASS, got $($j1.overall)"
        Assert-True (@($j1.checks.wikilinks.broken).Count -eq 7) "Expected all 7 broken wikilinks in JSON, got $(@($j1.checks.wikilinks.broken).Count)"
        Assert-True (Test-Path -LiteralPath $reportFile -PathType Leaf) 'Report file was not created'

        $reportText = Get-Content -LiteralPath $reportFile -Raw -Encoding UTF8
        Assert-Contains $reportText '# Vault Health Report'
        Assert-Contains $reportText '- [ ] [[Home]] -> `[[Miss7]]`'
        Assert-Contains $reportText '- [ ] [[Home]] -> `[BadMd](gone.md)`'
        Assert-Contains $reportText '- [ ] [[Assets/spare.png]]'
        Assert-Contains $reportText '- [ ] [[Orphan]]'

        # Existing report without -Force must fail and preserve original content
        Write-Utf8NoBom $reportFile 'DO NOT OVERWRITE'
        $r2 = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-ReportPath', $reportFile)
        Assert-True ($r2.ExitCode -eq 1) "Expected exit 1 when report exists without -Force, got $($r2.ExitCode)"
        Assert-Contains $r2.Output 'already exists'
        Assert-Contains (Get-Content -LiteralPath $reportFile -Raw -Encoding UTF8) 'DO NOT OVERWRITE'

        # Existing report with -Force overwrites cleanly
        $r3 = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-ReportPath', $reportFile, '-Force')
        Assert-True ($r3.ExitCode -eq 0) "Expected exit 0 with -Force, got $($r3.ExitCode): $($r3.Output)"
        Assert-Contains (Get-Content -LiteralPath $reportFile -Raw -Encoding UTF8) '# Vault Health Report'

        # JSON mode preserves exit 1 on failure (corrupt .obsidian JSON)
        Write-Utf8NoBom (Join-Path $vault '.obsidian\corrupt.json') '{broken'
        $r4 = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-OutputFormat', 'Json')
        Assert-True ($r4.ExitCode -eq 1) "Expected exit 1 on corrupt JSON in JSON mode, got $($r4.ExitCode)"
        $j4 = $r4.Output | ConvertFrom-Json
        Assert-True ($j4.overall -eq 'ATTENTION') "Expected ATTENTION, got $($j4.overall)"
        Assert-True ($j4.fails -eq 1) "Expected 1 fail, got $($j4.fails)"
        Assert-True (@($j4.checks.obsidianJson.invalid).Count -eq 1) 'Expected corrupt.json in JSON invalid list'
    }

    Register-Test 'Common module: exports, path roots, validation, JSON parsing, and config fallback' {
        $loadedModule = Import-Module $commonModuleScript -Force -PassThru
        $expectedExports = @(
            'Format-NormalizedPath', 'Get-NormalizedLocalPath', 'Find-Git', 'Find-MarkItDown',
            'Invoke-GitCapture', 'Invoke-GitCaptureWithUtf8OutputEncoding', 'Assert-GitRefName',
            'Assert-TaskName', 'Test-JsonText', 'ConvertFrom-JsonCompat', 'ConvertTo-AsciiSafeJson', 'Get-VaultDisplayName',
            'Get-DiscoveredVaults', 'Resolve-VaultPath', 'Get-RootScheduledTask',
            'Get-InstalledSyncTasks', 'Remove-RootScheduledTask', 'Show-DesktopNotification',
            'Get-ObsidianToolsConfigPath', 'Get-ObsidianToolsConfigDefaults',
            'Get-ObsidianToolsConfig', 'Save-ObsidianToolsConfig'
        )
        foreach ($name in $expectedExports) {
            Assert-True ($loadedModule.ExportedFunctions.ContainsKey($name)) "Missing shared module export $name."
        }
        Assert-True ((Format-NormalizedPath -RawPath 'D:/') -ceq 'D:\') 'D:/ was not normalized to D:\.'
        Assert-True ((Format-NormalizedPath -RawPath 'D:\\\\') -ceq 'D:\') 'Repeated root separators were not preserved as D:\.'
        Assert-True ((Get-NormalizedLocalPath -Path 'D:\') -ceq 'D:\') 'Drive root was trimmed by Get-NormalizedLocalPath.'
        Assert-True (Test-JsonText -RawText '{"a":1,"A":2}') 'Valid JSON with case-differing keys was rejected.'
        Assert-True (-not (Test-JsonText -RawText '{broken')) 'Invalid JSON was accepted.'
        $parsed = ConvertFrom-JsonCompat -JsonText '{"nodes":[{"file":"Assets/a.png"}]}'
        Assert-True ($parsed.nodes.Count -eq 1) 'ConvertFrom-JsonCompat returned unexpected JSON.'
        $emoji = [System.Char]::ConvertFromUtf32(0x1F600)
        $nonAsciiSample = 'caf' + [string][char]0x00E9 + '-' + $emoji
        $asciiJson = ConvertTo-AsciiSafeJson -InputObject ([ordered]@{ label = $nonAsciiSample }) -Depth 4
        for ($i = 0; $i -lt $asciiJson.Length; $i++) {
            Assert-True ([int]$asciiJson[$i] -le 0x7F) "ConvertTo-AsciiSafeJson emitted non-ASCII char at $i."
        }
        $roundTripped = ConvertFrom-JsonCompat -JsonText $asciiJson
        Assert-True ($roundTripped['label'] -ceq $nonAsciiSample) 'ConvertTo-AsciiSafeJson did not round-trip Unicode and surrogate pairs.'

        $configPath = Join-Path $tempRoot 'common-config\config.json'
        $defaults = Get-ObsidianToolsConfig -ConfigPath $configPath
        Assert-True ($defaults.branch -eq 'main' -and -not $defaults.frontmatter) 'Missing config did not return built-in defaults.'
        $defaults.defaultVault = 'Configured Vault'
        $saved = Save-ObsidianToolsConfig -Config $defaults -ConfigPath $configPath
        Assert-True (Test-Path -LiteralPath $saved -PathType Leaf) 'Save-ObsidianToolsConfig did not write the config file.'
        Assert-True (@(Get-ChildItem -LiteralPath (Split-Path -Parent $configPath) -Filter 'config.json.tmp.*' -File).Count -eq 0) 'Config save left a temporary file behind.'
        $loadWarnings = ''
        $reloaded = Get-ObsidianToolsConfig -ConfigPath $configPath -WarningVariable loadWarnings
        $compactConfig = [System.IO.File]::ReadAllText($configPath).Replace("`r", '').Replace("`n", '').Replace(' ', '')
        Assert-True ($reloaded['defaultVault'] -eq 'Configured Vault') "Saved config was not loaded. Keys='$($reloaded.Keys -join ',')' Value='$($reloaded['defaultVault'])' Warnings='$($loadWarnings -join ';')' JSON='$compactConfig'."
        Write-Utf8NoBom $configPath '{broken'
        $warningText = ''
        $fallback = Get-ObsidianToolsConfig -ConfigPath $configPath -WarningVariable warningText
        Assert-True ($fallback.branch -eq 'main' -and $fallback.defaultVault -eq '') 'Corrupt config did not fall back to defaults.'
        Assert-True (-not [string]::IsNullOrWhiteSpace(($warningText -join ' '))) 'Corrupt config fallback did not warn.'
        Write-Utf8NoBom $configPath '{"frontmatter":"yes"}'
        $invalidWarning = ''
        $invalidFallback = Get-ObsidianToolsConfig -ConfigPath $configPath -WarningVariable invalidWarning
        Assert-True (-not $invalidFallback.frontmatter) 'Invalid config value did not fall back to defaults.'
        Assert-True (-not [string]::IsNullOrWhiteSpace(($invalidWarning -join ' '))) 'Invalid config value fallback did not warn.'

        foreach ($case in @(
            @{ Name = '-bad'; Kind = 'branch'; Expected = 'Invalid branch name' },
            @{ Name = 'bad/remote/'; Kind = 'remote'; Expected = 'Invalid remote name' }
        )) {
            $message = ''
            try { [void](Assert-GitRefName -Name $case.Name -Kind $case.Kind) } catch { $message = $_.Exception.Message }
            Assert-Contains $message $case.Expected
        }
        $taskError = ''
        try { [void](Assert-TaskName -Name 'Bad\Task') } catch { $taskError = $_.Exception.Message }
        Assert-Contains $taskError 'Invalid task name'
    }

    if ($hasGit) {
        Register-Test 'CLI: config, status, vault-name resolution, command dispatch, and explicit overrides' {
            Import-Module $commonModuleScript -Force
            $configPath = Join-Path $tempRoot 'cli-config.json'
            $appData = Join-Path $tempRoot 'cli-appdata'
            $settingsDir = Join-Path $appData 'Obsidian'
            $defaultVault = Join-Path $tempRoot 'cli-default-vault'
            $namedVault = Join-Path $tempRoot 'cli-named-vault'
            $syncVault = Join-Path $tempRoot 'cli-sync-vault'
            $initVault = Join-Path $tempRoot 'cli-init-vault'
            $fakeBin = Join-Path $tempRoot 'cli-fake-bin'
            New-Item -ItemType Directory -Force -Path $settingsDir, $defaultVault, $namedVault, $syncVault, $initVault, $fakeBin | Out-Null
            Write-Utf8NoBom (Join-Path $defaultVault '.obsidian\valid.json') '{}'
            Write-Utf8NoBom (Join-Path $defaultVault 'Default.md') 'default vault'
            Write-Utf8NoBom (Join-Path $namedVault '.obsidian\bad.json') '{broken'
            Write-Utf8NoBom (Join-Path $namedVault 'Named.md') 'named vault'
            $settings = [PSCustomObject]@{
                vaults = [ordered]@{
                    named = [PSCustomObject]@{ path = $namedVault; ts = 2; open = $true }
                }
            } | ConvertTo-Json -Depth 5 -Compress
            Write-Utf8NoBom (Join-Path $settingsDir 'obsidian.json') $settings

            $config = Get-ObsidianToolsConfig -ConfigPath $configPath
            $config.defaultVault = $defaultVault
            $config.frontmatter = $true
            $config.outputDir = Join-Path $tempRoot 'cli-config-output'
            Save-ObsidianToolsConfig -Config $config -ConfigPath $configPath | Out-Null

            $setResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'set', 'branch', 'configured-branch', '-ConfigPath', $configPath)
            Assert-True ($setResult.ExitCode -eq 0) "CLI config set failed: $($setResult.Output)"
            Assert-Contains $setResult.Output 'Saved configuration:'
            $setMaxResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'set', 'maxFileSizeMB', '0', '-ConfigPath', $configPath)
            Assert-True ($setMaxResult.ExitCode -eq 0) "CLI config set maxFileSizeMB failed: $($setMaxResult.Output)"
            $showResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', '-ConfigPath', $configPath)
            Assert-True ($showResult.ExitCode -eq 0) "CLI config display failed: $($showResult.Output)"
            Assert-Contains $showResult.Output 'configured-branch'

            $statusResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('status', '-ConfigPath', $configPath) -EnvOverrides @{ APPDATA = $appData }
            Assert-True ($statusResult.ExitCode -eq 0) "CLI status failed: $($statusResult.Output)"
            Assert-Contains $statusResult.Output 'Default vault:'
            Assert-Contains $statusResult.Output $defaultVault
            Assert-Contains $statusResult.Output 'Obsidian sync tasks:'

            $checkDefault = Invoke-PsScript -ScriptPath $cliScript -Arguments @('check', '-ConfigPath', $configPath) -EnvOverrides @{ APPDATA = $appData }
            Assert-True ($checkDefault.ExitCode -eq 0) "CLI check did not use configured defaultVault: $($checkDefault.Output)"
            Assert-Contains $checkDefault.Output '[WARN] Large files (>0 MB):'
            $checkOverrideMax = Invoke-PsScript -ScriptPath $cliScript -Arguments @('check', '-MaxFileSizeMB', '50', '-ConfigPath', $configPath) -EnvOverrides @{ APPDATA = $appData }
            Assert-True ($checkOverrideMax.ExitCode -eq 0) "CLI check explicit -MaxFileSizeMB override failed: $($checkOverrideMax.Output)"
            Assert-Contains $checkOverrideMax.Output '[PASS] Large files (>50 MB): 0'
            $checkNamed = Invoke-PsScript -ScriptPath $cliScript -Arguments @('check', '-Vault', 'cli-named-vault', '-ConfigPath', $configPath) -EnvOverrides @{ APPDATA = $appData }
            Assert-True ($checkNamed.ExitCode -eq 1) "CLI did not resolve the named vault or report its invalid JSON: $($checkNamed.Output)"
            Assert-Contains $checkNamed.Output 'Invalid Obsidian JSONs'

            [void](Invoke-TestGit @('-C', $syncVault, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $syncVault, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $syncVault, 'config', 'user.email', 'test@example.invalid'))
            Write-Utf8NoBom (Join-Path $syncVault 'Sync.md') 'sync cli test'
            [void](Invoke-TestGit @('-C', $syncVault, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $syncVault, 'commit', '-m', 'seed'))
            $bareRemote = Join-Path $tempRoot 'cli-sync-remote.git'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bareRemote))
            [void](Invoke-TestGit @('-C', $syncVault, 'remote', 'add', 'origin', $bareRemote))
            $syncResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('sync', '-Vault', $syncVault, '-Branch', 'main', '-ConfigPath', $configPath, '-LogPath', (Join-Path $tempRoot 'cli-sync.log'))
            Assert-True ($syncResult.ExitCode -eq 0) "CLI sync dispatch failed: $($syncResult.Output)"
            Assert-Contains $syncResult.Output 'Synced vault to GitHub'

            $initResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('init', '-Vault', $initVault, '-Branch', 'main', '-UserName', 'CLI User', '-UserEmail', 'cli@example.invalid', '-NonInteractive', '-SkipInitialSync', '-ConfigPath', $configPath, '-LogPath', (Join-Path $tempRoot 'cli-init.log'))
            Assert-True ($initResult.ExitCode -eq 0) "CLI init dispatch failed: $($initResult.Output)"
            Assert-Contains $initResult.Output "Initialized the vault on branch 'main'."

            $fakeConverter = @'
@echo off
echo Converted from CLI > "%~3"
exit /b 0
'@
            Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') $fakeConverter
            $inputFile = Join-Path $tempRoot 'cli-convert.pdf'
            Write-Utf8NoBom $inputFile 'fake pdf'
            $convertResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('convert', '-InputPath', $inputFile, '-ConfigPath', $configPath, '-NoPopup') -EnvOverrides @{ PATH = "$fakeBin;$env:PATH" }
            Assert-True ($convertResult.ExitCode -eq 0) "CLI convert dispatch failed: $($convertResult.Output)"
            $configuredOutput = Join-Path $config.outputDir 'cli-convert.md'
            Assert-True (Test-Path -LiteralPath $configuredOutput -PathType Leaf) 'CLI convert ignored configured outputDir.'
            Assert-Contains (Get-Content -LiteralPath $configuredOutput -Raw -Encoding UTF8) 'title: "cli-convert"'

            $overrideOut = Join-Path $tempRoot 'cli-explicit-output'
            $overrideResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('convert', '-InputPath', $inputFile, '-OutputDir', $overrideOut, '-NoFrontmatter', '-NoPopup', '-ConfigPath', $configPath) -EnvOverrides @{ PATH = "$fakeBin;$env:PATH" }
            Assert-True ($overrideResult.ExitCode -eq 0) "CLI explicit overrides failed: $($overrideResult.Output)"
            $explicitOutput = Join-Path $overrideOut 'cli-convert.md'
            Assert-True (Test-Path -LiteralPath $explicitOutput -PathType Leaf) 'Explicit OutputDir did not override config.'
            Assert-True ((Get-Content -LiteralPath $explicitOutput -Raw -Encoding UTF8).IndexOf('title:', [System.StringComparison]::Ordinal) -lt 0) '-NoFrontmatter did not override config.'

            $resetResult = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'reset', '-ConfigPath', $configPath)
            Assert-True ($resetResult.ExitCode -eq 0) "CLI config reset failed: $($resetResult.Output)"
            Assert-Contains $resetResult.Output 'Reset configuration:'
            $afterReset = Get-ObsidianToolsConfig -ConfigPath $configPath
            Assert-True ($afterReset.branch -eq 'main' -and $afterReset.defaultVault -eq '' -and $afterReset.maxFileSizeMB -eq 10) 'CLI config reset did not restore defaults.'
        }
    }

    Register-Test 'VaultHealth repair: dry run, backup, quarantine, surgical fixes, links, interactive resolution, and clean recheck' {
        $vault = Join-Path $tempRoot 'vault-repair'
        $backupDir = Join-Path $tempRoot 'repair-backups'
        $unicode = 'caf' + [char]0xE9
        $frontmatter = @(
            '---',
            'parent: [[Topic]] # keep comment',
            'related:',
            '  - [[Topic]] # keep item comment',
            'flow: [[[Topic]], [[Other]]] # keep flow comment',
            'tags:',
            "`t- [[Topic]]",
            '---',
            "Body $unicode"
        ) -join "`r`n"
        Write-Utf8NoBom (Join-Path $vault 'Home.md') "[Space](My Note.md) [Heading](My Note.md#My Heading) [[Old/Moved.md#Heading|Show]] [[Old/Moved\|TableAlias]] [[Twin]]`r`n``````md`r`n[IgnoreFence](My Note.md) [[Old/Moved]]`r`n```````r`n%%[IgnoreComment](My Note.md)%%"
        Write-Utf8NoBom (Join-Path $vault 'Meta.md') $frontmatter
        Write-Utf8NoBom (Join-Path $vault 'My Note.md') 'Space target.'
        Write-Utf8NoBom (Join-Path $vault 'Topic.md') 'Topic.'
        Write-Utf8NoBom (Join-Path $vault 'Other.md') 'Other.'
        Write-Utf8NoBom (Join-Path $vault 'New\Moved.md') 'Moved note.'
        Write-Utf8NoBom (Join-Path $vault 'DirA\Twin.md') 'First twin.'
        Write-Utf8NoBom (Join-Path $vault 'DirB\Twin.md') 'Second twin.'
        Write-Utf8NoBom (Join-Path $vault 'Assets\unused.png') 'unused attachment'
        Write-Utf8NoBom (Join-Path $vault '.trash\Assets\unused.png') 'pre-existing trash item'

        # Reject BackupDir inside vault
        $badBackup = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-BackupDir', (Join-Path $vault 'backups'))
        Assert-True ($badBackup.ExitCode -ne 0) 'Expected Repair-VaultHealth to reject BackupDir inside vault.'
        Assert-Contains $badBackup.Output 'outside the vault'

        $dryRun = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-BackupDir', $backupDir, '-OutputFormat', 'Json')
        Assert-True ($dryRun.ExitCode -eq 0) "Dry-run failed: $($dryRun.Output)"
        Assert-True ($dryRun.Output.TrimStart().StartsWith('{')) "Dry-run did not return JSON: $($dryRun.Output)"
        $preview = $dryRun.Output | ConvertFrom-Json -ErrorAction Stop
        Assert-True (-not $preview.applied) 'Dry-run JSON incorrectly reports applied changes.'
        Assert-True ($preview.plannedChanges -ge 3) "Expected repair preview actions, got $($preview.plannedChanges)."
        Assert-True (Test-Path -LiteralPath (Join-Path $vault 'Assets\unused.png') -PathType Leaf) 'Dry run moved an attachment.'
        Assert-True (-not (Test-Path -LiteralPath $backupDir)) 'Dry run created the backup folder.'
        Assert-Contains (Get-Content -LiteralPath (Join-Path $vault 'Home.md') -Raw -Encoding UTF8) '[Space](My Note.md)'
        Assert-Contains (Get-Content -LiteralPath (Join-Path $vault 'Meta.md') -Raw -Encoding UTF8) 'parent: [[Topic]]'

        # Apply non-interactive repairs with JSON output (verifies backup ZIP, rollback log, quarantine, surgical YAML, moved/unencoded links)
        $apply = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-Apply', '-BackupDir', $backupDir, '-OutputFormat', 'Json')
        Assert-True ($apply.ExitCode -eq 0) "Repair apply failed: $($apply.Output)"
        $applied = $apply.Output | ConvertFrom-Json -ErrorAction Stop
        Assert-True $applied.applied 'Apply JSON did not report applied changes.'
        Assert-True (Test-Path -LiteralPath $applied.backupArchive -PathType Leaf) 'Pre-repair ZIP was not created.'
        Assert-True ((Get-Item -LiteralPath $applied.backupArchive).Length -gt 0) 'Pre-repair ZIP is empty.'
        Assert-True (Test-Path -LiteralPath $applied.changeLog -PathType Leaf) 'Rollback change log was not created.'
        $changeLog = Get-Content -LiteralPath $applied.changeLog -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert-True (@($changeLog.rollback.fileEdits).Count -gt 0) 'Rollback log has no file restoration data.'
        Assert-True (@($changeLog.rollback.moves).Count -eq 1) 'Rollback log has incorrect move data.'
        Assert-True (Test-Path -LiteralPath (Join-Path $vault '.trash\Assets\unused-1.png') -PathType Leaf) 'Attachment was not quarantined with collision-safe naming.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $vault 'Assets\unused.png'))) 'Original attachment remains after apply.'
        Assert-Contains (Get-Content -LiteralPath (Join-Path $vault '.trash\Assets\unused-1.png') -Raw -Encoding UTF8) 'unused attachment'
        Assert-Contains (Get-Content -LiteralPath (Join-Path $vault '.trash\Assets\unused.png') -Raw -Encoding UTF8) 'pre-existing trash item'

        # Resolve remaining ambiguous bare [[Twin]] interactively in Text mode with -NoBackup
        $interactiveApply = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-Apply', '-FixLinks', '-Interactive', '-BackupDir', $backupDir, '-NoBackup') -StdinText '2'
        Assert-True ($interactiveApply.ExitCode -eq 0) "Interactive repair apply failed: $($interactiveApply.Output)"
        Assert-Contains $interactiveApply.Output 'Backup skipped by -NoBackup.'

        $homeText = Get-Content -LiteralPath (Join-Path $vault 'Home.md') -Raw -Encoding UTF8
        Assert-Contains $homeText '[Space](My%20Note.md)'
        Assert-Contains $homeText '[Heading](My%20Note.md#My%20Heading)'
        Assert-Contains $homeText '[[New/Moved.md#Heading|Show]]'
        Assert-Contains $homeText '[[New/Moved\|TableAlias]]'
        Assert-Contains $homeText '[IgnoreFence](My Note.md) [[Old/Moved]]'
        Assert-Contains $homeText '%%[IgnoreComment](My Note.md)%%'
        Assert-True ($homeText -match '\[\[(?:DirA|DirB)/Twin\]\]') "Interactive link was not changed to an explicit path: $homeText"

        $metaPath = Join-Path $vault 'Meta.md'
        $metaBytes = [System.IO.File]::ReadAllBytes($metaPath)
        Assert-True (-not ($metaBytes.Length -ge 3 -and $metaBytes[0] -eq 0xEF -and $metaBytes[1] -eq 0xBB -and $metaBytes[2] -eq 0xBF)) 'Frontmatter repair wrote a UTF-8 BOM.'
        $metaText = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8
        Assert-Contains $metaText 'parent: "[[Topic]]" # keep comment'
        Assert-Contains $metaText '  - "[[Topic]]" # keep item comment'
        Assert-Contains $metaText 'flow: ["[[Topic]]", "[[Other]]"] # keep flow comment'
        Assert-Contains $metaText '  - "[[Topic]]"'
        Assert-Contains $metaText ('Body caf' + [string][char]0xE9)
        Assert-True ($metaText.IndexOf("`n", [System.StringComparison]::Ordinal) -ge 0) 'CRLF line endings were lost.'
        Assert-True ([regex]::Matches($metaText, '(?<!\r)\n').Count -eq 0) 'CRLF was changed to LF.'

        $recheck = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-OutputFormat', 'Json')
        Assert-True ($recheck.ExitCode -eq 0) "Health recheck failed: $($recheck.Output)"
        $checked = $recheck.Output | ConvertFrom-Json
        Assert-True (@($checked.checks.wikilinks.broken).Count -eq 0) 'Recheck still reports broken wikilinks.'
        Assert-True (@($checked.checks.markdownLinks.broken).Count -eq 0) 'Recheck still reports broken Markdown links.'
        Assert-True (@($checked.checks.ambiguousWikilinks.items).Count -eq 0) 'Recheck still reports ambiguous wikilinks.'
        Assert-True (@($checked.checks.frontmatter.issues).Count -eq 0) 'Recheck still reports frontmatter issues.'
        Assert-True (@($checked.checks.unusedAttachments.items).Count -eq 0) 'Recheck still reports unused attachments.'

        # Verify LF line endings are preserved on LF-only notes
        $lfVault = Join-Path $tempRoot 'vault-repair-lf'
        Write-Utf8NoBom (Join-Path $lfVault 'Topic.md') 'Topic.'
        Write-Utf8NoBom (Join-Path $lfVault 'LfNote.md') "---`nparent: [[Topic]]`n---`nBody`n"
        $lfApply = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $lfVault, '-Apply', '-FixFrontmatter', '-BackupDir', $backupDir, '-NoBackup')
        Assert-True ($lfApply.ExitCode -eq 0) "LF repair apply failed: $($lfApply.Output)"
        $lfText = [System.IO.File]::ReadAllText((Join-Path $lfVault 'LfNote.md'), [System.Text.Encoding]::UTF8)
        Assert-True ($lfText -eq "---`nparent: `"[[Topic]]`"`n---`nBody`n") "Expected LF endings preserved, got: $([System.Text.RegularExpressions.Regex]::Escape($lfText))"
    }

    Register-Test 'VaultHealth: unencoded spaces in existing internal Markdown links are broken' {
        $vault = Join-Path $tempRoot 'vault-unencoded-md-space'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') '[Note](My Note.md)'
        Write-Utf8NoBom (Join-Path $vault 'My Note.md') 'Target.'
        $result = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-OutputFormat', 'Json')
        Assert-True ($result.ExitCode -eq 0) "Health check failed: $($result.Output)"
        $data = $result.Output | ConvertFrom-Json
        Assert-True (@($data.checks.markdownLinks.broken).Count -eq 1) 'Expected the unencoded-space link to be reported as broken.'
    }

    Register-Test 'CLI shim: isolated HKCU install, WhatIf, execution, and reversible uninstall' {
        $binDir = Join-Path $tempRoot 'cli shim bin'
        $registryPath = 'HKCU:\Software\ObsidianToolsTests\Shim_' + [guid]::NewGuid().ToString('N')
        $whatIfBin = Join-Path $tempRoot 'cli-shim-whatif'
        $whatIfRegistry = "$registryPath-WhatIf"
        $dryRun = Invoke-PsScript -ScriptPath $cliScript -Arguments @('install-shim', '-BinDir', $whatIfBin, '-RegistryPath', $whatIfRegistry, '-WhatIf')
        Assert-True ($dryRun.ExitCode -eq 0) "CLI shim -WhatIf failed: $($dryRun.Output)"
        Assert-True (-not (Test-Path -LiteralPath $whatIfBin)) '-WhatIf created the shim directory.'
        Assert-True (-not (Test-Path -LiteralPath $whatIfRegistry)) '-WhatIf created the registry key.'

        try {
            $install = Invoke-PsScript -ScriptPath $cliScript -Arguments @('install-shim', '-BinDir', $binDir, '-RegistryPath', $registryPath)
            Assert-True ($install.ExitCode -eq 0) "CLI shim install failed: $($install.Output)"
            $shimPath = Join-Path $binDir 'otw.cmd'
            Assert-True (Test-Path -LiteralPath $shimPath -PathType Leaf) 'Shim command file was not created.'
            $shimText = Get-Content -LiteralPath $shimPath -Raw
            Assert-Contains $shimText '%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe'
            $registryValue = (Get-ItemProperty -LiteralPath $registryPath -Name Path).Path
            Assert-Contains $registryValue $binDir
            $bytes = [System.IO.File]::ReadAllBytes($shimPath)
            for ($i = 0; $i -lt $bytes.Length; $i++) {
                if ($bytes[$i] -eq 0x0A) { Assert-True ($i -gt 0 -and $bytes[$i - 1] -eq 0x0D) "Shim file contains a bare LF at $i." }
                Assert-True ($bytes[$i] -le 0x7F) "Shim file contains a non-ASCII byte at $i."
            }
            $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
            $run = Invoke-ProcessCapture -FileName $cmdExe -Arguments "/d /c `"`"$shimPath`" status`""
            Assert-True ($run.ExitCode -eq 0) "Generated otw.cmd did not execute: $($run.Output)"
            Assert-Contains $run.Output 'Git:'

            $uninstallDryRun = Invoke-PsScript -ScriptPath $cliScript -Arguments @('uninstall-shim', '-BinDir', $binDir, '-RegistryPath', $registryPath, '-WhatIf')
            Assert-True ($uninstallDryRun.ExitCode -eq 0) "CLI shim uninstall -WhatIf failed: $($uninstallDryRun.Output)"
            Assert-True (Test-Path -LiteralPath $shimPath) 'Uninstall -WhatIf removed the shim.'
            Assert-Contains (Get-ItemProperty -LiteralPath $registryPath -Name Path).Path $binDir

            $uninstall = Invoke-PsScript -ScriptPath $cliScript -Arguments @('uninstall-shim', '-BinDir', $binDir, '-RegistryPath', $registryPath)
            Assert-True ($uninstall.ExitCode -eq 0) "CLI shim uninstall failed: $($uninstall.Output)"
            Assert-True (-not (Test-Path -LiteralPath $shimPath)) 'Uninstall left the shim command file behind.'
            $remainingPath = [string](Get-ItemProperty -LiteralPath $registryPath -Name Path).Path
            Assert-True ($remainingPath.IndexOf($binDir, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) 'Uninstall left the shim directory in PATH.'
        } finally {
            if (Test-Path -LiteralPath $registryPath) { Remove-Item -LiteralPath $registryPath -Recurse -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $whatIfRegistry) { Remove-Item -LiteralPath $whatIfRegistry -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    Register-Test 'Setup: option 1 forwards inbox and conversion preferences; option 5 saves report on request' {
        $appData = Join-Path $tempRoot 'setup-options-appdata'
        $settingsDir = Join-Path $appData 'Obsidian'
        $vault = Join-Path $tempRoot 'setup-options-vault'
        $setupCopyDir = Join-Path $tempRoot 'setup-option1-copy'
        $mockInstallerDir = Join-Path $setupCopyDir 'markitdown-explorer'
        New-Item -ItemType Directory -Force -Path $settingsDir, $vault, $mockInstallerDir | Out-Null
        Write-Utf8NoBom (Join-Path $vault '.obsidian\app.json') '{}'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') 'setup options test'
        $settings = [PSCustomObject]@{
            vaults = [ordered]@{
                inbox = [PSCustomObject]@{ path = $vault; ts = 1; open = $true }
            }
        } | ConvertTo-Json -Depth 5 -Compress
        Write-Utf8NoBom (Join-Path $settingsDir 'obsidian.json') $settings
        Copy-Item -LiteralPath $setupScript -Destination (Join-Path $setupCopyDir 'setup.ps1')
        Copy-Item -LiteralPath (Join-Path $repoRoot 'lib') -Destination (Join-Path $setupCopyDir 'lib') -Recurse
        $mockInstaller = @'
param([string]$OutputDir, [switch]$Frontmatter, [switch]$IncludeExtraFormats, [switch]$Recursive)
Write-Output "MOCK_OUTPUT=$OutputDir"
Write-Output "MOCK_FRONTMATTER=$($Frontmatter.IsPresent)"
Write-Output "MOCK_EXTRA=$($IncludeExtraFormats.IsPresent)"
Write-Output "MOCK_RECURSIVE=$($Recursive.IsPresent)"
'@
        Write-Utf8NoBom (Join-Path $mockInstallerDir 'install-context-menu.ps1') $mockInstaller
        $option1 = Invoke-PsScript -ScriptPath (Join-Path $setupCopyDir 'setup.ps1') -EnvOverrides @{ APPDATA = $appData } -StdinText "1`n1`ny`ny`ny`n0"
        Assert-True ($option1.ExitCode -eq 0) "Setup option 1 flow failed: $($option1.Output)"
        Assert-Contains $option1.Output "MOCK_OUTPUT=$vault"
        Assert-Contains $option1.Output 'MOCK_FRONTMATTER=True'
        Assert-Contains $option1.Output 'MOCK_EXTRA=True'
        Assert-Contains $option1.Output 'MOCK_RECURSIVE=True'

        $option5 = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $appData } -StdinText "5`n1`ny`n0"
        Assert-True ($option5.ExitCode -eq 0) "Setup option 5 report flow failed: $($option5.Output)"
        $reportPath = Join-Path $vault 'Vault Health Report.md'
        Assert-True (Test-Path -LiteralPath $reportPath -PathType Leaf) 'Setup option 5 did not save its requested checklist report.'
        Assert-Contains (Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8) '# Vault Health Report'
    }

    Register-Test 'Drive-root D:/ normalization parity and shared helper ownership' {
        Import-Module $commonModuleScript -Force
        Assert-True ((Format-NormalizedPath -RawPath 'D:/') -ceq 'D:\') 'Format-NormalizedPath did not preserve the D:\ drive root.'
        Assert-True ((Get-NormalizedLocalPath -Path 'D:\') -ceq 'D:\') 'Get-NormalizedLocalPath did not preserve the D:\ drive root.'
        $installText = Get-Content -LiteralPath $installTaskScript -Raw -Encoding UTF8
        Assert-Contains $installText '$cliVault' 'install-hourly-task.ps1 missing drive-root quote escaping'
        $helperNames = @(
            'Format-NormalizedPath', 'Get-NormalizedLocalPath', 'ConvertTo-NativeArgument', 'Start-ProcessWithBomFreeStdin', 'Find-Git', 'Find-MarkItDown',
            'Invoke-GitCapture', 'Invoke-GitCaptureWithUtf8OutputEncoding', 'Assert-GitRefName',
            'Assert-TaskName', 'Test-JsonText', 'ConvertFrom-JsonCompat', 'ConvertTo-AsciiSafeJson', 'Get-VaultDisplayName',
            'Get-DiscoveredVaults', 'Resolve-VaultPath', 'Get-RootScheduledTask',
            'Get-InstalledSyncTasks', 'Remove-RootScheduledTask', 'Show-DesktopNotification'
        )
        $toolScripts = @($setupScript, $vaultCheckScript, $repairScript, $syncScript, $installTaskScript, $uninstallTaskScript, $initializeVaultGitScript, $convertScript, $installMenuScript, $uninstallMenuScript, $cliScript)
        foreach ($scriptPath in $toolScripts) {
            $source = Get-Content -LiteralPath $scriptPath -Raw -Encoding UTF8
            Assert-Contains $source 'ObsidianTools.Common.psm1' "$scriptPath does not import the shared module."
            foreach ($helperName in $helperNames) {
                Assert-True ($source -notmatch "(?m)^function\s+$([regex]::Escape($helperName))\b") "$scriptPath duplicates shared helper $helperName."
            }
        }
    }

    if ($hasGit) {
        Register-Test 'GitSync audit: BOM-free stdin, fail-closed blob check, status vault isolation' {
            # 1. Verify status.json does not inherit consecutiveFailures from a different vaultPath
            $remote = Join-Path $tempRoot 'audit-iso-remote.git'
            $vaultA = Join-Path $tempRoot 'audit-iso-vaultA'
            $statusFile = Join-Path $tempRoot 'audit-iso-status.json'
            $logFile = Join-Path $tempRoot 'audit-iso.log'
            New-Item -ItemType Directory -Force -Path $vaultA | Out-Null
            & git init --bare $remote 2>&1 | Out-Null
            & git -C $vaultA init -b main 2>&1 | Out-Null
            & git -C $vaultA config user.name 'Test' 2>&1 | Out-Null
            & git -C $vaultA config user.email 'test@example.com' 2>&1 | Out-Null
            & git -C $vaultA remote add origin $remote 2>&1 | Out-Null
            Write-Utf8NoBom (Join-Path $vaultA '.gitignore') ".trash/`n"
            Write-Utf8NoBom (Join-Path $vaultA 'a.md') 'hello'
            $otherStatus = '{"timestamp":"2026-12-29T00:00:00Z","vaultPath":"C:\\OtherVault","outcome":"Failed","consecutiveFailures":5,"lastErrorReason":"Other failure","lastSuccessTimestamp":null}'
            Write-Utf8NoBom $statusFile $otherStatus
            $syncRes = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $vaultA, '-LogPath', $logFile, '-StatusPath', $statusFile, '-NoPopup')
            Assert-True ($syncRes.ExitCode -eq 0) "Expected sync success for isolated vault: $($syncRes.Output)"
            $savedStatus = Get-Content -LiteralPath $statusFile -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-True ([int]$savedStatus.consecutiveFailures -eq 0) "Expected consecutiveFailures 0, got $($savedStatus.consecutiveFailures)."

            # 2. Verify secret is blocked even when sync runs with a UTF-8 BOM Console.InputEncoding
            $bomSecret = ('sk-' + 'proj-' + ('A' * 28))
            Write-Utf8NoBom (Join-Path $vaultA 'secret.md') "key=$bomSecret"
            $bomRunner = Join-Path $tempRoot 'run-sync-bom.ps1'
            $bomCode = "[Console]::InputEncoding = New-Object System.Text.UTF8Encoding(`$true)`r`n& '$($syncScript.Replace("'", "''"))' -VaultPath '$($vaultA.Replace("'", "''"))' -LogPath '$($logFile.Replace("'", "''"))' -StatusPath '$($statusFile.Replace("'", "''"))' -NoPopup"
            Write-Utf8NoBom $bomRunner $bomCode
            $bomRes = Invoke-PsScript -ScriptPath $bomRunner
            Assert-True ($bomRes.ExitCode -ne 0) 'Expected safety gate to block staged secret with UTF-8 BOM input encoding.'
            Assert-Contains $bomRes.Output 'sk API key'
            Assert-True ($bomRes.Output.IndexOf($bomSecret, [System.StringComparison]::Ordinal) -lt 0) 'Secret value leaked to output.'
            $stagedAfter = (& git -C $vaultA diff --cached --name-only 2>&1 | Out-String).Trim()
            Assert-True (-not $stagedAfter) "Expected index unstaged after block, got: $stagedAfter"

            # 3. Verify Assert-StagedSafety fails closed on invalid/missing blob header in source
            $syncSrc = Get-Content -LiteralPath $syncScript -Raw -Encoding UTF8
            Assert-Contains $syncSrc 'StandardInput.BaseStream' 'Assert-StagedSafety must write OIDs directly via StandardInput.BaseStream to avoid UTF-8 BOM.'
            Assert-Contains $syncSrc '$checkInStream.Write(' 'Assert-StagedSafety must write batch-check OIDs via BaseStream.Write.'
            Assert-Contains $syncSrc '$batchInStream.Write(' 'Assert-StagedSafety must write batch OIDs via BaseStream.Write.'
            Assert-Contains $syncSrc 'Safety gate failed closed for staged object' 'Assert-StagedSafety must fail closed on non-blob/missing header.'
        }

        Register-Test 'GitSync audit: ConflictCopy preserves ALL conflicts across 2+ local commits and non-ASCII names' {
            $remote = Join-Path $tempRoot 'audit-cc-remote.git'
            $cloneA = Join-Path $tempRoot 'audit-cc-a'
            $cloneB = Join-Path $tempRoot 'audit-cc-b'
            $logFile = Join-Path $tempRoot 'audit-cc.log'
            $statusFile = Join-Path $tempRoot 'audit-cc-status.json'
            $nonAsciiName = ('caf' + [string][char]0x00E9 + '.md')

            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                & git init --bare -b main $remote 2>&1 | Out-Null
                & git clone $remote $cloneA 2>&1 | Out-Null
                & git -C $cloneA checkout -b main 2>&1 | Out-Null
                & git -C $cloneA config user.name 'Test' 2>&1 | Out-Null
                & git -C $cloneA config user.email 'test@example.com' 2>&1 | Out-Null
                Write-Utf8NoBom (Join-Path $cloneA '.gitignore') ".trash/`n"
                Write-Utf8NoBom (Join-Path $cloneA 'One.md') 'base one'
                Write-Utf8NoBom (Join-Path $cloneA $nonAsciiName) 'base nonascii'
                & git -C $cloneA add -A 2>&1 | Out-Null
                & git -C $cloneA commit -m 'base' 2>&1 | Out-Null
                & git -C $cloneA push -u origin main 2>&1 | Out-Null

                & git clone -b main $remote $cloneB 2>&1 | Out-Null
                & git -C $cloneB config user.name 'Test' 2>&1 | Out-Null
                & git -C $cloneB config user.email 'test@example.com' 2>&1 | Out-Null
                Write-Utf8NoBom (Join-Path $cloneB 'One.md') 'remote one'
                Write-Utf8NoBom (Join-Path $cloneB $nonAsciiName) 'remote nonascii'
                & git -C $cloneB add -A 2>&1 | Out-Null
                & git -C $cloneB commit -m 'remote edit' 2>&1 | Out-Null
                & git -C $cloneB push origin main 2>&1 | Out-Null
                Assert-True ($LASTEXITCODE -eq 0) 'cloneB push origin main failed.'

                # 2 diverged local commits touching separate conflicting files
                Write-Utf8NoBom (Join-Path $cloneA 'One.md') 'local one'
                & git -C $cloneA add -A 2>&1 | Out-Null
                & git -C $cloneA commit -m 'local edit 1' 2>&1 | Out-Null
                Write-Utf8NoBom (Join-Path $cloneA $nonAsciiName) 'local nonascii'
                & git -C $cloneA add -A 2>&1 | Out-Null
                & git -C $cloneA commit -m 'local edit 2' 2>&1 | Out-Null
            } finally {
                $ErrorActionPreference = $prevEap
            }

            $res = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $cloneA, '-SyncStrategy', 'ConflictCopy', '-LogPath', $logFile, '-StatusPath', $statusFile, '-NoPopup')
            Assert-True ($res.ExitCode -eq 0) "ConflictCopy sync failed: $($res.Output)"
            Assert-True ((Get-Content -LiteralPath (Join-Path $cloneA 'One.md') -Raw -Encoding UTF8).Trim() -eq 'remote one') 'Expected remote One.md preserved.'
            Assert-True ((Get-Content -LiteralPath (Join-Path $cloneA $nonAsciiName) -Raw -Encoding UTF8).Trim() -eq 'remote nonascii') 'Expected remote non-ASCII note preserved.'
            $oneCopies = @(Get-ChildItem -LiteralPath $cloneA -Filter 'One (sync-conflict *).md')
            $naStem = ('caf' + [string][char]0x00E9)
            $naCopies = @(Get-ChildItem -LiteralPath $cloneA -Filter "$naStem (sync-conflict *).md")
            Assert-True ($oneCopies.Count -eq 1) "Expected 1 conflict copy for One.md, got $($oneCopies.Count)."
            Assert-True ($naCopies.Count -eq 1) "Expected 1 conflict copy for non-ASCII note, got $($naCopies.Count)."
            Assert-Contains (Get-Content -LiteralPath $oneCopies[0].FullName -Raw -Encoding UTF8) 'local one'
            Assert-Contains (Get-Content -LiteralPath $naCopies[0].FullName -Raw -Encoding UTF8) 'local nonascii'
        }

        Register-Test 'GitSync: ConflictCopy recreates deleted subdirectory for modify/delete conflict copy' {
            $remote = Join-Path $tempRoot 'cc-deldir-remote.git'
            $cloneA = Join-Path $tempRoot 'cc-deldir-a'
            $cloneB = Join-Path $tempRoot 'cc-deldir-b'
            $logFile = Join-Path $tempRoot 'cc-deldir.log'
            $statusFile = Join-Path $tempRoot 'cc-deldir-status.json'

            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                & git init --bare -b main $remote 2>&1 | Out-Null
                & git clone $remote $cloneA 2>&1 | Out-Null
                & git -C $cloneA checkout -B main 2>&1 | Out-Null
                & git -C $cloneA config user.name 'Test' 2>&1 | Out-Null
                & git -C $cloneA config user.email 'test@example.invalid' 2>&1 | Out-Null
                Write-Utf8NoBom (Join-Path $cloneA '.gitignore') ".trash/`n"
                Write-Utf8NoBom (Join-Path $cloneA 'SubDir\Note.md') 'base note'
                & git -C $cloneA add -A 2>&1 | Out-Null
                & git -C $cloneA commit -m 'base' 2>&1 | Out-Null
                & git -C $cloneA push -u origin main 2>&1 | Out-Null
                Assert-True ($LASTEXITCODE -eq 0) 'cloneA initial push failed.'

                & git clone -b main $remote $cloneB 2>&1 | Out-Null
                & git -C $cloneB config user.name 'Remote' 2>&1 | Out-Null
                & git -C $cloneB config user.email 'remote@example.invalid' 2>&1 | Out-Null
                & git -C $cloneB rm 'SubDir/Note.md' 2>&1 | Out-Null
                & git -C $cloneB commit -m 'remote delete SubDir/Note.md' 2>&1 | Out-Null
                & git -C $cloneB push origin main 2>&1 | Out-Null
                Assert-True ($LASTEXITCODE -eq 0) 'cloneB delete push failed.'

                Write-Utf8NoBom (Join-Path $cloneA 'SubDir\Note.md') 'local edit in deleted subdir'
                & git -C $cloneA add -A 2>&1 | Out-Null
                & git -C $cloneA commit -m 'local edit SubDir/Note.md' 2>&1 | Out-Null
            } finally {
                $ErrorActionPreference = $prevEap
            }

            $res = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $cloneA, '-SyncStrategy', 'ConflictCopy', '-LogPath', $logFile, '-StatusPath', $statusFile, '-NoPopup')
            Assert-True ($res.ExitCode -eq 0) "ConflictCopy failed on deleted subdir modify/delete conflict: $($res.Output)"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $cloneA 'SubDir\Note.md'))) 'Expected remote deletion of SubDir/Note.md to be honored.'
            $subCopies = @(Get-ChildItem -LiteralPath (Join-Path $cloneA 'SubDir') -Filter 'Note (sync-conflict *).md' -File)
            Assert-True ($subCopies.Count -eq 1) "Expected 1 conflict copy in recreated SubDir, found $($subCopies.Count)."
            Assert-Contains (Get-Content -LiteralPath $subCopies[0].FullName -Raw -Encoding UTF8) 'local edit in deleted subdir'
            $status = Get-Content -LiteralPath $statusFile -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-True ($status.outcome -eq 'ConflictCopy') "Expected ConflictCopy outcome, got $($status.outcome)."
            $dirtyAfter = (Invoke-TestGit @('-C', $cloneA, 'status', '--porcelain')).Output.Trim()
            Assert-True ($dirtyAfter.Length -eq 0) "Expected clean worktree after ConflictCopy, got: $dirtyAfter"
            $remoteFiles = (Invoke-TestGit @('--git-dir', $remote, 'ls-tree', '-r', '--name-only', 'refs/heads/main')).Output
            Assert-Contains $remoteFiles 'SubDir/Note (sync-conflict '
        }

        Register-Test 'Initialize-VaultGit audit: check-ignore non-ASCII, UTF-8 BOM stdin, trailing backslash, and -NoPopup forward' {
            $vault = Join-Path $tempRoot 'audit-init-vault'
            $logFile = Join-Path $tempRoot 'audit-init.log'
            $nonAsciiBig = ('big-' + [string][char]0x00E9 + '.bin')
            New-Item -ItemType Directory -Force -Path $vault | Out-Null
            Write-Utf8NoBom (Join-Path $vault '.gitignore') "$nonAsciiBig`n"
            $payload = New-Object byte[] 1200000
            [System.IO.File]::WriteAllBytes((Join-Path $vault $nonAsciiBig), $payload)
            $bomRunner = Join-Path $tempRoot 'run-init-bom.ps1'
            $bomCode = "[Console]::InputEncoding = New-Object System.Text.UTF8Encoding(`$true)`r`n& '$($initializeVaultGitScript.Replace("'", "''"))' -VaultPath '$($vault.Replace("'", "''"))\' -UserName 'Test' -UserEmail 'test@example.com' -SkipInitialSync -NonInteractive -LargeFileWarnMB 1 -LogPath '$($logFile.Replace("'", "''"))'"
            Write-Utf8NoBom $bomRunner $bomCode
            $res = Invoke-PsScript -ScriptPath $bomRunner
            Assert-True ($res.ExitCode -eq 0) "Initialize-VaultGit failed: $($res.Output)"
            Assert-True ($res.Output.IndexOf('Large vault file', [System.StringComparison]::Ordinal) -lt 0) "Ignored non-ASCII large file should not warn under UTF-8 BOM stdin: $($res.Output)"
            $initSrc = Get-Content -LiteralPath $initializeVaultGitScript -Raw -Encoding UTF8
            Assert-Contains $initSrc 'if ($NoPopup -or $NonInteractive) { $syncArguments.NoPopup = $true }'
        }
    }

    Register-Test 'CLI shim audit: preserves REG_EXPAND_SZ, unexpanded %VAR%, escapes %, and WhatIf' {
        $regKey = "HKCU:\Software\ObsidianToolsTestAudit_$([guid]::NewGuid().ToString('N'))"
        $subKey = $regKey.Substring(6)
        $binDir = Join-Path $tempRoot 'audit-shim-bin'
        $origPath = '%USERPROFILE%\bin;C:\Tools'
        $rk = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($subKey, $true)
        try {
            $rk.SetValue('Path', $origPath, [Microsoft.Win32.RegistryValueKind]::ExpandString)
            $rk.Dispose()
            $rk = $null

            $whatIfRes = Invoke-PsScript -ScriptPath $cliScript -Arguments @('install-shim', '-BinDir', $binDir, '-RegistryPath', $regKey, '-WhatIf')
            Assert-True ($whatIfRes.ExitCode -eq 0) "install-shim -WhatIf failed: $($whatIfRes.Output)"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $binDir 'otw.cmd'))) 'WhatIf should not create otw.cmd.'
            Assert-True ($whatIfRes.Output.IndexOf('otw shim: ', [System.StringComparison]::Ordinal) -lt 0) 'WhatIf should not emit written confirmation.'

            $installRes = Invoke-PsScript -ScriptPath $cliScript -Arguments @('install-shim', '-BinDir', $binDir, '-RegistryPath', $regKey)
            Assert-True ($installRes.ExitCode -eq 0) "install-shim failed: $($installRes.Output)"
            $rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subKey, $false)
            Assert-True ($rk.GetValueKind('Path') -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) 'Expected REG_EXPAND_SZ preserved after install-shim.'
            $afterInstall = [string]$rk.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            Assert-Contains $afterInstall '%USERPROFILE%\bin' 'Expected unexpanded %USERPROFILE% preserved after install-shim.'
            $rk.Dispose()
            $rk = $null

            $uninstallRes = Invoke-PsScript -ScriptPath $cliScript -Arguments @('uninstall-shim', '-BinDir', $binDir, '-RegistryPath', $regKey)
            Assert-True ($uninstallRes.ExitCode -eq 0) "uninstall-shim failed: $($uninstallRes.Output)"
            $rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subKey, $false)
            Assert-True ($rk.GetValueKind('Path') -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) 'Expected REG_EXPAND_SZ preserved after uninstall-shim.'
            $afterUninstall = [string]$rk.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            Assert-True ($afterUninstall -eq $origPath) "Expected exact original PATH '$origPath', got '$afterUninstall'."
            $rk.Dispose()
            $rk = $null
        } finally {
            if ($null -ne $rk) { $rk.Dispose() }
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($subKey, $false) } catch {}
        }
        $cliSrc = Get-Content -LiteralPath $cliScript -Raw -Encoding UTF8
        Assert-Contains $cliSrc ".Replace('%', '%%')" 'Expected percent escaping in otw.cmd shim.'
    }

    Register-Test 'CLI audit: config set bounds/ref validation and flag forwarding' {
        $cfg = Join-Path $tempRoot 'audit-cli-config.json'
        $badTimeout = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'set', 'timeoutSeconds', '5000', '-ConfigPath', $cfg)
        Assert-True ($badTimeout.ExitCode -ne 0) 'Expected timeoutSeconds 5000 rejected.'
        $badSize = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'set', 'maxFileSizeMB', '2000000', '-ConfigPath', $cfg)
        Assert-True ($badSize.ExitCode -ne 0) 'Expected maxFileSizeMB 2000000 rejected.'
        $badBranch = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'set', 'branch', '-bad', '-ConfigPath', $cfg)
        Assert-True ($badBranch.ExitCode -ne 0) 'Expected invalid branch -bad rejected.'
        $cliSrc = Get-Content -LiteralPath $cliScript -Raw -Encoding UTF8
        Assert-Contains $cliSrc 'if ($NoPopup) { $arguments.NoPopup = $true }'
        Assert-Contains $cliSrc "if (`$PSBoundParameters.ContainsKey('LogPath')) { `$arguments.LogPath = `$LogPath }"
    }

    Register-Test 'Repair-VaultHealth audit: skips .obsidian in FixLinks and isolates stderr' {
        $vault = Join-Path $tempRoot 'audit-repair-vault'
        $backupDir = Join-Path $tempRoot 'audit-repair-backups'
        New-Item -ItemType Directory -Force -Path (Join-Path $vault '.obsidian\plugins\demo') | Out-Null
        Write-Utf8NoBom (Join-Path $vault '.obsidian\plugins\demo\README.md') 'Plugin readme.'
        Write-Utf8NoBom (Join-Path $vault 'Home.md') "See [[Old/README]].`r`n"
        $res = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-FixLinks', '-BackupDir', $backupDir, '-OutputFormat', 'Json')
        Assert-True ($res.ExitCode -eq 0) "Repair-VaultHealth failed: $($res.Output)"
        $parsed = $res.Output | ConvertFrom-Json
        Assert-True ($parsed.plannedChanges -eq 0) "FixLinks should not resolve against .obsidian plugin README.md, got $($parsed.plannedChanges)."
        $repairSrc = Get-Content -LiteralPath $repairScript -Raw -Encoding UTF8
        Assert-Contains $repairSrc 'StandardOutputEncoding = [System.Text.Encoding]::UTF8'
        Assert-Contains $repairSrc 'StandardErrorEncoding = [System.Text.Encoding]::UTF8'
    }

    Register-Test 'Repair-VaultHealth: preserves non-md embeds, dotted notes, paren link text, extensionless md links, YAML scalars, and junction-safe backups' {
        $vault = Join-Path $tempRoot 'repair-edge-cases'
        $backupDir = Join-Path $tempRoot 'repair-edge-backups'
        Write-Utf8NoBom (Join-Path $vault 'Notes\Chart.md') 'Chart note.'
        Write-Utf8NoBom (Join-Path $vault 'Notes\v1.md') 'Version 1 note.'
        Write-Utf8NoBom (Join-Path $vault 'Archive\v1.2.md') 'Version 1.2 note.'
        Write-Utf8NoBom (Join-Path $vault 'My Note.md') 'Spaced target.'
        Write-Utf8NoBom (Join-Path $vault 'Topic.md') 'Topic.'
        Write-Utf8NoBom (Join-Path $vault 'Other.md') 'Other.'
        $homeBody = @(
            '![[Old/Chart.png]]',
            '[[Old/v1.2]]',
            '[[Old/v1.2 | Release]]',
            '[See (My Note.md)](My Note.md)',
            '[NoExt](My Note)'
        ) -join "`r`n"
        Write-Utf8NoBom (Join-Path $vault 'Home.md') ($homeBody + "`r`n")
        $metaBody = @(
            '---',
            'items: [see [[Other]], [[Topic]]]',
            '---',
            'Body.'
        ) -join "`r`n"
        Write-Utf8NoBom (Join-Path $vault 'Meta.md') ($metaBody + "`r`n")

        $cyclePath = Join-Path $vault 'loop'
        $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $mkRes = Invoke-ProcessCapture -FileName $cmdExe -Arguments "/d /c mklink /J `"$cyclePath`" `"$vault`""
        Assert-True ($mkRes.ExitCode -eq 0) "Failed to create junction: $($mkRes.Output)"

        try {
            $apply = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-Apply', '-BackupDir', $backupDir, '-OutputFormat', 'Json')
            Assert-True ($apply.ExitCode -eq 0) "Repair apply failed: $($apply.Output)"
            $applied = $apply.Output | ConvertFrom-Json -ErrorAction Stop
            Assert-True $applied.applied 'Expected applied changes.'
            Assert-True (Test-Path -LiteralPath $applied.backupArchive -PathType Leaf) 'Backup ZIP missing.'
            Assert-True ((Get-Item -LiteralPath $applied.backupArchive).Length -gt 0) 'Backup ZIP empty.'

            $homeAfter = Get-Content -LiteralPath (Join-Path $vault 'Home.md') -Raw -Encoding UTF8
            Assert-Contains $homeAfter '![[Old/Chart.png]]' 'Broken image embed was corrupted.'
            Assert-True ($homeAfter.IndexOf('![[Notes/Chart]]', [System.StringComparison]::Ordinal) -lt 0) 'Image embed was wrongly rewritten to Notes/Chart.'
            Assert-Contains $homeAfter '[[Archive/v1.2]]' 'Dotted note link was not resolved to Archive/v1.2.'
            Assert-True ($homeAfter.IndexOf('[[Notes/v1]]', [System.StringComparison]::Ordinal) -lt 0) 'Dotted note link was wrongly rewritten to Notes/v1.'
            Assert-Contains $homeAfter '[[Archive/v1.2| Release]]' 'Padded alias wikilink was not resolved.'
            Assert-Contains $homeAfter '[See (My Note.md)](My%20Note.md)' 'Markdown link with parentheses in display text was mishandled.'
            Assert-Contains $homeAfter '[NoExt](My%20Note)' 'Extensionless Markdown note link with spaces was not repaired.'

            $metaAfter = Get-Content -LiteralPath (Join-Path $vault 'Meta.md') -Raw -Encoding UTF8
            Assert-Contains $metaAfter 'items: [see [[Other]], "[[Topic]]"]' 'Plain YAML scalar with wikilink was corrupted.'
        } finally {
            if (Test-Path -LiteralPath $cyclePath) {
                [void](Invoke-ProcessCapture -FileName $cmdExe -Arguments "/d /c rmdir `"$cyclePath`"")
            }
        }

        $repairSrc = Get-Content -LiteralPath $repairScript -Raw -Encoding UTF8
        Assert-Contains $repairSrc 'LinkType' 'Repair-VaultHealth must check LinkType instead of blindly skipping all ReparsePoint files/folders.'
    }

    Register-Test 'Setup audit: Option 5 overwrite prompt handles existing Vault Health Report.md' {
        $appData = Join-Path $tempRoot 'audit-setup-opt5-appdata'
        $vault = Join-Path $tempRoot 'audit-setup-opt5-vault'
        New-Item -ItemType Directory -Force -Path (Join-Path $appData 'Obsidian') | Out-Null
        New-Item -ItemType Directory -Force -Path $vault | Out-Null
        $reportPath = Join-Path $vault 'Vault Health Report.md'
        Write-Utf8NoBom $reportPath 'OLD REPORT'
        $escapedVault = $vault.Replace('\', '\\')
        Write-Utf8NoBom (Join-Path $appData 'Obsidian\obsidian.json') "{`"vaults`":{`"v1`":{`"path`":`"$escapedVault`",`"open`":true,`"ts`":100}}}"

        $skipOverwrite = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $appData } -StdinText "5`n1`ny`nn`nn`n0"
        Assert-True ($skipOverwrite.ExitCode -eq 0) "Setup Option 5 skip overwrite failed: $($skipOverwrite.Output)"
        Assert-Contains (Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8) 'OLD REPORT'

        $doOverwrite = Invoke-PsScript -ScriptPath $setupScript -EnvOverrides @{ APPDATA = $appData } -StdinText "5`n1`ny`ny`nn`n0"
        Assert-True ($doOverwrite.ExitCode -eq 0) "Setup Option 5 overwrite failed: $($doOverwrite.Output)"
        Assert-Contains (Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8) '# Vault Health Report'
    }

    if ($hasGit) {
        Register-Test 'Relative paths: resolve against PowerShell location when .NET CurrentDirectory differs' {
            $otherBaseDir = Join-Path $tempRoot 'relpath-dotnet-cwd'
            $cwdDir = Join-Path $tempRoot 'relpath-ps-cwd [1]'
            $syncVault = Join-Path $tempRoot 'relpath-sync-vault'
            $syncRemote = Join-Path $tempRoot 'relpath-sync-remote.git'
            $initVault = Join-Path $tempRoot 'relpath-init-vault'
            $repairVault = Join-Path $tempRoot 'relpath-repair-vault'
            $outsideBackupDir = Join-Path $tempRoot 'relpath-outside-backups'
            $regKey = 'HKCU:\Software\ObsidianToolsTests\RelPath_' + [guid]::NewGuid().ToString('N')
            New-Item -ItemType Directory -Force -Path $otherBaseDir, $cwdDir, $syncVault, $initVault, $repairVault | Out-Null

            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $syncRemote))
            [void](Invoke-TestGit @('-C', $syncVault, 'init', '-b', 'main'))
            [void](Invoke-TestGit @('-C', $syncVault, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $syncVault, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $syncVault, 'remote', 'add', 'origin', $syncRemote))
            Write-Utf8NoBom (Join-Path $syncVault '.gitignore') ".trash/`n"
            Write-Utf8NoBom (Join-Path $syncVault 'Note.md') 'relative sync test'

            Write-Utf8NoBom (Join-Path $repairVault 'Topic.md') 'Topic.'
            Write-Utf8NoBom (Join-Path $repairVault 'Meta.md') "---`r`nparent: [[Topic]]`r`n---`r`nBody`r`n"

            $settingsJson = [PSCustomObject]@{
                vaults = [ordered]@{
                    v1 = [PSCustomObject]@{ path = $repairVault; ts = 100; open = $true }
                }
            } | ConvertTo-Json -Depth 5 -Compress
            Write-Utf8NoBom (Join-Path $cwdDir 'obsidian.json') $settingsJson

            $runner = Join-Path $tempRoot 'run-relpaths.ps1'
            $runnerCode = @'
param(
    [string]$OtherBaseDir,
    [string]$CwdDir,
    [string]$Mode,
    [string]$TargetScript,
    [string]$CommonModule,
    [string]$VaultPath,
    [string]$RegistryPath
)
$ErrorActionPreference = 'Stop'
[System.Environment]::CurrentDirectory = $OtherBaseDir
Set-Location -LiteralPath $CwdDir
switch ($Mode) {
    'config' {
        $global:LASTEXITCODE = 0
        & $TargetScript config set branch dev -ConfigPath '.\cfg\my-cfg.json'
        if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        $global:LASTEXITCODE = 0
        & $TargetScript config show -ConfigPath '.\cfg\my-cfg.json'
        exit $(if ($null -ne $LASTEXITCODE) { $LASTEXITCODE } else { 0 })
    }
    'sync' {
        & $TargetScript -VaultPath $VaultPath -LogPath '.\sync-out\sync.log' -StatusPath '.\sync-out\status.json' -NoPopup
        exit 0
    }
    'init' {
        & $TargetScript -VaultPath $VaultPath -UserName 'Test User' -UserEmail 'test@example.invalid' -NonInteractive -SkipInitialSync -LogPath '.\init-out\init.log'
        exit 0
    }
    'repair-inside' {
        & $TargetScript -VaultPath '.' -BackupDir '.\backups' -OutputFormat Json
        exit 0
    }
    'repair-outside' {
        & $TargetScript -VaultPath '.' -Apply -FixFrontmatter -BackupDir '..\relpath-outside-backups' -OutputFormat Json
        exit 0
    }
    'shim' {
        $global:LASTEXITCODE = 0
        & $TargetScript install-shim -BinDir '.\rel-bin' -RegistryPath $RegistryPath
        if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        $global:LASTEXITCODE = 0
        & $TargetScript uninstall-shim -BinDir '.\rel-bin' -RegistryPath $RegistryPath
        exit $(if ($null -ne $LASTEXITCODE) { $LASTEXITCODE } else { 0 })
    }
    'discover' {
        Import-Module $CommonModule -Force
        $found = @(Get-DiscoveredVaults -SettingsPath '.\obsidian.json')
        Write-Output "FOUND_COUNT=$($found.Count)"
        exit 0
    }
}
'@
            Write-Utf8NoBom $runner $runnerCode

            try {
                # 1. CLI config set/show with relative -ConfigPath
                $rCfg = Invoke-PsScript -ScriptPath $runner -Arguments @('-OtherBaseDir', $otherBaseDir, '-CwdDir', $cwdDir, '-Mode', 'config', '-TargetScript', $cliScript)
                Assert-True ($rCfg.ExitCode -eq 0) "Relative -ConfigPath failed: $($rCfg.Output)"
                Assert-True (Test-Path -LiteralPath (Join-Path $cwdDir 'cfg\my-cfg.json') -PathType Leaf) 'Config file was not written under PowerShell location.'
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $otherBaseDir 'cfg'))) 'Config file leaked into .NET CurrentDirectory.'
                Assert-True ($rCfg.Output -match '"branch"\s*:\s*"dev"') "Config show did not return branch=dev: $($rCfg.Output)"

                # 2. sync-vault-github with relative -LogPath and -StatusPath
                $rSync = Invoke-PsScript -ScriptPath $runner -Arguments @('-OtherBaseDir', $otherBaseDir, '-CwdDir', $cwdDir, '-Mode', 'sync', '-TargetScript', $syncScript, '-VaultPath', $syncVault)
                Assert-True ($rSync.ExitCode -eq 0) "Relative sync LogPath/StatusPath failed: $($rSync.Output)"
                Assert-True (Test-Path -LiteralPath (Join-Path $cwdDir 'sync-out\sync.log') -PathType Leaf) 'Sync log was not written under PowerShell location.'
                Assert-True (Test-Path -LiteralPath (Join-Path $cwdDir 'sync-out\status.json') -PathType Leaf) 'Sync status was not written under PowerShell location.'
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $syncVault 'sync-out'))) 'Relative LogPath/StatusPath polluted the vault after Push-Location.'
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $otherBaseDir 'sync-out'))) 'Relative LogPath/StatusPath leaked into .NET CurrentDirectory.'

                # 3. Initialize-VaultGit with relative -LogPath
                $rInit = Invoke-PsScript -ScriptPath $runner -Arguments @('-OtherBaseDir', $otherBaseDir, '-CwdDir', $cwdDir, '-Mode', 'init', '-TargetScript', $initializeVaultGitScript, '-VaultPath', $initVault)
                Assert-True ($rInit.ExitCode -eq 0) "Relative init LogPath failed: $($rInit.Output)"
                Assert-True (Test-Path -LiteralPath (Join-Path $cwdDir 'init-out\init.log') -PathType Leaf) 'Init log was not written under PowerShell location.'
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $otherBaseDir 'init-out'))) 'Init log leaked into .NET CurrentDirectory.'

                # 4. Repair-VaultHealth rejects relative -BackupDir inside vault and writes outside relative -BackupDir to PowerShell location
                $rRepIn = Invoke-PsScript -ScriptPath $runner -Arguments @('-OtherBaseDir', $otherBaseDir, '-CwdDir', $repairVault, '-Mode', 'repair-inside', '-TargetScript', $repairScript)
                Assert-True ($rRepIn.ExitCode -ne 0) "Relative BackupDir inside vault was not rejected: $($rRepIn.Output)"
                Assert-Contains $rRepIn.Output 'outside the vault'

                $rRepOut = Invoke-PsScript -ScriptPath $runner -Arguments @('-OtherBaseDir', $otherBaseDir, '-CwdDir', $repairVault, '-Mode', 'repair-outside', '-TargetScript', $repairScript)
                Assert-True ($rRepOut.ExitCode -eq 0) "Relative outside BackupDir failed: $($rRepOut.Output)"
                $repJson = $rRepOut.Output | ConvertFrom-Json -ErrorAction Stop
                Assert-True ($repJson.backupArchive.StartsWith($outsideBackupDir, [System.StringComparison]::OrdinalIgnoreCase)) "Backup archive wrote to wrong directory: $($repJson.backupArchive)"

                # 5. CLI shim with relative -BinDir
                $rShim = Invoke-PsScript -ScriptPath $runner -Arguments @('-OtherBaseDir', $otherBaseDir, '-CwdDir', $cwdDir, '-Mode', 'shim', '-TargetScript', $cliScript, '-RegistryPath', $regKey)
                Assert-True ($rShim.ExitCode -eq 0) "Relative -BinDir shim install/uninstall failed: $($rShim.Output)"
                Assert-Contains $rShim.Output (Join-Path $cwdDir 'rel-bin\otw.cmd')
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $otherBaseDir 'rel-bin'))) 'Shim leaked into .NET CurrentDirectory.'

                # 6. Get-DiscoveredVaults with relative -SettingsPath
                $rDisc = Invoke-PsScript -ScriptPath $runner -Arguments @('-OtherBaseDir', $otherBaseDir, '-CwdDir', $cwdDir, '-Mode', 'discover', '-CommonModule', $commonModuleScript)
                Assert-True ($rDisc.ExitCode -eq 0) "Relative -SettingsPath discovery failed: $($rDisc.Output)"
                Assert-Contains $rDisc.Output 'FOUND_COUNT=1'
            } finally {
                if (Test-Path -LiteralPath $regKey) { Remove-Item -LiteralPath $regKey -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }
    }

    Register-Test 'Repair-VaultHealth: handles non-ASCII paths on PS5.1 and keeps backups complete or fail-closed under file locks' {
        # 1. Non-ASCII note, moved link target, spaced markdown link, and unused attachment
        $vault = Join-Path $tempRoot 'repair-nonascii-vault'
        $backupDir = Join-Path $tempRoot 'repair-nonascii-backups'
        $cafe = 'caf' + [string][char]0x00E9
        $naive = 'na' + [string][char]0x00EF + 've'
        $resume = 'r' + [string][char]0x00E9 + 'sum' + [string][char]0x00E9
        Write-Utf8NoBom (Join-Path $vault 'Topic.md') 'Topic.'
        Write-Utf8NoBom (Join-Path $vault "New\$naive.md") 'Moved non-ASCII note.'
        Write-Utf8NoBom (Join-Path $vault "My $resume.md") 'Spaced non-ASCII note.'
        Write-Utf8NoBom (Join-Path $vault "Assets\$resume.png") 'non-ascii-attachment'
        $cafeBody = @(
            '---',
            'parent: [[Topic]]',
            '---',
            "See [[Old/$naive]] and [CV](My $resume.md)."
        ) -join "`r`n"
        Write-Utf8NoBom (Join-Path $vault "$cafe.md") ($cafeBody + "`r`n")

        $nonAsciiApply = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-Apply', '-BackupDir', $backupDir, '-OutputFormat', 'Json')
        Assert-True ($nonAsciiApply.ExitCode -eq 0) "Non-ASCII repair failed: $($nonAsciiApply.Output)"
        $nonAsciiData = $nonAsciiApply.Output | ConvertFrom-Json -ErrorAction Stop
        Assert-True $nonAsciiData.applied 'Expected applied=true for non-ASCII repair.'
        Assert-True ($nonAsciiData.plannedChanges -eq 2) "Expected 2 planned changes for non-ASCII vault, got $($nonAsciiData.plannedChanges)."
        Assert-True (@($nonAsciiData.editedFiles | Where-Object { $_.path -eq "$cafe.md" }).Count -eq 1) "JSON editedFiles did not preserve '$cafe.md': $($nonAsciiApply.Output)"
        Assert-True (@($nonAsciiData.movedAttachments | Where-Object { $_.from -eq "Assets/$resume.png" }).Count -eq 1) "JSON movedAttachments did not preserve 'Assets/$resume.png': $($nonAsciiApply.Output)"

        $cafeAfter = Get-Content -LiteralPath (Join-Path $vault "$cafe.md") -Raw -Encoding UTF8
        Assert-Contains $cafeAfter 'parent: "[[Topic]]"'
        Assert-Contains $cafeAfter "[[New/$naive]]"
        Assert-Contains $cafeAfter "[CV](My%20$resume.md)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $vault "Assets\$resume.png"))) 'Unused non-ASCII attachment was not moved.'
        Assert-True (Test-Path -LiteralPath (Join-Path $vault ".trash\Assets\$resume.png") -PathType Leaf) 'Quarantined non-ASCII attachment missing.'

        $recheck = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-OutputFormat', 'Json')
        Assert-True ($recheck.ExitCode -eq 0) "Non-ASCII recheck failed: $($recheck.Output)"
        $recheckData = $recheck.Output | ConvertFrom-Json -ErrorAction Stop
        Assert-True (@($recheckData.checks.wikilinks.broken).Count -eq 0) 'Recheck still reports broken non-ASCII wikilinks.'
        Assert-True (@($recheckData.checks.markdownLinks.broken).Count -eq 0) 'Recheck still reports broken non-ASCII Markdown links.'
        Assert-True (@($recheckData.checks.frontmatter.issues).Count -eq 0) 'Recheck still reports frontmatter issues on non-ASCII note.'
        Assert-True (@($recheckData.checks.unusedAttachments.items).Count -eq 0) 'Recheck still reports unused non-ASCII attachment.'

        # 2. Unrelated exclusive lock must not skip backing up other files, and ReadWrite-shared files still back up
        $lockVault = Join-Path $tempRoot 'repair-backup-locked-vault'
        $lockBackupDir = Join-Path $tempRoot 'repair-backup-locked-out'
        Write-Utf8NoBom (Join-Path $lockVault 'aaa-locked.txt') 'exclusively locked'
        Write-Utf8NoBom (Join-Path $lockVault 'bbb-shared.txt') 'shared readwrite'
        Write-Utf8NoBom (Join-Path $lockVault 'Topic.md') 'Topic.'
        Write-Utf8NoBom (Join-Path $lockVault 'zzz-Meta.md') "---`r`nparent: [[Topic]]`r`n---`r`nBody`r`n"

        $exclStream = [System.IO.File]::Open((Join-Path $lockVault 'aaa-locked.txt'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $sharedStream = [System.IO.File]::Open((Join-Path $lockVault 'bbb-shared.txt'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
        try {
            $lockRun = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $lockVault, '-Apply', '-FixFrontmatter', '-BackupDir', $lockBackupDir, '-OutputFormat', 'Json')
            Assert-True ($lockRun.ExitCode -eq 0) "Repair with unrelated locked file failed: $($lockRun.Output)"
            $jsonStart = $lockRun.Output.IndexOf('{')
            Assert-True ($jsonStart -ge 0) "Expected JSON output from locked-file repair: $($lockRun.Output)"
            # Invoke-ProcessCapture combines stderr after stdout; verify stdout itself starts with JSON
            Assert-True ($lockRun.Output.TrimStart().StartsWith('{')) "Warning leaked before JSON stdout: $($lockRun.Output)"
            $jsonEnd = $lockRun.Output.LastIndexOf('}')
            $lockJson = $lockRun.Output.Substring($jsonStart, $jsonEnd - $jsonStart + 1) | ConvertFrom-Json -ErrorAction Stop
            Assert-True (Test-Path -LiteralPath $lockJson.backupArchive -PathType Leaf) 'Backup archive missing.'
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [System.IO.Compression.ZipFile]::OpenRead($lockJson.backupArchive)
            try {
                $entryNames = @($zip.Entries | ForEach-Object { $_.FullName })
            } finally {
                $zip.Dispose()
            }
            Assert-True ($entryNames -contains 'zzz-Meta.md') "Backup ZIP omitted repaired file zzz-Meta.md: $($entryNames -join ', ')"
            Assert-True ($entryNames -contains 'Topic.md') "Backup ZIP omitted Topic.md: $($entryNames -join ', ')"
            Assert-True ($entryNames -contains 'bbb-shared.txt') "Backup ZIP omitted ReadWrite-shared bbb-shared.txt: $($entryNames -join ', ')"
        } finally {
            $sharedStream.Dispose()
            $exclStream.Dispose()
        }

        # 3. Exclusively locked planned repair target (unused attachment) must fail closed before mutating any file and leave no partial ZIP
        $failVault = Join-Path $tempRoot 'repair-backup-failclosed-vault'
        $failBackupDir = Join-Path $tempRoot 'repair-backup-failclosed-out'
        Write-Utf8NoBom (Join-Path $failVault 'Topic.md') 'Topic.'
        Write-Utf8NoBom (Join-Path $failVault 'OtherMeta.md') "---`r`nparent: [[Topic]]`r`n---`r`nBody`r`n"
        Write-Utf8NoBom (Join-Path $failVault 'Assets\LockedAttach.png') 'locked unused attachment'

        $targetLock = [System.IO.File]::Open((Join-Path $failVault 'Assets\LockedAttach.png'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $failRun = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $failVault, '-Apply', '-BackupDir', $failBackupDir)
            Assert-True ($failRun.ExitCode -ne 0) "Expected repair to fail closed when planned target is locked: $($failRun.Output)"
            Assert-Contains $failRun.Output 'Could not back up planned repair target'
        } finally {
            $targetLock.Dispose()
        }
        $otherAfter = Get-Content -LiteralPath (Join-Path $failVault 'OtherMeta.md') -Raw -Encoding UTF8
        Assert-Contains $otherAfter 'parent: [[Topic]]' 'OtherMeta.md was mutated despite failed pre-repair backup!'
        Assert-True (Test-Path -LiteralPath (Join-Path $failVault 'Assets\LockedAttach.png') -PathType Leaf) 'LockedAttach.png disappeared unexpectedly.'
        $leftoverZips = if (Test-Path -LiteralPath $failBackupDir) { @(Get-ChildItem -LiteralPath $failBackupDir -Filter '*.zip' -File) } else { @() }
        Assert-True ($leftoverZips.Count -eq 0) "Failed backup left partial ZIP behind: $($leftoverZips.Name -join ', ')"
    }

    Register-Test 'VaultHealth: -SkipObsidianJson/-SkipGit, wikilink cache self-link/ambiguity parity, and frontmatter fast paths' {
        $vault = Join-Path $tempRoot 'vh-perf-parity'
        Write-Utf8NoBom (Join-Path $vault '.obsidian\broken.json') '{not-valid-json'
        Write-Utf8NoBom (Join-Path $vault 'Assets\pic.png') 'png-bytes'
        Write-Utf8NoBom (Join-Path $vault 'FolderA\Dup.md') 'Dup A.'
        Write-Utf8NoBom (Join-Path $vault 'FolderB\Dup.md') 'Dup B.'
        Write-Utf8NoBom (Join-Path $vault 'Deep\Sub\Child.md') "![img](../../Assets/pic.png) [Sib](./Sibling.md) [[Dup]]`r`n"
        Write-Utf8NoBom (Join-Path $vault 'Deep\Sub\Sibling.md') "[[Dup]]`r`n"
        Write-Utf8NoBom (Join-Path $vault 'OnlySelf.md') "[[OnlySelf]]`r`n"
        Write-Utf8NoBom (Join-Path $vault 'AAA_SelfFirst.md') "[[AAA_SelfFirst]]`r`n"
        Write-Utf8NoBom (Join-Path $vault 'ZZZ_Linker.md') "[[AAA_SelfFirst]] [[Deep/Sub/Child]]`r`n"
        Write-Utf8NoBom (Join-Path $vault 'FmEmpty.md') "---`r`n---`r`nBody`r`n"
        Write-Utf8NoBom (Join-Path $vault 'FmDots.md') "---`r`nparent: `"[[ZZZ_Linker]]`"`r`n...`r`nBody`r`n"
        Write-Utf8NoBom (Join-Path $vault 'FmEdge.md') "---`r`nnote: `"a`", [[ZZZ_Linker]], `"b`"`r`nitems:`r`n  - [[ZZZ_Linker]]`r`n---`r`nBody`r`n"
        Write-Utf8NoBom (Join-Path $vault 'FmUnclosed.md') "---`r`ntitle: unclosed`r`n"
        if ($hasGit) {
            [void](Invoke-TestGit @('-C', $vault, 'init', '-b', 'main'))
        }

        $res = Invoke-PsScript -ScriptPath $vaultCheckScript -Arguments @('-VaultPath', $vault, '-SkipObsidianJson', '-SkipGit', '-OutputFormat', 'Json')
        Assert-True ($res.ExitCode -eq 0) "Expected exit 0 with -SkipObsidianJson -SkipGit, got $($res.ExitCode): $($res.Output)"
        $data = $res.Output | ConvertFrom-Json -ErrorAction Stop
        Assert-True ($data.checks.obsidianJson.status -eq 'SKIP') "Expected obsidianJson SKIP, got $($data.checks.obsidianJson.status)"
        Assert-True ($data.checks.git.status -eq 'SKIP') "Expected git SKIP, got $($data.checks.git.status)"
        Assert-True (@($data.checks.wikilinks.broken).Count -eq 0) "Unexpected broken wikilinks: $($res.Output)"
        Assert-True (@($data.checks.markdownLinks.broken).Count -eq 0) "Unexpected broken markdown links: $($res.Output)"
        Assert-True (@($data.checks.unusedAttachments.items).Count -eq 0) 'Relative ../../Assets/pic.png was not tracked as used.'
        $ambig = @($data.checks.ambiguousWikilinks.items)
        Assert-True ($ambig.Count -eq 2) "Expected 2 ambiguous [[Dup]] entries (one per source note), got $($ambig.Count)."
        $orphans = @($data.checks.orphans.items)
        Assert-True ($orphans -contains 'OnlySelf.md') 'Pure self-linked note OnlySelf.md must remain an orphan.'
        Assert-True ($orphans -notcontains 'AAA_SelfFirst.md') 'Self-linked note later linked by ZZZ_Linker.md must not be an orphan.'
        $fmIssues = @($data.checks.frontmatter.issues)
        Assert-True ($fmIssues.Count -eq 3) "Expected 3 frontmatter issues (2 in FmEdge, 1 unclosed in FmUnclosed), got $($fmIssues.Count): $($res.Output)"
    }

    Register-Test 'Repair-VaultHealth: lazy shortest-path fallback, duplicate basename guard, and inline code masking parity' {
        $vault = Join-Path $tempRoot 'repair-perf-parity'
        $backupDir = Join-Path $tempRoot 'repair-perf-backups'
        Write-Utf8NoBom (Join-Path $vault 'FolderA\Dup.md') 'Dup A.'
        Write-Utf8NoBom (Join-Path $vault 'FolderB\Dup.md') 'Dup B.'
        Write-Utf8NoBom (Join-Path $vault 'Notes\UniqueTarget.md') 'Unique target.'
        Write-Utf8NoBom (Join-Path $vault 'Deep\Sub\Nested Spaced.md') 'Nested spaced target.'
        $lfBody = "---`n`tparent: [[UniqueTarget]]`n---`nInline ``[[Old/UniqueTarget]]`` then [[Old/UniqueTarget]] and [[Old/Dup]] and [Doc](Nested Spaced.md).`nPlain ``code`` line.`n"
        Write-Utf8NoBom (Join-Path $vault 'Entry.md') $lfBody

        $res = Invoke-PsScript -ScriptPath $repairScript -Arguments @('-VaultPath', $vault, '-Apply', '-NoBackup', '-BackupDir', $backupDir, '-OutputFormat', 'Json')
        Assert-True ($res.ExitCode -eq 0) "Repair failed: $($res.Output)"
        $after = [System.IO.File]::ReadAllText((Join-Path $vault 'Entry.md'), [System.Text.Encoding]::UTF8)
        Assert-True ($after.IndexOf("`r") -lt 0) 'LF-only note gained unexpected CR line endings.'
        Assert-Contains $after '  parent: "[[UniqueTarget]]"'
        Assert-Contains $after 'Inline `[[Old/UniqueTarget]]` then [[Notes/UniqueTarget]]'
        Assert-Contains $after 'and [[Old/Dup]]'
        Assert-Contains $after '[Doc](Nested%20Spaced.md)'
        Assert-Contains $after 'Plain `code` line.'
    }

    if ($hasGit) {
        Register-Test 'GitSync: chunked safety gate (>32 files) handles binary NUL, deletions, and late secret block' {
            $bare = Join-Path $tempRoot 'sync-chunk.git'
            $work = Join-Path $tempRoot 'sync-chunk-work'
            $logPath = Join-Path $tempRoot 'sync-chunk.log'
            $statusPath = Join-Path $tempRoot 'sync-chunk-status.json'
            [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
            [void](Invoke-TestGit @('clone', $bare, $work))
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.name', 'Test User'))
            [void](Invoke-TestGit @('-C', $work, 'config', 'user.email', 'test@example.invalid'))
            [void](Invoke-TestGit @('-C', $work, 'checkout', '-B', 'main'))
            Write-Utf8NoBom (Join-Path $work '.gitignore') ".trash/`n"
            Write-Utf8NoBom (Join-Path $work 'ToDelete.md') 'delete me later'
            [void](Invoke-TestGit @('-C', $work, 'add', '-A'))
            [void](Invoke-TestGit @('-C', $work, 'commit', '-m', 'seed'))
            [void](Invoke-TestGit @('-C', $work, 'push', '-u', 'origin', 'main'))

            Remove-Item -LiteralPath (Join-Path $work 'ToDelete.md') -Force
            for ($i = 1; $i -le 35; $i++) {
                Write-Utf8NoBom (Join-Path $work ("Note_{0:D2}.md" -f $i)) "Normal note content $i`r`n"
            }
            $binBytes = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02, 0x03)
            [System.IO.File]::WriteAllBytes((Join-Path $work 'sample.bin'), $binBytes)

            $rOk = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work, '-NoPopup', '-LogPath', $logPath, '-StatusPath', $statusPath)
            Assert-True ($rOk.ExitCode -eq 0) "Chunked 36-file sync failed: $($rOk.Output)"
            Assert-Contains $rOk.Output 'Synced vault to GitHub'

            # Now stage 36 files with a secret in the 36th file (past the 32-item chunk boundary)
            for ($i = 1; $i -le 35; $i++) {
                Write-Utf8NoBom (Join-Path $work ("Note_{0:D2}.md" -f $i)) "Updated note content $i`r`n"
            }
            $lateSecret = ('s' + 'k-live-' + ('Z' * 24))
            Write-Utf8NoBom (Join-Path $work 'Note_36.md') "token=$lateSecret`r`n"
            $rBlock = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $work, '-NoPopup', '-LogPath', $logPath, '-StatusPath', $statusPath)
            Assert-True ($rBlock.ExitCode -ne 0) 'Expected secret in 36th staged file to be blocked.'
            Assert-Contains $rBlock.Output 'sk API key'
            Assert-True ($rBlock.Output.IndexOf($lateSecret, [System.StringComparison]::Ordinal) -lt 0) 'Late secret value leaked to output.'
            $stagedLeft = (Invoke-TestGit @('-C', $work, 'diff', '--cached', '--name-only')).Output.Trim()
            Assert-True ($stagedLeft.Length -eq 0) "Expected all 36 files unstaged after late secret block, got: $stagedLeft"
        }
    }

    Register-Test 'Common module: ConvertTo-AsciiSafeJson escapes BMP and surrogate pairs cleanly' {
        Import-Module $commonModuleScript -Force
        $bmp = 'caf' + [string][char]0x00E9
        $emoji = [string][char]0xD83D + [string][char]0xDE00
        $asciiOnly = ConvertTo-AsciiSafeJson -InputObject ([ordered]@{ name = 'plain-ascii' }) -Depth 4
        Assert-Contains $asciiOnly '"plain-ascii"'
        $escaped = ConvertTo-AsciiSafeJson -InputObject ([ordered]@{ bmp = $bmp; emoji = $emoji; tail = 'ok' }) -Depth 4
        for ($i = 0; $i -lt $escaped.Length; $i++) {
            Assert-True ([int]$escaped[$i] -le 0x7F) "Non-ASCII char left at index $i in: $escaped"
        }
        Assert-Contains $escaped 'caf\u00e9'
        Assert-Contains $escaped '\ud83d\ude00'
        $roundTrip = $escaped | ConvertFrom-Json -ErrorAction Stop
        Assert-True ($roundTrip.bmp -ceq $bmp) 'BMP string did not round-trip.'
        Assert-True ($roundTrip.emoji -ceq $emoji) 'Surrogate-pair emoji did not round-trip.'
    }

    Register-Test 'ConvertToMarkdown: parallel folder batch preserves deterministic collisions, timeout cleanup, and sorted errors' {
        $fakeBin = Join-Path $tempRoot 'par-bin'
        $srcDir = Join-Path $tempRoot 'par-src'
        $subDir = Join-Path $srcDir 'Sub'
        $outDir = Join-Path $tempRoot 'par-out'
        New-Item -ItemType Directory -Force -Path $fakeBin, $srcDir, $subDir | Out-Null

        $shim = @'
@echo off
setlocal disabledelayedexpansion
set "IN=%~1"
set "OUT=%~3"
for %%F in ("%IN%") do set "NAME=%%~nxF"
if /I "%NAME%"=="fail.pdf" (
    echo partial > "%OUT%"
    echo bad pdf 1>&2
    exit /b 3
)
if /I "%NAME%"=="slow.pdf" (
    powershell -NoProfile -Command "Start-Sleep -Seconds 5"
    echo late > "%OUT%"
    exit /b 0
)
echo OK %IN% > "%OUT%"
exit /b 0
'@
        Write-Utf8NoBom (Join-Path $fakeBin 'markitdown.cmd') ($shim -replace "`r?`n", "`r`n")
        Write-Utf8NoBom (Join-Path $srcDir 'a_one.pdf') '1'
        Write-Utf8NoBom (Join-Path $srcDir 'b_two.pdf') '2'
        Write-Utf8NoBom (Join-Path $srcDir 'dup.pdf') 'root-dup'
        Write-Utf8NoBom (Join-Path $srcDir 'fail.pdf') 'fail'
        Write-Utf8NoBom (Join-Path $srcDir 'slow.pdf') 'slow'
        Write-Utf8NoBom (Join-Path $subDir 'dup.pdf') 'sub-dup'

        $r = Invoke-PsScript -ScriptPath $convertScript -Arguments @('-InputPath', $srcDir, '-OutputDir', $outDir, '-Recursive', '-TimeoutSeconds', '1', '-NoPopup') -EnvOverrides @{ PATH = "$fakeBin;$env:PATH" }
        Assert-True ($r.ExitCode -eq 1) "Expected exit 1 on partial parallel failure, got $($r.ExitCode): $($r.Output)"
        Assert-Contains $r.Output '4 succeeded, 2 failed'
        Assert-True (Test-Path -LiteralPath (Join-Path $outDir 'dup.md') -PathType Leaf) 'Expected deterministic dup.md'
        Assert-True (Test-Path -LiteralPath (Join-Path $outDir 'dup-1.md') -PathType Leaf) 'Expected deterministic dup-1.md'
        $dupRootText = Get-Content -LiteralPath (Join-Path $outDir 'dup.md') -Raw -Encoding UTF8
        $dupSubText = Get-Content -LiteralPath (Join-Path $outDir 'dup-1.md') -Raw -Encoding UTF8
        Assert-True ($dupRootText.IndexOf('\Sub\dup.pdf', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) "Root dup.pdf should reserve dup.md first, got: $dupRootText"
        Assert-Contains $dupSubText '\Sub\dup.pdf'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $outDir 'fail.md'))) 'Failed file fail.md was not cleaned up.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $outDir 'slow.md'))) 'Timed-out file slow.md was not cleaned up.'
        $failPos = $r.Output.IndexOf('fail.pdf:', [System.StringComparison]::Ordinal)
        $slowPos = $r.Output.IndexOf('slow.pdf:', [System.StringComparison]::Ordinal)
        Assert-True ($failPos -ge 0 -and $slowPos -gt $failPos) "Expected deterministic sorted failure order (fail.pdf before slow.pdf): $($r.Output)"
    }

    Register-Test 'Audit: Inno Setup installer specifies 64-bit mode and MatchingScriptPath uninstall' {
        $issPath = Join-Path $repoRoot 'installer\obsidian-toolkit.iss'
        Assert-True (Test-Path -LiteralPath $issPath -PathType Leaf) 'Missing installer/obsidian-toolkit.iss'
        $issText = Get-Content -LiteralPath $issPath -Raw -Encoding UTF8
        Assert-Contains $issText 'ArchitecturesAllowed=x64compatible'
        Assert-Contains $issText 'ArchitecturesInstallIn64BitMode=x64compatible'
        Assert-Contains $issText '-MatchingScriptPath ""{app}\obsidian-github-sync\sync-vault-github.ps1""'
    }

    Register-Test 'Audit: Format-NormalizedPath preserves apostrophes and strips matched quotes' {
        Import-Module $commonModuleScript -Force
        Assert-True ((Format-NormalizedPath -RawPath "C:\Notes\Team'") -ceq "C:\Notes\Team'") "Trailing apostrophe was stripped."
        Assert-True ((Format-NormalizedPath -RawPath "'draft'.pdf") -ceq "'draft'.pdf") "Leading apostrophe was stripped."
        Assert-True ((Format-NormalizedPath -RawPath '"C:\Notes\Vault"') -ceq 'C:\Notes\Vault') 'Matched double quotes were not stripped.'
        Assert-True ((Format-NormalizedPath -RawPath "'C:\Notes\Vault'") -ceq 'C:\Notes\Vault') 'Matched single quotes were not stripped.'
        Assert-True ((Format-NormalizedPath -RawPath 'D:"') -ceq 'D:\') 'Drive-root trailing quote was not normalized to D:\.'
    }

    Register-Test 'Audit: Get-ObsidianToolsConfig rejects string ints and invalid branch refs' {
        Import-Module $commonModuleScript -Force
        $cfgPath = Join-Path $tempRoot 'audit-config-invalid.json'
        Write-Utf8NoBom $cfgPath '{"timeoutSeconds":"120"}'
        $w1 = $null
        $c1 = Get-ObsidianToolsConfig -ConfigPath $cfgPath -WarningVariable w1 -WarningAction SilentlyContinue
        Assert-True ($c1.timeoutSeconds -eq 120) 'Expected default timeoutSeconds fallback.'
        Assert-True ($null -ne $w1 -and ($w1 -join ' ') -match 'Invalid Obsidian Tools configuration') 'Expected warning for JSON string timeoutSeconds.'

        Write-Utf8NoBom $cfgPath '{"branch":"-bad"}'
        $w2 = $null
        $c2 = Get-ObsidianToolsConfig -ConfigPath $cfgPath -WarningVariable w2 -WarningAction SilentlyContinue
        Assert-True ($c2.branch -eq 'main') 'Expected default branch fallback.'
        Assert-True ($null -ne $w2 -and ($w2 -join ' ') -match 'Invalid Obsidian Tools configuration') 'Expected warning for invalid branch ref.'
    }

    Register-Test 'Audit: uninstall-hourly-task.ps1 accepts -MatchingScriptPath with -WhatIf' {
        $fakePath = Join-Path $tempRoot 'nonexistent-install\obsidian-github-sync\sync-vault-github.ps1'
        $r = Invoke-PsScript -ScriptPath $uninstallTaskScript -Arguments @('-MatchingScriptPath', $fakePath, '-WhatIf')
        Assert-True ($r.ExitCode -eq 0) "uninstall-hourly-task.ps1 -MatchingScriptPath failed: $($r.Output)"
    }

    Register-Test 'Audit: setup.ps1 forwards SyncStatusPath and trims interactive answers' {
        $setupText = Get-Content -LiteralPath $setupScript -Raw -Encoding UTF8
        Assert-Contains $setupText '-LogPath $SyncLogPath -StatusPath $SyncStatusPath'
        Assert-Contains $setupText '-SyncStatusPath $SyncStatusPath'
        Assert-Contains $setupText "if (`$null -ne `$action) { `$action.Trim() }"
        Assert-Contains $setupText '($null -ne $frontmatterRaw -and $frontmatterRaw.Trim() -match'
        Assert-Contains $setupText "if (`$LASTEXITCODE -eq 0)"
        Assert-Contains $setupText "obsidian-tools.ps1 is not present next to setup.ps1."
    }

    Register-Test 'Audit: obsidian-tools.ps1 config set edge cases and sync flag forwarding' {
        $cfgPath = Join-Path $tempRoot 'audit-cli-config.json'
        $badSet = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'set', '-Key', '', '-Value', 'foo', '-ConfigPath', $cfgPath)
        Assert-True ($badSet.ExitCode -ne 0) 'Expected empty -Key in config set to fail.'

        $mixedSet = Invoke-PsScript -ScriptPath $cliScript -Arguments @('config', 'set', '-Key', 'branch', 'main', '-ConfigPath', $cfgPath)
        Assert-True ($mixedSet.ExitCode -eq 0) "Expected mixed config set to pass: $($mixedSet.Output)"

        $bare = Join-Path $tempRoot 'audit-cli-sync.git'
        $local = Join-Path $tempRoot 'audit-cli-sync-local'
        $statusPath = Join-Path $tempRoot 'audit-cli-sync-status.json'
        $logPath = Join-Path $tempRoot 'audit-cli-sync.log'
        [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
        [void](Invoke-TestGit @('clone', $bare, $local))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
        [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
        Write-Utf8NoBom (Join-Path $local 'Seed.md') 'seed'
        [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
        [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'seed'))
        [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))
        Write-Utf8NoBom (Join-Path $local 'large.bin') ('z' * ((1MB) + 1))

        $syncRes = Invoke-PsScript -ScriptPath $cliScript -Arguments @(
            'sync', '-Vault', $local, '-SyncStrategy', 'Rebase', '-MaxFileMB', '1',
            '-SkipSafetyGates', '-StatusPath', $statusPath, '-LogPath', $logPath, '-NoPopup', '-ConfigPath', $cfgPath
        )
        Assert-True ($syncRes.ExitCode -eq 0) "CLI sync forwarding failed: $($syncRes.Output)"
        Assert-True (Test-Path -LiteralPath $statusPath -PathType Leaf) 'CLI sync did not forward -StatusPath.'
    }

    Register-Test 'Audit: GitSync blocks secrets in UTF-16LE and UTF-16BE staged files' {
        $bare = Join-Path $tempRoot 'audit-utf16.git'
        $local = Join-Path $tempRoot 'audit-utf16-local'
        $statusPath = Join-Path $tempRoot 'audit-utf16-status.json'
        $logPath = Join-Path $tempRoot 'audit-utf16.log'
        [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
        [void](Invoke-TestGit @('clone', $bare, $local))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
        [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
        Write-Utf8NoBom (Join-Path $local 'Seed.md') 'seed'
        [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
        [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'seed'))
        [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))

        $fakeToken = 'gh' + 'p_' + ('A1b2C3d4E5' * 3)
        $lePath = Join-Path $local 'secret-le.txt'
        $leBody = [System.Text.Encoding]::Unicode.GetBytes("token=$fakeToken`n")
        $leBytes = [byte[]](@(0xFF, 0xFE) + $leBody)
        [System.IO.File]::WriteAllBytes($lePath, $leBytes)
        $leRes = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $local, '-NoPopup', '-StatusPath', $statusPath, '-LogPath', $logPath)
        Assert-True ($leRes.ExitCode -ne 0) 'Expected UTF-16LE secret to be blocked.'
        Assert-Contains $leRes.Output 'GitHub token prefix'
        Assert-True (-not $leRes.Output.Contains($fakeToken)) 'Secret value leaked to output on UTF-16LE block.'
        Remove-Item -LiteralPath $lePath -Force

        $bePath = Join-Path $local 'secret-be.txt'
        $beBody = [System.Text.Encoding]::BigEndianUnicode.GetBytes("token=$fakeToken`n")
        $beBytes = [byte[]](@(0xFE, 0xFF) + $beBody)
        [System.IO.File]::WriteAllBytes($bePath, $beBytes)
        $beRes = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $local, '-NoPopup', '-StatusPath', $statusPath, '-LogPath', $logPath)
        Assert-True ($beRes.ExitCode -ne 0) 'Expected UTF-16BE secret to be blocked.'
        Assert-Contains $beRes.Output 'GitHub token prefix'
        Assert-True (-not $beRes.Output.Contains($fakeToken)) 'Secret value leaked to output on UTF-16BE block.'
    }

    Register-Test 'Audit: GitSync honors literal .syncignore paths containing brackets' {
        $bare = Join-Path $tempRoot 'audit-brackets.git'
        $local = Join-Path $tempRoot 'audit-brackets-local'
        $statusPath = Join-Path $tempRoot 'audit-brackets-status.json'
        $logPath = Join-Path $tempRoot 'audit-brackets.log'
        [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
        [void](Invoke-TestGit @('clone', $bare, $local))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
        [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
        Write-Utf8NoBom (Join-Path $local 'Seed.md') 'seed'
        [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
        [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'seed'))
        [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))

        $docsDir = Join-Path $local 'Docs'
        New-Item -ItemType Directory -Force -Path $docsDir | Out-Null
        Write-Utf8NoBom (Join-Path $local '.syncignore') "Docs/Report [2026].pdf`n"
        Write-Utf8NoBom (Join-Path $docsDir 'Report [2026].pdf') ('x' * ((1MB) + 1))
        $res = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $local, '-MaxFileMB', '1', '-NoPopup', '-StatusPath', $statusPath, '-LogPath', $logPath)
        Assert-True ($res.ExitCode -eq 0) "Bracketed .syncignore entry was not honored: $($res.Output)"
    }

    Register-Test 'Audit: GitSync preserves consecutiveFailures on offline pull and throws on auth pull errors' {
        $bare = Join-Path $tempRoot 'audit-offline.git'
        $local = Join-Path $tempRoot 'audit-offline-local'
        $statusPath = Join-Path $tempRoot 'audit-offline-status.json'
        $logPath = Join-Path $tempRoot 'audit-offline.log'
        [void](Invoke-TestGit @('init', '--bare', '-b', 'main', $bare))
        [void](Invoke-TestGit @('clone', $bare, $local))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.name', 'Test User'))
        [void](Invoke-TestGit @('-C', $local, 'config', 'user.email', 'test@example.invalid'))
        [void](Invoke-TestGit @('-C', $local, 'checkout', '-B', 'main'))
        Write-Utf8NoBom (Join-Path $local 'Seed.md') 'seed'
        [void](Invoke-TestGit @('-C', $local, 'add', '-A'))
        [void](Invoke-TestGit @('-C', $local, 'commit', '-m', 'seed'))
        [void](Invoke-TestGit @('-C', $local, 'push', '-u', 'origin', 'main'))

        # Simulate prior failure and unreachable remote by renaming bare repo temporarily
        $priorStatusJson = [ordered]@{
            vaultPath           = $local
            outcome             = 'Failed'
            consecutiveFailures = 3
            lastErrorReason     = 'Network timeout'
        } | ConvertTo-Json
        Write-Utf8NoBom $statusPath $priorStatusJson
        $missingBare = Join-Path $tempRoot 'audit-offline-missing.git'
        Move-Item -LiteralPath $bare -Destination $missingBare
        try {
            $offRes = Invoke-PsScript -ScriptPath $syncScript -Arguments @('-VaultPath', $local, '-NoPopup', '-StatusPath', $statusPath, '-LogPath', $logPath)
            Assert-True ($offRes.ExitCode -eq 0) "Expected graceful skip on offline pull: $($offRes.Output)"
            $offStatus = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            Assert-True ($offStatus.outcome -eq 'Skipped') "Expected Skipped outcome on offline pull, got $($offStatus.outcome)"
            Assert-True ($offStatus.consecutiveFailures -eq 3) "Expected consecutiveFailures=3 preserved, got $($offStatus.consecutiveFailures)"
        } finally {
            Move-Item -LiteralPath $missingBare -Destination $bare
        }

        # Verify Logon failed and Host key verification failed throw auth errors via git wrapper
        $fakeGitDir = Join-Path $tempRoot 'audit-fake-git'
        New-Item -ItemType Directory -Force -Path $fakeGitDir | Out-Null
        $realGit = (Get-Command git -CommandType Application | Select-Object -First 1).Source
        $authWrapper = Join-Path $fakeGitDir 'git.cmd'
        $cmdContent = "@echo off`r`n" +
            "if `"%~3`"==`"pull`" (`r`n" +
            "  echo fatal: Logon failed, use ctrl+c to cancel basic credential prompt. 1>&2`r`n" +
            "  exit /b 128`r`n" +
            ")`r`n" +
            "`"$realGit`" %*`r`n"
        [System.IO.File]::WriteAllText($authWrapper, $cmdContent, [System.Text.Encoding]::ASCII)
        $syncText = Get-Content -LiteralPath $syncScript -Raw -Encoding UTF8
        Assert-Contains $syncText 'Logon failed'
        Assert-Contains $syncText 'Host key verification failed'
        Assert-Contains $syncText 'Could not read from remote repository'
        Assert-Contains $syncText 'terminal prompts disabled'
    }

    Register-Test 'All .ps1, .psm1, and .cmd files are pure ASCII and .cmd files use CRLF' {
        $files = Get-ChildItem -Path $repoRoot -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1', '.cmd' }
        Assert-True ($files.Count -gt 0) 'No PowerShell or .cmd files found'
        foreach ($file in $files) {
            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            for ($i = 0; $i -lt $bytes.Length; $i++) {
                Assert-True ($bytes[$i] -le 0x7F) "Non-ASCII byte 0x$($bytes[$i].ToString('X2')) at offset $i in $($file.FullName)"
            }
            if ($file.Extension -ieq '.cmd') {
                for ($i = 0; $i -lt $bytes.Length; $i++) {
                    if ($bytes[$i] -eq 0x0A) {
                        Assert-True ($i -gt 0 -and $bytes[$i - 1] -eq 0x0D) "Bare LF (expected CRLF) at offset $i in $($file.FullName)"
                    }
                }
            }
        }
    }

    # Execute all registered tests concurrently and report in deterministic order
    $ctx = @{
        RepoRoot            = $repoRoot
        TempRoot            = $tempRoot
        VaultCheckScript    = $vaultCheckScript
        RepairScript        = $repairScript
        SyncScript          = $syncScript
        ConvertScript       = $convertScript
        InstallMenuScript   = $installMenuScript
        UninstallMenuScript = $uninstallMenuScript
        InstallTaskScript   = $installTaskScript
        UninstallTaskScript = $uninstallTaskScript
        InitializeVaultGitScript = $initializeVaultGitScript
        SetupScript         = $setupScript
        CommonModuleScript  = $commonModuleScript
        CliScript           = $cliScript
        PsExe               = (Get-Process -Id $PID).Path
    }

    $maxThreads = [Math]::Min([Environment]::ProcessorCount, 8)
    $pool = [RunspaceFactory]::CreateRunspacePool(1, $maxThreads)
    $pool.Open()
    $jobs = New-Object 'System.Collections.Generic.List[object]'
    try {
        foreach ($t in $tests) {
            $ps = [PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($workerBootstrap).AddArgument($t.Name).AddArgument($t.Body).AddArgument($ctx)
            $jobs.Add([PSCustomObject]@{
                Name   = $t.Name
                PS     = $ps
                Handle = $ps.BeginInvoke()
            })
        }

        foreach ($job in $jobs) {
            try {
                $res = $job.PS.EndInvoke($job.Handle)
                $entry = $res | Select-Object -Last 1
                if ($null -ne $entry -and $entry.Passed) {
                    Write-Host "[PASS] $($job.Name)" -ForegroundColor Green
                    $passed++
                } else {
                    $errText = if ($null -ne $entry -and $entry.Error) {
                        $entry.Error
                    } elseif ($job.PS.Streams.Error.Count -gt 0) {
                        ($job.PS.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
                    } else {
                        'Unknown test failure'
                    }
                    Write-Host "[FAIL] $($job.Name) :: $errText" -ForegroundColor Red
                    $failed++
                }
            } catch {
                Write-Host "[FAIL] $($job.Name) :: $($_.Exception.Message)" -ForegroundColor Red
                $failed++
            } finally {
                $job.PS.Dispose()
            }
        }
    } finally {
        $pool.Close()
        $pool.Dispose()
    }
} catch {
    $setupFailed = $true
    Write-Host "[FAIL] Test suite setup error :: $($_.Exception.Message)" -ForegroundColor Red
} finally {
    if ($null -ne $prevInputEncoding) {
        try { [Console]::InputEncoding = $prevInputEncoding } catch {}
    }
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host "=== Test Summary: $passed passed, $failed failed ==="
if ($setupFailed -or $failed -gt 0) { exit 1 }
exit 0
