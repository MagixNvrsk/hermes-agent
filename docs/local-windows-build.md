# Local Windows Desktop build

The repository can be synchronized and the Hermes Desktop app built on a local
Windows machine. GitHub remains the source-control/backup location; the local
machine performs dependency installation, checks, compilation, and optional
MSIX packaging.

## Requirements

- Windows 10/11 x64 or ARM64 (use the matching supported toolchain).
- Git for Windows.
- PowerShell 7 recommended.
- The repository's pinned development tools. The script provisions/activates
  the PM environment by dot-sourcing `activate.ps1`; do not install a random
  pnpm version globally.
- Network access for the first dependency/tool setup and Git synchronization.

## Run

From the repository root in PowerShell:

```powershell
# Fetch latest branch changes, install locked dependencies, run Desktop checks,
# and compile the Desktop app locally.
.\scripts\local-build.ps1

# Build a Windows MSIX package as well.
.\scripts\local-build.ps1 -Package

# Work on a named branch instead of the currently checked-out branch.
.\scripts\local-build.ps1 -Branch feature/autonomous-team-mode

# Skip the GitHub fetch/pull (for an intentionally offline or already-synced run).
.\scripts\local-build.ps1 -SkipSync

# Skip tests for a quick compile-only iteration.
.\scripts\local-build.ps1 -SkipTests

# Publish already-committed local branch commits to GitHub after a successful build.
.\scripts\local-build.ps1 -Push
```

The default flow is deliberately conservative:

1. Fetches the latest refs from `origin` before starting the build.
2. Compares the selected local branch with its GitHub counterpart. If GitHub
   is ahead, fast-forwards the local branch; if both are equal, no sync is
   needed; if local is ahead, keeps the local commits without pulling.
3. Refuses to switch or update when the worktree has uncommitted changes.
   If local and remote have diverged, stops and asks for manual resolution;
   it never resets, rebases, force-pushes, or overwrites local commits.
4. Activates the repository-pinned Hermes development environment and verifies
   Node.js is at least 26 and pnpm exactly matches `pm/lock.json`.
5. Runs `pnpm install --frozen-lockfile` unless `-SkipInstall` is supplied.
6. Runs the Desktop source quality checks in separate logged stages:
   typecheck + lint, UI tests, and Electron platform tests. The packaged-app
   acceptance test is kept out of the default path because on Windows it
   creates an MSIX package. `-SkipTests` skips all three source-check stages.
7. Runs the Desktop production build and verifies that the expected renderer,
   Electron main, and preload outputs exist.
8. With `-Package`, runs the Windows MSIX packaging command, verifies that an
   `.msix` file was produced, then runs `test:desktop:all` against that
   already-built package (without rebuilding it).
9. With `-Push`, pushes the current branch only after all requested checks and
   builds succeed. It does not create commits or upload build artifacts.

The build monitor maintains three live artifacts under `.build/local-build/`:

- `current-build.json`: current stage, status, commit SHA, completed stage
  history, and the start time of the active stage.
- `runs/build-<run-id>.log`: complete stdout/build log, appended as output
  arrives rather than after the child process exits.
- `runs/build-<run-id>.errors.log`: stderr and PowerShell error output,
  separate from the complete log.

PowerShell's transcript is kept separately under `logs/`. The standalone
build script updates `current-build.json` at each stage transition. When
launched by `watch-build.ps1`, the watcher also tails the live log in the
PowerShell window (including stage transitions) and the child updates
`watch-state.json` at every transition, preserving the watcher's polling state. Stage history records
start/end timestamps, result and duration in seconds. The final state is
`SUCCESS` or `FAILED` and includes the log/error-log paths.

Inspect the live monitor and logs with:

```powershell
Get-Content .build/local-build/current-build.json
Get-Content .build/local-build/watch-state.json
$runLog = Get-ChildItem .build/local-build/runs/*.log |
    Where-Object { $_.Name -notlike "*.errors.log" } |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
Get-Content $runLog.FullName -Tail 40 -Wait
Get-Content ([System.IO.Path]::ChangeExtension($runLog.FullName, ".errors.log")) -Tail 40
```

Build products remain in the repository's existing Desktop build/output
locations and are not committed.

## What this builds

