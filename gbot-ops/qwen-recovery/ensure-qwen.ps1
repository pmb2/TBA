# Supervise the HTTP router. A sleeping or unloaded engine is healthy.
param([int]$Port = 9931, [string]$Preset = "$PSScriptRoot\models.ini")
$ErrorActionPreference = 'Stop'
$exe = 'D:\LLM-Models\qwen4-35b-a3b-obliterated\tools\runtime-e98053\ninfer-windows-x64-cuda12.9-sm70-75-80-86-89-e98053ac2687\ninfer-serve.exe'
$uri = "http://127.0.0.1:$Port/models"
$lock = [Threading.Mutex]::new($false, "Global\TBA-Qwen-Router-$Port")
try {
    try { $held = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { return }
    if ($Port -eq 9931 -and !(Get-NetTCPConnection -LocalPort 9932 -State Listen -ErrorAction SilentlyContinue)) {
        $shim = Join-Path $env:USERPROFILE '.omniroute\tools\ollama-compat-proxy.mjs'
        Start-Process node -ArgumentList "`"$shim`"" -WindowStyle Hidden
    }
    $listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($listener) {
        $owner = Get-Process -Id $listener.OwningProcess
        if ($owner.Path -ne $exe) { throw "Port $Port belongs to another server; leaving it running." }
        # Retry transient failures before replacing a nonresponsive router.
        foreach ($attempt in 1..3) {
            try { $null = Invoke-RestMethod $uri -TimeoutSec 10; return } catch { if ($attempt -lt 3) { Start-Sleep 2 } }
        }
        $owner.Kill()
        if (!$owner.WaitForExit(15000)) { throw 'Router did not exit' }
    }
    $logs = Join-Path $env:USERPROFILE '.omniroute\logs'
    $arguments = @('--models-preset', "`"$Preset`"", '--host', '127.0.0.1', '--port', $Port,
        '--unload-idle-seconds', '86400', '--recover-invariant-failures')
    $proc = Start-Process $exe -ArgumentList $arguments -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$logs\qwen-$Port.log" -RedirectStandardError "$logs\qwen-$Port.err"
    foreach ($attempt in 1..30) {
        if ($proc.HasExited) { throw "Router exited with code $($proc.ExitCode); see $logs\qwen-$Port.err" }
        try { $null = Invoke-RestMethod $uri -TimeoutSec 2; return } catch { Start-Sleep 1 }
    }
    $proc.Kill()
    throw 'Router failed its startup probe'
} finally {
    if ($held) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
