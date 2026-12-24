param([switch]$Inventory)
throw 'LAB build: operation disabled; no enrollment or task changes'
& (Join-Path $env:LOCALAPPDATA 'PCMonitor\v6\pcmonitor-agent.ps1') -Once -Inventory:$Inventory
