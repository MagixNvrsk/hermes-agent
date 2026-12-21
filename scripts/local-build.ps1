[CmdletBinding()]
param(
    [string]$Branch = "",
    [switch]$SkipSync,
    [switch]$SkipInstall,
    [switch]$SkipTests,
    [switch]$Package,
    [switch]$Push
)

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$logDir = Join-Path $repoRoot ".build\local-build\logs"
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logPath = Join-Path $logDir ("build-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")
Start-Transcript -Path $logPath -Force | Out-Null

function Invoke-Checked {
    param([string]$Command, [string[]]$Arguments)
    Write-Host ([Environment]::NewLine + "> $Command $($Arguments -join ' ')") -ForegroundColor Cyan
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw ("Command failed with exit code {0}: {1} {2}" -f $LASTEXITCODE, $Command, ($Arguments -join ' '))
    }
}

try {
    Push-Location $repoRoot
    try {
        $top = (& git rev-parse --show-toplevel 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $top) { throw "This script must live inside a Git worktree." }
        $top = (Resolve-Path $top.Trim()).Path
        if (-not $top.Equals($repoRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unexpected Git root '$top'; expected '$repoRoot'."
        }

        if (-not $SkipSync) {
            if (-not $Branch) {
                $Branch = (& git branch --show-current).Trim()
                if ($LASTEXITCODE -ne 0 -or -not $Branch) { throw "Detached HEAD detected. Supply -Branch explicitly." }
            }

            # Fetch first so the comparison below is against the actual GitHub tip.
            Invoke-Checked "git" @("fetch", "--prune", "origin")

            $remoteRef = "refs/remotes/origin/$Branch"
            & git show-ref --verify --quiet $remoteRef
            if ($LASTEXITCODE -ne 0) {
                throw "Branch 'origin/$Branch' does not exist on GitHub. Check -Branch and the remote."
            }

            # Never switch branches or update files while local edits are present.
            $dirty = @(& git status --porcelain)
            if ($LASTEXITCODE -ne 0) { throw "Could not inspect Git worktree." }
            if ($dirty.Count -gt 0) {
                throw "Worktree has uncommitted changes. Commit or stash them before syncing; no files were changed."
            }

            $localBranch = @(& git branch --list $Branch)
            if ($localBranch.Count -eq 0) {
                Invoke-Checked "git" @("switch", "--track", "-c", $Branch, "origin/$Branch")
            } else {
                Invoke-Checked "git" @("switch", $Branch)
            }

            # Count local-only (ahead) and GitHub-only (behind) commits.
            $counts = (& git rev-list --left-right --count "HEAD...origin/$Branch")
            if ($LASTEXITCODE -ne 0 -or -not $counts) {
                throw "Could not compare local branch '$Branch' with 'origin/$Branch'."
            }
            $parts = $counts.Trim() -split '\s+'
            if ($parts.Count -ne 2) { throw "Unexpected Git comparison result: '$counts'." }
            $ahead = [int]$parts[0]
            $behind = [int]$parts[1]

            if ($ahead -gt 0 -and $behind -gt 0) {
                throw "Local branch '$Branch' and GitHub have diverged (local ahead $ahead, behind $behind). Resolve the divergence manually; the script will not rebase or reset."
            } elseif ($behind -gt 0) {
                Write-Host "GitHub has $behind new commit(s); fast-forwarding local branch..." -ForegroundColor Cyan
                Invoke-Checked "git" @("merge", "--ff-only", "origin/$Branch")
            } elseif ($ahead -gt 0) {
                Write-Host "Local branch is already ahead of GitHub by $ahead commit(s); no pull is needed." -ForegroundColor Yellow
            } else {
                Write-Host "Local repository is up to date with origin/$Branch." -ForegroundColor Green
            }
        } elseif (-not $Branch) {
            $Branch = (& git branch --show-current).Trim()
        }

        Write-Host ([Environment]::NewLine + "Preparing the pinned Hermes development environment...") -ForegroundColor Cyan
        . (Join-Path $repoRoot "activate.ps1")

        if (-not $SkipInstall) {
            Invoke-Checked "pnpm" @("install", "--frozen-lockfile")
        }

        if (-not $SkipTests) {
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "typecheck")
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "test:ui")
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "test:desktop:platforms")
        }

        Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "build")

        if ($Package) {
            if ($env:OS -ne "Windows_NT") { throw "The -Package option currently targets Windows MSIX only." }
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "dist:win")
        }

        if ($Push) {
            Invoke-Checked "git" @("push", "origin", $Branch)
        }

        Write-Host ([Environment]::NewLine + "Hermes local build completed successfully.") -ForegroundColor Green
        Write-Host "Branch: $Branch"
        Write-Host "Log: $logPath"
        if ($Package) { Write-Host "Windows MSIX output is in the Desktop build output directory." }
    } finally {
        Pop-Location
    }
} catch {
    Write-Error $_
    Write-Host "Build failed. Log: $logPath" -ForegroundColor Red
    exit 1
} finally {
    Stop-Transcript | Out-Null
}
