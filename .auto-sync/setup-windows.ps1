$ErrorActionPreference = "Stop"

$RepoPath = (Resolve-Path (Split-Path $PSScriptRoot -Parent)).Path
$WatcherScript = Join-Path $PSScriptRoot "auto-sync.ps1"
$TaskName = "AquaTrack-GitAutoSync"

Write-Host "=== Aqua-Track Two-Way Auto-Sync Setup ===" -ForegroundColor Cyan
Write-Host "Repository: $RepoPath"

if (-not (Test-Path (Join-Path $RepoPath ".git"))) {
    Write-Error "No .git folder found in '$RepoPath'. Clone the repository with 'git clone' first."
    exit 1
}

if (-not (Test-Path $WatcherScript)) {
    Write-Error "Watcher script not found at '$WatcherScript'."
    exit 1
}

$gitCmd = Get-Command git -ErrorAction SilentlyContinue
$gitExe = if ($gitCmd) { $gitCmd.Source } elseif (Test-Path "C:\Program Files\Git\cmd\git.exe") { "C:\Program Files\Git\cmd\git.exe" } else { $null }
if (-not $gitExe) {
    Write-Host "Git for Windows was not found. Install it first (for example: winget install Git.Git), then run this setup again." -ForegroundColor Red
    exit 1
}

Push-Location $RepoPath
try {
    $userName = (& $gitExe config user.name 2>$null)
    $userEmail = (& $gitExe config user.email 2>$null)

    if ([string]::IsNullOrWhiteSpace($userName)) {
        $userName = Read-Host "Enter your Git name (shown on commits)"
        if ([string]::IsNullOrWhiteSpace($userName)) {
            Write-Error "Git user.name is required."
            exit 1
        }
        & $gitExe config --global user.name $userName
    }

    if ([string]::IsNullOrWhiteSpace($userEmail)) {
        $userEmail = Read-Host "Enter your GitHub email address"
        if ([string]::IsNullOrWhiteSpace($userEmail)) {
            Write-Error "Git user.email is required."
            exit 1
        }
        & $gitExe config --global user.email $userEmail
    }

    Write-Host "Checking GitHub connection (sign in if prompted)..." -ForegroundColor Yellow
    & $gitExe ls-remote origin | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Could not reach GitHub remote 'origin'. Make sure you are signed in and have access to the repository."
        exit 1
    }
} finally {
    Pop-Location
}

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing -and $existing.State -eq "Running") {
    Stop-ScheduledTask -TaskName $TaskName
    Start-Sleep -Seconds 1
}

$userId = "$env:USERDOMAIN\$env:USERNAME"
$action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$WatcherScript`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -MultipleInstances IgnoreNew `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -StartWhenAvailable

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings `
    -Description "Two-way auto-sync between local aqua-track repository and GitHub." `
    -Force | Out-Null

Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 1

$task = Get-ScheduledTask -TaskName $TaskName
$logPath = Join-Path $RepoPath ".git\auto-sync\auto-sync.log"
Write-Host ""
Write-Host "Done! Task '$TaskName' is $($task.State)." -ForegroundColor Green
Write-Host "Changes save -> GitHub in ~10s, and remote changes pull every ~30s."
Write-Host "Log file: $logPath"
Write-Host ""
Write-Host "Important: Make sure your GitHub account has Collaborator (Write) access on the repo so pushes succeed." -ForegroundColor Cyan
