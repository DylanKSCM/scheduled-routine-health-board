<#
  Routine Health Board - collector
  Reads the Windows Task Scheduler fleet live (or from a snapshot file), merges
  the scheduled AI-agent routine roster snapshot, checks each routine's OUTPUT
  artifact for freshness, rolls the result into a rolling history, and renders
  the single-file dashboard.

  Run:  powershell -NoProfile -ExecutionPolicy Bypass -File collector\collect_routine_health.ps1
        [-ConfigPath <settings.json>] [-TaskSnapshot <tasks.json>] [-NoToast]

  Every path and rule comes from config\settings.json (see README).
  -TaskSnapshot reads the Windows fleet from a JSON file instead of Task Scheduler,
  which is how the demo runs with no Task Scheduler access.
#>
param(
  [string]$ConfigPath,
  [string]$TaskSnapshot,
  [switch]$NoToast
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $ConfigPath) { $ConfigPath = Join-Path $repoRoot 'config\settings.json' }
$settings = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$rules    = $settings.rules

# Relative paths in settings.json are relative to the repo root.
function Resolve-RepoPath([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return $null }
  $p = $p -replace '/', '\'
  if ([System.IO.Path]::IsPathRooted($p)) { return $p }
  return (Join-Path $repoRoot $p)
}

$stateDir = Resolve-RepoPath $settings.stateDir
if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir | Out-Null }

# Prune launcher logs older than logRetentionDays. Safe to run first: the current
# run's log is minutes old, so it can never be the one removed.
$logDir = Resolve-RepoPath $settings.logDir
if ($logDir -and (Test-Path -LiteralPath $logDir)) {
  Get-ChildItem -LiteralPath $logDir -Filter 'collect_*.log' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-[int]$rules.logRetentionDays) } |
    ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop } catch { } }
}

$cfg      = Get-Content -LiteralPath (Resolve-RepoPath $settings.registry) -Raw -Encoding UTF8 | ConvertFrom-Json
$roster   = Get-Content -LiteralPath (Resolve-RepoPath $settings.agentRoster) -Raw -Encoding UTF8 | ConvertFrom-Json
$base     = Resolve-RepoPath $settings.base
$now      = Get-Date
$today    = $now.ToString('yyyy-MM-dd')

# ---- severity model -------------------------------------------------------
$sev = @{ 'ok' = 0; 'running' = 0; 'skip' = 1; 'unknown' = 1; 'warn' = 2; 'fail' = 3; 'miss' = 4; 'off' = -1 }

# Task Scheduler reports informational HRESULTs in LastTaskResult. These are
# status, NOT exit codes, and treating them as failures is a false-alarm factory:
# a recon pass can run 72 minutes, so a 15-minute collector will catch tasks
# mid-flight constantly and every sample would read 267009 as a crash.
$schedInfo = @{
  267008 = 'ready'; 267009 = 'running'; 267010 = 'disabled'; 267011 = 'has not run yet'
  267012 = 'no more scheduled runs'; 267014 = 'terminated by the scheduler'; 267015 = 'no valid triggers'
}

# Hours of grace to add for non-publishing days. The upstream data source publishes
# nothing on the configured weekendDays, so a Sunday reading of a Friday artifact
# is 36h old and looks stale when it is simply the weekend - the same rule the
# recon passes already follow by exiting early when no exports were published.
# A weekday on which the source published nothing counts like a weekend day. The fleet
# had no data to act on, so a downstream "stale output" reading is an artifact of
# the calendar, not a fault: on Thanksgiving 2026-11-26 NINE rows warned for this
# reason alone and not one of them was broken.
#
# MEASURED, never predicted. A hardcoded federal-holiday list would have been
# wrong in both directions - exports flowed normally on Juneteenth, Labor Day,
# Columbus Day and Veterans Day 2026, so granting grace on those days would have
# masked a real failure. Across the last 129 weekdays this test fires on exactly
# two, 07-03 (Jul 4 observed) and 11-26 (Thanksgiving), and on nothing else.
#
# An ABSENT day folder grants nothing: those are archive gaps from before the
# archive existed, and a folder missing on a live weekday is itself a fault.
# TODAY never counts - this morning's own staleness is exactly what we want to
# see. And when the export source itself is what failed, the export routines'
# own rows carry that, so downstream rows staying quiet points at the cause
# instead of lighting up nine rows that only repeat it.
# The day folder and file pattern come from rules.noDataDay in settings.json.
function Test-NoExportDay([datetime]$d) {
  if ($d.Date -ge $now.Date) { return $false }
  $nd = $rules.noDataDay
  if (-not $nd -or -not $nd.folder) { return $false }
  $rel = ([string]$nd.folder).Replace('{YYYY}', $d.ToString('yyyy')).Replace('{Mon}', $d.ToString('MMM')).Replace('{MM-DD}', $d.ToString('MM-dd')) -replace '/', '\'
  $p = Join-Path $base $rel
  if (-not (Test-Path -LiteralPath $p)) { return $false }
  return (@(Get-ChildItem -LiteralPath $p -Filter ([string]$nd.filter) -File -ErrorAction SilentlyContinue).Count -eq 0)
}

