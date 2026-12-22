[CmdletBinding()]
param(
    [string]$Branch = "",
    [switch]$SkipSync,
    [switch]$SkipInstall,
    [switch]$SkipTests,
    [switch]$Package,
    [switch]$Push,
    [string]$StatusPath = "",
    [string]$LiveLogPath = "",
    [string]$ErrorLogPath = "",
    [string]$WatchStatePath = ""
)

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$runId = "{0}-{1}" -f (Get-Date -Format "yyyyMMdd-HHmmss-fff"), $PID
$stateRoot = Join-Path $repoRoot ".build\local-build"
$logDir = Join-Path $stateRoot "logs"
$runDir = Join-Path $stateRoot "runs"
New-Item -ItemType Directory -Force -Path $logDir, $runDir | Out-Null
$transcriptPath = Join-Path $logDir "transcript-$runId.log"
if (-not $LiveLogPath) { $LiveLogPath = Join-Path $runDir "build-$runId.log" }
if (-not $ErrorLogPath) { $ErrorLogPath = Join-Path $runDir "build-$runId.errors.log" }
if (-not $StatusPath) { $StatusPath = Join-Path $stateRoot "current-build.json" }
$buildSha = ""
$script:CurrentBuildStage = "Starting"
$script:BuildStatus = "STARTING"
$script:ActiveStage = $null
$script:StageHistory = New-Object System.Collections.ArrayList
$script:FailureExitCode = 1
$script:BuildStartedAt = Get-Date

function Write-BuildLog {
    param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Add-Content -LiteralPath $LiveLogPath -Value $line -Encoding UTF8
    Write-Host $line
}

function Save-JsonAtomic {
    param([string]$Path, $Value)
    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }
    $temporaryPath = "$Path.$PID.tmp"
    $Value | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temporaryPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
}

