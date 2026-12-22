# Supervise the lightweight on-demand Qwen proxy. The proxy answers health and
# discovery requests itself, then starts/stops NInfer around inference demand.
param([int]$Port = 9931, [string]$Preset = "$PSScriptRoot\models.ini")
$ErrorActionPreference = 'Stop'
$proxy = Join-Path $PSScriptRoot 'qwen-ondemand-proxy.mjs'
$uri = "http://127.0.0.1:$Port/health"
$lock = [Threading.Mutex]::new($false, "Global\TBA-Qwen-Router-$Port")
try {
    try { $held = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { return }
    if ($Port -eq 9931 -and !(Get-NetTCPConnection -LocalPort 9932 -State Listen -ErrorAction SilentlyContinue)) {
        $shim = Join-Path $env:USERPROFILE '.omniroute\tools\ollama-compat-proxy.mjs'
        if (Test-Path $shim) {
            Start-Process node -ArgumentList "`"$shim`"" -WindowStyle Hidden
        }
    }
    $listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($listener) {
        $owner = Get-CimInstance Win32_Process -Filter "ProcessId = $($listener.OwningProcess)" -ErrorAction SilentlyContinue
        if (!$owner) { throw "Port $Port belongs to an unknown process; leaving it running." }
        $commandLine = [string]$owner.CommandLine
        if ($commandLine -match 'qwen-ondemand-proxy\.mjs') {
            foreach ($attempt in 1..3) {
                try {
                    $health = Invoke-RestMethod $uri -TimeoutSec 5
                    if ($health.status -eq 'ok') { return }
                } catch { }
                if ($attempt -lt 3) { Start-Sleep 2 }
            }
            Stop-Process -Id $owner.ProcessId -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $owner.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
        } elseif ($commandLine -match 'infer-serve\.exe') {
            # Migrate a legacy always-on NInfer off the public port. The proxy
            # owns a private engine port and starts NInfer on first inference.
            Stop-Process -Id $owner.ProcessId -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $owner.ProcessId -Timeout 15 -ErrorAction SilentlyContinue
        } else {
            throw "Port $Port belongs to another server; leaving it running."
        }
    }
    # When (re)starting the proxy, clean up an orphaned NInfer left by a
    # previous proxy instance so the private engine port is available.
    foreach ($wait in 1..40) {
        if (!(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 250
    }
    if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) {
        throw "Port $Port is still held after stopping the previous listener."
    }
    $enginePort = if ($env:QWEN_ENGINE_PORT) { [int]$env:QWEN_ENGINE_PORT } else { 9933 }
    $engineListener = Get-NetTCPConnection -LocalPort $enginePort -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($engineListener) {
        $engineOwner = Get-CimInstance Win32_Process -Filter "ProcessId = $($engineListener.OwningProcess)" -ErrorAction SilentlyContinue
        if ($engineOwner -and ([string]$engineOwner.CommandLine -match 'infer-serve\.exe')) {
            Stop-Process -Id $engineListener.OwningProcess -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $engineListener.OwningProcess -Timeout 15 -ErrorAction SilentlyContinue
        }
    }
    if (!(Test-Path $proxy)) { throw "Qwen on-demand proxy not found: $proxy" }
    if ($Preset) { $env:QWEN_PRESET = $Preset }
    $logs = Join-Path $env:USERPROFILE '.omniroute\logs'
    New-Item -ItemType Directory -Force -Path $logs | Out-Null
    $proc = Start-Process node -ArgumentList "`"$proxy`"" -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$logs\qwen-$Port.log" -RedirectStandardError "$logs\qwen-$Port.err"
    foreach ($attempt in 1..40) {
        if ($proc.HasExited) { throw "Qwen on-demand proxy exited with code $($proc.ExitCode); see $logs\qwen-$Port.err" }
        try {
            $health = Invoke-RestMethod $uri -TimeoutSec 2
            if ($health.status -eq 'ok') { return }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    $proc.Kill()
    throw 'Qwen on-demand proxy failed its startup probe'
} finally {
    if ($held) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
