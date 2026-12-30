<div align="center">

# Obsidian Toolkit

<p><strong>Right-click Markdown conversion, hourly GitHub backups, and vault checks — no admin rights.</strong></p>

[![CI](https://img.shields.io/github/actions/workflow/status/lilbordyyy/Obsidian-Toolkit/ps-syntax.yml?branch=main&style=flat-square&label=CI&logo=githubactions&logoColor=E6EDF3&labelColor=0D1117)](https://github.com/lilbordyyy/Obsidian-Toolkit/actions/workflows/ps-syntax.yml)
[![CodeQL](https://img.shields.io/github/actions/workflow/status/lilbordyyy/Obsidian-Toolkit/github-code-scanning/codeql?style=flat-square&label=CodeQL&logo=github&logoColor=E6EDF3&labelColor=0D1117)](https://github.com/lilbordyyy/Obsidian-Toolkit/actions/workflows/github-code-scanning/codeql)
[![Release](https://img.shields.io/github/v/release/lilbordyyy/Obsidian-Toolkit?style=flat-square&label=Release&logo=github&logoColor=E6EDF3&labelColor=0D1117&color=1F6FEB)](https://github.com/lilbordyyy/Obsidian-Toolkit/releases)
[![Downloads](https://img.shields.io/github/downloads/lilbordyyy/Obsidian-Toolkit/total?style=flat-square&label=Downloads&logo=github&logoColor=E6EDF3&labelColor=0D1117&color=2EA043)](https://github.com/lilbordyyy/Obsidian-Toolkit/releases)
[![Platform](https://img.shields.io/badge/Platform-Windows%2010%20%7C%2011-8957E5?style=flat-square&logo=windows11&logoColor=E6EDF3&labelColor=0D1117)](https://github.com/lilbordyyy/Obsidian-Toolkit#quick-start)
[![Zero Admin](https://img.shields.io/badge/Zero%20Admin-PowerShell-238636?style=flat-square&logo=powershell&logoColor=E6EDF3&labelColor=0D1117)](#highlights)
[![License](https://img.shields.io/badge/License-MIT-30363D?style=flat-square&labelColor=0D1117)](LICENSE)

<p><a href="#quick-start">Quick Start</a> · <a href="#faq">FAQ</a> · <a href="#guides">Guides</a> · <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/releases">Releases</a></p>

<img src="docs/hero-preview.svg" width="860" alt="Obsidian Toolkit menu and vault health check output">

</div>

## Highlights

- **Zero Admin Rights:** User-scoped PowerShell scripts tested on both Windows PowerShell 5.1 and PowerShell 7+.
- **Double-Click Setup:** Open `Start-Setup.cmd` for a clean install, uninstall, and run menu — no terminal required.
- **Vault Setup:** Setup discovers Obsidian vaults, shows live tool and sync status, and provides Sync Now, a sync log viewer, and a guided Git setup wizard.
- **Unified CLI:** `obsidian-tools.ps1` provides `status`, `check`, `sync`, `convert`, `init`, and configuration commands.
- **3 Focused Tools:** File Explorer [MarkItDown](https://github.com/microsoft/markitdown) conversion, hourly Task Scheduler GitHub sync, and vault health audits with optional dry-run-first repairs.
- **No Extra Obsidian Plugins:** Runs outside Obsidian so your vault stays lean.

## Quick Start

Extract this folder into a **permanent location** (for example `C:\Tools\Obsidian-Toolkit`) before running setup. Do not leave it in `Downloads`, because Explorer and Task Scheduler point directly to the scripts inside it.

1. Open [Releases](https://github.com/lilbordyyy/Obsidian-Toolkit/releases) and download **`Obsidian-Toolkit-vX.Y.Z.zip`** under **Assets** (not `Source code (zip)`).
2. *(Recommended for unsigned downloads)* Right-click the `.zip` -> **Properties** -> check **Unblock** -> **OK**.
3. Right-click the `.zip` -> **Extract All...** into `C:\Tools` (creates `C:\Tools\Obsidian-Toolkit`).
4. Double-click **`Start-Setup.cmd`** to open the menu. If SmartScreen shows **"Windows protected your PC"**, click **More info** -> **Run anyway**.

## What's Inside

| Tool | What it does |
| :--- | :--- |
| [`Start-Setup.cmd`](Start-Setup.cmd) / [`setup.ps1`](setup.ps1) | Double-click launcher and menu with vault discovery, live status, manual sync, log viewing, and guided Git setup. Option 1 configures conversion output and formats; option 5 can save a checklist report; option 9 manages the optional `otw` command. |
| [`obsidian-tools.ps1`](obsidian-tools.ps1) | Unified command line for status, health checks, sync, conversion, Git setup, and user configuration. |
| [`lib/`](lib/) | Shared PowerShell helpers used by the toolkit scripts. |
| [`markitdown-explorer/`](markitdown-explorer/) | Adds a right-click option in File Explorer to convert `.pdf`, `.docx`, `.pptx`, and `.xlsx` files to Markdown using [MarkItDown](https://github.com/microsoft/markitdown). |
| [`obsidian-github-sync/`](obsidian-github-sync/) | Backs up your vault to GitHub every hour with Task Scheduler. It checks staged files for oversized content and common secrets, supports fast-forward, rebase, and conflict-copy sync, and records sync health. |
| [`vault-health-check/`](vault-health-check/) | Checks vault links, frontmatter, attachments, large files, and Git status. Its separate repair script previews changes first, moves unused attachments to `.trash`, and backs up applied changes. |

Each folder also has its own `README.md` if you want to run a script directly.

## Command Line

Run commands from the extracted toolkit folder:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 status
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 check -Vault "My Vault"
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 sync -Vault "C:\Notes\My Vault"
```

`-Vault` accepts a discovered vault name or a folder path. If it is omitted, the CLI uses `defaultVault` from `%LOCALAPPDATA%\ObsidianTools\config.json`. Set defaults with `obsidian-tools.ps1 config set <key> <value>`; explicit command-line options take precedence. Use `config` to view settings or `config reset` to restore defaults. `-ConfigPath` and `OBSIDIAN_TOOLS_CONFIG` can select another config file.

The `otw` PATH command is opt-in. Run `obsidian-tools.ps1 install-shim` to install it under `%LOCALAPPDATA%\ObsidianTools\bin` and add that user-scoped folder to PATH. Run `obsidian-tools.ps1 uninstall-shim` to remove the command and its PATH entry. Neither operation needs administrator rights.

## Guides

<a id="faq"></a>
<details>
<summary><strong>FAQ</strong></summary>

**What does this tool do?**
Adds a right-click converter for PDF/Word/Excel/PowerPoint files to Markdown, backs up your Obsidian vault to GitHub every hour or on demand, and checks your vault for broken links or oversized files.

**Do I need admin rights or coding skills?**
No. Everything runs under your own Windows account using the `Start-Setup.cmd` menu.

**Why did Windows show a security warning when I opened `Start-Setup.cmd`?**
The scripts are open source and not digitally signed, so Windows SmartScreen warns on downloaded ZIPs. Right-click the ZIP, open Properties, check Unblock, and extract it first.

**Does this upload my private notes anywhere?**
Only if you turn on the hourly GitHub backup tool, which pushes to your own GitHub repo (make it Private for personal vaults). The other two tools stay 100% on your PC.

**How do I undo or remove it?**
Open `Start-Setup.cmd` and pick the Uninstall option for each tool, then delete the folder.

</details>

<details>
<summary><strong>Git / PowerShell Setup & Sample Output</strong></summary>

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
<summary><strong>Requirements & Automated Tests</strong></summary>

- Windows 10 or 11 (PowerShell 5.1+ or 7+)
- Git (only for `obsidian-github-sync` and Git checks)
- `winget` (only if you want `markitdown-explorer` to auto-install `uv`)
- [MarkItDown](https://github.com/microsoft/markitdown) (the installer can grab `uv` and `markitdown[pdf,docx,pptx,xlsx]` for you if missing)

Run the automated test suite locally (runs on both PowerShell 5.1 and 7+ in CI):

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
```

</details>

---

<div align="center">

**Built by [lilbordyyy](https://github.com/lilbordyyy)** · [Contributing](CONTRIBUTING.md) · [MIT License](LICENSE) · [Support via Finance HQ](https://lilbordyyy.github.io/Finance-HQ/)

<sub>Built and tested with help from Google Antigravity.</sub>

</div>
