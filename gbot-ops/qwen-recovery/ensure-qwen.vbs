' Windowless launcher for TBA-Qwen-Router-Watchdog.
' Task Scheduler flashes a console when the action is pwsh.exe directly,
' even with -WindowStyle Hidden. WScript.Shell window style 0 does not.
Set sh = CreateObject("WScript.Shell")
cmd = """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -NonInteractive -WindowStyle Hidden -File ""C:\Users\TBA\gbot-ops\qwen-recovery\ensure-qwen.ps1"" -Port 9931"
sh.Run cmd, 0, False
