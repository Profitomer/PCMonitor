throw 'LAB build: no local device inspection'
Get-ScheduledTask -TaskName 'PCMonitorAgent-v6' -ErrorAction SilentlyContinue|Select-Object TaskName,State
$p=Join-Path $env:LOCALAPPDATA 'PCMonitor\v6\status.json';if(Test-Path $p){Get-Content -LiteralPath $p -Raw}
