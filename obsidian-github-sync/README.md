# Obsidian GitHub Hourly Sync

PowerShell scripts to back up a local Obsidian vault to GitHub on demand or every hour.

## What It Does
- Guides first-time Git setup with `Initialize-VaultGit.ps1` (protective `.gitignore`, `git init -b main`, repo-local Git identity, large-file warnings over 50 MB, remote setup, and verified first sync)
- Commits only when files change (no empty commits)
- Uses `FastForwardOnly` by default. `Rebase` integrates non-conflicting edits. `ConflictCopy` saves local conflict versions as separate files.
- Checks staged file sizes and common secret formats before committing. Secret scanning inspects staged text files up to 5 MB (larger files are still gated by `-MaxFileMB`). Use `.syncignore` for relative paths or globs to exempt selected files from these checks.
- `setup.ps1` hides filenames in commit messages by default. Direct sync lists up to 4 changed filenames unless `-NoFilenames` is passed.
- Skips syncing if a detached `HEAD`, merge, rebase, or `.git/index.lock` is active
- Pushes queued offline commits on the next online run
- Writes logs and health status to `%LOCALAPPDATA%\ObsidianVaultGitSync\sync.log` and `status.json`
- Sends a desktop alert for a new failure reason and when a failed sync recovers. Use `-NoPopup` to disable alerts.

## Before You Start (First-Time Setup)
The fastest path is to open `Start-Setup.cmd` and pick option **3** (Install Hourly Obsidian GitHub Sync task) or option **8** (Bootstrap Vault for Git Sync). `setup.ps1` auto-discovers vaults from `%APPDATA%\Obsidian\obsidian.json` (with manual path fallback) and offers to run the guided Git setup wizard automatically if your vault is not initialized yet. Existing `.gitignore` files are never overwritten unless you explicitly confirm.

You can also run the guided wizard directly:
```powershell
cd obsidian-github-sync
powershell -ExecutionPolicy Bypass -File .\Initialize-VaultGit.ps1 -VaultPath "C:\path\to\YourVault"
```

If you prefer manual setup, follow this exact order so the first sync does not fail or leak plugin tokens:

1. Install [Git for Windows](https://git-scm.com/download/win).
2. Create an **empty, Private** GitHub repository (do **not** initialize it with a README or license).
3. Set your Git identity once (use your GitHub noreply email to keep your real email private):
   ```powershell
   git config --global user.name "Your Name"
   git config --global user.email "your-id+username@users.noreply.github.com"
   ```
4. Create `.gitignore` inside your vault **before** running any sync (check community plugin `data.json` files because some store API keys or tokens):
   ```gitignore
   .obsidian/workspace.json
   .obsidian/workspace-mobile.json
   .obsidian/plugins/*/data.json
   .trash/
   .env
   .env.*
   *.pem
   *.key
   .DS_Store
   Thumbs.db
   desktop.ini
   ```
5. Initialize Git inside your vault and connect it to your empty private repo:
   ```powershell
   cd "C:\path\to\YourVault"
   git init -b main
   git remote add origin https://github.com/YOUR_USER/YOUR_PRIVATE_REPO.git
   ```
6. Run `sync-vault-github.ps1` **manually once** (or use **Sync Vault Now** / **View Sync Log** in `Start-Setup.cmd`) so GitHub authentication completes and your first push succeeds before registering the hidden scheduled task.

## Run Manually
```powershell
cd obsidian-github-sync
powershell -ExecutionPolicy Bypass -File .\sync-vault-github.ps1 -VaultPath "C:\path\to\YourVault"
```

## Install Hourly Scheduled Task
Requires Windows 10 or 11. Run from inside `obsidian-github-sync\`:
```powershell
cd obsidian-github-sync
powershell -ExecutionPolicy Bypass -File .\install-hourly-task.ps1 -VaultPath "C:\path\to\YourVault" -TaskName "ObsidianVaultGitSync" -IntervalHours 1
```
Optional flags: `-Branch main`, `-Remote origin`, `-NoFilenames`, `-SyncStrategy FastForwardOnly|Rebase|ConflictCopy`, `-MaxFileMB 95`, `-SkipSafetyGates`, and `-NoPopup`.

Run a sync directly with a different strategy:
```powershell
powershell -ExecutionPolicy Bypass -File .\sync-vault-github.ps1 -VaultPath "C:\path\to\YourVault" -SyncStrategy Rebase
```

`.syncignore` contains one relative path or wildcard pattern per line. Lines starting with `#` are comments. Matching files skip both staged size and secret checks. Safety checks can also be disabled with `-SkipSafetyGates`.

> [!WARNING]
> Do not move or delete this folder after installing, because Task Scheduler points directly to `sync-vault-github.ps1`.

## Uninstall
```powershell
cd obsidian-github-sync
powershell -ExecutionPolicy Bypass -File .\uninstall-hourly-task.ps1 -TaskName "ObsidianVaultGitSync"
```
