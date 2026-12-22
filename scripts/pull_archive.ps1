<#
.SYNOPSIS
  Prune old clan logs on the server, copy the archive to this machine, verify it, then clean up the server.

.DESCRIPTION
  1. Runs scripts/prune_clanlogs.py inside the bot container over SSH.
  2. Copies the new archive (and the pre-prune backup) into -Dest.
  3. Checks the SHA-256 of each file and the archived row count.
  4. Only if everything matches, deletes the archive and backup from the server.

  The SSH target comes from -SshTarget, else LILHELPER_SSH in the environment or .env
  (for example root@1.2.3.4). The compose directory is found from the running container.

.EXAMPLE
  .\scripts\pull_archive.ps1 -DryRun
  .\scripts\pull_archive.ps1
#>
param(
    [string]$SshTarget,
    [string]$Dest = "archives",
    [string]$Container = "klutzco-lil-helper",
    [switch]$DryRun,
    [switch]$NoBackup
)

$ErrorActionPreference = "Stop"

function Fail($msg) { Write-Host "Error: $msg" -ForegroundColor Red; exit 1 }

if (-not $SshTarget) { $SshTarget = $env:LILHELPER_SSH }
if (-not $SshTarget -and (Test-Path ".env")) {
    $line = Get-Content ".env" | Where-Object { $_ -match '^\s*LILHELPER_SSH\s*=' } | Select-Object -First 1
    if ($line) { $SshTarget = ($line -split '=', 2)[1].Trim().Trim('"', "'") }
}
if (-not $SshTarget) { Fail "no SSH target. Pass -SshTarget or set LILHELPER_SSH in .env." }

# Run a bash script on the server via stdin, so no quoting is needed. Returns its output lines.
function Invoke-Remote([string]$Script, [string[]]$ScriptArgs) {
    $body = ($Script -replace "`r", "")
    $out = $body | ssh $SshTarget "bash -s -- $($ScriptArgs -join ' ')"
    if ($LASTEXITCODE -ne 0) { Fail "remote command failed (exit $LASTEXITCODE)." }
    $out | ForEach-Object { Write-Host $_ }
    return @($out | ForEach-Object { "$_".Trim() })
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$archiveName = "clanlogs_$stamp.db"

# --- 1. Prune on the server ------------------------------------------------
$flags = @()
if ($DryRun) { $flags += "--dry-run" }
if ($NoBackup) { $flags += "--no-backup" }

$prune = @'
set -e
D=$(docker inspect "$CONTAINER" --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}')
if [ -z "$D" ] || [ ! -d "$D/data" ]; then echo "compose data dir not found for $CONTAINER" >&2; exit 1; fi
echo "DIR=$D"
docker exec "$CONTAINER" uv run python scripts/prune_clanlogs.py --archive "data/archive/$1" "${@:2}"
'@
$prune = "CONTAINER=$Container`n" + $prune
$lines = Invoke-Remote $prune (@($archiveName) + $flags)

if ($DryRun) { return }
if ($lines -match '^Nothing to archive') { return }

$remoteDir = ($lines | Where-Object { $_ -like 'DIR=*' } | Select-Object -First 1) -replace '^DIR=', ''
$archived = ($lines | Where-Object { $_ -match '^Archived:\s+([\d,]+) rows' } | Select-Object -First 1)
if (-not $remoteDir -or -not $archived) { Fail "could not read the prune result, server files left untouched." }
$archivedCount = [int](([regex]::Match($archived, '([\d,]+) rows').Groups[1].Value) -replace ',', '')
$backupLine = $lines | Where-Object { $_ -match '^Backup:\s+(\S+)' } | Select-Object -First 1
$backupName = if ($backupLine) { Split-Path ([regex]::Match($backupLine, '^Backup:\s+(\S+)').Groups[1].Value) -Leaf } else { $null }

$remoteFiles = @("$remoteDir/data/archive/$archiveName")
if ($backupName) { $remoteFiles += "$remoteDir/data/$backupName" }

# --- 2. Copy to this machine ----------------------------------------------
New-Item -ItemType Directory -Force -Path $Dest | Out-Null
foreach ($f in $remoteFiles) {
    Write-Host "Copying $f"
    scp "${SshTarget}:$f" $Dest
    if ($LASTEXITCODE -ne 0) { Fail "scp failed, server files left untouched." }
}

# --- 3. Verify -------------------------------------------------------------
$verify = @'
sha256sum "$@"
'@
$remoteHashes = @{}
foreach ($l in (Invoke-Remote $verify $remoteFiles)) {
    if ($l -match '^([0-9a-f]{64})\s+\*?(.+)$') { $remoteHashes[(Split-Path $Matches[2] -Leaf)] = $Matches[1] }
}
foreach ($f in $remoteFiles) {
    $leaf = Split-Path $f -Leaf
    $local = (Get-FileHash -Algorithm SHA256 (Join-Path $Dest $leaf)).Hash
    if ($local -ne $remoteHashes[$leaf]) { Fail "checksum mismatch for $leaf, server files left untouched." }
}

$py = Get-Command python, py -ErrorAction SilentlyContinue | Select-Object -First 1
if ($py) {
    $localCount = & $py.Source -I -c "import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute('select count(*) from clan_logs').fetchone()[0])" (Join-Path $Dest $archiveName)
    if ([int]$localCount -lt $archivedCount) { Fail "archive has $localCount rows, expected at least $archivedCount. Server files left untouched." }
    Write-Host "Verified: checksums match, archive holds $localCount rows."
} else {
    Write-Host "Verified: checksums match (python not found, row count not checked)."
}

# --- 4. Clean up the server ------------------------------------------------
$cleanup = @'
rm -f -- "$@"
'@
Invoke-Remote $cleanup $remoteFiles | Out-Null
Write-Host "Removed the archive and backup from the server. Local copies are in $((Resolve-Path $Dest).Path)"
