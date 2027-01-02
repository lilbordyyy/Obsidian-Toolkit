<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/hero-light.svg">
  <img src="docs/hero-dark.svg" width="880" alt="Obsidian Toolkit menu and vault health check output">
</picture>

<p>
  <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/releases"><img src="https://img.shields.io/github/v/release/lilbordyyy/Obsidian-Toolkit?style=flat&amp;label=Release&amp;labelColor=0D1117&amp;color=F5C451" alt="Latest release"></a>
  <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/actions/workflows/ps-syntax.yml"><img src="https://img.shields.io/github/actions/workflow/status/lilbordyyy/Obsidian-Toolkit/ps-syntax.yml?branch=main&amp;style=flat&amp;label=CI&amp;labelColor=0D1117&amp;color=30D158" alt="CI status"></a>
  <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/security/code-scanning"><img src="https://github.com/lilbordyyy/Obsidian-Toolkit/actions/workflows/github-code-scanning/codeql/badge.svg" alt="CodeQL status"></a>
  <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/releases"><img src="https://img.shields.io/github/downloads/lilbordyyy/Obsidian-Toolkit/total?style=flat&amp;label=Downloads&amp;labelColor=0D1117&amp;color=409CFF" alt="Downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-FF453A?style=flat&amp;labelColor=0D1117" alt="License: MIT"></a>
</p>

<p><a href="#quick-start">Quick Start</a> · <a href="#highlights">Highlights</a> · <a href="#faq">FAQ</a> · <a href="https://lilbordyyy.github.io/dev-docs/projects/obsidian-toolkit/">Dev Docs</a> · <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/releases">Releases</a></p>

</div>

PowerShell scripts I wrote to handle boring Obsidian vault chores on Windows 10 and 11: right-click MarkItDown conversion, hourly GitHub backups, and health checks. Tested on both PowerShell 5.1 and 7+ with no extra Obsidian plugins.

## Highlights