The default command compiles the Hermes Desktop product from the current source
revision. It does not sign a release or publish an installer. `-Package`
invokes the repository's `dist:win` script to create the Windows MSIX package;
code signing and release publication remain separate steps and depend on the
appropriate signing credentials and release process.

## Safety notes

- Commit or stash local edits before running the default sync flow.
- Use `-SkipSync` when you intentionally need to build uncommitted local work.
- Use `-Push` only when the local commits are ready to publish.
- The script does not merge PRs, change PR draft status, or push to another
  branch.
- The script is a Windows PowerShell helper. macOS/Linux can use the existing
  `just desktop-build` and `pnpm --dir apps/desktop run dist:<platform>`
  commands from the repository's documented development environment.

## Continuous watch mode

For an always-on local build agent, start the watcher once from the repository
root in PowerShell 7:

```powershell
.\scripts\watch-build.ps1
```

The watcher remains in the foreground until Ctrl+C. Every 30 seconds it runs
`git ls-remote --heads origin refs/heads/feature/autonomous-team-mode`.
This asks Git for only the remote branch tip SHA; it does not fetch repository
objects or inspect the working tree. When the SHA changes, the watcher fetches that revision and compares
the changed paths with the last attempted revision before invoking
`local-build.ps1`. Changes confined to `docs/**`, `scripts/**`,
`.github/**`, and root-level `AGENT.md`, `AGENTS.md`, `README*`,
`CONTRIBUTING*`, or `CHANGELOG*` files are treated as tooling/documentation
changes and do not trigger a Desktop product build. All other paths are treated
as build-relevant by default, so source and configuration changes are not
silently missed. If the comparison cannot be completed, the watcher runs a
conservative full build.

The comparison uses `lastAttemptedSha`, not `lastSuccessfulSha`. This is
intentional: after a failed product build, a docs-only or watcher-script commit
must not cause the same failing product revision to be rebuilt; a subsequent
product-code change still triggers a new attempt. Skipped revisions are recorded
in `.build/local-build/watch-state.json` as the latest attempted revision.
Dependency installation remains conservative and is skipped only when the
changes since the last successful build do not touch package manifests, pnpm
lock/workspace files, `.npmrc`, or `activate.ps1`.

Options:

```powershell
# Watch another branch and poll every 15 seconds.
.\scripts\watch-build.ps1 -Branch feature/autonomous-team-mode -PollSeconds 15

# Also create the Windows MSIX package for each detected revision.
.\scripts\watch-build.ps1 -Package

# Force a build on startup, even if the current SHA was already processed.
.\scripts\watch-build.ps1 -RunImmediately
```

Each detected revision is attempted once. The watcher stores its state under
`.build/local-build/watch-state.json`; the live stage snapshot is
`.build/local-build/current-build.json`. This directory is local and ignored
by Git. A failed build does not stop monitoring, and a later source commit triggers
another build. If the branch advances while a build is running, the next poll
detects the newer SHA.

Reports are committed and pushed to the separate `build-reports` branch, under
`reports/<built-commit-sha>/build-report.md` and `build.log`. This branch is
never watched, so publishing a report cannot trigger another build. The watcher
creates the reports branch on first use. Git must already have working
`origin` authentication and permission to push both branches. Because report
commits are generated artifacts in an isolated temporary worktree, the watcher
disables Lefthook only for the report-branch push; normal source-branch checks
and `local-build.ps1 -Push` behavior remain unchanged.

A report is **not** marked as published merely because the local `git push`
command returned success. After every publication attempt (including when the
files already exist), the watcher fetches `build-reports` from GitHub and
compares the remote blob IDs for both `build-report.md` and `build.log` with
the local report commit. Only after both files match does it clear
`pendingReport` and print the “verified on GitHub” success message. If the
fetch or either comparison fails, the report remains pending and is retried
during the next polling cycle.

The report includes the detected and built commit SHAs, result, exit code,
total duration, per-stage duration/result table, timestamp, and machine name.
It links to the full `build.log` and separate `build-errors.log`; all three
artifacts are published to `build-reports/reports/<sha>/` and verified against
the remote branch before publication is acknowledged. Watcher logs and working
state remain under `.build/local-build/`.

The watcher does not run as a Windows service and does not start automatically
after reboot; keep its PowerShell window open while you want continuous builds.
