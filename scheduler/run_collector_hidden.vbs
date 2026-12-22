' Hidden launcher for collector\collect_routine_health.ps1 (point a Task Scheduler
' action at: wscript.exe "<repo>\scheduler\run_collector_hidden.vbs").
'
' WHY: a Task Scheduler action that executes powershell.exe directly under
' LogonType=InteractiveToken puts a real console window on the logged-in user's
' desktop. Closing that window sends CTRL_CLOSE_EVENT and the process exits
' 0xC000013A. The same fix is used for every scheduled script in the fleet.
' WshShell.Run's third argument (0) hides the window; bWaitOnReturn=True passes
' the child's exit code back to Task Scheduler.
'
' A NEW log file per run: one
' shared log let a hung pass keep an exclusive append handle, so every later
' launch died with exit 1 and no output. The collector prunes logs older than
' rules.logRetentionDays (config\settings.json) on each run.

Option Explicit

Dim sh, fso, here, root, ps, target, logDir, logFile, cmd, rc, stamp, ptr

Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here   = fso.GetParentFolderName(WScript.ScriptFullName)
root   = fso.GetParentFolderName(here)   ' repo root (this file lives in scheduler\)
ps     = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
target = fso.BuildPath(root, "collector\collect_routine_health.ps1")
logDir = fso.BuildPath(root, "logs")
If Not fso.FolderExists(logDir) Then fso.CreateFolder logDir

Function Pad2(n)
  Pad2 = Right("0" & n, 2)
End Function

stamp = Year(Now) & Pad2(Month(Now)) & Pad2(Day(Now)) & "_" & _
        Pad2(Hour(Now)) & Pad2(Minute(Now)) & Pad2(Second(Now))
logFile = fso.BuildPath(logDir, "collect_" & stamp & ".log")

Set ptr = fso.CreateTextFile(fso.BuildPath(logDir, "collect_latest.txt"), True)
ptr.WriteLine logFile
ptr.Close

cmd = "cmd /c """"" & ps & """ -NoProfile -ExecutionPolicy Bypass -File """ & target & """" & _
      " >> """ & logFile & """ 2>&1"""

rc = sh.Run(cmd, 0, True)
WScript.Quit rc
