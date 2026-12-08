<#
.SYNOPSIS
    Timestamped ZIP + SQL Server Express (.bak) backup engine with dual-drive mirroring
    and tier-aware retention pruning for Vertex Systems / DATADIUM Inc.
.EXAMPLE
    .\Invoke-VertexBackup.ps1 -Tier "1_Daily"
.EXAMPLE
    .\Invoke-VertexBackup.ps1 -Tier "2_Weekly" -SqlDatabase "VertexSecOps"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("1_Daily", "2_Weekly", "3_Monthly", "4_CompleteWorkingProduct", "5_ReleasedVersions")]
    [string]$Tier,

    [string]$Source = "V:\Development\VertexSystems_Web",

    [string]$PrimaryDestination = "V:\Development\Backups\ZIP Folders\ZIP Backup Folders_DO NOT ERASE\Third_BackupFoldersFrom20261118",

    [string]$MirrorDestination = "D:\_VERTEX BACKUP\ZIP Folders\ZIP Backup Folders_DO NOT ERASE\Third_BackupFoldersFrom20261118",

    [string]$ProjectName = "VertexSystems_Web",

    [string]$SqlInstance = "localhost\SQLEXPRESS",

    [string]$SqlDatabase = "VertexSecOps",

    [switch]$WhatIfRun
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $Source)) {
    throw "Source path not found: $Source"
}

$retentionMap = @{
    "1_Daily"                  = 14
    "2_Weekly"                 = 8
    "3_Monthly"                = 12
    "4_CompleteWorkingProduct" = 0
    "5_ReleasedVersions"       = 0
}
$keepCount = $retentionMap[$Tier]

$timestamp  = Get-Date -Format "yyyyMMdd_HHmm"
$tierDir    = Join-Path -Path $PrimaryDestination -ChildPath $Tier
$logDir     = Join-Path -Path $PrimaryDestination -ChildPath "_Logs"
$zipName    = "${ProjectName}_$timestamp.zip"
$zipOutPath = Join-Path -Path $tierDir -ChildPath $zipName
$stageDir   = Join-Path -Path $env:TEMP -ChildPath "VertexStage_${Tier}_$timestamp"

if ($WhatIfRun) {
    $retLabel = if ($keepCount -gt 0) { "keep newest $keepCount" } else { "unlimited" }
    Write-Host "[DRY RUN] Would create $zipOutPath (with $SqlDatabase.bak), mirror to $MirrorDestination\$Tier, retention: $retLabel" -ForegroundColor Yellow
    return
}

New-Item -ItemType Directory -Path $tierDir  -Force | Out-Null
New-Item -ItemType Directory -Path $logDir   -Force | Out-Null
New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
$logFile = Join-Path -Path $logDir -ChildPath "${Tier}_${ProjectName}_$timestamp.log"

$excludeDirs  = @(".venv", "__pycache__", ".git", "node_modules", "Backups", "Third_BackupFoldersFrom20261118")
$excludeFiles = @("*.tmp", "*.log", "Thumbs.db")

