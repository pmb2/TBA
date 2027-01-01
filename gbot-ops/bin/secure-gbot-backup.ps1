$ErrorActionPreference = 'Stop'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backups = 'C:\Users\TBA\gbot-backups\secure'
$secrets = 'C:\Users\TBA\.secrets'
$stage = Join-Path $env:TEMP "gbot-secure-$stamp"
New-Item -ItemType Directory -Force -Path $backups, $secrets, $stage | Out-Null

$dumpName = "rakazo-secure-$stamp.dump"
$dumpOut = Join-Path $stage $dumpName
docker exec rakazo-postgres-1 sh -lc "pg_dump -U rakazo -d rakazo -Fc -f /tmp/$dumpName"
if ($LASTEXITCODE -ne 0) { throw 'pg_dump failed' }
docker cp "rakazo-postgres-1:/tmp/$dumpName" $dumpOut
if ($LASTEXITCODE -ne 0) { throw 'docker cp failed' }
docker exec rakazo-postgres-1 rm -f "/tmp/$dumpName" | Out-Null

# Verify the dump TOC is readable.
docker cp $dumpOut "rakazo-postgres-1:/tmp/$dumpName" | Out-Null
$tocLines = docker exec rakazo-postgres-1 sh -lc "pg_restore -l /tmp/$dumpName | grep -vc '^;'"
docker exec rakazo-postgres-1 rm -f "/tmp/$dumpName" | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'pg_restore -l verification failed' }

Copy-Item 'C:\Users\TBA\rakazo\.env' (Join-Path $stage 'rakazo.env') -Force
Copy-Item 'C:\Users\TBA\rakazo\docker-compose.images.yml' (Join-Path $stage 'docker-compose.images.yml') -Force
$manifest = [ordered]@{
  created = (Get-Date).ToString('o')
  source = 'G-Bot local stack (rakazo) on TBA-SERVER'
  contents = @('rakazo.env', 'docker-compose.images.yml', $dumpName)
  dumpFormat = 'pg_dump -Fc (custom format)'
  tocEntries = [int]$tocLines
  restoreNotes = 'Extract with 7z and passphrase in C:\Users\TBA\.secrets\gbot-backup-passphrase.txt. The database restore needs the matching ENCRYPTION_KEY/ENCRYPTION_MASTER_KEYS/BETTER_AUTH_SECRET and Postgres passwords from rakazo.env; keep rakazo.env with the database restore.'
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $stage 'manifest.json') -Encoding utf8

$passFile = Join-Path $secrets 'gbot-backup-passphrase.txt'
$pass = (Get-Content $passFile -Raw).Trim()
$envCopy = Join-Path $secrets 'rakazo-env-backup.env'
Copy-Item 'C:\Users\TBA\rakazo\.env' $envCopy -Force
icacls $envCopy /inheritance:r /grant:r "$($env:USERNAME):(F)" | Out-Null

$archive = Join-Path $backups "gbot-secure-$stamp.7z"
& 'C:\Program Files\7-Zip\7z.exe' a -t7z -mhe=on -mx=5 "-p$pass" $archive (Join-Path $stage '*') | Out-Null
if ($LASTEXITCODE -ne 0) { throw '7z add failed' }
& 'C:\Program Files\7-Zip\7z.exe' t "-p$pass" $archive | Out-Null
if ($LASTEXITCODE -ne 0) { throw '7z test failed' }

$receipt = [ordered]@{
  archive = $archive
  archiveBytes = (Get-Item $archive).Length
  archiveSha256 = (Get-FileHash $archive -Algorithm SHA256).Hash
  dumpBytes = (Get-Item $dumpOut).Length
  tocEntries = [int]$tocLines
  envBytes = (Get-Item (Join-Path $stage 'rakazo.env')).Length
  passphraseFile = $passFile
  envBackup = $envCopy
  createdAt = (Get-Date).ToString('o')
}
$receipt | ConvertTo-Json | Set-Content (Join-Path $backups "receipt-$stamp.json") -Encoding utf8
Remove-Item -Recurse -Force $stage
$receipt | ConvertTo-Json
