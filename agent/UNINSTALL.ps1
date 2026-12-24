param([switch]$Purge,[switch]$OwnerRevocationConfirmed)
throw 'LAB build: operation disabled; no task changes'
$ErrorActionPreference='Stop'
$target=Join-Path $env:LOCALAPPDATA 'PCMonitor\v6'
if($Purge -and !$OwnerRevocationConfirmed){throw 'Owner must independently verify device revoked before local purge'}
if($Purge -and (Read-Host 'Type PURGE to delete only PCMonitor v6 local credential, spool, status and source') -ne 'PURGE'){throw 'Cancelled'}
if($Purge -and (Test-Path -LiteralPath $target)){
 $item=Get-Item -LiteralPath $target -Force
 if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Refuse reparse-point purge'}
 if(@(Get-ChildItem -LiteralPath $target -Recurse -Force|Where-Object {$_.Attributes -band [IO.FileAttributes]::ReparsePoint}).Count){throw 'Refuse nested reparse-point purge'}
}
Stop-ScheduledTask -TaskName 'PCMonitorAgent-v6' -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'PCMonitorAgent-v6' -Confirm:$false -ErrorAction Stop
if($Purge -and (Test-Path -LiteralPath $target)){Remove-Item -LiteralPath $target -Recurse -Force;Write-Host 'Local v6 data purged after owner revocation confirmation.'}
else{Write-Host 'Task removed. Local DPAPI enrollment retained only here. Owner should revoke server-side; optionally purge after verified revocation.'}