$roboArgs = @(
    "`"$Source`"",
    "`"$stageDir`"",
    "/E", "/R:2", "/W:2", "/MT:8",
    "/NP", "/NDL",
    "/XD"
) + $excludeDirs + @("/XF") + $excludeFiles + @("/LOG+:`"$logFile`"")

Write-Host "[BACKUP] Staging $Tier -> $zipName" -ForegroundColor Cyan
$proc = Start-Process -FilePath "robocopy.exe" -ArgumentList $roboArgs -Wait -NoNewWindow -PassThru
if ($proc.ExitCode -ge 8) {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Robocopy staging failed (ExitCode: $($proc.ExitCode)). Check log: $logFile"
}

# Export live SQL Server Express database snapshot via C:\VertexSqlTemp (accessible to MSSQL$SQLEXPRESS)
if (-not [string]::IsNullOrWhiteSpace($SqlDatabase)) {
    $sqlTempDir = "C:\VertexSqlTemp"
    New-Item -ItemType Directory -Path $sqlTempDir -Force | Out-Null
    $bakFileName = "${SqlDatabase}_$timestamp.bak"
    $tempBakPath = Join-Path -Path $sqlTempDir -ChildPath $bakFileName
    $sqlQuery = "BACKUP DATABASE [$SqlDatabase] TO DISK = N'$tempBakPath' WITH INIT, NAME = N'$SqlDatabase-$Tier-$timestamp';"

    try {
        $sqlOut = & sqlcmd.exe -S $SqlInstance -E -C -b -Q $sqlQuery 2>&1
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tempBakPath)) {
            $sqlStageDir = Join-Path -Path $stageDir -ChildPath "_SQL_Backup"
            New-Item -ItemType Directory -Path $sqlStageDir -Force | Out-Null
            Move-Item -LiteralPath $tempBakPath -Destination (Join-Path -Path $sqlStageDir -ChildPath $bakFileName) -Force
            $bakMB = [math]::Round((Get-Item -LiteralPath (Join-Path -Path $sqlStageDir -ChildPath $bakFileName)).Length / 1MB, 2)
            Write-Host "[SQL]     Database [$SqlDatabase] snapshot captured ($bakMB MB)" -ForegroundColor Green
        } else {
            Write-Warning "SQL backup failed (code $LASTEXITCODE): $sqlOut"
        }
    } catch {
        Write-Warning "SQL backup skipped ($($_.Exception.Message)); continuing file archive."
    }
}

if (Test-Path -LiteralPath $zipOutPath) {
    Remove-Item -LiteralPath $zipOutPath -Force
}

Compress-Archive -Path "$stageDir\*" -DestinationPath $zipOutPath -CompressionLevel Optimal
Remove-Item -LiteralPath $stageDir -Recurse -Force

$sizeMB = [math]::Round((Get-Item -LiteralPath $zipOutPath).Length / 1MB, 2)
Write-Host "[PRIMARY] $Tier archive created: $zipOutPath ($sizeMB MB)" -ForegroundColor Green

# Mirror archive to secondary physical drive (D:\_VERTEX BACKUP\...) if available
$mirrorTierDir = $null
if (-not [string]::IsNullOrWhiteSpace($MirrorDestination)) {
    $mirrorDrive = Split-Path -Path $MirrorDestination -Qualifier
    if (Test-Path -LiteralPath $mirrorDrive) {
        $mirrorTierDir = Join-Path -Path $MirrorDestination -ChildPath $Tier
        New-Item -ItemType Directory -Path $mirrorTierDir -Force | Out-Null
        $mirrorZipPath = Join-Path -Path $mirrorTierDir -ChildPath $zipName
        Copy-Item -LiteralPath $zipOutPath -Destination $mirrorZipPath -Force
        Write-Host "[MIRROR]  $Tier archive replicated: $mirrorZipPath" -ForegroundColor Cyan
    } else {
        Write-Warning "Mirror drive $mirrorDrive not mounted; primary backup on V:\ succeeded."
    }
}

# Enforce tier-aware retention pruning across Primary and Mirror folders
if ($keepCount -gt 0) {
    foreach ($targetFolder in @($tierDir, $mirrorTierDir)) {
        if ($targetFolder -and (Test-Path -LiteralPath $targetFolder)) {
            $oldArchives = Get-ChildItem -LiteralPath $targetFolder -Filter "${ProjectName}_*.zip" -File |
                Sort-Object LastWriteTime -Descending |
                Select-Object -Skip $keepCount

            foreach ($old in $oldArchives) {
                Remove-Item -LiteralPath $old.FullName -Force
                Write-Host "[PRUNE]   Removed expired archive: $($old.Name)" -ForegroundColor DarkGray
            }
        }
    }
}

