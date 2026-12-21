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
            $dirty = @(& git status --porcelain)
            if ($LASTEXITCODE -ne 0) { throw "Could not inspect Git worktree." }
            if ($dirty.Count -gt 0) {
                throw "Worktree has uncommitted changes. Commit or stash them before syncing; no files were changed."
            }

            if (-not $Branch) {
                $Branch = (& git branch --show-current).Trim()
                if ($LASTEXITCODE -ne 0 -or -not $Branch) { throw "Detached HEAD detected. Supply -Branch explicitly." }
            }

            Invoke-Checked "git" @("fetch", "--prune", "origin")
            $localBranch = @(& git branch --list $Branch)
            if ($localBranch.Count -eq 0) {
                Invoke-Checked "git" @("switch", "--track", "-c", $Branch, "origin/$Branch")
            } else {
                Invoke-Checked "git" @("switch", $Branch)
            }
            Invoke-Checked "git" @("pull", "--ff-only", "origin", $Branch)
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
