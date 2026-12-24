throw 'LAB build: operation disabled; no task changes'
$ErrorActionPreference='Stop'
Disable-ScheduledTask -TaskName 'PCMonitorAgent-v6'|Out-Null
Stop-ScheduledTask -TaskName 'PCMonitorAgent-v6'
Get-ScheduledTask -TaskName 'PCMonitorAgent-v6'|Select-Object TaskName,State