function Get-GraceHours([datetime]$from, [datetime]$to) {
  $h = 0; $d = $from.Date
  while ($d -le $to.Date) {
    if (@($rules.weekendDays) -contains $d.DayOfWeek.ToString()) { $h += 24 }
    elseif (Test-NoExportDay $d) { $h += 24 }   # elseif: never double-count
    $d = $d.AddDays(1)
  }
  return $h
}

function Resolve-Tokens([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return $null }
  $p = $p.Replace('{YYYY}',       $now.ToString('yyyy'))
  $p = $p.Replace('{Mon}',        $now.ToString('MMM'))
  $p = $p.Replace('{MM-DD}',      $now.ToString('MM-dd'))
  $p = $p.Replace('{YYYY-MM-DD}', $now.ToString('yyyy-MM-dd'))
  # {HOME} reaches run logs kept outside the synced folder on purpose
  $p = $p.Replace('{HOME}',       $env:USERPROFILE)
  return $p
}

# Newest file matching a (possibly wildcarded) path. Returns $null if none.
function Get-NewestMatch([string]$relative) {
  $rel = Resolve-Tokens $relative
  if (-not $rel) { return $null }
  $rel = $rel -replace '/', '\'
  if ([System.IO.Path]::IsPathRooted($rel)) { $full = $rel } else { $full = Join-Path $base $rel }
  try {
    $hit = Get-ChildItem -Path $full -File -ErrorAction SilentlyContinue |
           Sort-Object LastWriteTime -Descending | Select-Object -First 1
    return $hit
  } catch { return $null }
}

# ---- Windows fleet, read live (or from -TaskSnapshot) ---------------------
$winInfo = @{}
if ($TaskSnapshot) {
  # Same fields Get-ScheduledTask / Get-ScheduledTaskInfo give, saved as JSON:
  # [{ "TaskName", "State", "LastRunTime", "LastTaskResult", "NextRunTime" }]
  # Assign first: PS 5.1's ConvertFrom-Json emits a JSON array as ONE pipeline object.
  $snap = Get-Content -LiteralPath $TaskSnapshot -Raw -Encoding UTF8 | ConvertFrom-Json
  foreach ($t in $snap) {
    $winInfo[$t.TaskName] = [PSCustomObject]@{
      State   = [string]$t.State
      Last    = $(if ($t.LastRunTime) { [datetime]$t.LastRunTime } else { $null })
      Result  = $t.LastTaskResult
      Next    = $(if ($t.NextRunTime) { [datetime]$t.NextRunTime } else { $null })
    }
  }
} else {
  foreach ($t in (Get-ScheduledTask -ErrorAction SilentlyContinue)) {
    if (-not $winInfo.ContainsKey($t.TaskName)) {
      $i = $null
      try { $i = $t | Get-ScheduledTaskInfo -ErrorAction Stop } catch { }
      $winInfo[$t.TaskName] = [PSCustomObject]@{
        State   = [string]$t.State
        Last    = $(if ($i) { $i.LastRunTime } else { $null })
        Result  = $(if ($i) { $i.LastTaskResult } else { $null })
        Next    = $(if ($i) { $i.NextRunTime } else { $null })
      }
    }
  }
}

# ---- AI-agent fleet, from snapshot ----------------------------------------
$agentInfo = @{}
foreach ($r in $roster.tasks) { $agentInfo[$r.task] = $r }
$rosterAgeHours = [math]::Round(($now - [datetime]$roster.syncedAt).TotalHours, 1)
# Past this, the snapshot can no longer prove an agent routine did or did not run.
$rosterStale    = $rosterAgeHours -gt [double]$rules.rosterStaleHours

