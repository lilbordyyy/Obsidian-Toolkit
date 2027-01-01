# AGENTS.md

Instructions for Google Antigravity, GitHub Copilot, and other automated coding agents working in this repo.

## Commands (run from repo root)
- **Run tests (PowerShell 7):** `pwsh -File ./tests/Run-Tests.ps1`
- **Run tests (Windows PowerShell 5.1):** `powershell -ExecutionPolicy Bypass -File ./tests/Run-Tests.ps1`
- **Syntax check:** Every `.ps1` file must parse with 0 errors under both PowerShell 7 and Windows PowerShell 5.1 (`[System.Management.Automation.Language.Parser]::ParseFile`).

## Repo Structure
- `lib/ObsidianTools.Common.psm1` — shared PowerShell helper module
- `obsidian-tools.ps1` — unified CLI entrypoint and opt-in `otw` shim installer
- `markitdown-explorer/` — Explorer right-click MarkItDown converter and installers
- `obsidian-github-sync/` — hourly GitHub vault sync script and scheduled task installers
- `vault-health-check/` — read-only vault health checker and dry-run-first `Repair-VaultHealth.ps1`
- `tests/Run-Tests.ps1` — automated test suite
- `installer/obsidian-toolkit.iss` — user-scoped Inno Setup Windows installer script
- `setup.ps1`, `Start-Setup.cmd` — user-scoped interactive installer

## Guardrails
- Keep every `.ps1` script compatible with **both Windows PowerShell 5.1 and PowerShell 7** (no PS 7-only operators: `??`, `&&`, `||`, `?:`; pure ASCII files).
- Keep installs **user-scoped** (no admin rights required).
- Write READMEs and docs in short, plain sentences with no marketing buzzwords.
- Never commit personal names, local machine paths, secrets, or real vault names.

## Testing & PR Rules
- Keep each PR focused on one task.
- Add or update tests in `tests/Run-Tests.ps1` for any script behavior change.
- CI runs on `windows-latest` with both PowerShell 5.1 and PowerShell 7.

## Day Shift Mode
- **Scope:** This repository only; never read, search, or edit external vaults (other local Obsidian vaults) or unrelated repositories.
- **No Copilot Delegation (`no copilot`):** Execute all auditing, coding, debugging, and testing directly inside Antigravity. Never invoke `copilot.cmd` or assign `@copilot`.
- **Scout Mode (`/day-scout`):** Read-only audit plus prior-art check (`gh search repos` and `search_web`). Open at most 3 issues per repo using the Issue Polish Standard (capitalized prefix, max 2 labels: `<type>` + `proposal`, short `**Problem:**` / `**Goal:**` / `**Done when:**` / `**Scope/Constraints:**` body). Zero code edits and zero PRs.
- **Builder Mode (`/day-build`):** Execute up to 3 open `day-shift` issues in sequence per run. Use 1 short-lived branch and 1 Draft PR (`Closes #N`) per issue, run all local tests, linters, and Privacy Gate checks, allow at most 2 fix retries per issue, include exact `**Verification:**` output in the PR body, and never merge or push directly to `main`.
