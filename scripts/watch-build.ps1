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
function Write-NewBuildLogLines {
    param([string]$Path, [ref]$LastLine)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    try {
        # ReadAllLines closes its file handle before returning. The watcher therefore
        # never holds the child's append-only live log open between polling intervals.
        $lines = [System.IO.File]::ReadAllLines($Path)
        while ($LastLine.Value -lt $lines.Length) {
            Write-Host $lines[$LastLine.Value]
            $LastLine.Value++
        }
    } catch [System.IO.IOException] {
        # The child may be appending at this instant; retry on the next poll.
    }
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
    $merged = @{}
    if (Test-Path -LiteralPath $statePath) {
        try {
            $latest = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            foreach ($property in $latest.PSObject.Properties) { $merged[$property.Name] = $property.Value }
        } catch { throw "Cannot merge watcher state '$statePath': $($_.Exception.Message)" }
    }
    foreach ($key in $State.Keys) { $merged[$key] = $State[$key] }
    $temporary = "$statePath.$PID.tmp"
    $merged | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination $statePath -Force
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
function Verify-RemoteReport {
    param([string]$Sha, [switch]$IncludeErrorLog)
    $reportFiles = @(
        "reports/$Sha/build-report.md",
        "reports/$Sha/build.log"
    )
    if ($IncludeErrorLog) { $reportFiles += "reports/$Sha/build-errors.log" }
    # Fetch the branch again after push (or when the report already existed).
    # A successful local git push is not treated as proof that GitHub has the files.
    Invoke-Git @("fetch", "--no-tags", "origin", $ReportsBranch)
    foreach ($relativePath in $reportFiles) {
        $localBlob = (Invoke-Git @("rev-parse", "HEAD:$relativePath")).ToString().Trim()
        $remoteBlob = (Invoke-Git @("rev-parse", "FETCH_HEAD:$relativePath")).ToString().Trim()
        if (-not $localBlob -or -not $remoteBlob -or $localBlob -ne $remoteBlob) {
            throw "GitHub verification failed for '$relativePath' on branch '$ReportsBranch'."
        }
    }
    return $true
}
function Publish-Report {
    param([string]$Sha, [string]$ReportPath, [string]$LogPath, [string]$ErrorLogPath = "")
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
        if (-not (Test-Path -LiteralPath $LogPath -PathType Leaf)) {
            $logDirectory = Split-Path -Parent $LogPath
            if ($logDirectory -and -not (Test-Path -LiteralPath $logDirectory)) {
                New-Item -ItemType Directory -Force -Path $logDirectory | Out-Null
            }
            Set-Content -LiteralPath $LogPath -Value @(
                "The child PowerShell process exited before creating the live build log.",
                "The watcher generated this diagnostic placeholder so the failure report can still be published.",
                "See build-errors.log for the captured startup or parser errors."
            ) -Encoding UTF8
        }
        Copy-Item -Force $LogPath (Join-Path $destination "build.log")
        $reportArtifacts = @("reports/$Sha/build-report.md", "reports/$Sha/build.log")
        if ($ErrorLogPath -and (Test-Path -LiteralPath $ErrorLogPath)) {
            Copy-Item -Force $ErrorLogPath (Join-Path $destination "build-errors.log")
            $reportArtifacts += "reports/$Sha/build-errors.log"
        }
        Invoke-Git (@("add") + $reportArtifacts) | Out-Null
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
        # Verify both report artifacts against the fetched GitHub branch before
        # allowing the caller to clear pendingReport or announce publication.
        Verify-RemoteReport -Sha $Sha -IncludeErrorLog:([bool]($ErrorLogPath -and (Test-Path -LiteralPath $ErrorLogPath))) | Out-Null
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
                        Publish-Report -Sha $state.pendingReport.sha -ReportPath $state.pendingReport.reportPath -LogPath $state.pendingReport.logPath -ErrorLogPath $state.pendingReport.errorLogPath
                        Write-Status "Previously pending report published and verified on GitHub for $($state.pendingReport.sha)." Green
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
                # Compare with lastAttemptedSha so failed product builds are not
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
                                $candidatePath -match '^(AGENT|AGENTS|README|CONTRIBUTING|CHANGELOG)'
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
                    $errorLog = [System.IO.Path]::ChangeExtension($runLog, ".errors.log")
                    if (-not (Test-Path -LiteralPath $errorLog)) { New-Item -ItemType File -Path $errorLog | Out-Null }
                    Set-Content -LiteralPath $runLog -Value ("[{0}] Watcher starting local-build.ps1 for {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $remoteSha) -Encoding UTF8
                    $reportPath = Join-Path $runsDir ("watch-report-$runStamp.md")
                    $statusPath = Join-Path $stateDir "current-build.json"
                    $stdoutPath = $runLog + ".stdout"
                    $stderrPath = $runLog + ".powershell.stderr"
                    $initialStatus = [ordered]@{
                        branch = $Branch
                        commitSha = $remoteSha
                        stage = "Starting"
                        status = "RUNNING"
                        detail = "Watcher launched local-build.ps1"
                        updatedAt = (Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz")
                        logPath = $runLog
                        errorLogPath = $errorLog
                        stages = @()
                    }
                    $initialStatus | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $statusPath -Encoding UTF8
                    $buildArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ('"{0}"' -f $buildScript), "-Branch", $Branch, "-StatusPath", ('"{0}"' -f $statusPath), "-LiveLogPath", ('"{0}"' -f $runLog), "-ErrorLogPath", ('"{0}"' -f $errorLog), "-WatchStatePath", ('"{0}"' -f $statePath))
                    if ($Package) { $buildArgs += "-Package" }
                    if (-not $installNeeded) { $buildArgs += "-SkipInstall" }
                    $shell = (Get-Process -Id $PID).Path
                    $process = Start-Process -FilePath $shell -ArgumentList $buildArgs -PassThru -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
                    # Tail the child's live log while monitoring its exit status. The
                    # build process appends each output line as it arrives, so neither
                    # the UI nor the report waits for process completion to see output.
                    $lastReadLine = 0
                    try {
                        while ($true) {
                            $process.Refresh()
                            Write-NewBuildLogLines -Path $runLog -LastLine ([ref]$lastReadLine)
                            if ($process.HasExited) { break }
                            Start-Sleep -Milliseconds 500
                        }
                        $process.WaitForExit()
                        $process.Refresh()
                        $childExitCode = [int]$process.ExitCode
                        Write-NewBuildLogLines -Path $runLog -LastLine ([ref]$lastReadLine)
                    } finally {
                        # No file handle remains open between polling intervals.
                    }
                    # Append only the child PowerShell error stream to the separate
                    # errors file; native stderr is already redirected there live.
                    if (Test-Path -LiteralPath $stderrPath) {
                        $capturedErrors = @(Get-Content -LiteralPath $stderrPath)
                        if ($capturedErrors.Count -gt 0) {
                            Add-Content -LiteralPath $errorLog -Value $capturedErrors -Encoding UTF8
                        }
                        Remove-Item -LiteralPath $stderrPath -Force
                    }
                    if (Test-Path -LiteralPath $stdoutPath) {
                        Remove-Item -LiteralPath $stdoutPath -Force
                    }
                    $builtSha = (Invoke-Git @("rev-parse", "HEAD")).ToString().Trim()
                    $now = Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz"
                    $buildSnapshot = $null
                    if (Test-Path -LiteralPath $statusPath) {
                        $buildSnapshot = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
                    }
                    if (-not $buildSnapshot -or -not $buildSnapshot.stages -or $buildSnapshot.stage -eq "Starting") {
                        $startupFailure = "Child PowerShell exited before local-build.ps1 initialized its build stages (exit code $childExitCode)."
                        Add-Content -LiteralPath $errorLog -Value $startupFailure -Encoding UTF8
                        Add-Content -LiteralPath $runLog -Value ("[{0}] {1}" -f $now, $startupFailure) -Encoding UTF8
                    }
                    $failedStages = @()
                    if ($buildSnapshot -and $buildSnapshot.stages) {
                        $failedStages = @($buildSnapshot.stages | Where-Object { $_.status -ne "SUCCESS" })
                    }
                    $buildSucceeded = (
                        $childExitCode -eq 0 -and
                        $buildSnapshot -and
                        $buildSnapshot.status -eq "SUCCESS" -and
                        $buildSnapshot.stage -eq "Completed" -and
                        $null -eq $buildSnapshot.currentStage -and
                        $failedStages.Count -eq 0
                    )
                    if ($childExitCode -eq 0 -and -not $buildSucceeded) {
                        $statusMismatch = "Child PowerShell exited with code 0, but its final build status was not a completed SUCCESS (status='$($buildSnapshot.status)', stage='$($buildSnapshot.stage)')."
                        Add-Content -LiteralPath $errorLog -Value $statusMismatch -Encoding UTF8
                        Add-Content -LiteralPath $runLog -Value ("[{0}] {1}" -f $now, $statusMismatch) -Encoding UTF8
                    }
                    $reportedExitCode = if ($buildSucceeded) { 0 } elseif ($childExitCode -ne 0) { $childExitCode } else { 1 }
                    $status = if ($buildSucceeded) { "SUCCESS" } else { "FAILED" }
                    $stageRows = @()
                    if ($buildSnapshot -and $buildSnapshot.stages) {
                        foreach ($stage in $buildSnapshot.stages) {
                            $duration = if ($null -ne $stage.durationSeconds) { "{0:N2}s" -f [double]$stage.durationSeconds } else { "in progress" }
                            $stageRows += "| $($stage.name) | $duration | $($stage.status) |"
                        }
                    }
                    $stageTable = if ($stageRows.Count -gt 0) {
                        "| Stage | Duration | Result |" + [Environment]::NewLine + "|---|---:|---|" + [Environment]::NewLine + ($stageRows -join [Environment]::NewLine)
                    } else { "_No stage timing data was recorded._" }
                    $totalDuration = if ($buildSnapshot -and $buildSnapshot.startedAt) {
                        $startTime = [datetime]::Parse($buildSnapshot.startedAt)
                        "{0:N2}s" -f ((Get-Date) - $startTime).TotalSeconds
                    } else { "unknown" }
                    $report = @"
# Hermes local build report

- Result: **$status**
- Branch: $Branch
- Detected remote SHA: $remoteSha
- Built local SHA: $builtSha
- Build finished: $now
- Total duration: $totalDuration
- Exit code: $($reportedExitCode)
- Machine: $env:COMPUTERNAME
- Package requested: $([bool]$Package)
- Dependency install: $(if ($installNeeded) { "performed" } else { "skipped; dependency manifests unchanged" })

## Stage durations

$stageTable

## Build output

- [Full build log](build.log)
- [Errors only](build-errors.log)
"@
                    Set-Content -Path $reportPath -Value $report -Encoding utf8
                    $finalStatus = [ordered]@{
                        branch = $Branch
                        commitSha = $builtSha
                        stage = if ($buildSucceeded) { "Completed" } else { "Failed" }
                        status = if ($buildSucceeded) { "SUCCESS" } else { "FAILED" }
                        detail = "Build process exited with code $($childExitCode); validated result: $status (reported exit code $reportedExitCode)"
                        updatedAt = $now
                        logPath = $runLog
                        errorLogPath = $errorLog
                        stages = if ($buildSnapshot) { @($buildSnapshot.stages) } else { @() }
                        reportPath = $reportPath
                    }
                    $finalStatus | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $statusPath -Encoding UTF8
                    $state.lastAttemptedSha = if ($buildSucceeded) { $builtSha } else { $remoteSha }
                    if ($buildSucceeded) { $state.lastSuccessfulSha = $builtSha }
                    $state.lastRunAt = $now
                    $state.lastExitCode = $reportedExitCode
                    $reportSha = if ($buildSucceeded) { $builtSha } else { $remoteSha }
                    $state.pendingReport = @{ sha = $reportSha; reportPath = $reportPath; logPath = $runLog; errorLogPath = $errorLog }
                    Save-State $state
                    try {
                        Publish-Report -Sha $reportSha -ReportPath $reportPath -LogPath $runLog -ErrorLogPath $errorLog
                        $state.pendingReport = $null
                        Save-State $state
                        $color = if ($buildSucceeded) { [ConsoleColor]::Green } else { [ConsoleColor]::Red }
                        Write-Status "Build $status. Report verified on GitHub: $ReportsBranch/reports/$reportSha/." $color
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
