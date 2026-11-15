# 主机侧看门狗：每 0.5 s 读手机的 MemAvailable 和 app 的 RSS，写 CSV；
# MemAvailable 低于 $FloorMb 时强停 app（不让系统的 lmkd 连带杀掉 system_server）。
param([string]$Out, [string]$Serial = $env:ANDROID_SERIAL, [string]$Pkg = 'com.yusuaois.e4pix', [int]$FloorMb = 1800, [int]$Seconds = 3600)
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
