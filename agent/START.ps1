throw 'LAB build: operation disabled; no enrollment or task changes'
$ErrorActionPreference='Stop'
Enable-ScheduledTask -TaskName 'PCMonitorAgent-v6'|Out-Null
Start-ScheduledTask -TaskName 'PCMonitorAgent-v6'
Get-ScheduledTask -TaskName 'PCMonitorAgent-v6'|Select-Object TaskName,State
