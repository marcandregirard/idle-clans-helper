<#
.SYNOPSIS
  Prune old clan logs on the server, copy the archive to this machine, verify it, then clean up the server.

.DESCRIPTION
  1. Runs scripts/prune_clanlogs.py inside the bot container over SSH.
  2. Copies the new archive (and the pre-prune backup) into -Dest.
  3. Checks the SHA-256 of each file and the archived row count.
  4. Only if everything matches, deletes the archive and backup from the server.

  With -Resume, step 1 is skipped. Use it when a previous run was interrupted after the
  prune: it finds the archives and backups still on the server and does steps 2-4.

  The SSH target comes from -SshTarget, else LILHELPER_SSH in the environment or .env
  (for example root@1.2.3.4). The compose directory is found from the running container.
  Each ssh/scp call asks for the password unless you use an SSH key.

.EXAMPLE
  .\scripts\pull_archive.ps1 -DryRun
  .\scripts\pull_archive.ps1
  .\scripts\pull_archive.ps1 -Resume
#>
param(
    [string]$SshTarget,
    [string]$Dest = "archives",
    [string]$Container = "klutzco-lil-helper",
    [switch]$DryRun,
    [switch]$NoBackup,
    [switch]$Resume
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
    $Script = "CONTAINER=$Container`n" + $Script
    # PowerShell pipes text with CRLF line endings, which would leave a stray CR on the
    # last argument. Strip every CR on the server before bash reads the script.
    $out = $Script | ssh $SshTarget "tr -d '\r' | bash -s -- $($ScriptArgs -join ' ')"
    if ($LASTEXITCODE -ne 0) { Fail "remote command failed (exit $LASTEXITCODE)." }
    $out | ForEach-Object { Write-Host $_ }
    return @($out | ForEach-Object { "$_".Trim() })
}

$findDir = @'
D=$(docker inspect "$CONTAINER" --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}')
if [ -z "$D" ] || [ ! -d "$D/data" ]; then echo "compose data dir not found for $CONTAINER" >&2; exit 1; fi
echo "DIR=$D"
'@ + "`n"

if ($Resume) {
    # --- 1. Find what an interrupted run left on the server -----------------
    if ($DryRun -or $NoBackup) { Fail "-Resume cannot be combined with -DryRun or -NoBackup." }
    $discover = "set -e`n" + $findDir + @'
for f in "$D"/data/archive/clanlogs_*.db "$D"/data/*_backup_*.db; do
  if [ -e "$f" ]; then echo "FILE=$f"; fi
done
'@
    $lines = Invoke-Remote $discover @()
    $remoteFiles = @($lines | Where-Object { $_ -like 'FILE=*' } | ForEach-Object { $_ -replace '^FILE=', '' })
    if (-not $remoteFiles) { Write-Host "No leftover archives or backups on the server."; return }
}
else {
    # --- 1. Prune on the server ---------------------------------------------
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $archiveName = "clanlogs_$stamp.db"
    $flags = @()
    if ($DryRun) { $flags += "--dry-run" }
    if ($NoBackup) { $flags += "--no-backup" }

    $prune = "set -e`n" + $findDir + @'
docker exec "$CONTAINER" uv run python scripts/prune_clanlogs.py --archive "data/archive/$1" "${@:2}"
'@
    $lines = Invoke-Remote $prune (@($archiveName) + $flags)

    if ($DryRun) { return }
    if ($lines -match '^Nothing to archive') { return }

    $remoteDir = ($lines | Where-Object { $_ -like 'DIR=*' } | Select-Object -First 1) -replace '^DIR=', ''
    $archived = $lines | Where-Object { $_ -match '^Archived:\s+[\d,]+ rows' } | Select-Object -First 1
    if (-not $remoteDir -or -not $archived) { Fail "could not read the prune result, server files left untouched." }
    $backupLine = $lines | Where-Object { $_ -match '^Backup:\s+(\S+)' } | Select-Object -First 1
    $backupName = if ($backupLine) { Split-Path ([regex]::Match($backupLine, '^Backup:\s+(\S+)').Groups[1].Value) -Leaf } else { $null }

    $remoteFiles = @("$remoteDir/data/archive/$archiveName")
    if ($backupName) { $remoteFiles += "$remoteDir/data/$backupName" }
}

Write-Host "Files to transfer:"
$remoteFiles | ForEach-Object { Write-Host "  $_" }

# --- 2. Copy to this machine ----------------------------------------------
New-Item -ItemType Directory -Force -Path $Dest | Out-Null
foreach ($f in $remoteFiles) {
    Write-Host "Copying $f"
    scp "${SshTarget}:$f" $Dest
    if ($LASTEXITCODE -ne 0) { Fail "scp failed, server files left untouched. Run again with -Resume." }
}

# --- 3. Verify -------------------------------------------------------------
$remoteHashes = @{}
foreach ($l in (Invoke-Remote 'sha256sum "$@"' $remoteFiles)) {
    if ($l -match '^([0-9a-f]{64})\s+\*?(.+)$') { $remoteHashes[(Split-Path $Matches[2] -Leaf)] = $Matches[1] }
}
foreach ($f in $remoteFiles) {
    $leaf = Split-Path $f -Leaf
    $local = (Get-FileHash -Algorithm SHA256 (Join-Path $Dest $leaf)).Hash
    if ($local -ne $remoteHashes[$leaf]) { Fail "checksum mismatch for $leaf, server files left untouched." }
}

# Row counts: the server's own count of each archive must equal the local copy's.
$archiveLeaves = @($remoteFiles | Where-Object { $_ -like '*/archive/*' } | ForEach-Object { Split-Path $_ -Leaf })
$py = Get-Command python, py -ErrorAction SilentlyContinue | Select-Object -First 1
if ($archiveLeaves -and $py) {
    $count = @'
for n in "$@"; do
  c=$(docker exec "$CONTAINER" uv run python -c "import sqlite3,sys; print(sqlite3.connect('data/archive/'+sys.argv[1]).execute('select count(*) from clan_logs').fetchone()[0])" "$n")
  echo "COUNT $n $c"
done
'@
    foreach ($l in (Invoke-Remote $count $archiveLeaves)) {
        if ($l -match '^COUNT (\S+) (\d+)$') {
            $localCount = & $py.Source -I -c "import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute('select count(*) from clan_logs').fetchone()[0])" (Join-Path $Dest $Matches[1])
            if ([int]$localCount -ne [int]$Matches[2]) { Fail "$($Matches[1]) has $localCount rows locally but $($Matches[2]) on the server. Server files left untouched." }
            Write-Host "Verified $($Matches[1]): checksum matches, $localCount rows."
        }
    }
}
else {
    Write-Host "Verified: checksums match (python not found, row counts not checked)."
}

# --- 4. Clean up the server ------------------------------------------------
Invoke-Remote 'rm -f -- "$@"' $remoteFiles | Out-Null
Write-Host "Removed the archive and backup from the server. Local copies are in $((Resolve-Path $Dest).Path)"
