[CmdletBinding()]
param(
    [string]$Branch = "",
    [switch]$SkipSync,
    [switch]$SkipInstall,
    [switch]$SkipTests,
    [switch]$Package,
    [switch]$Push,
    [string]$StatusPath = "",
    [string]$LiveLogPath = ""
)

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$logDir = Join-Path $repoRoot ".build\local-build\logs"
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logPath = Join-Path $logDir ("build-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")
if (-not $LiveLogPath) { $LiveLogPath = $logPath }
if (-not $StatusPath) { $StatusPath = Join-Path $repoRoot ".build\local-build\current-build.json" }
$buildSha = ""
$script:CurrentBuildStage = "Starting"

function Write-BuildLog {
    param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Add-Content -LiteralPath $LiveLogPath -Value $line -Encoding UTF8
    Write-Host $line
}

function Set-BuildStage {
    param([string]$Stage, [string]$Status = "RUNNING", [string]$Detail = "")
    $script:CurrentBuildStage = $Stage
    $snapshot = [ordered]@{
        branch = $Branch
        commitSha = $buildSha
        stage = $Stage
        status = $Status
        detail = $Detail
        updatedAt = (Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz")
        logPath = $LiveLogPath
    }
    $temporaryStatusPath = "$StatusPath.tmp"
    $snapshot | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporaryStatusPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryStatusPath -Destination $StatusPath -Force
    Write-BuildLog ("[{0}] {1}{2}" -f $Status, $Stage, $(if ($Detail) { " — $Detail" } else { "" }))
}

function Invoke-Checked {
    param([string]$Command, [string[]]$Arguments)
    Write-BuildLog ("> $Command $($Arguments -join ' ')")
    & $Command @Arguments 2>&1 | ForEach-Object {
        $outputLine = "$_"
        Add-Content -LiteralPath $LiveLogPath -Value $outputLine -Encoding UTF8
        Write-Host $outputLine
    }
    $commandExitCode = $LASTEXITCODE
    if ($commandExitCode -ne 0) {
        throw ("Command failed with exit code {0}: {1} {2}" -f $commandExitCode, $Command, ($Arguments -join ' '))
    }
}

Start-Transcript -Path $logPath -Force | Out-Null

try {
    Push-Location $repoRoot
    try {
        $top = (& git rev-parse --show-toplevel 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $top) { throw "This script must live inside a Git worktree." }
        $top = (Resolve-Path $top.Trim()).Path
        if (-not $top.Equals($repoRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unexpected Git root '$top'; expected '$repoRoot'."
        }

        Set-BuildStage -Stage "Git synchronization" -Detail "Checking branch and fetching GitHub changes"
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

        $buildSha = (& git rev-parse HEAD).Trim()
        Set-BuildStage -Stage "Environment setup" -Detail "Activating pinned Hermes development environment"
        . (Join-Path $repoRoot "activate.ps1")

        if (-not $SkipInstall) {
            Set-BuildStage -Stage "Dependency installation" -Detail "pnpm install --frozen-lockfile"
            Invoke-Checked "pnpm" @("install", "--frozen-lockfile")
        } else {
            Write-BuildLog "Dependency installation skipped by request."
        }

        if (-not $SkipTests) {
            Set-BuildStage -Stage "Typecheck" -Detail "Desktop TypeScript typecheck"
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "typecheck")
            Set-BuildStage -Stage "UI tests" -Detail "Vitest projects ui and ui-node"
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "test:ui")
            Set-BuildStage -Stage "Desktop platform tests" -Detail "Electron platform tests"
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "test:desktop:platforms")
        } else {
            Write-BuildLog "Tests skipped by request."
        }

        Set-BuildStage -Stage "Desktop build" -Detail "Production application build"
        Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "build")

        if ($Package) {
            if ($env:OS -ne "Windows_NT") { throw "The -Package option currently targets Windows MSIX only." }
            Set-BuildStage -Stage "Windows packaging" -Detail "Creating Windows MSIX package"
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "dist:win")
        }

        if ($Push) {
            Set-BuildStage -Stage "Git push" -Detail "Publishing already-committed local changes"
            Invoke-Checked "git" @("push", "origin", $Branch)
        }

        Set-BuildStage -Stage "Completed" -Status "SUCCESS" -Detail "All requested checks and build steps passed"
        Write-Host "Branch: $Branch"
        Write-Host "Commit: $buildSha"
        Write-Host "Live log: $LiveLogPath"
        Write-Host "Transcript: $logPath"
        if ($Package) { Write-Host "Windows MSIX output is in the Desktop build output directory." }
    } finally {
        Pop-Location
    }
} catch {
    try {
        Set-BuildStage -Stage $script:CurrentBuildStage -Status "FAILED" -Detail $_.Exception.Message
    } catch {
        Add-Content -LiteralPath $LiveLogPath -Value ("Build failed: " + $_.Exception.Message) -Encoding UTF8
    }
    Write-Error $_
    Write-Host "Build failed. Live log: $LiveLogPath; transcript: $logPath" -ForegroundColor Red
    exit 1
} finally {
    Stop-Transcript | Out-Null
}
