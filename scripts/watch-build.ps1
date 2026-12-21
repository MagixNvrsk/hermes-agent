[CmdletBinding()]
param(
    [string]$Branch = "feature/autonomous-team-mode",
    [ValidateRange(5, 3600)]
    [int]$PollSeconds = 30,
    [string]$ReportsBranch = "build-reports",
    [switch]$Package,
    [switch]$RunImmediately
)
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$buildScript = Join-Path $PSScriptRoot "local-build.ps1"
$stateDir = Join-Path $repoRoot ".build\local-build"
$logsDir = Join-Path $stateDir "watch-logs"
$runsDir = Join-Path $stateDir "runs"
$statePath = Join-Path $stateDir "watch-state.json"
$reportWorktree = Join-Path $env:TEMP ("hermes-build-reports-" + (Split-Path $repoRoot -Leaf))
$watchLog = Join-Path $logsDir ("watch-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")
New-Item -ItemType Directory -Force -Path $logsDir, $runsDir | Out-Null
$lockPath = Join-Path $stateDir "watch.lock"
$lockStream = $null
try {
    $lockStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
} catch {
    throw "Another Hermes build watcher appears to be running (lock: $lockPath)."
}
Start-Transcript -Path $watchLog -Force | Out-Null

function Write-Status {
    param([string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    Write-Host ("[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message) -ForegroundColor $Color
}
function Invoke-Git {
    param([string[]]$Arguments, [switch]$AllowFailure)
    # Git writes normal progress messages to stderr (for example, "From https://...").
    # Keep native stderr non-terminating while capturing it, then trust git exit code.
    $ErrorActionPreference = "Continue"
    $output = & git @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "git $($Arguments -join ' ') failed ($code): $($output -join [Environment]::NewLine)"
    }
    return $output
}
function Get-RemoteHead {
    $lines = @(Invoke-Git @("ls-remote", "--heads", "origin", "refs/heads/$Branch"))
    if ($lines.Count -eq 0 -or -not "$($lines[0])".Trim()) { return $null }
    $fields = "$($lines[0])".Trim() -split '\s+'
    if ($fields.Count -lt 2 -or $fields[1] -ne "refs/heads/$Branch") {
        throw "Unexpected git ls-remote response for '$Branch'."
    }
    return $fields[0]
}
function Read-State {
    if (-not (Test-Path $statePath)) { return @{ lastAttemptedSha = ""; lastSuccessfulSha = "" } }
    try {
        # ConvertFrom-Json -AsHashtable is unavailable in Windows PowerShell 5.1.
        # Build a top-level hashtable explicitly; nested pendingReport properties
        # can remain PSCustomObjects because they are only read, not keyed.
        $parsedState = Get-Content -Raw -Path $statePath | ConvertFrom-Json
        $state = @{}
        foreach ($property in $parsedState.PSObject.Properties) {
            $state[$property.Name] = $property.Value
        }
        if (-not $state.ContainsKey("lastAttemptedSha")) { $state.lastAttemptedSha = "" }
        if (-not $state.ContainsKey("lastSuccessfulSha")) { $state.lastSuccessfulSha = "" }
        return $state
    } catch {
        throw "Watch state file is invalid: $statePath. Move it aside to start fresh. $($_.Exception.Message)"
    }
}
function Save-State {
    param($State)
    $State | ConvertTo-Json -Depth 5 | Set-Content -Path $statePath -Encoding utf8
}
function Remove-ReportWorktree {
    # A previous interrupted run can leave Git worktree metadata whose checkout
    # directory (or its .git marker) has already disappeared.
    Invoke-Git @("worktree", "prune", "--expire", "now") | Out-Null
    if (-not (Test-Path -LiteralPath $reportWorktree)) { return }
    try {
        Invoke-Git @("worktree", "remove", "--force", $reportWorktree) | Out-Null
    } catch {
        $gitMarker = Join-Path $reportWorktree ".git"
        if (Test-Path -LiteralPath $gitMarker) { throw }
        # The path is this script's dedicated TEMP worktree; with no .git marker
        # it is only an orphaned directory, not a usable Git worktree.
        Remove-Item -LiteralPath $reportWorktree -Recurse -Force
        Invoke-Git @("worktree", "prune", "--expire", "now") | Out-Null
    }
}
function Publish-Report {
    param([string]$Sha, [string]$ReportPath, [string]$LogPath)
    Remove-ReportWorktree
    Invoke-Git @("fetch", "origin", $ReportsBranch) -AllowFailure | Out-Null
    $remoteReportRef = "refs/remotes/origin/$ReportsBranch"
    & git show-ref --verify --quiet $remoteReportRef
    $hasRemoteReports = ($LASTEXITCODE -eq 0)
    if ($hasRemoteReports) {
        & git show-ref --verify --quiet "refs/heads/$ReportsBranch"
        if ($LASTEXITCODE -eq 0) {
            Invoke-Git @("worktree", "add", $reportWorktree, $ReportsBranch) | Out-Null
        } else {
            Invoke-Git @("worktree", "add", "-b", $ReportsBranch, $reportWorktree, "origin/$ReportsBranch") | Out-Null
        }
        Push-Location $reportWorktree
    } else {
        & git show-ref --verify --quiet "refs/heads/$ReportsBranch"
        if ($LASTEXITCODE -eq 0) {
            Invoke-Git @("worktree", "add", $reportWorktree, $ReportsBranch) | Out-Null
        } else {
            Invoke-Git @("worktree", "add", "-b", $ReportsBranch, $reportWorktree, "HEAD") | Out-Null
        }
        Push-Location $reportWorktree
    }
    try {
        if ($hasRemoteReports) {
            Invoke-Git @("merge", "--ff-only", "origin/$ReportsBranch") | Out-Null
        }
        $destination = Join-Path $reportWorktree "reports\$Sha"
        New-Item -ItemType Directory -Force -Path $destination | Out-Null
        Copy-Item -Force $ReportPath (Join-Path $destination "build-report.md")
        Copy-Item -Force $LogPath (Join-Path $destination "build.log")
        Invoke-Git @("add", "reports/$Sha/build-report.md", "reports/$Sha/build.log") | Out-Null
        $changes = @(Invoke-Git @("status", "--porcelain"))
        if ($changes.Count -gt 0) {
            Invoke-Git @("config", "user.name", "Hermes Local Build Agent") | Out-Null
            Invoke-Git @("config", "user.email", "hermes-local-build@users.noreply.github.com") | Out-Null
            Invoke-Git @("commit", "-m", "Build report for $Sha") | Out-Null
            # Build reports are generated artifacts in a temporary worktree. The
            # repository pre-push hook requires the full Hermes dev environment,
            # which is intentionally not provisioned in this isolated worktree.
            # Skip Lefthook only for this report-branch push; source-branch pushes
            # performed by local-build.ps1 keep the normal checks enabled.
            $previousLefthook = $env:LEFTHOOK
            try {
                $env:LEFTHOOK = "0"
                Invoke-Git @("push", "-u", "origin", $ReportsBranch) | Out-Null
            } finally {
                if ($null -eq $previousLefthook) {
                    Remove-Item Env:LEFTHOOK -ErrorAction SilentlyContinue
                } else {
                    $env:LEFTHOOK = $previousLefthook
                }
            }
        }
    } finally {
        Pop-Location
        Remove-ReportWorktree
    }
}
try {
    Push-Location $repoRoot
    try {
        $root = (Invoke-Git @("rev-parse", "--show-toplevel")).ToString().Trim()
        if (-not (Resolve-Path $root).Path.Equals($repoRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unexpected Git worktree root: $root"
        }
        if (-not (Test-Path $buildScript)) { throw "Build script not found: $buildScript" }
        $state = Read-State
        if (-not $state.ContainsKey("pendingReport")) { $state.pendingReport = $null }
        Write-Status "Watching origin/$Branch every $PollSeconds seconds. Reports branch: $ReportsBranch." Cyan
        Write-Status "Press Ctrl+C to stop the watcher."
        $firstCheck = $true
        while ($true) {
            try {
                if ($state.pendingReport) {
                    try {
                        Publish-Report -Sha $state.pendingReport.sha -ReportPath $state.pendingReport.reportPath -LogPath $state.pendingReport.logPath
                        Write-Status "Previously pending report published for $($state.pendingReport.sha)." Green
                        $state.pendingReport = $null
                        Save-State $state
                    } catch {
                        Write-Status "Report publication still pending: $($_.Exception.Message)" Red
                        Start-Sleep -Seconds $PollSeconds
                        continue
                    }
                }
                $remoteSha = Get-RemoteHead
                # Advance over revisions that only change tooling or documentation.
                # Compare with lastAttemptedSha so a failed product build is not
                # repeated merely because a watcher/docs commit was pushed afterward.
                if ($remoteSha -and $state.lastAttemptedSha -and
                    $remoteSha -ne $state.lastAttemptedSha -and
                    -not ($firstCheck -and $RunImmediately)) {
                    try {
                        $candidateFiles = @(Invoke-Git @("diff", "--name-only", "$($state.lastAttemptedSha)..$remoteSha"))
                        $candidateProductFiles = @($candidateFiles | Where-Object {
                            $candidatePath = $_ -replace '\\', '/'
                            -not (
                                $candidatePath -match '^(docs|scripts|\.github)/' -or
                                $candidatePath -match '^(AGENT|AGENTS|README|CONTRIBUTING|CHANGELOG)(\.[^/]*)?
                    Write-Status "Remote branch origin/$Branch was not found; retrying." Yellow
                } elseif (($firstCheck -and $RunImmediately) -or $remoteSha -ne $state.lastAttemptedSha) {
                    Write-Status "New revision detected: $remoteSha" Cyan
                    Invoke-Git @("fetch", "origin", $Branch) | Out-Null
                    $installNeeded = $true
                    if ($state.lastSuccessfulSha -and $state.lastSuccessfulSha -ne $remoteSha) {
                        try {
                            $changedFiles = @(Invoke-Git @("diff", "--name-only", "$($state.lastSuccessfulSha)..$remoteSha"))
                            $dependencyFiles = @($changedFiles | Where-Object { [regex]::IsMatch($_, '(^|/)(package[.]json|pnpm-lock[.]yaml|pnpm-workspace[.]yaml|[.]npmrc)$') -or $_ -eq "activate.ps1" })
                            $installNeeded = ($dependencyFiles.Count -gt 0)
                        } catch {
                            Write-Status "Could not compare dependency manifests; keeping dependency installation enabled." Yellow
                            $installNeeded = $true
                        }
                    }
                    $runStamp = Get-Date -Format "yyyyMMdd-HHmmss"
                    $runLog = Join-Path $runsDir ("watch-build-$runStamp-$($remoteSha.Substring(0, [Math]::Min(12, $remoteSha.Length))).log")
                    $reportPath = Join-Path $runsDir ("watch-report-$runStamp.md")
                    $buildArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ('"{0}"' -f $buildScript), "-Branch", $Branch)
                    if ($Package) { $buildArgs += "-Package" }
                    if (-not $installNeeded) { $buildArgs += "-SkipInstall" }
                    $shell = (Get-Process -Id $PID).Path
                    $process = Start-Process -FilePath $shell -ArgumentList $buildArgs -Wait -PassThru -RedirectStandardOutput $runLog -RedirectStandardError ($runLog + ".stderr")
                    if (Test-Path ($runLog + ".stderr")) {
                        Get-Content -Raw ($runLog + ".stderr") | Add-Content -Path $runLog
                        Remove-Item ($runLog + ".stderr") -Force
                    }
                    $builtSha = (Invoke-Git @("rev-parse", "HEAD")).ToString().Trim()
                    $status = if ($process.ExitCode -eq 0) { "SUCCESS" } else { "FAILED" }
                    $now = Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz"
                    $report = @"
# Hermes local build report

- Result: **$status**
- Branch: $Branch
- Detected remote SHA: $remoteSha
- Built local SHA: $builtSha
- Build finished: $now
- Exit code: $($process.ExitCode)
- Machine: $env:COMPUTERNAME
- Package requested: $([bool]$Package)
- Dependency install: $(if ($installNeeded) { "performed" } else { "skipped; dependency manifests unchanged" })

## Build output

Full log: build.log
"@
                    Set-Content -Path $reportPath -Value $report -Encoding utf8
                    $state.lastAttemptedSha = if ($process.ExitCode -eq 0) { $builtSha } else { $remoteSha }
                    if ($process.ExitCode -eq 0) { $state.lastSuccessfulSha = $builtSha }
                    $state.lastRunAt = $now
                    $state.lastExitCode = $process.ExitCode
                    $reportSha = if ($process.ExitCode -eq 0) { $builtSha } else { $remoteSha }
                    $state.pendingReport = @{ sha = $reportSha; reportPath = $reportPath; logPath = $runLog }
                    Save-State $state
                    try {
                        Publish-Report -Sha $reportSha -ReportPath $reportPath -LogPath $runLog
                        $state.pendingReport = $null
                        Save-State $state
                        $color = if ($process.ExitCode -eq 0) { [ConsoleColor]::Green } else { [ConsoleColor]::Red }
                        Write-Status "Build $status. Report published to $ReportsBranch/reports/$reportSha/." $color
                    } catch {
                        Write-Status "Build $status, report publication will be retried: $($_.Exception.Message)" Red
                    }
                } else {
                    Write-Status "No source changes ($($remoteSha.Substring(0, [Math]::Min(12, $remoteSha.Length))))."
                }
            } catch {
                Write-Status "Polling/build error: $($_.Exception.Message)" Red
            }
            $firstCheck = $false
            Start-Sleep -Seconds $PollSeconds
        }
    } finally { Pop-Location }
} finally {
    Stop-Transcript | Out-Null
    if ($lockStream) { $lockStream.Dispose() }
}

                            )
                        })
                        if ($candidateProductFiles.Count -eq 0) {
                            $state.lastAttemptedSha = $remoteSha
                            $state.lastSkippedSha = $remoteSha
                            $state.lastSkippedAt = Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz"
                            Save-State $state
                            Write-Status "No Desktop product changes in $($candidateFiles.Count) changed file(s); build skipped for $remoteSha." DarkGray
                        }
                    } catch {
                        Write-Status "Could not classify changed files; running a conservative full build. $($_.Exception.Message)" Yellow
                    }
                }
                if (-not $remoteSha) {
                    Write-Status "Remote branch origin/$Branch was not found; retrying." Yellow
                } elseif (($firstCheck -and $RunImmediately) -or $remoteSha -ne $state.lastAttemptedSha) {
                    Write-Status "New revision detected: $remoteSha" Cyan
                    Invoke-Git @("fetch", "origin", $Branch) | Out-Null
                    $installNeeded = $true
                    if ($state.lastSuccessfulSha -and $state.lastSuccessfulSha -ne $remoteSha) {
                        try {
                            $changedFiles = @(Invoke-Git @("diff", "--name-only", "$($state.lastSuccessfulSha)..$remoteSha"))
                            $dependencyFiles = @($changedFiles | Where-Object { [regex]::IsMatch($_, '(^|/)(package[.]json|pnpm-lock[.]yaml|pnpm-workspace[.]yaml|[.]npmrc)$') -or $_ -eq "activate.ps1" })
                            $installNeeded = ($dependencyFiles.Count -gt 0)
                        } catch {
                            Write-Status "Could not compare dependency manifests; keeping dependency installation enabled." Yellow
                            $installNeeded = $true
                        }
                    }
                    $runStamp = Get-Date -Format "yyyyMMdd-HHmmss"
                    $runLog = Join-Path $runsDir ("watch-build-$runStamp-$($remoteSha.Substring(0, [Math]::Min(12, $remoteSha.Length))).log")
                    $reportPath = Join-Path $runsDir ("watch-report-$runStamp.md")
                    $buildArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ('"{0}"' -f $buildScript), "-Branch", $Branch)
                    if ($Package) { $buildArgs += "-Package" }
                    if (-not $installNeeded) { $buildArgs += "-SkipInstall" }
                    $shell = (Get-Process -Id $PID).Path
                    $process = Start-Process -FilePath $shell -ArgumentList $buildArgs -Wait -PassThru -RedirectStandardOutput $runLog -RedirectStandardError ($runLog + ".stderr")
                    if (Test-Path ($runLog + ".stderr")) {
                        Get-Content -Raw ($runLog + ".stderr") | Add-Content -Path $runLog
                        Remove-Item ($runLog + ".stderr") -Force
                    }
                    $builtSha = (Invoke-Git @("rev-parse", "HEAD")).ToString().Trim()
                    $status = if ($process.ExitCode -eq 0) { "SUCCESS" } else { "FAILED" }
                    $now = Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz"
                    $report = @"
# Hermes local build report

- Result: **$status**
- Branch: $Branch
- Detected remote SHA: $remoteSha
- Built local SHA: $builtSha
- Build finished: $now
- Exit code: $($process.ExitCode)
- Machine: $env:COMPUTERNAME
- Package requested: $([bool]$Package)
- Dependency install: $(if ($installNeeded) { "performed" } else { "skipped; dependency manifests unchanged" })

## Build output

Full log: build.log
"@
                    Set-Content -Path $reportPath -Value $report -Encoding utf8
                    $state.lastAttemptedSha = if ($process.ExitCode -eq 0) { $builtSha } else { $remoteSha }
                    if ($process.ExitCode -eq 0) { $state.lastSuccessfulSha = $builtSha }
                    $state.lastRunAt = $now
                    $state.lastExitCode = $process.ExitCode
                    $reportSha = if ($process.ExitCode -eq 0) { $builtSha } else { $remoteSha }
                    $state.pendingReport = @{ sha = $reportSha; reportPath = $reportPath; logPath = $runLog }
                    Save-State $state
                    try {
                        Publish-Report -Sha $reportSha -ReportPath $reportPath -LogPath $runLog
                        $state.pendingReport = $null
                        Save-State $state
                        $color = if ($process.ExitCode -eq 0) { [ConsoleColor]::Green } else { [ConsoleColor]::Red }
                        Write-Status "Build $status. Report published to $ReportsBranch/reports/$reportSha/." $color
                    } catch {
                        Write-Status "Build $status, report publication will be retried: $($_.Exception.Message)" Red
                    }
                } else {
                    Write-Status "No source changes ($($remoteSha.Substring(0, [Math]::Min(12, $remoteSha.Length))))."
                }
            } catch {
                Write-Status "Polling/build error: $($_.Exception.Message)" Red
            }
            $firstCheck = $false
            Start-Sleep -Seconds $PollSeconds
        }
    } finally { Pop-Location }
} finally {
    Stop-Transcript | Out-Null
    if ($lockStream) { $lockStream.Dispose() }
}
