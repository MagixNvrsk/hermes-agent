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
4. Activates the repository-pinned Hermes development environment.
5. Runs `pnpm install --frozen-lockfile`.
6. Runs Desktop typecheck, UI tests, and Electron platform tests.
7. Runs the Desktop production build.
8. With `-Package`, runs the Windows MSIX packaging command.
9. With `-Push`, pushes the current branch only after all requested checks and
   builds succeed. It does not create commits or upload build artifacts.

Logs are written under `.build/local-build/logs/`. Build products remain in
the repository's existing Desktop build/output locations and are not committed.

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
