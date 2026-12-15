param(
    [string]$RepoPath = "",
    [int]$DebounceSeconds = 10,
    [int]$SyncCheckSeconds = 30
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($RepoPath)) {
    # Script lives in <RepoPath>\.auto-sync\auto-sync.ps1
    $RepoPath = Split-Path $PSScriptRoot -Parent
}
$RepoPath = (Resolve-Path $RepoPath).Path

$SyncDir = Join-Path $RepoPath ".git\auto-sync"
$LogFile = Join-Path $SyncDir "auto-sync.log"
$GitExe = "C:\Program Files\Git\cmd\git.exe"
if (-not (Test-Path $GitExe)) {
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) {
        $GitExe = $cmd.Source
    } else {
        throw "git.exe was not found."
    }
}

New-Item -ItemType Directory -Force -Path $SyncDir | Out-Null

function Write-Log {
    param([string]$Message)
    try {
        if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 1048576)) {
            $tail = Get-Content -Path $LogFile -Tail 200 -ErrorAction SilentlyContinue
            Set-Content -Path $LogFile -Value $tail -Encoding UTF8
        }
        $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        Add-Content -Path $LogFile -Value "[$ts] $Message" -Encoding UTF8
    } catch {
        # Best-effort logging
    }
}

$script:LastErrorKey = $null

function Write-ErrorOnce {
    param([string]$Key, [string]$Message)
    if ($script:LastErrorKey -ne $Key) {
        $script:LastErrorKey = $Key
        Write-Log $Message
    }
}

function Clear-ErrorState {
    if ($script:LastErrorKey) {
        Write-Log "Sync recovered."
        $script:LastErrorKey = $null
    }
}

# Single-instance mutex so duplicate watchers cannot run concurrently
$sha = [System.Security.Cryptography.SHA256]::Create()
$hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($RepoPath.ToLowerInvariant()))
$sha.Dispose()
$repoHash = ([BitConverter]::ToString($hashBytes) -replace "-", "").Substring(0, 12)
$mutexName = "Local\AquaTrackAutoSync_$repoHash"

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Write-Log "Another auto-sync instance is already running for '$RepoPath'. Exiting."
    $mutex.Dispose()
    exit 0
}

$env:GIT_TERMINAL_PROMPT = "0"

function Invoke-Git {
    param([string[]]$GitArgs)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $GitExe
    $psi.WorkingDirectory = $RepoPath
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $escapedArgs = foreach ($arg in $GitArgs) {
        if ($arg -match '[\s"]') {
            '"' + ($arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
        } else {
            $arg
        }
    }
    $psi.Arguments = ($escapedArgs -join " ")

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()
    [System.Threading.Tasks.Task]::WaitAll(@($stdoutTask, $stderrTask))

    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdoutTask.Result.Trim()
        StdErr   = $stderrTask.Result.Trim()
    }
}

function Test-GitBusy {
    $gitDir = Join-Path $RepoPath ".git"
    $markers = @(
        "index.lock",
        "MERGE_HEAD",
        "REBASE_HEAD",
        "rebase-merge",
        "rebase-apply",
        "CHERRY_PICK_HEAD",
        "BISECT_LOG"
    )
    foreach ($marker in $markers) {
        if (Test-Path (Join-Path $gitDir $marker)) {
            return $true
        }
    }
    return $false
}

function Test-IgnoredEventPath {
    param([string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath)) {
        return $true
    }
    return ($RelativePath -match '^(?:\.git(?:$|\\|/))')
}

