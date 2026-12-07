<#
.SYNOPSIS
    Conflict-safe parity sync and Access DB "Sure Backup" for VS-GGS-MOB01.
.EXAMPLE
    .\Sync-VertexMob.ps1
.EXAMPLE
    .\Sync-VertexMob.ps1 -RestartServer
#>
[CmdletBinding()]
param(
    [string]$RepoPath = "V:\Development\VertexSystems_Web",
    [string]$SureBackupDir = "V:\Development\Backups\MOB01_Access_SureBackup",
    [string]$Branch = "main",
    [int]$RetentionCount = 10,
    [switch]$RestartServer
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $RepoPath)) {
    throw "Repository path not found: $RepoPath"
}

Set-Location -LiteralPath $RepoPath
$nodeName  = $env:COMPUTERNAME
$timestamp = Get-Date -Format "yyyyMMdd_HHmm"
Write-Host "=== VERTEX MOBILE PARITY SYNC [$nodeName] @ $timestamp ===" -ForegroundColor Cyan

# 1. Pre-Sync Access DB "Sure Backup" (protects standalone field database)
$accdbFiles = Get-ChildItem -Path $RepoPath -Filter "*.accdb" -Recurse -Depth 2 -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notmatch "\\Backups\\" }

if ($accdbFiles) {
    New-Item -ItemType Directory -Path $SureBackupDir -Force | Out-Null
    foreach ($db in $accdbFiles) {
        $bakName = "$($db.BaseName)_${nodeName}_$timestamp$($db.Extension)"
        $bakDest = Join-Path -Path $SureBackupDir -ChildPath $bakName
        Copy-Item -LiteralPath $db.FullName -Destination $bakDest -Force
        Write-Host "[SURE-BACKUP] Saved standalone DB snapshot: $bakDest" -ForegroundColor Green

        # Prune older snapshots beyond RetentionCount
        Get-ChildItem -Path $SureBackupDir -Filter "$($db.BaseName)_${nodeName}_*$($db.Extension)" |
            Sort-Object LastWriteTime -Descending |
            Select-Object -Skip $RetentionCount |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "[SURE-BACKUP] No .accdb file detected under $RepoPath (skipped)." -ForegroundColor DarkGray
}

# 2. Check for Uncommitted Local Changes & Stash Safely
$dirtyFiles = git status --porcelain
$didStash = $false
if (-not [string]::IsNullOrWhiteSpace(($dirtyFiles -join ""))) {
    Write-Host "[GIT] Uncommitted local changes detected. Stashing safely before pull..." -ForegroundColor Yellow
    git stash push -u -m "MOB01_AutoStash_$timestamp" | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $didStash = $true
        Write-Host "[GIT] Local changes preserved in stash: MOB01_AutoStash_$timestamp" -ForegroundColor Yellow
    } else {
        throw "Failed to stash local changes. Aborting pull to protect working tree."
    }
}

# 3. Fetch & Fast-Forward / Rebase Pull from origin/main
Write-Host "[GIT] Fetching origin/$Branch..." -ForegroundColor Cyan
git fetch origin $Branch
if ($LASTEXITCODE -ne 0) {
    throw "git fetch failed. Check network connectivity."
}

git pull --ff-only origin $Branch
if ($LASTEXITCODE -ne 0) {
    Write-Warning "Fast-forward pull was not possible (divergent local commits). Attempting rebase..."
    git pull --rebase origin $Branch
    if ($LASTEXITCODE -ne 0) {
        throw "Merge/rebase conflict detected! Resolve conflicts manually, then run 'git rebase --continue'."
    }
}
Write-Host "[GIT] Repository synced to origin/$Branch." -ForegroundColor Green

# 4. Restore Stashed Local Edits (if any) with Conflict Alert
if ($didStash) {
    Write-Host "[GIT] Restoring stashed local changes..." -ForegroundColor Cyan
    git stash pop
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "CONFLICT during 'git stash pop'! Your local edits are still safe in 'git stash list'."
        Write-Warning "Inspect conflicts with 'git status', resolve markers, and keep local secrets intact."
    } else {
        Write-Host "[GIT] Stashed local changes restored cleanly." -ForegroundColor Green
    }
}

# 5. Optional Waitress / Flask Process Restart
if ($RestartServer) {
    Write-Host "[SERVER] Restarting VertexSystems_Web listener..." -ForegroundColor Cyan
    $procs = Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
        Where-Object { $_.CommandLine -match "app\.py|waitress" }
    foreach ($p in $procs) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "[SERVER] Stopped old Python PID $($p.ProcessId)" -ForegroundColor Yellow
    }
    Start-Process -FilePath "python" -ArgumentList "app.py" -WorkingDirectory $RepoPath
    Write-Host "[SERVER] Started fresh instance from $RepoPath\app.py" -ForegroundColor Green
}

Write-Host "=== SYNC COMPLETE [$nodeName] ===" -ForegroundColor Cyan
