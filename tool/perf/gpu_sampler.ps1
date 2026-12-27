# Writes the dedicated and shared GPU memory and the working set of lightkiln.exe to a CSV every second. Waits while it is
# not running.
param([string]$Out, [int]$Seconds = 7200)
"wallMs,pid,dedicatedMB,sharedMB,workingSetMB" | Out-File -FilePath $Out -Encoding utf8
$end = (Get-Date).AddSeconds($Seconds)
while ((Get-Date) -lt $end) {
  $p = Get-Process -Name lightkiln -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($p) {
    try {
      $s = Get-Counter -Counter "\GPU Process Memory(pid_$($p.Id)*)\Dedicated Usage","\GPU Process Memory(pid_$($p.Id)*)\Shared Usage" -ErrorAction Stop
      $d = ($s.CounterSamples | Where-Object { $_.Path -like '*dedicated usage' } | Measure-Object CookedValue -Sum).Sum
      $sh = ($s.CounterSamples | Where-Object { $_.Path -like '*shared usage' } | Measure-Object CookedValue -Sum).Sum
      $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
      "$ms,$($p.Id),$([math]::Round($d/1MB)),$([math]::Round($sh/1MB)),$([math]::Round($p.WorkingSet64/1MB))" | Out-File -FilePath $Out -Append -Encoding utf8
    } catch {}
  }
  Start-Sleep -Milliseconds 1000
}
