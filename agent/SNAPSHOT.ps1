param([switch]$Inventory)
$exe=Join-Path $env:LOCALAPPDATA 'PCMonitor\v6\PCMonitorAgent.exe'
if(!(Test-Path -LiteralPath $exe)){throw 'Native agent unavailable'}
if($Inventory){& $exe --once --inventory}else{& $exe --once}
if($LASTEXITCODE -ne 0){throw 'Snapshot not confirmed'}