function Sync-Repo {
    if (-not (Test-Path (Join-Path $RepoPath ".git"))) {
        Write-ErrorOnce "missing-git" "Repository not found at '$RepoPath'; skipping."
        return
    }
    if (Test-GitBusy) {
        Write-Log "Git operation in progress (lock/merge/rebase detected); skipping cycle."
        return
    }

    $branchRes = Invoke-Git @("rev-parse", "--abbrev-ref", "HEAD")
    if ($branchRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($branchRes.StdOut) -or $branchRes.StdOut -eq "HEAD") {
        Write-ErrorOnce "detached" "Detached HEAD or branch check failed ($($branchRes.StdErr)); skipping."
        return
    }
    $branch = $branchRes.StdOut

    # 1. Stage and commit local changes first so incoming pulls never overwrite unsaved work
    $statusRes = Invoke-Git @("status", "--porcelain")
    if ($statusRes.ExitCode -ne 0) {
        Write-ErrorOnce "status:$($statusRes.StdErr)" "git status failed: $($statusRes.StdErr)"
        return
    }

    if (-not [string]::IsNullOrWhiteSpace($statusRes.StdOut)) {
        $addRes = Invoke-Git @("add", "-A")
        if ($addRes.ExitCode -ne 0) {
            Write-ErrorOnce "add:$($addRes.StdErr)" "git add failed: $($addRes.StdErr)"
            return
        }

        $diffRes = Invoke-Git @("diff", "--cached", "--quiet")
        if ($diffRes.ExitCode -eq 1) {
            $changedLines = @($statusRes.StdOut -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
            $count = $changedLines.Count
            $device = $env:COMPUTERNAME
            $msg = "Auto-sync ($device): $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) ($count file(s))"
            $commitRes = Invoke-Git @("commit", "-m", $msg)
            if ($commitRes.ExitCode -ne 0) {
                Write-ErrorOnce "commit:$($commitRes.StdErr)" "git commit failed: $($commitRes.StdErr) $($commitRes.StdOut)"
                return
            }
            Write-Log "Committed: $msg"
        }
    }

    # 2. Fetch remote changes and rebase local commits on top if remote is ahead
    $remoteCheck = Invoke-Git @("remote", "get-url", "origin")
    if ($remoteCheck.ExitCode -ne 0) {
        Write-ErrorOnce "no-origin" "No 'origin' remote configured; skipping remote sync."
        return
    }

    $fetchRes = Invoke-Git @("fetch", "origin", $branch)
    if ($fetchRes.ExitCode -ne 0) {
        Write-ErrorOnce "fetch:$($fetchRes.StdErr)" "git fetch failed (offline or auth issue; local commits kept): $($fetchRes.StdErr)"
        return
    }

    $remoteRef = "refs/remotes/origin/$branch"
    $remoteExists = (Invoke-Git @("rev-parse", "--verify", $remoteRef)).ExitCode -eq 0

    if ($remoteExists) {
        $remoteAheadRes = Invoke-Git @("rev-list", "--count", "HEAD..origin/$branch")
        $remoteAhead = 0
        if ($remoteAheadRes.ExitCode -eq 0 -and [int]::TryParse($remoteAheadRes.StdOut, [ref]$remoteAhead) -and $remoteAhead -gt 0) {
            $cleanCheck = Invoke-Git @("status", "--porcelain")
            if (-not [string]::IsNullOrWhiteSpace($cleanCheck.StdOut)) {
                # New edit arrived during fetch; commit it next cycle before rebasing
                return
            }

            $pullRes = Invoke-Git @("pull", "--rebase", "origin", $branch)
            if ($pullRes.ExitCode -eq 0) {
                Write-Log "Pulled $remoteAhead commit(s) from origin/$branch."
            } else {
                $null = Invoke-Git @("rebase", "--abort")
                $headHash = (Invoke-Git @("rev-parse", "--short", "HEAD")).StdOut
                $remoteHash = (Invoke-Git @("rev-parse", "--short", "origin/$branch")).StdOut
                Write-ErrorOnce "conflict:${headHash}:${remoteHash}" "CONFLICT: Local ($headHash) and origin/$branch ($remoteHash) modified the same lines. Rebase aborted safely; run 'git pull --rebase origin $branch' to resolve."
                return
            }
        }
    }

    # 3. Push any local unpushed commits to GitHub
    $localAhead = 0
    if ($remoteExists) {
        $localAheadRes = Invoke-Git @("rev-list", "--count", "origin/$branch..HEAD")
        if ($localAheadRes.ExitCode -eq 0) {
            $null = [int]::TryParse($localAheadRes.StdOut, [ref]$localAhead)
        }
    } else {
        $localAhead = 1
    }

    if ($localAhead -gt 0) {
        $pushRes = Invoke-Git @("push", "-u", "origin", $branch)
        if ($pushRes.ExitCode -eq 0) {
            Clear-ErrorState
            Write-Log "Pushed $localAhead commit(s) to origin/$branch."
        } else {
            Write-ErrorOnce "push:$($pushRes.StdErr)" "git push failed (will retry automatically): $($pushRes.StdErr) $($pushRes.StdOut)"
        }
    } else {
        Clear-ErrorState
    }
}

$watcher = $null
$sourceIdPrefix = "AquaFS_$repoHash"

try {
    Write-Log "Two-way auto-sync watcher started for '$RepoPath' (debounce=${DebounceSeconds}s, check=${SyncCheckSeconds}s)."

    try { Sync-Repo } catch { Write-Log "Initial sync error: $($_.Exception.Message)" }

    $watcher = New-Object System.IO.FileSystemWatcher
    $watcher.Path = $RepoPath
    $watcher.IncludeSubdirectories = $true
    $watcher.InternalBufferSize = 65536
    $watcher.NotifyFilter = [System.IO.NotifyFilters]::FileName `
        -bor [System.IO.NotifyFilters]::DirectoryName `
        -bor [System.IO.NotifyFilters]::LastWrite `
        -bor [System.IO.NotifyFilters]::Size

    foreach ($evt in @("Changed", "Created", "Deleted", "Renamed")) {
        $null = Register-ObjectEvent -InputObject $watcher -EventName $evt -SourceIdentifier "${sourceIdPrefix}_${evt}"
    }
    $watcher.EnableRaisingEvents = $true

    $pendingChange = $false
    $lastChangeUtc = [datetime]::MinValue
    $lastSyncCheckUtc = [datetime]::UtcNow

    while ($true) {
        $null = Wait-Event -Timeout 1

        $events = Get-Event -ErrorAction SilentlyContinue | Where-Object { $_.SourceIdentifier -like "${sourceIdPrefix}_*" }
        if ($events) {
            foreach ($ev in $events) {
                $relPath = $null
                if ($ev.SourceEventArgs -and ($ev.SourceEventArgs.PSObject.Properties.Match("Name").Count -gt 0)) {
                    $relPath = $ev.SourceEventArgs.Name
                }
                if (-not (Test-IgnoredEventPath $relPath)) {
                    $pendingChange = $true
                    $lastChangeUtc = [datetime]::UtcNow
                }
                Remove-Event -EventIdentifier $ev.EventIdentifier -ErrorAction SilentlyContinue
            }
        }

        $nowUtc = [datetime]::UtcNow
        if ($pendingChange -and (($nowUtc - $lastChangeUtc).TotalSeconds -ge $DebounceSeconds)) {
            $pendingChange = $false
            try { Sync-Repo } catch { Write-Log "Sync error: $($_.Exception.Message)" }
            $lastSyncCheckUtc = [datetime]::UtcNow
        } elseif ((-not $pendingChange) -and (($nowUtc - $lastSyncCheckUtc).TotalSeconds -ge $SyncCheckSeconds)) {
            try { Sync-Repo } catch { Write-Log "Periodic sync error: $($_.Exception.Message)" }
            $lastSyncCheckUtc = [datetime]::UtcNow
        }
    }
} finally {
    if ($watcher) {
        $watcher.EnableRaisingEvents = $false
        $watcher.Dispose()
    }
    Get-EventSubscriber -ErrorAction SilentlyContinue | Where-Object { $_.SourceIdentifier -like "${sourceIdPrefix}_*" } | Unregister-Event -Force -ErrorAction SilentlyContinue
    Get-Event -ErrorAction SilentlyContinue | Where-Object { $_.SourceIdentifier -like "${sourceIdPrefix}_*" } | Remove-Event -ErrorAction SilentlyContinue
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
    Write-Log "Auto-sync watcher stopped."
}
