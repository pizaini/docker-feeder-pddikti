param(
    [string]$ComposeDir = (Split-Path -Parent $PSScriptRoot),
    [string]$ServiceName = 'app-pddikti',
    [int]$PollSeconds = 3,
    [int]$HealthTimeoutSeconds = 180,
    [int]$BackupRetention = 1,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'
$updateDir = Join-Path $ComposeDir 'update'
$stateFile = Join-Path $updateDir 'state.json'
$logFile = Join-Path $updateDir 'updater.log'
$lockFile = Join-Path $updateDir 'host-updater.lock'

New-Item -ItemType Directory -Path $updateDir -Force | Out-Null

function Write-Log([string]$Message) {
    Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) $Message"
}

function Read-State {
    if (-not (Test-Path -LiteralPath $stateFile)) { return $null }
    try { return Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } catch { return $null }
}

function Write-State($Current, [string]$Status, [string]$Phase, [string]$Message) {
    $next = [ordered]@{
        schema_version = 1
        request_id = [string]$Current.request_id
        target_version = [string]$Current.target_version
        status = $Status
        phase = $Phase
        message = $Message
        updated_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    $temporary = "$stateFile.$PID.tmp"
    $next | ConvertTo-Json | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination $stateFile -Force
}

function Invoke-Compose([string[]]$Arguments) {
    # Docker Compose menulis progres normal ke stderr. Dengan ErrorActionPreference
    # Stop, PowerShell 5 dapat salah menganggap progres tersebut sebagai exception.
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & docker compose --project-directory $ComposeDir @Arguments 2>&1 |
            ForEach-Object { Write-Log ([string]$_) }
        $composeExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
    if ($composeExitCode -ne 0) { throw "docker compose $($Arguments -join ' ') gagal dengan kode $composeExitCode" }
}

function Clear-UpdateArtifacts {
    Get-ChildItem -LiteralPath $updateDir -Directory -Filter 'extract-*' -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force

    $downloadDir = Join-Path $updateDir 'downloads'
    if (Test-Path -LiteralPath $downloadDir) {
        Get-ChildItem -LiteralPath $downloadDir -Force -ErrorAction SilentlyContinue |
            Remove-Item -Recurse -Force
    }

    $backupDir = Join-Path $updateDir 'backups'
    if (Test-Path -LiteralPath $backupDir) {
        Get-ChildItem -LiteralPath $backupDir -Directory -Filter 'backup-*' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            Select-Object -Skip ([Math]::Max(0, $BackupRetention)) |
            Remove-Item -Recurse -Force
    }

    Remove-Item -LiteralPath (Join-Path $ComposeDir '.env.pre-update') -Force -ErrorAction SilentlyContinue

    # Remove interrupted atomic-write/download remnants, but preserve state,
    # lock, and log files used by the UI and workers.
    Get-ChildItem -LiteralPath $updateDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like '*.tmp' -or $_.Name -like '*.part' } |
        Remove-Item -Force

    # Prevent a long-lived installation from accumulating an unlimited log.
    if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt 5MB) {
        $tail = Get-Content -LiteralPath $logFile -Tail 3000
        $tail | Set-Content -LiteralPath $logFile -Encoding UTF8
    }
}

function Process-Update($State) {
    $lockStream = $null
    try {
        $lockStream = [System.IO.File]::Open($lockFile, 'OpenOrCreate', 'ReadWrite', 'None')
    } catch {
        return
    }

    try {
        Write-State $State 'building' 'build' 'Updater Windows sedang membangun image aplikasi...'
        Write-Log "Mulai build $($State.target_version)"
        Invoke-Compose @('build', $ServiceName)

        Write-State $State 'recreating' 'recreate' 'Updater Windows sedang menjalankan container aplikasi...'
        Invoke-Compose @('up', '-d', '--no-deps', $ServiceName)

        Write-State $State 'healthcheck' 'healthcheck' 'Menunggu aplikasi kembali sehat...'
        $deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
        do {
            Start-Sleep -Seconds 3
            $containerId = (& docker compose --project-directory $ComposeDir ps -q $ServiceName).Trim()
            if ($containerId) {
                $health = (& docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{if .State.Running}}healthy{{else}}stopped{{end}}{{end}}' $containerId).Trim()
                $migrationText = & docker exec $containerId sh -c 'if [ -f /app/scratch/data-update-state.json ]; then cat /app/scratch/data-update-state.json; else printf absent; fi'
                if ($LASTEXITCODE -ne 0) { throw 'Status migrasi tidak dapat dibaca; periksa database secara manual.' }
                if (($migrationText -join "`n").Trim() -ne 'absent') {
                    $migration = ($migrationText -join "`n") | ConvertFrom-Json
                    if ($migration.phase -notin @('waiting', 'running', 'finalizing', 'completed')) {
                        throw 'Migrasi gagal atau status tidak valid; aplikasi dan backup dipertahankan untuk pemeriksaan manual.'
                    }
                    if ($migration.phase -ne 'completed') {
                        $ownerPid = [string]$migration.ownerPid
                        if ($ownerPid -notmatch '^[1-9][0-9]*$') { throw 'PID pemilik migrasi tidak valid.' }
                        & docker exec $containerId sh -c 'kill -0 "$1"' sh $ownerPid
                        if ($LASTEXITCODE -ne 0) { throw 'Proses pemilik migrasi tidak lagi aktif; perlu pemeriksaan manual.' }
                        Write-State $State 'healthcheck' 'migration' "Menunggu migrasi database ($($migration.phase)); batas startup ditangguhkan."
                        $deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
                        continue
                    }
                }
                if ($health -eq 'healthy') {
                    Clear-UpdateArtifacts
                    Write-State $State 'completed' 'completed' "Pembaruan ke $($State.target_version) berhasil dan aplikasi sudah aktif normal."
                    Write-Log 'Pembaruan selesai dan container sehat.'
                    return
                }
            }
        } while ((Get-Date) -lt $deadline)

        throw 'Container tidak sehat dalam batas waktu.'
    } catch {
        Write-Log "GAGAL: $($_.Exception.Message)"
        Write-State $State 'failed' 'failed' "Updater Windows gagal: $($_.Exception.Message)"
    } finally {
        if ($lockStream) { $lockStream.Dispose() }
    }
}

# Also clean leftovers when Windows starts, even when a previous update was
# interrupted before it could reach the normal success cleanup.
Clear-UpdateArtifacts
Write-Log 'Worker updater Windows aktif.'
do {
    $state = Read-State
    if ($state -and $state.status -eq 'awaiting_host') {
        Process-Update $state
    }
    if (-not $Once) { Start-Sleep -Seconds $PollSeconds }
} while (-not $Once)
