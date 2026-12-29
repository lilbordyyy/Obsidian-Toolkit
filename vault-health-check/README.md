# Vault Health Check

Quick PowerShell audit for any local Obsidian vault. Runs locally with no plugins or external dependencies.

## Checks
- `.obsidian/**/*.json` syntax validity (UTF-8, including files over 2 MB on PowerShell 5.1)
- Broken `[[wikilinks]]` and standard Markdown internal links/embeds (`[text](target)`, `![alt](asset)`, with `%20` URL decoding; ignores fenced code blocks, inline code, comments, anchors, and external URLs)
- Ambiguous bare `[[Name]]` wikilinks that match multiple notes with the same basename in different folders
- Orphan notes with no incoming links (informational; ignores self-links, root `README.md`, `index.md`, `Home.md`, and optional `-IndexFile`)
- Unused non-Markdown attachments across `.md` and `.canvas` files (excludes `.obsidian/` and dotfiles), with total reclaimable MB
- Malformed leading YAML frontmatter (`---` blocks): unclosed fence, tab indentation, unquoted bare `[[wikilink]]` values, and duplicate top-level keys
- Large files exceeding `-MaxFileSizeMB` (default `10` MB, excludes `.git/` and `.trash/`)
- Git branch, uncommitted changes, and `ahead / behind` against `origin/main` (if `.git` exists)
- **Optional:** `-IndexFile` line-count cap (`-MaxIndexLines`, default `50`), `-TaskNames` scheduled task states, `-BackupDir` latest backup ZIP age (`<=36h`), and `-RequiredFiles`
- `Repair-VaultHealth.ps1` previews or safely applies supported fixes. The checker stays read-only.

## Usage
Basic check (works on any Obsidian vault):
```powershell
cd vault-health-check
powershell -ExecutionPolicy Bypass -File ".\Test-VaultHealth.ps1" -VaultPath "C:\Users\You\MyVault"
```

Write a full, untruncated Obsidian Markdown checklist report (will not overwrite an existing file unless `-Force` is passed):
```powershell
cd vault-health-check
powershell -ExecutionPolicy Bypass -File ".\Test-VaultHealth.ps1" -VaultPath "C:\Users\You\MyVault" -ReportPath "C:\Users\You\MyVault\Vault-Health-Report.md"
```

Emit machine-readable JSON output with full finding lists (exit code `0` on pass/warnings, `1` on failures):
```powershell
cd vault-health-check
powershell -ExecutionPolicy Bypass -File ".\Test-VaultHealth.ps1" -VaultPath "C:\Users\You\MyVault" -OutputFormat Json
```

Full check with optional array flags (use `-Command` so PowerShell parses `@(...)` arrays):
```powershell
cd vault-health-check
powershell -ExecutionPolicy Bypass -Command "& '.\Test-VaultHealth.ps1' -VaultPath 'C:\Users\You\MyVault' -MaxFileSizeMB 25 -IndexFile 'INDEX.md' -BackupDir 'C:\Users\You\Backups' -TaskNames @('MyDailyBackup','ObsidianVaultGitSync') -RequiredFiles @('README.md','.gitignore')"
```

Skip individual checks with `-SkipLinks`, `-SkipOrphans`, `-SkipAttachments`, or `-SkipFrontmatter`.

## Repair

Preview repairs first. This does not change the vault:
```powershell
powershell -ExecutionPolicy Bypass -File ".\Repair-VaultHealth.ps1" -VaultPath "C:\Users\You\MyVault"
```

By default, the preview includes unused attachments, frontmatter, and broken links. To apply the fixes, pass `-Apply`. A ZIP backup and rollback change log are written outside the vault before any changes. Use `-BackupDir` to choose another backup folder, or `-NoBackup` to skip the backup. Unused attachments are moved into `.trash`; they are not deleted.

Choose specific repairs with `-CleanAttachments`, `-FixFrontmatter`, or `-FixLinks`. Use `-Interactive` with `-FixLinks` to choose paths for ambiguous links. Use `-OutputFormat Json` for structured output.

## Example Output
```text
=== Vault Health Check (20-12-2026 01:02) ===
[PASS] Obsidian JSONs valid: 1/1
[WARN] Broken wikilinks: 1 (Home.md -> [[Missing Note]])
[PASS] Markdown links: 2 checked, 0 broken
[PASS] Ambiguous wikilinks: 0
[INFO] Orphan notes: 1 (Notes/Orphan.md)
[PASS] Unused attachments: 0 (0.00 MB)
[PASS] YAML frontmatter: 3 checked, 0 malformed
[PASS] Large files (>10 MB): 0
[INFO] Git: not a Git repository
=== OVERALL: PASS (0 fails, 1 warning(s)) ===
```
