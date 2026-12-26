# Fetches SpaceX launches, rates jellyfish visibility, writes data.js for the dashboard,
# and keeps ntfy alerts queued on the server so they arrive even if this PC is asleep.
param(
  [string]$DataDir = $PSScriptRoot,   # where config.json, state.json and data.js live
  [string]$LaunchFile,                # test only: read launches from a file
  [string]$Now,                       # test only: pretend it is this time
  [switch]$NoSend                     # test only: print alerts instead of sending
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$utf8 = New-Object Text.UTF8Encoding $false
$nowUtc = if ($Now) { [DateTimeOffset]::Parse($Now).UtcDateTime } else { [DateTime]::UtcNow }
$cfg = Get-Content "$DataDir\config.json" -Raw | ConvertFrom-Json
if ($env:NTFY_TOPIC) { $cfg.topic = $env:NTFY_TOPIC.Trim() }
if (-not $NoSend -and $cfg.topic -notmatch '^[-_A-Za-z0-9]{12,64}$') { throw 'The NTFY_TOPIC secret is missing or not a valid channel name' }
$agent = 'launch-dashboard/1.0'

function Write-Log($text) {
  $file = "$DataDir\checker.log"
  if ((Test-Path $file) -and (Get-Item $file).Length -gt 300KB) { Move-Item $file "$file.old" -Force }
  Add-Content -Path $file -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $text) -Encoding UTF8
  Write-Output $text
}
function Save-Text($path, $text) {
  [IO.File]::WriteAllText("$path.tmp", $text, $utf8)
  Move-Item "$path.tmp" $path -Force
}
function ConvertTo-Utc($s) { [DateTimeOffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime }
function Get-Compass($deg) {
  @('north','north-northeast','northeast','east-northeast','east','east-southeast','southeast','south-southeast',
    'south','south-southwest','southwest','west-southwest','west','west-northwest','northwest','north-northwest')[[int][Math]::Round($deg / 22.5) % 16]
}
function Get-Azimuths($name, $orbit, $location) {
  # Launch direction is rarely published, so infer it from the mission.
  if ($location -match 'Vandenberg') { return @(160, 195) }
  if ($location -match 'Starbase|Boca Chica') { return @(97) }
  if ($name -match 'Starlink Group (\d+)-') { if (@('6','12') -contains $Matches[1]) { return @(124) } else { return @(43) } }
  if ($name -match 'Dragon|Crew-|CRS-|Cygnus|Axiom|Amazon Leo|Kuiper|GPS' -or $orbit -match 'ISS') { return @(45) }
  if ($orbit -match 'GTO|GEO|GSO') { return @(92) }
  if ($orbit -match 'SSO|PO') { return @(165) }
  return @(45, 92, 124)
}
function Get-Rating($score) {
  if ($score -ge 0.7) { 'Excellent' } elseif ($score -ge 0.45) { 'Good' } elseif ($score -ge 0.15) { 'Possible' } else { 'Unlikely' }
}
function Get-Clouds($lat, $lon, $az, $when) {
  # Forecast at home and 80 km toward the plume, since it sits low on the horizon.
  # Coordinates are rounded to about 10 km for privacy.
  if (($when - $nowUtc).TotalDays -gt 14) { return $null }
  try {
    $p = [Jelly]::Destination($lat, $lon, $az, 80)
    $la = '{0:N1},{1:N1}' -f $lat, $p[0]; $lo = '{0:N1},{1:N1}' -f $lon, $p[1]
    $u = "https://api.open-meteo.com/v1/forecast?latitude=$la&longitude=$lo&hourly=cloud_cover_low,cloud_cover_mid,cloud_cover_high&timezone=GMT&forecast_days=16"
    $w = Invoke-RestMethod $u -UserAgent $agent -TimeoutSec 30
    $key = $when.AddMinutes(30).ToString('yyyy-MM-ddTHH:00')
    $vals = foreach ($site in $w) {
      $i = [array]::IndexOf($site.hourly.time, $key)
      if ($i -ge 0 -and $null -ne $site.hourly.cloud_cover_low[$i]) {
        100 * (1 - (1 - $site.hourly.cloud_cover_low[$i] / 100) * (1 - $site.hourly.cloud_cover_mid[$i] / 100) * (1 - $site.hourly.cloud_cover_high[$i] / 200))
      }
    }
    if ($vals) { return [int](($vals | Measure-Object -Average).Average) }
  } catch { Write-Log "Cloud forecast unavailable: $($_.Exception.Message)" | Out-Null }
  return $null
}
function Get-CloudWord($c) {
  if ($null -eq $c) { 'cloud forecast not available yet' } elseif ($c -lt 25) { 'mostly clear' } elseif ($c -lt 60) { 'partly cloudy' } elseif ($c -lt 85) { 'mostly cloudy' } else { 'overcast' }
}
function Send-Ntfy($seq, $title, $message, $at, $click) {
  $body = @{ topic = $cfg.topic; title = $title; message = $message; priority = [int]$cfg.priority; tags = @('rocket'); sequence_id = $seq }
  if ($click) { $body.click = $click }
  if ($at) { $body.delay = [string][int64]($at - [DateTime]'1970-01-01').TotalSeconds }
  if ($NoSend) { Write-Output "SEND $seq at $(if ($at) { $at.ToString('u') } else { 'now' }) | $title | $message" | Out-Host; return }
  Invoke-RestMethod $cfg.server -Method Post -Body $utf8.GetBytes(($body | ConvertTo-Json)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 30 | Out-Null
}
function Remove-Ntfy($seq) {
  if ($NoSend) { "CANCEL $seq" | Out-Host; return }
  Invoke-RestMethod "$($cfg.server)/$($cfg.topic)/$seq" -Method Delete -TimeoutSec 30 | Out-Null
}

# Only one copy at a time.
$mutex = New-Object Threading.Mutex $false, 'Local\JellyfishWatch'
try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) { exit 0 }
try {
  Add-Type -TypeDefinition (Get-Content "$PSScriptRoot\Visibility.cs" -Raw) -ReferencedAssemblies System.Core

  if ($LaunchFile) { $raw = Get-Content $LaunchFile -Raw | ConvertFrom-Json }
  else {
    # Cloud machines share addresses, so the free launch service may briefly refuse us.
    for ($try = 1; ; $try++) {
      try { $raw = Invoke-RestMethod 'https://ll.thespacedevs.com/2.3.0/launches/upcoming/?lsp__name=SpaceX&limit=40&mode=detailed' -UserAgent $agent -TimeoutSec 45; break }
      catch { if ($try -ge 3) { throw }; Start-Sleep 20 }
    }
  }
  if ($null -eq $raw.results) { throw 'Launch service returned no list' }

  $launches = foreach ($l in $raw.results) {
    $net = ConvertTo-Utc $l.net
    $precise = $l.net_precision.id -le 1
    $done = @('Success','Failure','Partial Failure','In Flight','Deployed') -contains $l.status.abbrev
    if ($net -lt $nowUtc.AddHours(-2) -and $precise) { continue }
    $padLat = [double]$l.pad.latitude; $padLon = [double]$l.pad.longitude
    $orbit = "$($l.mission.orbit.abbrev) $($l.mission.orbit.name)"
    $o = [ordered]@{
      id = $l.id; name = ($l.name -replace '^[^|]*\|\s*', ''); rocket = $l.rocket.configuration.name
      net = $net.ToString('yyyy-MM-ddTHH:mm:ssZ'); precise = $precise; precision = $l.net_precision.name
      status = $l.status.abbrev; done = $done; pad = $l.pad.name; location = $l.pad.location.name
      mission = $l.mission.description; stream = $null
      rating = $null; geometry = 0.0; score = 0.0; clouds = $null; cloudWord = $null
      reason = $null; look = $null; slip = $null; path = @()
    }
    $v = @($l.vid_urls | Where-Object { $_.url -match '^https?://' } | Sort-Object priority -Descending)
    if ($v.Count) { $o.stream = $v[0].url }

    if ($precise) {
      $azs = @(Get-Azimuths $l.name $orbit $l.pad.location.name)
      $res = @($azs | ForEach-Object { [Jelly]::Evaluate($cfg.latitude, $cfg.longitude, $padLat, $padLon, $_, $net) })
      $geo = ($res | Measure-Object Score -Average).Average
      $r = $res | Sort-Object Score -Descending | Select-Object -First 1
      $o.geometry = [Math]::Round($geo, 3)
      $o.path = @($r.Path | Where-Object { $_.El -gt -2 } | ForEach-Object { ,@($_.T, [Math]::Round($_.Az, 1), [Math]::Round($_.El, 1), [int]$_.Lit) })
      if ($geo -ge 0.15) {
        $c = Get-Clouds $cfg.latitude $cfg.longitude $r.BestAz $net
        $o.clouds = $c; $o.cloudWord = Get-CloudWord $c
        if ($null -ne $c) { $geo = $geo * (1 - $c / 100) }
        $o.look = [ordered]@{ direction = Get-Compass $r.BestAz; azimuth = [int]$r.BestAz; elevation = [int]$r.BestEl
          start = $r.StartT; end = $r.EndT; best = $r.BestT; directionGuess = ($azs.Count -gt 1) }
      }
      $o.score = [Math]::Round($geo, 3)
      $o.rating = Get-Rating $geo
      $o.reason = if ($r.MaxElevation -lt 1) { 'Too far away: it stays below your horizon.' }
        elseif ($o.geometry -ge 0.15) {
          if ($o.rating -eq 'Unlikely') { "The light is right, but the forecast is $($o.cloudWord)." }
          else { "Your sky is dark while the plume catches sunlight; $($o.cloudWord)." } }
        elseif ($r.SunElevation -gt -4) { 'Your sky will be too bright.' }
        elseif (-not $r.AnyLit) { "Too deep into the night for sunlight to reach the plume. You may still catch an orange streak low in the $(Get-Compass $r.BestAz)." }
        else { 'Only a brief or very low glimpse at best.' }

      # Would a slip inside the launch window make it better?
      $we = ConvertTo-Utc $l.window_end
      if ($we -gt $net -and ($we - $net).TotalHours -le 8) {
        $bestS = 0; $bestAt = $null
        for ($t = $net.AddMinutes(10); $t -le $we; $t = $t.AddMinutes(10)) {
          $s = ($azs | ForEach-Object { [Jelly]::Evaluate($cfg.latitude, $cfg.longitude, $padLat, $padLon, $_, $t).Score } | Measure-Object -Average).Average
          if ($s -gt $bestS) { $bestS = $s; $bestAt = $t }
        }
        if ($bestAt -and $bestS -ge 0.45 -and $bestS -gt $o.geometry + 0.2) {
          $o.slip = [ordered]@{ net = $bestAt.ToString('yyyy-MM-ddTHH:mm:ssZ'); rating = Get-Rating $bestS }
        }
      }
    }
    [pscustomobject]$o
  }
  $launches = @($launches | Sort-Object { $_.net })

  # ---- Alerts ----
  # state: key "<seq>" -> { at, net, hash }. An entry whose time has passed counts as delivered.
  $state = @{}
  if (Test-Path "$DataDir\state.json") {
    (Get-Content "$DataDir\state.json" -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $state[$_.Name] = $_.Value }
  }
  $wanted = @{}; $problems = 0
  $local = { param($u) [TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::SpecifyKind($u, 'Utc'), [TimeZoneInfo]::Local) }
  $seen = @{}
  foreach ($l in $launches) {
    $k = 'jf-' + $l.id.Substring(0, 8)
    $seen[$k] = $true
    $net = ConvertTo-Utc $l.net
    $day = $state["$k-d"]; $hour = $state["$k-h"]; $upd = $state["$k-u"]
    $told = @($day, $hour, $upd | Where-Object { $_ -and (ConvertTo-Utc $_.at) -le $nowUtc } | Sort-Object { ConvertTo-Utc $_.at }) | Select-Object -Last 1
    $go = $l.precise -and -not $l.done -and $l.status -ne 'Hold' -and $net -gt $nowUtc
    $sentNow = $false

    if ($go -and $l.look) {
      $when = (& $local $net).ToString('ddd MMM d, h:mm tt')
      $from = (& $local $net.AddSeconds($l.look.start)).ToString('h:mm tt'); $to = (& $local $net.AddSeconds($l.look.end)).ToString('h:mm tt')
      $where = "Look low in the $($l.look.direction), about $($l.look.elevation) degrees up, from $from to $to."
      $sky = "Sky: $($l.cloudWord)."
      $plans = @()
      $plans += ,@('d', $net.AddHours(-24), "Jellyfish chance: $($l.rating)", "$($l.name) lifts off $when. $where $sky")
      if ($l.score -ge 0.15) {
        $plans += ,@('h', $net.AddMinutes(-60), "Jellyfish in about an hour: $($l.rating)", "$($l.name) lifts off at $((& $local $net).ToString('h:mm tt')). $where $sky Check the stream for delays.")
      }
      foreach ($p in $plans) {
        $seq = "$k-$($p[0])"; $at = $p[1]; $old = $state[$seq]
        $slack = if ($p[0] -eq 'd') { 12 * 60 } else { 14 }
        if ($old -and (ConvertTo-Utc $old.at) -le $nowUtc -and [Math]::Abs(($net - (ConvertTo-Utc $old.net)).TotalMinutes) -le $slack) { continue } # already delivered
        if (($at - $nowUtc).TotalHours -gt 71) { continue } # ntfy holds messages for at most 3 days
        if ($p[0] -eq 'd' -and ($net - $nowUtc).TotalMinutes -lt 75) { continue } # the one-hour alert covers it
        if ($p[0] -eq 'h' -and ($net - $nowUtc).TotalMinutes -lt 5) { continue }
        $late = ($at - $nowUtc).TotalSeconds -lt 30
        $title = if ($late -and $p[0] -eq 'h') { "Jellyfish soon: $($l.rating)" } else { $p[2] }
        $hash = "$title|$($p[3])|$($at.ToString('u'))"
        $wanted[$seq] = $true
        if ($old -and $old.hash -eq $hash) { continue }
        try {
          Send-Ntfy $seq $title $p[3] $(if ($late) { $null } else { $at }) $l.stream
          $state[$seq] = [pscustomobject]@{ at = $(if ($late) { $nowUtc } else { $at }).ToString('yyyy-MM-ddTHH:mm:ssZ'); net = $l.net; hash = $hash }
          if ($late) { $sentNow = $true }
          Write-Log "Alert $seq set for $(if ($late) { 'now' } else { (& $local $at).ToString('g') })"
        } catch { $problems++; Write-Log "Alert $seq failed: $($_.Exception.Message)" }
      }
    }

    # Tell the user about slips and holds, but only if they were already alerted.
    if ($told -and -not $sentNow -and -not $l.done) {
      $moved = [Math]::Abs(($net - (ConvertTo-Utc $told.net)).TotalMinutes) -ge 15
      $held = $l.status -eq 'Hold'
      $hash = "$($l.net)|$held|$($l.precise)"
      if (($moved -or $held -or -not $l.precise) -and -not ($upd -and $upd.hash -eq $hash)) {
        $msg = if ($held) { "$($l.name) is on hold. No new time yet." }
          elseif (-not $l.precise) { "$($l.name) was postponed. No firm new time yet." }
          else { "$($l.name) now lifts off $((& $local $net).ToString('ddd MMM d, h:mm tt')). Jellyfish chance: $($l.rating)." }
        try {
          Send-Ntfy "$k-u" 'Launch time changed' $msg $null $l.stream
          $state["$k-u"] = [pscustomobject]@{ at = $nowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ'); net = $l.net; hash = $hash }
          Write-Log "Update sent for $($l.name)"
        } catch { $problems++; Write-Log "Update failed: $($_.Exception.Message)" }
      }
    }
  }
  # Cancel queued alerts that no longer apply; forget old ones.
  foreach ($seq in @($state.Keys)) {
    $e = $state[$seq]
    if ((ConvertTo-Utc $e.at) -gt $nowUtc) {
      if (-not $wanted[$seq]) {
        try { Remove-Ntfy $seq; $state.Remove($seq); Write-Log "Alert $seq cancelled" }
        catch { $problems++; Write-Log "Cancel $seq failed: $($_.Exception.Message)" }
      }
    } elseif ((ConvertTo-Utc $e.at) -lt $nowUtc.AddDays(-14)) { $state.Remove($seq) }
  }
  Save-Text "$DataDir\state.json" ([pscustomobject]$state | ConvertTo-Json -Depth 4)

  $data = [ordered]@{ updated = $nowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ'); place = $cfg.place; alertProblems = $problems
    queued = @($state.Keys | Where-Object { (ConvertTo-Utc $state[$_].at) -gt $nowUtc }).Count; launches = $launches }
  Save-Text "$DataDir\data.js" ('window.receive(' + ($data | ConvertTo-Json -Depth 6 -Compress) + ');')
  Write-Log "OK: $($launches.Count) launches, $($data.queued) alerts queued"
} catch {
  Write-Log "FAILED: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
  exit 1
} finally { $mutex.ReleaseMutex() }
