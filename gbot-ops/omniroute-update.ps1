param([switch]$ForceBuild)

# Keeps the local OmniRoute deployment branch current with the upstream release
# line. Every run:
#   1. fetch origin and merge origin/release/v3.8.57 into the checked-out
#      branch (a conflicted merge is aborted and the run holds)
#   2. npm install when the lockfile moved (or with -ForceBuild)
#   3. snapshot the live data dir, then build with the hardened SWC cache and
#      the webpack backend (Turbopack cannot resolve this host's Tailscale path)
#   4. restart the OmniRoute service and health-check, rolling back on failure
# Status goes to omniroute-update-status.json; when OMNIROUTE_UPDATE_WEBHOOK_URL
# is set, a hold or a failed deploy is posted there too. Native command output is
# appended through a retrying writer, so a concurrent reader on the log can never
# fail a step or leave $LASTEXITCODE unset.
$ErrorActionPreference = 'Continue'
$repo = 'C:\Users\TBA\OmniRoute'
$service = 'OmniRoute'
$releaseRef = 'release/v3.8.57'
$log = 'C:\Users\TBA\gbot-ops\omniroute-update.log'
$statusFile = 'C:\Users\TBA\gbot-ops\omniroute-update-status.json'
$markerFile = 'C:\Users\TBA\gbot-ops\omniroute-deployed.txt'
$build = Join-Path $repo '.build'
$previous = Join-Path $repo '.build.previous'
$dataBackup = Join-Path $repo '.build-data'
$backups = 'C:\Users\TBA\gbot-backups'

function Append-Log([string]$message) {
  for ($i = 0; $i -lt 10; $i++) {
    try {
      if ((Test-Path $log) -and (Get-Item $log).Length -gt 5MB) {
        Set-Content -LiteralPath $log -Value '' -Encoding utf8
      }
      Add-Content -LiteralPath $log -Value $message -Encoding utf8
      return
    } catch {
      Start-Sleep -Milliseconds 300
    }
  }
}

function Write-SyncLog([string]$message) {
  Append-Log "$(Get-Date -Format o) $message"
}

# Runs a native command, appends its combined output through the retrying
# writer, and returns its real exit code (0 when the command never set one).
function Invoke-Logged([scriptblock]$block) {
  $out = & $block 2>&1
  $code = if ($null -ne $LASTEXITCODE) { $LASTEXITCODE } else { 0 }
  $text = ($out | Out-String)
  if ($text.Trim()) { Append-Log $text.TrimEnd() }
  return $code
}

function Write-UpdateStatus([string]$state, [string]$head, [string]$reason) {
  try {
    $json = @{ state = $state; head = $head; at = (Get-Date -Format o); reason = $reason } | ConvertTo-Json -Compress
    Set-Content -LiteralPath $statusFile -Value $json -Encoding utf8
  } catch {}
}