| Tool | What it does | Status |
| :--- | :--- | :--- |
| [`Start-Setup.cmd`](Start-Setup.cmd) / [`setup.ps1`](setup.ps1) | Gives you a double-click menu for vault discovery, live status, manual sync, logs, and guided Git setup. Option 1 sets conversion output and formats, option 5 saves a checklist report, and option 9 manages the optional `otw` command. | ![Verified](https://img.shields.io/badge/status-verified-30D158?style=flat&labelColor=0D1117) |
| [`obsidian-tools.ps1`](obsidian-tools.ps1) | Runs `status`, `check`, `sync`, `convert`, `init`, and config commands (`config`, `config set`, `config reset`, `install-shim`, `uninstall-shim`) from one CLI. | ![Verified](https://img.shields.io/badge/status-verified-30D158?style=flat&labelColor=0D1117) |
| [`lib/`](lib/) | Shared PowerShell helpers used by the toolkit scripts. | ![Verified](https://img.shields.io/badge/status-verified-30D158?style=flat&labelColor=0D1117) |
| [`markitdown-explorer/`](markitdown-explorer/) | Adds a right-click File Explorer option so you can convert `.pdf`, `.docx`, `.pptx`, and `.xlsx` files to Markdown with [MarkItDown](https://github.com/microsoft/markitdown). | ![Verified](https://img.shields.io/badge/status-verified-30D158?style=flat&labelColor=0D1117) |
| [`obsidian-github-sync/`](obsidian-github-sync/) | Backs up your vault to GitHub every hour with Task Scheduler. It checks staged files for oversized content and common secrets, supports fast-forward, rebase, and conflict-copy sync, and logs sync health. | ![Verified](https://img.shields.io/badge/status-verified-30D158?style=flat&labelColor=0D1117) |
| [`vault-health-check/`](vault-health-check/) | Checks your links, frontmatter, attachments, large files, and Git status. Its repair script previews edits first, moves unused attachments to `.trash`, and backs up every applied change. | ![Verified](https://img.shields.io/badge/status-verified-30D158?style=flat&labelColor=0D1117) |

> [!TIP]
> Each tool folder also has its own `README.md` if you want to run a single script directly without the setup menu.

## Quick Start

1. Open [Releases](https://github.com/lilbordyyy/Obsidian-Toolkit/releases) and download **`Obsidian-Toolkit-vX.Y.Z-Setup.exe`** under **Assets**.
2. Run the installer. It installs under `%LOCALAPPDATA%\Programs\Obsidian-Toolkit` with no admin rights, adds **Start Menu** shortcuts (including the offline **User Manual**), and opens the setup menu when finished.
3. Uninstall anytime from **Windows Settings -> Installed apps** (automatically removes the Explorer menu, hourly sync task, and `otw` shim).

> [!NOTE]
> The installer is open source and not digitally signed. If Windows SmartScreen warns you, click **More info** -> **Run anyway**.

### Portable ZIP & Command Line

If you prefer a portable folder instead of the installer:

1. Download **`Obsidian-Toolkit-vX.Y.Z.zip`** from [Releases](https://github.com/lilbordyyy/Obsidian-Toolkit/releases) (not `Source code (zip)`).
2. Right-click the `.zip` -> **Properties** -> check **Unblock** -> **OK**.
3. Extract into a **permanent location** (for example `C:\Tools\Obsidian-Toolkit`, not `Downloads`), then double-click **`Start-Setup.cmd`**.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 status
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 check -Vault "My Vault"
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 sync -Vault "C:\Notes\My Vault"
```

`-Vault` takes a discovered vault name or a folder path. When you leave it out, the CLI reads `defaultVault` from `%LOCALAPPDATA%\ObsidianTools\config.json`. You can override that path with `-ConfigPath` or `OBSIDIAN_TOOLS_CONFIG`.

The `otw` PATH command is opt-in. Run `obsidian-tools.ps1 install-shim` to add it under `%LOCALAPPDATA%\ObsidianTools\bin`, or `uninstall-shim` to remove it. Neither step needs admin rights.

## Guides

<a id="faq"></a>
<details>
<summary><strong>FAQ</strong></summary>

**What does this toolkit do?**<br>
- Adds a right-click converter for PDF, Word, Excel, and PowerPoint files to Markdown.
- Backs up your Obsidian vault to GitHub every hour or on demand.
- Checks your vault for broken links, unused attachments, and oversized files.

---

**Do I need admin rights or coding skills?**<br>
**No.** Everything runs under your own Windows account through the `Start-Setup.cmd` menu.

---

**Why does Windows show a security warning?**<br>
The installer `.exe` and scripts are open source and not digitally signed, so Windows SmartScreen may warn you. Click **More info** -> **Run anyway** for the installer, or right-click a downloaded ZIP -> **Properties** -> **Unblock** before extracting.

---

**Does this upload my private notes anywhere?**<br>
**No**, unless you turn on the hourly GitHub backup tool. That tool pushes only to your own GitHub repo (make it Private for personal vaults), and the other tools stay 100% on your PC.

---

**How do I undo or remove it?**<br>
Open **Windows Settings -> Installed apps** and uninstall **Obsidian Toolkit**. If you used the portable ZIP, open `Start-Setup.cmd`, pick the **Uninstall** option for each tool you enabled, and delete the folder.

</details>

<details>
<summary><strong>Architecture &amp; Pipeline</strong></summary>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/architecture-light.svg">
  <img src="docs/architecture-dark.svg" width="880" alt="Obsidian Toolkit four-stage automation schematic">
</picture>

| # | Stage | What it does | Module |
| :--- | :--- | :--- | :--- |
| `1` | Common Module | Vault discovery, JSON validation, Git ref checks, and safe path helpers. | `lib/ObsidianTools.Common.psm1` |
| `2` | MarkItDown | Atomic output reservation, 120s timeout, and cleanup on failure. | `markitdown-explorer/convert-to-markdown.ps1` |
| `3` | Git Sync Gate | Porcelain v2 status, secret scan, parent-repo block, and offline `Skipped` state. | `obsidian-github-sync/sync-vault-github.ps1` |
| `4` | Health Audit | Cycle-guarded vault walk, preview-first repair, and fail-closed backup ZIP. | `vault-health-check/Test-VaultHealth.ps1` |

Explore the [interactive schematic on dev-docs](https://lilbordyyy.github.io/dev-docs/projects/obsidian-toolkit/vault-automation/) or open the offline [User Manual](docs/manual.html).

</details>

<details>
<summary><strong>Git / PowerShell Setup &amp; Sample Output</strong></summary>

```powershell
git clone https://github.com/lilbordyyy/Obsidian-Toolkit.git
cd Obsidian-Toolkit
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1
```

Sample output (`vault-health-check`):

```text
> powershell -ExecutionPolicy Bypass -File .\vault-health-check\Test-VaultHealth.ps1 -VaultPath "C:\Users\You\MyVault"
=== Vault Health Check (20-12-2026 01:02) ===
[PASS] Obsidian JSONs valid: 1/1
[WARN] Broken wikilinks: 1 (Home.md -> [[Missing Note]])
[INFO] Orphan notes: 1 (Notes/Orphan.md)
[PASS] Large files (>10 MB): 0
[INFO] Git: not a Git repository
=== OVERALL: PASS (0 fails, 1 warning(s)) ===
```

</details>

<details>
<summary><strong>Requirements &amp; Automated Tests</strong></summary>

- Windows 10 or 11 (PowerShell 5.1+ or 7+)
- Git (only for `obsidian-github-sync` and Git checks)
- `winget` (only if you want `markitdown-explorer` to auto-install `uv`)
- [MarkItDown](https://github.com/microsoft/markitdown) (the installer can grab `uv` and `markitdown[pdf,docx,pptx,xlsx]` if missing)

Run the automated test suite locally (runs on both PowerShell 5.1 and 7+ in CI):

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
```

</details>

## Contributing

Issues, bug reports, and PRs are welcome. Check [CONTRIBUTING.md](CONTRIBUTING.md) or browse [open `help wanted` issues](https://github.com/lilbordyyy/Obsidian-Toolkit/issues?q=is%3Aopen+label%3A%22help+wanted%22) if you want to help out:

- **Broken embed & orphan attachment detection in vault health** ([#118](https://github.com/lilbordyyy/Obsidian-Toolkit/issues/118)) — `help wanted`
- **PowerShell 5.1 & 7+ compatibility fixes** — resolve real cross-version bugs verified by `tests/Run-Tests.ps1`
- **MarkItDown context menu features** — add new format support or improve error handling for real workflows

---

<div align="center">

**Built by [lilbordyyy](https://github.com/lilbordyyy)** · [Contributing](CONTRIBUTING.md) · [MIT License](LICENSE) · [Support via Finance HQ](https://lilbordyyy.github.io/Finance-HQ/)

</div>
