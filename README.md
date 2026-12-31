<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/hero-light.svg">
  <img src="docs/hero-dark.svg" width="880" alt="Obsidian Toolkit menu and vault health check output">
</picture>

<p>
  <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/releases"><img src="https://img.shields.io/github/v/release/lilbordyyy/Obsidian-Toolkit?style=flat&amp;label=release&amp;labelColor=0D1117&amp;color=FFC799" alt="Latest release"></a>
  <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/actions/workflows/ps-syntax.yml"><img src="https://img.shields.io/github/actions/workflow/status/lilbordyyy/Obsidian-Toolkit/ps-syntax.yml?branch=main&amp;style=flat&amp;label=CI&amp;labelColor=0D1117&amp;color=30D158" alt="CI status"></a>
  <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/releases"><img src="https://img.shields.io/github/downloads/lilbordyyy/Obsidian-Toolkit/total?style=flat&amp;label=downloads&amp;labelColor=0D1117&amp;color=409CFF" alt="Downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-30363D?style=flat&amp;labelColor=0D1117" alt="License: MIT"></a>
</p>

<p><a href="#quick-start">Quick Start</a> · <a href="#spec">Tools</a> · <a href="#faq">FAQ</a> · <a href="https://github.com/lilbordyyy/Obsidian-Toolkit/releases">Releases</a></p>

</div>

User-scoped PowerShell tools for Windows 10 and 11. Tested on both Windows PowerShell 5.1 and PowerShell 7+. No extra Obsidian plugins required.

<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/bento-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/bento-light.svg">
  <img src="docs/bento-dark.svg" width="880" alt="Obsidian Toolkit feature overview">
</picture>

</div>

## Spec

| Tool | What it does |
| :--- | :--- |
| [`Start-Setup.cmd`](Start-Setup.cmd) / [`setup.ps1`](setup.ps1) | Double-click launcher and menu with vault discovery, live status, manual sync, log viewing, and guided Git setup. Option 1 configures conversion output and formats; option 5 saves a checklist report; option 9 manages the optional `otw` command. |
| [`obsidian-tools.ps1`](obsidian-tools.ps1) | Unified CLI for `status`, `check`, `sync`, `convert`, `init`, and user configuration (`config`, `config set`, `config reset`, `install-shim`, `uninstall-shim`). |
| [`lib/`](lib/) | Shared PowerShell helpers used by the toolkit scripts. |
| [`markitdown-explorer/`](markitdown-explorer/) | Adds a right-click File Explorer option to convert `.pdf`, `.docx`, `.pptx`, and `.xlsx` files to Markdown using [MarkItDown](https://github.com/microsoft/markitdown). |
| [`obsidian-github-sync/`](obsidian-github-sync/) | Backs up your vault to GitHub every hour via Task Scheduler. Checks staged files for oversized content and common secrets, supports fast-forward, rebase, and conflict-copy sync, and records sync health. |
| [`vault-health-check/`](vault-health-check/) | Checks vault links, frontmatter, attachments, large files, and Git status. The repair script previews changes first, moves unused attachments to `.trash`, and backs up applied edits. |

Each folder also has its own `README.md` if you want to run a script directly.

## Quick Start

Extract this folder into a **permanent location** (for example `C:\Tools\Obsidian-Toolkit`) before running setup. Do not leave it in `Downloads`, because Explorer and Task Scheduler point directly to the scripts inside it.

1. Open [Releases](https://github.com/lilbordyyy/Obsidian-Toolkit/releases) and download **`Obsidian-Toolkit-vX.Y.Z.zip`** under **Assets** (not `Source code (zip)`).
2. *(Recommended for unsigned downloads)* Right-click the `.zip` -> **Properties** -> check **Unblock** -> **OK**.
3. Right-click the `.zip` -> **Extract All...** into `C:\Tools` (creates `C:\Tools\Obsidian-Toolkit`).
4. Double-click **`Start-Setup.cmd`** to open the menu. If SmartScreen shows **"Windows protected your PC"**, click **More info** -> **Run anyway**.

### Command Line

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 status
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 check -Vault "My Vault"
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsidian-tools.ps1 sync -Vault "C:\Notes\My Vault"
```

`-Vault` accepts a discovered vault name or a folder path. When omitted, it reads `defaultVault` from `%LOCALAPPDATA%\ObsidianTools\config.json`. Override the config path with `-ConfigPath` or `OBSIDIAN_TOOLS_CONFIG`.

The `otw` PATH command is opt-in. Run `obsidian-tools.ps1 install-shim` to add it under `%LOCALAPPDATA%\ObsidianTools\bin`, or `uninstall-shim` to remove it. Neither needs admin rights.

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

---

<div align="center">

**Built by [lilbordyyy](https://github.com/lilbordyyy)** · [Contributing](CONTRIBUTING.md) · [MIT License](LICENSE) · [Support via Finance HQ](https://lilbordyyy.github.io/Finance-HQ/)

<sub>Built and tested with help from Google Antigravity.</sub>

</div>
