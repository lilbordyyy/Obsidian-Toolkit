# MarkItDown Explorer Context Menu

Right-click a supported file or folder in Windows Explorer and convert it to Markdown. No admin rights needed.

If `<filename>.md` already exists, the script saves `<filename>-1.md` instead of overwriting your note. When finished, a non-blocking Windows desktop notification shows the conversion result (skip notifications in scripts with `-NoPopup`).

## Prerequisites
- Windows 10 or 11
- [MarkItDown](https://github.com/microsoft/markitdown) CLI installed with PDF/Office extras on `PATH` or at `%USERPROFILE%\.local\bin\markitdown.exe`
  ```powershell
  uv tool install "markitdown[pdf,docx,pptx,xlsx]"
  ```

## Install
Run from inside `markitdown-explorer\` (registers file and folder menus strictly under `HKCU:\Software\Classes\`):
```powershell
cd markitdown-explorer
powershell -ExecutionPolicy Bypass -File .\install-context-menu.ps1
```

If `markitdown` is not installed yet, the installer asks to install `uv` + `markitdown[pdf,docx,pptx,xlsx]` automatically. Pass `-AutoInstall` to skip the prompt:
```powershell
powershell -ExecutionPolicy Bypass -File .\install-context-menu.ps1 -AutoInstall
```

### Obsidian Inbox, Frontmatter & Extra Formats
Configure default options at install time (saved directly in your `HKCU:` command string, with no extra config files):
- `-OutputDir "C:\Users\You\MyVault\Inbox"`: route converted `.md` files straight into an Obsidian vault inbox folder
- `-Frontmatter`: prepend escaped YAML frontmatter (`title`, `source`, `converted`, `tags`)
- `-IncludeExtraFormats`: also register `.epub`, `.html`, `.htm`, and `.csv` (built into core `markitdown` with no extra Python packages)
- `-Recursive`: include subfolders when using the folder right-click menu
- `-WhatIf`: preview all `HKCU:` registry changes without writing anything

Example Obsidian inbox install:
```powershell
cd markitdown-explorer
powershell -ExecutionPolicy Bypass -File .\install-context-menu.ps1 -OutputDir "C:\Users\You\MyVault\Inbox" -Frontmatter -IncludeExtraFormats -Recursive
```

> [!WARNING]
> Do not move or delete this folder after installing, because File Explorer points directly to `convert-to-markdown.ps1`.

## Usage
### File Explorer
1. On Windows 11, press **Shift + Right-click** (or **Right-click -> Show more options**) on a supported file, a folder, or empty space inside a folder.
2. Click **Convert to Markdown (MarkItDown)** or **Convert folder to Markdown (MarkItDown)**.
3. Converted `.md` files are saved next to the source file (or inside your configured `-OutputDir`), using `<filename>-1.md` if a note already exists.

### Direct CLI
Convert a single file or batch-convert a folder directly from PowerShell:
```powershell
powershell -ExecutionPolicy Bypass -File .\convert-to-markdown.ps1 -InputPath "C:\Users\You\Docs" -OutputDir "C:\Users\You\MyVault\Inbox" -Frontmatter -Recursive -NoPopup
```

Filter specific extensions on folder runs with `-Extensions ".pdf,.docx,.epub"` (or `@('.pdf', '.docx', '.epub')` under `-Command`).

## Uninstall
Removes all registered file menus (including extra formats) and both folder context menus from `HKCU:`:
```powershell
cd markitdown-explorer
powershell -ExecutionPolicy Bypass -File .\uninstall-context-menu.ps1
```