# ---- registry drift -------------------------------------------------------
# A routine added in the agent app is invisible to this board until someone
# adds it to routines.json. One pilot routine sat unmonitored that way for days,
# so the gap is reported rather than left to be noticed by accident.
$registeredAgent = @($cfg.routines | Where-Object { $_.fleet -eq 'agent' } | ForEach-Object { $_.task })
# Disabled routines (finished one-time checks, retired contests) have nothing to
# watch, so only enabled ones count as drift (2026-11-23; five finished one-time
# checks were otherwise reported every night forever).
$drift = @($roster.tasks | Where-Object { $_.enabled -ne $false -and $registeredAgent -notcontains $_.task } | ForEach-Object { $_.task })

# ---- evaluate -------------------------------------------------------------
$rows = @()
foreach ($r in $cfg.routines) {

  $lastRun = $null; $exit = $null; $next = $null; $enabled = $true; $src = ''; $isRunning = $false

  if ($r.fleet -eq 'windows') {
    $src = 'Task Scheduler'
    if ($winInfo.ContainsKey($r.task)) {
      $w = $winInfo[$r.task]
      $enabled = ($w.State -ne 'Disabled')
      $exit    = $w.Result
      $next    = $w.Next
      $isRunning = ($w.State -eq 'Running') -or ($exit -eq 267009)
      if ($w.Last -and $w.Last.Year -gt 2000) { $lastRun = $w.Last }
    } else { $src = 'MISSING from Task Scheduler' }
  } else {
    $src = "agent routines (snapshot ${rosterAgeHours}h old)"
    if ($agentInfo.ContainsKey($r.task)) {
      $c = $agentInfo[$r.task]
      $enabled = [bool]$c.enabled
      if ($c.lastRunAt) { $lastRun = ([datetime]$c.lastRunAt).ToLocalTime() }
      if ($c.nextRunAt) { $next    = ([datetime]$c.nextRunAt).ToLocalTime() }
    } else { $src = 'MISSING from agent roster' }
  }

  # --- output artifact -----------------------------------------------------
  $outPath = $null; $outAge = $null; $outWired = $false
  if ($r.output) {
    $outWired = $true
    $hit = Get-NewestMatch $r.output
    if ($hit) {
      $outPath = $hit.FullName.Replace($base.Replace('/','\') + '\', '')
      $outAge  = [math]::Round(($now - $hit.LastWriteTime).TotalHours, 1)
    }
  }

  # --- verdict -------------------------------------------------------------
  $state = 'ok'; $why = ''; $idleWhy = ''
  $runAge = $null
  if ($lastRun) { $runAge = [math]::Round(($now - $lastRun).TotalHours, 1) }

  # An agent routine's "fired" column comes from the agent roster, which is a
  # SNAPSHOT: it cannot distinguish "never ran" from "ran after the snapshot was
  # taken", and judging anyway invents MISSED alerts for routines that fired
  # normally. But staleness is PER ROUTINE, not global - the snapshot recorded
  # each routine's nextRunAt, and until that moment passes the recorded lastRunAt
  # is still the truth. So a snapshot taken last night is perfectly good for a
  # routine not due again until tomorrow, and only expires for routines that have
  # since come due. The output check reads the live filesystem and is always valid.
  $canJudgeFired = $true
  if ($r.fleet -eq 'agent' -and $rosterStale) {
    $canJudgeFired = ($next -ne $null -and $now -lt $next)
  }

  if (-not $enabled) {
    $state = 'off'; $why = 'disabled'
  } else {
    # 1. did it fire?
    $weekdayOnly = ($r.PSObject.Properties.Name -contains 'weekdayOnly' -and $r.weekdayOnly)

    if ($canJudgeFired) {
      $maxAge = $r.maxAgeHours
      if ($weekdayOnly -and $lastRun) { $maxAge += (Get-GraceHours $lastRun $now) }
      if (-not $lastRun) {
        # A routine added today has no run history yet. That is not a miss until
        # its first scheduled run has actually come and gone.
        if ($next -and $now -lt $next) {
          $state = 'unknown'
          $why = "no run recorded yet; first run due $(([datetime]$next).ToString('MM-dd HH:mm'))"
        } else {
          $state = 'miss'; $why = 'never recorded a run'
        }
      } elseif ($runAge -gt $maxAge) {
        $state = 'miss'; $why = "last run $($runAge)h ago, over the $($maxAge)h limit"
      }
    }

    # 2. did it exit clean?
    if ($isRunning) {
      # In flight right now. Its exit code is a status marker and its output is
      # mid-write, so neither tells us anything yet - judge it on the next pass.
      $state = 'running'; $why = 'currently running'
    } elseif ($state -ne 'miss' -and $null -ne $exit -and $exit -ne 0) {
      $skip = @(); if ($r.PSObject.Properties.Name -contains 'exitSkip' -and $r.exitSkip) { $skip = @($r.exitSkip) }
      $warn = @(); if ($r.PSObject.Properties.Name -contains 'exitWarn' -and $r.exitWarn) { $warn = @($r.exitWarn) }
      if ($exit -eq 267014) {
        $state = 'warn'; $why = 'terminated by the scheduler - check the execution time limit'
      } elseif ($exit -le [int]::MaxValue -and $schedInfo.ContainsKey([int]$exit)) {
        # Informational scheduler status, not a process exit code. Leave the
        # verdict to the fired and produced checks.
        $why = "scheduler status: $($schedInfo[[int]$exit])"
      } elseif ($skip -contains $exit) {
        $state = 'skip'; $why = "exit $exit - $($r.exitNote)"
      } elseif ($warn -contains $exit) {
        $state = 'warn'; $why = "exit $exit - $($r.exitNote)"
      } else {
        $state = 'fail'; $why = "exit code $exit"
      }
    }

    # 3. did it produce? (never downgrades a worse verdict; skipped while running)
    # An hourly routine files nothing overnight, so a bound tight enough to catch
    # a single missed slot would cry wolf every night. freshFromHour and
    # freshUntilHour (local hours, both inclusive) limit the check to the window
    # in which the routine is genuinely expected to have filed something recently.
    # Outside it the produce column is reported idle rather than guessed at.
    $produced = ($outWired -and -not $isRunning)
    if ($produced) {
      $fromH = $null; $untilH = $null
      if ($r.PSObject.Properties.Name -contains 'freshFromHour'  -and $null -ne $r.freshFromHour)  { $fromH  = [int]$r.freshFromHour }
      if ($r.PSObject.Properties.Name -contains 'freshUntilHour' -and $null -ne $r.freshUntilHour) { $untilH = [int]$r.freshUntilHour }
      if (($null -ne $fromH -and $now.Hour -lt $fromH) -or ($null -ne $untilH -and $now.Hour -gt $untilH)) {
        $produced = $false
        $lo = $(if ($null -ne $fromH)  { '{0:00}:00' -f $fromH }  else { 'start of day' })
        $hi = $(if ($null -ne $untilH) { '{0:00}:59' -f $untilH } else { 'end of day' })
        $idleWhy = "output check idle outside $lo-$hi"
      }
    }
    if ($produced) {
      $prodWhy = ''
      $fresh = $r.freshHours
      if ($weekdayOnly -and $outAge -ne $null) {
        $fresh += (Get-GraceHours $now.AddHours(-$outAge) $now)
      }
      if (-not $outPath) { $prodWhy = 'no output file found' }
      elseif ($outAge -gt $fresh) { $prodWhy = "output $($outAge)h old, stale past $($fresh)h" }
      if ($prodWhy -and $sev[$state] -lt $sev['warn']) {
        $state = 'warn'; $why = $prodWhy
      } elseif ($prodWhy -and -not $why) { $why = $prodWhy }
    }

    # 4. with the fired check suppressed, say honestly what is left standing.
    # $produced, not $outWired: a wired check that sat outside its window proved
    # nothing, so there is no verified output to lean on here either.
    if (-not $canJudgeFired -and $state -eq 'ok') {
      if ($produced) {
        $why = "output fresh; fired-check skipped (roster $($rosterAgeHours)h old, this routine has since come due)"
      } else {
        $state = 'unknown'
        $leftWhy = $(if ($idleWhy) { $idleWhy } else { 'no output check is wired' })
        $why = "not verifiable: roster is $($rosterAgeHours)h old, this routine has since come due, and $leftWhy"
      }
    }
  }
  if (-not $why -and $idleWhy) { $why = "ran clean; $idleWhy" }
  # Never claim fresh output for a routine that has no output check. With a stale
  # roster step 4 already said so; with a FRESH one this line is the only thing
  # standing between an unwired routine and a row that reads fully verified.
  if (-not $why -and -not $outWired) { $why = 'ran clean; no output check wired' }
  if (-not $why) { $why = 'ran clean, output fresh' }

  $rows += [PSCustomObject]@{
    id        = $r.id
    name      = $r.name
    fleet     = $r.fleet
    stream    = $r.stream
    task      = $r.task
    source    = $src
    state     = $state
    why       = $why
    lastRun   = $(if ($lastRun) { $lastRun.ToString('yyyy-MM-dd HH:mm') } else { $null })
    runAgeH   = $runAge
    exitCode  = $exit
    nextRun   = $(if ($next) { ([datetime]$next).ToString('MM-dd HH:mm') } else { $null })
    outWired  = $outWired
    outPath   = $outPath
    outAgeH   = $outAge
  }
}

# ---- history roll-up ------------------------------------------------------
$histPath = Join-Path $stateDir 'history.json'
$hist = @{}
if (Test-Path -LiteralPath $histPath) {
  $raw = Get-Content -LiteralPath $histPath -Raw -Encoding UTF8 | ConvertFrom-Json
  foreach ($p in $raw.PSObject.Properties) {
    $inner = @{}
    foreach ($d in $p.Value.PSObject.Properties) { $inner[$d.Name] = $d.Value }
    $hist[$p.Name] = $inner
  }
}
$cutoff = $now.AddDays(-[int]$rules.historyDays).ToString('yyyy-MM-dd')
foreach ($row in $rows) {
  if (-not $hist.ContainsKey($row.id)) { $hist[$row.id] = @{} }
  $prev = $hist[$row.id][$today]
  # keep the WORST state seen today, so an afternoon green can't hide a morning failure
  if ($null -eq $prev -or $sev[$row.state] -gt $sev[[string]$prev]) { $hist[$row.id][$today] = $row.state }
  foreach ($k in @($hist[$row.id].Keys)) { if ($k -lt $cutoff) { $hist[$row.id].Remove($k) } }
}
($hist | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $histPath -Encoding UTF8

# ---- assemble payload -----------------------------------------------------
$days = @()
for ($i = [int]$rules.ribbonDays - 1; $i -ge 0; $i--) { $days += $now.AddDays(-$i).ToString('yyyy-MM-dd') }

$ribbon = @{}
foreach ($row in $rows) {
  $cells = @()
  foreach ($d in $days) {
    $v = $null
    if ($hist.ContainsKey($row.id) -and $hist[$row.id].ContainsKey($d)) { $v = [string]$hist[$row.id][$d] }
    $cells += $v
  }
  $ribbon[$row.id] = $cells
}

# NOTE: @() is required - PS 5.1 returns $null for .Count on a single PSCustomObject.
$counts = @{
  total  = @($rows | Where-Object { $_.state -ne 'off' }).Count
  ok     = @($rows | Where-Object { $_.state -eq 'ok'   }).Count
  running= @($rows | Where-Object { $_.state -eq 'running' }).Count
  warn   = @($rows | Where-Object { $_.state -eq 'warn' }).Count
  fail   = @($rows | Where-Object { $_.state -eq 'fail' }).Count
  miss   = @($rows | Where-Object { $_.state -eq 'miss' }).Count
  skip   = @($rows | Where-Object { $_.state -eq 'skip' }).Count
  off    = @($rows | Where-Object { $_.state -eq 'off'  }).Count
  unknown= @($rows | Where-Object { $_.state -eq 'unknown' }).Count
  unwired= @($rows | Where-Object { -not $_.outWired -and $_.state -ne 'off' }).Count
}

$payload = [PSCustomObject]@{
  generatedAt     = $now.ToString('yyyy-MM-dd HH:mm:ss')
  boardStaleAfterMinutes = [int]$rules.boardStaleAfterMinutes
  collectorTask   = [string]$settings.collectorTaskName
  rosterSyncedAt  = ([datetime]$roster.syncedAt).ToString('yyyy-MM-dd HH:mm')
  rosterAgeHours  = $rosterAgeHours
  rosterStale     = $rosterStale
  drift           = $drift
  days            = $days
  counts          = $counts
  ribbon          = $ribbon
  rows            = $rows
}

$json = $payload | ConvertTo-Json -Depth 6 -Compress
Set-Content -LiteralPath (Join-Path $stateDir 'routine_health.json') -Value $json -Encoding UTF8

# ---- render the board -----------------------------------------------------
$tplPath = Join-Path $repoRoot 'board\board_template.html'
$outHtml = Resolve-RepoPath $settings.board
$outDir  = Split-Path -Parent $outHtml
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
$tpl = Get-Content -LiteralPath $tplPath -Raw -Encoding UTF8
$rendered = $tpl.Replace('/*__DATA__*/null', $json)
Set-Content -LiteralPath $outHtml -Value $rendered -Encoding UTF8

# ---- alerting ------------------------------------------------------------
# Fires only on a TRANSITION: a routine that got worse since the last
# collection, or one that recovered. Steady state is silent, so a failure that
# sits unfixed for a day does not produce 56 toasts.

function Get-Fix($row) {
  $f = $cfg.fixes
  if ($f.PSObject.Properties.Name -contains $row.id -and $f.($row.id)) { return $f.($row.id) }
  if ($row.fleet -eq 'agent') { return ($f.'_default_agent').Replace('<task>', $row.task) }
  return $f.'_default_windows'
}

function Show-Toast([string]$title, [string]$body) {
  if ($NoToast) { return }
  try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]
    $esc = { param($s) $s -replace '&','&amp;' -replace '<','&lt;' -replace '>','&gt;' }
    $xml = '<toast><visual><binding template="ToastGeneric"><text>' + (& $esc $title) +
           '</text><text>' + (& $esc $body) + '</text></binding></visual></toast>'
    $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
    $doc.LoadXml($xml)
    $t = New-Object Windows.UI.Notifications.ToastNotification $doc
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier(
      '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe').Show($t)
  } catch { Write-Output ("  (toast failed: {0})" -f $_.Exception.Message) }
}

$alertPath = Join-Path $stateDir 'alerts.json'
$prev = @{}
if (Test-Path -LiteralPath $alertPath) {
  $pr = Get-Content -LiteralPath $alertPath -Raw -Encoding UTF8 | ConvertFrom-Json
  foreach ($p in $pr.PSObject.Properties) {
    $v = $p.Value
    if ($v -is [string]) { $prev[$p.Name] = @{ state = $v; since = $null; alerted = $true } }
    else { $prev[$p.Name] = @{ state = [string]$v.state; since = $v.since; alerted = [bool]$v.alerted } }
  }
}

# 'running' and 'unknown' are NOT verdicts - they mean "cannot tell yet". Scoring
# them as recoveries made a 4x-daily recon flap WARN/RECOVERED 8x a day: each pass
# started (-> running, read as recovered) and finished (-> warn, read as new).
# So they are skipped entirely and the last DECIDED state carries forward.
$undecided = @('running','unknown','off')

$worse = @(); $better = @(); $ledger = @{}
foreach ($row in $rows) {
  $was = $null; if ($prev.ContainsKey($row.id)) { $was = $prev[$row.id] }

  if ($undecided -contains $row.state) {
    if ($was) { $ledger[$row.id] = $was }     # carry forward, decide nothing
    continue
  }

  $isBad  = $sev[$row.state] -ge 2
  $wasBad = $was -and ($sev[$was.state] -ge 2)

  if (-not $isBad) {
    if ($wasBad -and $was.alerted) { $better += $row }
    $ledger[$row.id] = @{ state = $row.state; since = $null; alerted = $false }
    continue
  }

  # Bad. Start or continue a dwell, and re-arm on an escalation.
  $since   = $now
  $alerted = $false
  $escalated = $wasBad -and ($sev[$row.state] -gt $sev[$was.state])
  if ($wasBad -and -not $escalated) {
    if ($was.since) { $since = [datetime]$was.since }
    $alerted = $was.alerted
  }

  # Some routines are expected to sit bad for a while: a guardian check can report
  # a stale report from 06:00 until the 09:30 build. Only alert once it persists.
  $dwellMin = 0
  if ($r = $cfg.routines | Where-Object { $_.id -eq $row.id } | Select-Object -First 1) {
    if ($r.PSObject.Properties.Name -contains 'alertAfterMinutes' -and $r.alertAfterMinutes) { $dwellMin = [int]$r.alertAfterMinutes }
  }
  $heldFor = ($now - $since).TotalMinutes

  if ((-not $alerted) -and $heldFor -ge $dwellMin) {
    $worse += $row
    $alerted = $true
  }
  $ledger[$row.id] = @{ state = $row.state; since = $since.ToString('o'); alerted = $alerted }
}

if ($worse.Count -gt 0 -or $better.Count -gt 0) {
  $md = Resolve-RepoPath $settings.alerts
  if (-not (Test-Path -LiteralPath $md)) {
    Set-Content -LiteralPath $md -Encoding UTF8 -Value @(
      '# Routine alerts',
      '',
      'Newest first. Written by collect_routine_health.ps1 on a state change only.',
      '')
  }
  $entry = New-Object System.Collections.Generic.List[string]
  foreach ($row in $worse) {
    $hdr = "## {0} - {1}: {2}" -f $now.ToString('yyyy-MM-dd HH:mm'), $row.name, $row.state.ToUpper()
    $entry.Add($hdr)
    $entry.Add('')
    $entry.Add(("**What happened:** {0}" -f $row.why))
    if ($row.lastRun) { $entry.Add(("**Last run:** {0}  **Exit:** {1}" -f $row.lastRun, $(if ($null -ne $row.exitCode) { $row.exitCode } else { 'n/a' }))) }
    if ($row.outPath) { $entry.Add(("**Output:** {0} ({1}h old)" -f $row.outPath, $row.outAgeH)) }
    $entry.Add('')
    $entry.Add(("**Fix:** {0}" -f (Get-Fix $row)))
    $entry.Add('')
  }
  foreach ($row in $better) {
    $entry.Add(("## {0} - {1}: RECOVERED" -f $now.ToString('yyyy-MM-dd HH:mm'), $row.name))
    $entry.Add('')
    $entry.Add(("Back to {0}. {1}" -f $row.state, $row.why))
    $entry.Add('')
  }
  # newest first: splice the new block under the heading
  $old = @(Get-Content -LiteralPath $md -Encoding UTF8)
  $head = $old[0..3]; $tail = @(); if ($old.Count -gt 4) { $tail = $old[4..($old.Count-1)] }
  Set-Content -LiteralPath $md -Encoding UTF8 -Value ($head + $entry.ToArray() + $tail)

  if ($worse.Count -eq 1) {
    $r = $worse[0]
    $fix = Get-Fix $r
    $first = ($fix -split '(?<=\.)\s')[0]
    Show-Toast ("{0}: {1}" -f $r.name, $r.state.ToUpper()) ("{0}  FIX: {1}" -f $r.why, $first)
  } elseif ($worse.Count -gt 1) {
    $names = ($worse | ForEach-Object { $_.name }) -join ', '
    Show-Toast ("{0} routines need attention" -f $worse.Count) ("{0}. Fixes are in ALERTS.md." -f $names)
  }
  if ($better.Count -gt 0 -and $worse.Count -eq 0) {
    Show-Toast ("Recovered: {0}" -f (($better | ForEach-Object { $_.name }) -join ', ')) 'Back to healthy.'
  }

  foreach ($row in $worse)  { Write-Output ("  ALERT  [{0}] {1} - {2}" -f $row.state.ToUpper(), $row.name, $row.why) }
  foreach ($row in $better) { Write-Output ("  CLEAR  {0}" -f $row.name) }
}

# ledger of decided states + dwell, so steady state stays silent
($ledger | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $alertPath -Encoding UTF8

if ($drift.Count -gt 0) {
  Write-Output ("  DRIFT  {0} agent routine(s) not in routines.json: {1}" -f $drift.Count, ($drift -join ', '))
}

Write-Output ("Routine Health Board written: {0}" -f $outHtml)
Write-Output ("  {0} active | ok {1} | warn {2} | fail {3} | missed {4} | skipped {5} | disabled {6}" -f `
  $counts.total, $counts.ok, $counts.warn, $counts.fail, $counts.miss, $counts.skip, $counts.off)
foreach ($row in ($rows | Where-Object { $_.state -eq 'fail' -or $_.state -eq 'miss' })) {
  Write-Output ("  [{0}] {1} - {2}" -f $row.state.ToUpper(), $row.name, $row.why)
}