function Update-WatchState {
    if (-not $WatchStatePath) { return }
    $watchState = [ordered]@{}
    if (Test-Path -LiteralPath $WatchStatePath) {
        $existing = Get-Content -LiteralPath $WatchStatePath -Raw | ConvertFrom-Json
        foreach ($property in $existing.PSObject.Properties) {
            $watchState[$property.Name] = $property.Value
        }
    }
    $watchState["activeBuild"] = [ordered]@{
        branch = $Branch
        commitSha = $buildSha
        stage = $script:CurrentBuildStage
        status = $script:BuildStatus
        stages = @($script:StageHistory.ToArray())
        currentStage = $script:ActiveStage
        logPath = $LiveLogPath
        errorLogPath = $ErrorLogPath
        updatedAt = (Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz")
    }
    Save-JsonAtomic -Path $WatchStatePath -Value $watchState
}

function Set-BuildStage {
    param(
        [string]$Stage,
        [string]$Status = "RUNNING",
        [string]$Detail = "",
        [int]$ExitCode = 0
    )
    $now = Get-Date
    if ($script:ActiveStage -and $script:ActiveStage.name -ne $Stage) {
        $script:ActiveStage.finishedAt = $now.ToString("yyyy-MM-dd HH:mm:ss zzz")
        $script:ActiveStage.durationSeconds = [Math]::Round(($now - $script:ActiveStage.startedAtDate).TotalSeconds, 2)
        $script:ActiveStage.Remove("startedAtDate")
        [void]$script:StageHistory.Add($script:ActiveStage)
        $script:ActiveStage = $null
    }
    if (-not $script:ActiveStage) {
        $script:ActiveStage = [ordered]@{
            name = $Stage
            detail = $Detail
            status = "RUNNING"
            startedAt = $now.ToString("yyyy-MM-dd HH:mm:ss zzz")
            startedAtDate = $now
            finishedAt = $null
            durationSeconds = $null
            exitCode = $null
        }
    }
    $script:CurrentBuildStage = $Stage
    $script:BuildStatus = $Status
    if ($Status -ne "RUNNING") {
        $script:ActiveStage.status = $Status
        $script:ActiveStage.exitCode = $ExitCode
        $script:ActiveStage.finishedAt = $now.ToString("yyyy-MM-dd HH:mm:ss zzz")
        $script:ActiveStage.durationSeconds = [Math]::Round(($now - $script:ActiveStage.startedAtDate).TotalSeconds, 2)
        $script:ActiveStage.Remove("startedAtDate")
        [void]$script:StageHistory.Add($script:ActiveStage)
        $script:ActiveStage = $null
    }
    $snapshot = [ordered]@{
        branch = $Branch
        commitSha = $buildSha
        stage = $Stage
        status = $Status
        detail = $Detail
        exitCode = $ExitCode
        startedAt = $script:BuildStartedAt.ToString("yyyy-MM-dd HH:mm:ss zzz")
        updatedAt = $now.ToString("yyyy-MM-dd HH:mm:ss zzz")
        logPath = $LiveLogPath
        errorLogPath = $ErrorLogPath
        transcriptPath = $transcriptPath
        stages = @($script:StageHistory.ToArray())
        currentStage = $script:ActiveStage
    }
    Save-JsonAtomic -Path $StatusPath -Value $snapshot
    Update-WatchState
    $stageMessage = "[{0}] {1}" -f $Status, $Stage
    if ($Detail) { $stageMessage += " - " + $Detail }
    Write-BuildLog $stageMessage
}
function Invoke-Checked {
    param([string]$Command, [string[]]$Arguments)
    Write-BuildLog ("> {0} {1}" -f $Command, ($Arguments -join " "))
    # Windows PowerShell 5.1 promotes native stderr records to terminating
    # errors when ErrorActionPreference is Stop, even if the native exit code is 0.
    # Keep stderr redirected to the error log and make the exit code authoritative.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        & $Command @Arguments 2>> $ErrorLogPath | ForEach-Object {
            $outputLine = "$_"
            Add-Content -LiteralPath $LiveLogPath -Value $outputLine -Encoding UTF8
            Write-Host $outputLine
        }
        $commandExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($null -eq $commandExitCode) { $commandExitCode = 1 }
    if ($commandExitCode -ne 0) {
        $script:FailureExitCode = [int]$commandExitCode
        throw ("Command failed with exit code {0}: {1} {2}" -f $commandExitCode, $Command, ($Arguments -join " "))
    }
    $script:FailureExitCode = 1
}

function Get-CurrentBranch {
    $current = (& git branch --show-current 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Could not determine the current Git branch: $current" }
    $current = "$current".Trim()
    if (-not $current) { throw "Detached HEAD detected. Supply -Branch and check out that branch before building." }
    return $current
}

function Assert-DesktopBuildOutput {
    $dist = Join-Path $repoRoot "apps\desktop\dist"
    $required = @("index.html", "electron-main.mjs", "electron-preload.js")
    $missing = @($required | Where-Object { -not (Test-Path -LiteralPath (Join-Path $dist $_) -PathType Leaf) })
    if ($missing.Count -gt 0) {
        throw "Desktop build returned success but required output is missing: $($missing -join ', ') (expected under $dist)."
    }
    Write-BuildLog "Verified Desktop output: $dist"
}

function Assert-WindowsPackageOutput {
    param([datetime]$NotBefore)
    $release = Join-Path $repoRoot "apps\desktop\release"
    $packages = @(Get-ChildItem -LiteralPath $release -Filter "*.msix" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $NotBefore.AddSeconds(-2) })
    if ($packages.Count -eq 0) {
        throw "MSIX command returned success but no .msix package was found under $release."
    }
    $latest = $packages | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    Write-BuildLog "Verified Windows package: $($latest.FullName) ($($latest.Length) bytes)"
}

