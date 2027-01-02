# Contributing

Thanks for helping improve Obsidian Toolkit. Issues, bug reports, and PRs are welcome — open an Issue first for bigger changes, and follow the PowerShell rules below.

## Rules

1. **Windows PowerShell 5.1+ compatibility:** All `.ps1` scripts must parse and run on both Windows PowerShell 5.1 and PowerShell 7+. CI checks both.
2. **No admin rights required:** Keep installers and scripts user-scoped (no system-wide registry or Program Files writes).
3. **No personal data:** Do not commit personal vault paths, names, emails, or real tokens. Use placeholder paths like `C:\Users\You\MyVault`.
4. **ASCII and CRLF:** All `.ps1` and `.cmd` files must contain only ASCII bytes (0x00-0x7F). `.cmd` launchers must use CRLF line endings; `.gitattributes` and CI enforce this.

## Before Opening a PR

Run the automated test suite locally:

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
```

Wait for the `PowerShell Syntax & Tests` CI workflow to pass on your PR.
