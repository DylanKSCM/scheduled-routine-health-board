<#
  End-to-end demo on synthetic data - no Task Scheduler, no agent app, no real files.

    powershell -NoProfile -ExecutionPolicy Bypass -File demo\run_demo.ps1     (Windows PowerShell 5.1)
    pwsh -NoProfile -File demo/run_demo.ps1                                   (PowerShell 7)

  1. Reads sample_data\demo_scenario.json (12 routines across both fleets, relative times).
  2. Builds demo_output\: a workspace of output files with back-dated timestamps, a Task
     Scheduler snapshot, an agent roster snapshot, 13 days of ribbon history and the
     alerter's previous states.
  3. Runs the real collector against it with -TaskSnapshot and -NoToast, which writes
     demo_output\routine_health_board.html and demo_output\ALERTS.md.

  Everything it writes goes to demo_output\ (git-ignored).
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$out  = Join-Path $repo 'demo_output'
$now  = Get-Date

if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
New-Item -ItemType Directory -Path $out | Out-Null
$state = Join-Path $out 'state'
New-Item -ItemType Directory -Path $state | Out-Null

$sc = Get-Content -LiteralPath (Join-Path $repo 'sample_data\demo_scenario.json') -Raw -Encoding UTF8 | ConvertFrom-Json

function Expand-Day([string]$p, [datetime]$d) {
  return $p.Replace('{YYYY-MM-DD}', $d.ToString('yyyy-MM-dd')).Replace('{YYYY}', $d.ToString('yyyy')).Replace('{Mon}', $d.ToString('MMM')).Replace('{MM-DD}', $d.ToString('MM-dd'))
}
function Write-Json($obj, [string]$path) {
  ($obj | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $path -Encoding UTF8
}

# 1. workspace: output files, back-dated
$ws = Join-Path $out 'workspace'
foreach ($o in $sc.outputs) {
  $f = Join-Path $ws ((Expand-Day $o.path $now) -replace '/', '\')
  $dir = Split-Path -Parent $f
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  Set-Content -LiteralPath $f -Value 'synthetic demo output' -Encoding UTF8
  (Get-Item -LiteralPath $f).LastWriteTime = $now.AddHours(-[double]$o.ageHours)
}

# 2. Task Scheduler snapshot (same fields as Get-ScheduledTask / Get-ScheduledTaskInfo)
$tasks = @()
foreach ($t in $sc.windowsTasks) {
  $tasks += [PSCustomObject]@{
    TaskName       = $t.task
    State          = $t.state
    LastRunTime    = $now.AddHours(-[double]$t.lastRunHoursAgo).ToString('s')
    LastTaskResult = $t.result
    NextRunTime    = $(if ($null -ne $t.nextInHours) { $now.AddHours([double]$t.nextInHours).ToString('s') } else { $null })
  }
}
$snapshot = Join-Path $out 'task_scheduler_snapshot.json'
Write-Json $tasks $snapshot

# 3. agent roster snapshot
$roster = [PSCustomObject]@{
  syncedAt = $now.AddHours(-[double]$sc.rosterSyncedHoursAgo).ToString('o')
  tasks    = @($sc.agentRoster | ForEach-Object {
    [PSCustomObject]@{
      task      = $_.task
      enabled   = $_.enabled
      schedule  = $_.schedule
      lastRunAt = $now.AddHours(-[double]$_.lastRunHoursAgo).ToString('o')
      nextRunAt = $now.AddHours([double]$_.nextInHours).ToString('o')
    }
  })
}
Write-Json $roster (Join-Path $out 'agent_roster.json')

# 4. ribbon history for the 13 days before today, and the alerter's last decided states
$code = @{ 'o' = 'ok'; 'w' = 'warn'; 'f' = 'fail'; 'm' = 'miss'; 's' = 'skip'; 'r' = 'running'; 'u' = 'unknown'; 'x' = 'off' }
$hist = @{}
foreach ($p in $sc.history.PSObject.Properties) {
  $days = @{}
  $pat = [string]$p.Value
  for ($i = 0; $i -lt $pat.Length; $i++) {
    $c = [string]$pat[$i]
    if ($code.ContainsKey($c)) { $days[$now.AddDays(-($pat.Length - $i)).ToString('yyyy-MM-dd')] = $code[$c] }
  }
  $hist[$p.Name] = $days
}
Write-Json $hist (Join-Path $state 'history.json')
$prev = @{}
foreach ($p in $sc.previousState.PSObject.Properties) {
  $prev[$p.Name] = @{ state = [string]$p.Value; since = $now.AddHours(-20).ToString('o'); alerted = ($p.Value -ne 'ok') }
}
Write-Json $prev (Join-Path $state 'alerts.json')

# 5. settings for this run: the repo's rules and registry, the demo's files
$base = Get-Content -LiteralPath (Join-Path $repo 'config\settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$demoSettings = [PSCustomObject]@{
  base              = 'demo_output/workspace'
  registry          = 'config/routines.json'
  agentRoster       = 'demo_output/agent_roster.json'
  stateDir          = 'demo_output/state'
  logDir            = 'demo_output/logs'
  board             = 'demo_output/routine_health_board.html'
  alerts            = 'demo_output/ALERTS.md'
  collectorTaskName = $base.collectorTaskName
  rules             = $base.rules
}
$cfgPath = Join-Path $out 'settings.json'
Write-Json $demoSettings $cfgPath

# 6. run the real collector
$collector = Join-Path $repo 'collector\collect_routine_health.ps1'
$log = & $collector -ConfigPath $cfgPath -TaskSnapshot $snapshot -NoToast
$lines = @("DEMO RUN $($now.ToString('yyyy-MM-dd HH:mm')) - synthetic data only, no Task Scheduler / agent app", '',
           "collector/collect_routine_health.ps1 -TaskSnapshot demo_output/task_scheduler_snapshot.json -NoToast", '')
$lines += @($log | ForEach-Object { ([string]$_).Replace($repo + '\', '').Replace('\', '/') })
$lines += ''
$lines += 'Board  -> demo_output/routine_health_board.html'
$lines += 'Alerts -> demo_output/ALERTS.md'
$lines | ForEach-Object { Write-Output $_ }
$lines | Set-Content -LiteralPath (Join-Path $out 'demo_report.txt') -Encoding UTF8
