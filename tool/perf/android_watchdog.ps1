# Runs on the computer. Writes the phone's MemAvailable and the app's RSS to a CSV every 0.5 s, and force-stops the app
# when MemAvailable falls below $FloorMb, before lmkd also kills system_server.
param([string]$Out, [string]$Serial = $env:ANDROID_SERIAL, [string]$Pkg = 'com.lightkiln.lightkiln', [int]$FloorMb = 1800, [int]$Seconds = 3600)
"wallMs,memAvailMB,rssMB,killed" | Out-File -FilePath $Out -Encoding utf8
$end = (Get-Date).AddSeconds($Seconds)
while ((Get-Date) -lt $end) {
  $r = (adb -s $Serial shell "grep MemAvailable /proc/meminfo; p=`$(pidof $Pkg); [ -n `"`$p`" ] && grep VmRSS /proc/`$p/status" 2>$null) -join ' '
  $av = if ($r -match 'MemAvailable:\s+(\d+)') { [int]([int64]$Matches[1] / 1024) } else { -1 }
  $rss = if ($r -match 'VmRSS:\s+(\d+)') { [int]([int64]$Matches[1] / 1024) } else { 0 }
  $killed = 0
  if ($av -ge 0 -and $av -lt $FloorMb -and $rss -gt 0) {
    adb -s $Serial shell "am force-stop $Pkg" | Out-Null
    $killed = 1
  }
  $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  "$ms,$av,$rss,$killed" | Out-File -FilePath $Out -Append -Encoding utf8
  Start-Sleep -Milliseconds 400
}