$transcriptStarted = $false
try {
    Start-Transcript -Path $transcriptPath -Force | Out-Null
    $transcriptStarted = $true
    Push-Location $repoRoot
    try {
        $top = (& git rev-parse --show-toplevel 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $top) { throw "This script must run inside a Git worktree." }
        $top = (Resolve-Path $top.Trim()).Path
        if (-not $top.Equals($repoRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unexpected Git root '$top'; expected '$repoRoot'."
        }

        if (-not $Branch) { $Branch = Get-CurrentBranch }

        Set-BuildStage -Stage "Git synchronization" -Detail "Checking $Branch and fetching GitHub changes"
        if (-not $SkipSync) {
            Invoke-Checked "git" @("fetch", "--prune", "origin")

            $remoteRef = "refs/remotes/origin/$Branch"
            & git show-ref --verify --quiet $remoteRef
            if ($LASTEXITCODE -ne 0) {
                throw "Branch 'origin/$Branch' does not exist on GitHub. Check -Branch and the remote."
            }

            # Refuse to switch or update any branch while tracked or untracked edits exist.
            $dirty = @(& git status --porcelain --untracked-files=all)
            if ($LASTEXITCODE -ne 0) { throw "Could not inspect Git worktree." }
            if ($dirty.Count -gt 0) {
                throw "Worktree has uncommitted changes. Commit or stash them before syncing; no files were changed."
            }

            $localBranch = @(& git branch --list $Branch)
            if ($LASTEXITCODE -ne 0) { throw "Could not inspect local branch '$Branch'." }
            $currentBranch = Get-CurrentBranch
            if ($currentBranch -eq $Branch) {
                Write-BuildLog "Already on '$Branch'; skipping git switch."
            } elseif ($localBranch.Count -eq 0) {
                Invoke-Checked "git" @("switch", "--track", "-c", $Branch, "origin/$Branch")
            } else {
                Invoke-Checked "git" @("switch", $Branch)
            }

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
                Write-BuildLog "GitHub has $behind new commit(s); fast-forwarding local branch."
                Invoke-Checked "git" @("merge", "--ff-only", "origin/$Branch")
            } elseif ($ahead -gt 0) {
                Write-BuildLog "Local branch is ahead of GitHub by $ahead commit(s); keeping local commits."
            } else {
                Write-BuildLog "Local branch is up to date with origin/$Branch."
            }
        } else {
            Write-BuildLog "Git synchronization skipped by request."
            $actualBranch = Get-CurrentBranch
            if ($actualBranch -ne $Branch) {
                throw "-SkipSync does not switch branches: checked out '$actualBranch', requested '$Branch'."
            }
            $dirty = @(& git status --porcelain --untracked-files=all)
            if ($LASTEXITCODE -ne 0) { throw "Could not inspect Git worktree." }
            if ($dirty.Count -gt 0) {
                Write-BuildLog "WARNING: building a dirty worktree because -SkipSync was explicitly requested."
            }
        }

        $buildSha = (& git rev-parse HEAD).Trim()
        if ($LASTEXITCODE -ne 0 -or -not $buildSha) { throw "Could not determine the build commit SHA." }
        Set-BuildStage -Stage "Environment setup" -Detail "Activating the repository-pinned Hermes toolchain"
        . (Join-Path $repoRoot "activate.ps1")

        $nodeVersion = (& node --version 2>&1)
        if ($LASTEXITCODE -ne 0) { throw "Node.js is unavailable after environment activation: $nodeVersion" }
        $nodeVersion = "$nodeVersion".Trim()
        $parsedNodeVersion = [version]($nodeVersion -replace '^v', '')
        if ($parsedNodeVersion.Major -lt 26) {
            throw "Hermes requires Node.js >=26; activated version is $nodeVersion."
        }
        $lock = Get-Content -LiteralPath (Join-Path $repoRoot "pm\lock.json") -Raw | ConvertFrom-Json
        $expectedPnpm = [string]$lock.packages.pnpm.version
        $actualPnpm = (& pnpm --version 2>&1)
        if ($LASTEXITCODE -ne 0) { throw "Pinned pnpm is unavailable: $actualPnpm" }
        $actualPnpm = "$actualPnpm".Trim()
        if ($expectedPnpm -and $actualPnpm -ne $expectedPnpm) {
            throw "Wrong pnpm version. Repository pins $expectedPnpm; activated $actualPnpm."
        }
        Write-BuildLog "Toolchain verified: Node $nodeVersion; pnpm $actualPnpm; commit $buildSha."

        if (-not $SkipInstall) {
            Set-BuildStage -Stage "Dependency installation" -Detail "pnpm install --frozen-lockfile"
            Invoke-Checked "pnpm" @("install", "--frozen-lockfile")
        } else {
            Write-BuildLog "Dependency installation skipped by request."
        }

        if (-not $SkipTests) {
            Set-BuildStage -Stage "Desktop typecheck and lint" -Detail "Canonical Desktop check: check:lint"
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "check:lint")
            Set-BuildStage -Stage "Desktop UI tests" -Detail "pnpm --dir apps/desktop run test:ui"
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "test:ui")
            Set-BuildStage -Stage "Desktop Electron platform tests" -Detail "pnpm --dir apps/desktop run test:desktop:platforms"
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "test:desktop:platforms")
        } else {
            Write-BuildLog "All tests, typecheck, and lint skipped by request."
        }

        Set-BuildStage -Stage "Desktop build" -Detail "Building the production Electron renderer and main process"
        Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "build")
        Assert-DesktopBuildOutput

        if ($Package) {
            if ($env:OS -ne "Windows_NT") { throw "The -Package option currently targets Windows MSIX only." }
            Set-BuildStage -Stage "Windows packaging" -Detail "Creating and verifying the Windows MSIX package"
            $packageStartedAt = Get-Date
            Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "dist:win")
            Assert-WindowsPackageOutput -NotBefore $packageStartedAt

            # The packaged acceptance command would rebuild MSIX unless told to reuse
            # the package just produced above. Keep this environment override scoped.
            $previousSkipBuild = $env:HERMES_DESKTOP_SKIP_BUILD
            try {
                $env:HERMES_DESKTOP_SKIP_BUILD = "1"
                Set-BuildStage -Stage "Packaged Desktop validation" -Detail "Validating the generated Windows package and unpacked app"
                Invoke-Checked "pnpm" @("--dir", "apps/desktop", "run", "test:desktop:all")
            } finally {
                if ($null -eq $previousSkipBuild) {
                    Remove-Item Env:HERMES_DESKTOP_SKIP_BUILD -ErrorAction SilentlyContinue
                } else {
                    $env:HERMES_DESKTOP_SKIP_BUILD = $previousSkipBuild
                }
            }
        }

        if ($Push) {
            Set-BuildStage -Stage "Git push" -Detail "Pushing already-committed changes on $Branch"
            Invoke-Checked "git" @("push", "origin", $Branch)
        }

        Set-BuildStage -Stage "Completed" -Status "SUCCESS" -Detail "All requested checks and build steps passed"
        Write-BuildLog "Branch: $Branch"
        Write-BuildLog "Commit: $buildSha"
        Write-BuildLog "Live log: $LiveLogPath"
        Write-BuildLog "Error log: $ErrorLogPath"
        Write-BuildLog "Transcript: $transcriptPath"
    } finally {
        Pop-Location
    }
} catch {
    $failureMessage = $_.Exception.Message
    try {
        Add-Content -LiteralPath $ErrorLogPath -Value ("[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $failureMessage) -Encoding UTF8
    } catch {}
    try {
        Set-BuildStage -Stage $script:CurrentBuildStage -Status "FAILED" -Detail $failureMessage -ExitCode $script:FailureExitCode
    } catch {
        Add-Content -LiteralPath $LiveLogPath -Value ("Build failed while recording status: " + $_.Exception.Message) -Encoding UTF8
    }
    Write-Error $failureMessage -ErrorAction Continue
    Write-Host "Build failed. Live log: $LiveLogPath; transcript: $transcriptPath" -ForegroundColor Red
    exit 1
} finally {
    if ($transcriptStarted) { Stop-Transcript | Out-Null }
}