function Notify([string]$message) {
  $url = $env:OMNIROUTE_UPDATE_WEBHOOK_URL
  if (-not $url) { return }
  try {
    Invoke-WebRequest -Uri $url -Method Post -ContentType 'application/json' `
      -Body (@{ text = $message } | ConvertTo-Json -Compress) -TimeoutSec 10 | Out-Null
  } catch {}
}

function Hold([string]$reason, [string]$head) {
  Write-SyncLog $reason
  Write-UpdateStatus 'holding' $head $reason
  Notify "OmniRoute update is holding: $reason"
  exit 1
}

# This host needs a DACL-safe SWC cache and the webpack backend.
$env:SWC_NATIVE_BINDING_CACHE = 'C:\ProgramData\swc-cache-omniroute'
$env:OMNIROUTE_USE_TURBOPACK = '0'
# Scheduled tasks run without the user's npm directory on PATH; nested npm scripts need it too.
$env:Path = "C:\Program Files\nodejs;C:\Users\TBA\AppData\Roaming\npm;$env:Path"

function Test-Omni([int]$seconds = 90) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    if (Get-NetTCPConnection -LocalPort 20128 -State Listen -ErrorAction SilentlyContinue) {
      try {
        $r = Invoke-WebRequest -Uri 'http://127.0.0.1:20128/api/health' -TimeoutSec 5 -UseBasicParsing
        if ($r.StatusCode -eq 200) { return $true }
      } catch {}
    }
    Start-Sleep -Seconds 3
  }
  return $false
}

$fetch = Invoke-Logged { git -C $repo fetch origin }
if ($fetch -ne 0) {
  Start-Sleep -Seconds 20
  $fetch = Invoke-Logged { git -C $repo fetch origin }
}
if ($fetch -ne 0) {
  $head = (git -C $repo rev-parse HEAD).Trim()
  Hold 'fetch failed' $head
}

$head = (git -C $repo rev-parse HEAD).Trim()
if ((git -C $repo status --porcelain) -and -not $ForceBuild) {
  Hold 'working tree not clean; refusing to merge' $head
}

$merge = Invoke-Logged { git -C $repo merge --no-edit "origin/$releaseRef" }
if ($merge -ne 0) {
  Invoke-Logged { git -C $repo merge --abort }
  Hold "merge conflict with origin/$releaseRef; resolve manually" $head
}

$new = (git -C $repo rev-parse HEAD).Trim()
$deployed = if (Test-Path $markerFile) { (Get-Content -LiteralPath $markerFile -Raw).Trim() } else { '' }
if (-not $ForceBuild -and ($new -eq $deployed)) {
  Write-SyncLog "up to date $new"
  Write-UpdateStatus 'current' $new ''
  exit 0
}

$compareFrom = if ($deployed -and $deployed -ne $new) { $deployed } else { $head }
$lockChanged = git -C $repo diff --name-only "$compareFrom..$new" |
  Select-String -Pattern '^(package-lock.json|package.json)$'
if ($lockChanged -or $ForceBuild) {
  Push-Location $repo
  try { $install = Invoke-Logged { npm install --no-audit --no-fund } } finally { Pop-Location }
  if ($install -ne 0) { Hold "npm install failed; keeping current build" $new }
}

if (Test-Path $previous) { Remove-Item -LiteralPath $previous -Recurse -Force -ErrorAction SilentlyContinue }
Stop-Service $service -Force -ErrorAction SilentlyContinue
for ($i = 0; $i -lt 30; $i++) {
  if ((Get-Service $service -ErrorAction SilentlyContinue).Status -eq 'Stopped') { break }
  Start-Sleep -Seconds 1
}
if ((Get-Service $service -ErrorAction SilentlyContinue).Status -ne 'Stopped') {
  Hold 'service did not stop; refusing to rebuild locked files' $new
}

$liveData = Join-Path $build 'next\standalone\data'
if (Test-Path $liveData) {
  if (Test-Path $dataBackup) { Remove-Item -LiteralPath $dataBackup -Recurse -Force -ErrorAction SilentlyContinue }
  Copy-Item -LiteralPath $liveData -Destination $dataBackup -Recurse -Force
  New-Item -ItemType Directory -Force -Path $backups | Out-Null
  Copy-Item -LiteralPath $liveData -Destination (Join-Path $backups ("omniroute-data-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))) -Recurse -Force
  Write-SyncLog 'snapshotted live data before rebuild'
}
if (Test-Path $build) { Rename-Item -LiteralPath $build -NewName '.build.previous' }

$nodeExe = 'C:\Program Files\nodejs\node.exe'
Push-Location $repo
try {
  $buildCode = Invoke-Logged { & $nodeExe scripts/check/check-native-deps.mjs }
  if ($buildCode -eq 0) { $buildCode = Invoke-Logged { & $nodeExe scripts/build/build-next-isolated.mjs } }
  if ($buildCode -eq 0) { $buildCode = Invoke-Logged { & $nodeExe scripts/build/colocate-standalone.mjs } }
} finally { Pop-Location }
$built = $buildCode -eq 0 -and (Test-Path (Join-Path $build 'next\standalone\server.js'))

if (-not $built) {
  Write-SyncLog "build failed for $new; rolling back to $head"
  if (Test-Path $build) { Remove-Item -LiteralPath $build -Recurse -Force -ErrorAction SilentlyContinue }
  if (Test-Path $previous) { Rename-Item -LiteralPath $previous -NewName '.build' }
  Start-Service $service
  Hold "build failed for $new; rolled back" $new
}

$newData = Join-Path $build 'next\standalone\data'
if (Test-Path $dataBackup) {
  if (Test-Path $newData) { Remove-Item -LiteralPath $newData -Recurse -Force -ErrorAction SilentlyContinue }
  New-Item -ItemType Directory -Force -Path (Split-Path $newData) | Out-Null
  Copy-Item -LiteralPath $dataBackup -Destination $newData -Recurse -Force
  Write-SyncLog 'restored live data into the new build'
}

Start-Service $service
if (-not (Test-Omni 120)) {
  Write-SyncLog 'new build did not come up; rolling back'
  Stop-Service $service -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $build -Recurse -Force -ErrorAction SilentlyContinue
  if (Test-Path $previous) { Rename-Item -LiteralPath $previous -NewName '.build' }
  Start-Service $service
  Hold "new build did not come up; rolled back" $new
}

Remove-Item -LiteralPath $previous -Recurse -Force -ErrorAction SilentlyContinue
Set-Content -LiteralPath $markerFile -Value $new -Encoding utf8
Write-UpdateStatus 'deployed' $new ''
Write-SyncLog "updated $head -> $new"
