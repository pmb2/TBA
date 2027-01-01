# Nightly G-Bot database backup: pg_dump from the running Postgres container
# into gbot-backups, keeping the newest $KeepDumps. A failed dump writes a
# non-zero exit so the Task Scheduler result shows it.
param([int]$KeepDumps = 14)

$ErrorActionPreference = 'Continue'
$pgContainer = 'rakazo-postgres-1'
$backups = 'C:\Users\TBA\gbot-backups'
$log = 'C:\Users\TBA\gbot-ops\db-backup.log'

function Write-BackupLog([string]$message) {
  try {
    if ((Test-Path $log) -and (Get-Item $log).Length -gt 2MB) {
      Set-Content -LiteralPath $log -Value '' -Encoding utf8
    }
    Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) $message" -Encoding utf8
  } catch {}
}

try {
  New-Item -ItemType Directory -Force -Path $backups | Out-Null
  $name = "rakazo-nightly-$(Get-Date -Format 'yyyyMMdd-HHmmss').dump"
  docker exec $pgContainer sh -lc "pg_dump -U rakazo -d rakazo -Fc -f /tmp/$name"
  if ($LASTEXITCODE -ne 0) { Write-BackupLog 'dump failed'; exit 1 }
  docker cp "${pgContainer}:/tmp/$name" (Join-Path $backups $name)
  docker exec $pgContainer rm -f "/tmp/$name"
  if ($LASTEXITCODE -ne 0) { Write-BackupLog 'copy out failed'; exit 1 }
  # Keep a current copy of the deployment .env (contains ENCRYPTION_KEY) apart from the dumps.
  $envSrc = 'C:\Users\TBA\rakazo\.env'
  $envCopy = 'C:\Users\TBA\.secrets\rakazo-env-backup.env'
  if (Test-Path -LiteralPath $envSrc) {
    New-Item -ItemType Directory -Force -Path (Split-Path $envCopy) | Out-Null
    Copy-Item -LiteralPath $envSrc -Destination $envCopy -Force
    & icacls $envCopy /inheritance:r /grant:r "$($env:USERNAME):(F)" | Out-Null
  }
  Get-ChildItem -LiteralPath $backups -Filter 'rakazo-nightly-*.dump' |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip $KeepDumps | Remove-Item -Force
  Write-BackupLog "saved $name"
  exit 0
} catch {
  Write-BackupLog "error: $_"
  exit 1
}
