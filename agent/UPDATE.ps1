param([Parameter(Mandatory=$true)][string]$ExpectedManifestSha256)
throw 'LAB build: operation disabled; no enrollment or task changes'
$ErrorActionPreference='Stop'
& (Join-Path $PSScriptRoot 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
$target=Join-Path $env:LOCALAPPDATA 'PCMonitor\v6'
if($PSScriptRoot -eq $target){throw 'Run UPDATE from verified source package'}
$record=Get-Content -LiteralPath (Join-Path $target 'config.json') -Raw|ConvertFrom-Json
if($record.version -ne '0.6.1' -or !$record.protected){throw 'Old enrollment schema requires explicit owner-reviewed migration/re-enrollment; no old token imported'}
$task='PCMonitorAgent-v6';$before=Get-ScheduledTask -TaskName $task
$backup=Join-Path $target ('rollback-'+[Guid]::NewGuid().ToString('N'));$stage=Join-Path $target ('update-'+[Guid]::NewGuid().ToString('N'))
$files=@('pcmonitor-agent.ps1','INSTALL.ps1','VERIFY-PACKAGE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UPDATE.ps1','UNINSTALL.ps1','AGENT_SHA256.txt')
New-Item -ItemType Directory -Path $backup,$stage|Out-Null
# Both staging and rollback are under protected current-user directory; never copy DPAPI config.
foreach($f in $files){Copy-Item -LiteralPath (Join-Path $target $f) -Destination $backup;Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination $stage}
& (Join-Path $stage 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
Disable-ScheduledTask -TaskName $task|Out-Null;Stop-ScheduledTask -TaskName $task
try{
 foreach($f in $files){Copy-Item -LiteralPath (Join-Path $stage $f) -Destination (Join-Path $target $f) -Force}
 & (Join-Path $target 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
 # Preserve intentional disabled/stopped state. Start/verify only if previously Running.
 if($before.State -eq 'Running'){
  $sfile=Join-Path $target 'status.json';if(Test-Path $sfile){Move-Item $sfile (Join-Path $backup 'old-status.json')}
  Enable-ScheduledTask -TaskName $task|Out-Null;Start-ScheduledTask -TaskName $task
  $deadline=[DateTime]::UtcNow.AddSeconds(90);$ok=$false
  do{Start-Sleep -Seconds 3;if(Test-Path $sfile){try{$s=Get-Content $sfile -Raw|ConvertFrom-Json;$ok=($s.startup_verified -eq $true -and $s.channel_verified -eq $true -and (Get-ScheduledTask -TaskName $task).State -eq 'Running')}catch{}}}while(!$ok -and [DateTime]::UtcNow -lt $deadline)
  if(!$ok){throw 'Updated task not verified'}
 }elseif($before.State -ne 'Disabled'){Enable-ScheduledTask -TaskName $task|Out-Null}
 Write-Host 'Update verified or intentionally remains stopped. Local protected config unchanged.'
}catch{
 Disable-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue|Out-Null;Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
 foreach($f in $files){Copy-Item -LiteralPath (Join-Path $backup $f) -Destination (Join-Path $target $f) -Force}
 if($before.State -ne 'Disabled'){Enable-ScheduledTask -TaskName $task|Out-Null}
 if($before.State -eq 'Running'){Start-ScheduledTask -TaskName $task}
 Write-Warning 'Update failed; previous complete source restored, previous task state requested. Verify STATUS; recovery source retained.'
 throw
}
