param([Parameter(Mandatory=$true)][string]$ExpectedManifestSha256,[Parameter(Mandatory=$true)][string]$ExpectedExeSha256)
$ErrorActionPreference='Stop'
$updateSeen=@{}
function Update-Step([string]$code){if(!$updateSeen.ContainsKey($code)){$updateSeen[$code]=$true;Write-Host ('PCM UPDATE '+$code)}}
Update-Step 'preflight-begin'
$exe=Join-Path $PSScriptRoot 'PCMonitorAgent.exe'
if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'LAB_ONLY.txt')){throw 'LAB package cannot update'}
if(!(Test-Path -LiteralPath $exe) -or $ExpectedExeSha256 -notmatch '^[a-fA-f0-9]{64}$' -or (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne $ExpectedExeSha256){throw 'Executable unavailable or integrity failure'}
& (Join-Path $PSScriptRoot 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
Update-Step 'source-package-verified'
$target=Join-Path $env:LOCALAPPDATA 'PCMonitor\v6'
if($PSScriptRoot -eq $target){throw 'Run UPDATE from verified source package'}
$record=Get-Content -LiteralPath (Join-Path $target 'config.json') -Raw|ConvertFrom-Json
if($record.version -ne '0.6.1' -or !$record.protected){throw 'Old enrollment schema requires explicit owner-reviewed migration/re-enrollment; no old token imported'}
Update-Step 'enrollment-config-verified'
$task='PCMonitorAgent-v6';$before=Get-ScheduledTask -TaskName $task
if(@($before.Actions).Count -ne 1){Update-Step 'task-action-count-rejected';throw 'Existing task is not a single native v6 action'}
if($before.Actions[0].Execute -ne (Join-Path $target 'PCMonitorAgent.exe')){Update-Step 'task-identity-rejected';throw 'Existing task is not native v6; use reviewed migration'}
$beforeState=[string]$before.State
if($beforeState -notin @('Running','Ready','Disabled')){Update-Step 'task-state-rejected';throw 'Existing task must have stable state'}
Update-Step 'task-identity-verified'
switch($beforeState){'Running'{Update-Step 'previous-running'};'Ready'{Update-Step 'previous-ready'};'Disabled'{Update-Step 'previous-disabled'}}
$backup=Join-Path $target ('rollback-'+[Guid]::NewGuid().ToString('N'));$stage=Join-Path $target ('update-'+[Guid]::NewGuid().ToString('N'))
$files=@('pcmonitor-agent.ps1','INSTALL.ps1','VERIFY-PACKAGE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UPDATE.ps1','UNINSTALL.ps1','AGENT_SHA256.txt','PCMonitorAgent.exe')
New-Item -ItemType Directory -Path $backup,$stage|Out-Null
Update-Step 'rollback-and-stage-created'
# Both staging and rollback are under protected current-user directory; never copy DPAPI config.
$priorHashes=@{}
foreach($f in $files){
 $priorHashes[$f]=(Get-FileHash -LiteralPath (Join-Path $target $f) -Algorithm SHA256).Hash
 Copy-Item -LiteralPath (Join-Path $target $f) -Destination $backup
 Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination $stage
 if((Get-FileHash -LiteralPath (Join-Path $backup $f) -Algorithm SHA256).Hash -ne $priorHashes[$f]){throw 'Rollback byte verification failed'}
}
Update-Step 'rollback-bytes-verified'
if((Get-FileHash -LiteralPath (Join-Path $stage 'PCMonitorAgent.exe') -Algorithm SHA256).Hash -ne $ExpectedExeSha256){throw 'Staged executable integrity failure'}
& (Join-Path $stage 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
Update-Step 'stage-package-verified'
# Windows may still lock the actual image after Stop-ScheduledTask returns. Open exactly the image without writing.
function Test-TargetWritable {
 try{$fh=[IO.File]::Open((Join-Path $target 'PCMonitorAgent.exe'),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None);try{return $true}finally{$fh.Dispose()}}catch{return $false}
}
function Wait-TargetQuiescent([string]$label){
 $first=Test-TargetWritable
 if($label -eq 'update'){if($first){Update-Step 'post-stop-exe-writable'}else{Update-Step 'post-stop-exe-still-locked'}}
 $limit=[DateTime]::UtcNow.AddSeconds(15)
 do{
  $state=[string](Get-ScheduledTask -TaskName $task -ErrorAction Stop).State
  if($state -eq 'Disabled' -and (Test-TargetWritable)){return}
  Start-Sleep -Milliseconds 250
 }while([DateTime]::UtcNow -lt $limit)
 throw 'Task or executable did not quiesce; do not overwrite'
}
$copyStarted=$false
$taskMutation=$false
$startedCandidate=$false
try{
 $taskMutation=$true
 Disable-ScheduledTask -TaskName $task -ErrorAction Stop|Out-Null
 Update-Step 'task-disabled'
 if($beforeState -eq 'Running'){
  Stop-ScheduledTask -TaskName $task -ErrorAction Stop
  Update-Step 'task-stop-returned'
 }
 Wait-TargetQuiescent 'update'
 Update-Step 'target-quiescent'
 $copyStarted=$true
 foreach($f in $files){Copy-Item -LiteralPath (Join-Path $stage $f) -Destination (Join-Path $target $f) -Force}
 Update-Step 'target-copied'
 & (Join-Path $target 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
 if((Get-FileHash -LiteralPath (Join-Path $target 'PCMonitorAgent.exe') -Algorithm SHA256).Hash -ne $ExpectedExeSha256){throw 'Installed EXE integrity failure'}
 Update-Step 'target-package-verified'
 # Preserve intentional disabled/stopped state. Start/verify only if previously Running.
 if($beforeState -eq 'Running'){
  $sfile=Join-Path $target 'status.json';if(Test-Path -LiteralPath $sfile){Move-Item -LiteralPath $sfile -Destination (Join-Path $backup 'old-status.json')}
  Enable-ScheduledTask -TaskName $task -ErrorAction Stop|Out-Null
  $startedCandidate=$true
  Start-ScheduledTask -TaskName $task -ErrorAction Stop
  Update-Step 'candidate-start-requested'
  $deadline=[DateTime]::UtcNow.AddSeconds(90);$ok=$false
  do{Start-Sleep -Seconds 3;if(Test-Path -LiteralPath $sfile){try{$s=Get-Content -LiteralPath $sfile -Raw|ConvertFrom-Json;$ok=($s.success -eq $true -and $s.startup_verified -eq $true -and $s.channel_verified -eq $true -and $s.process -eq 'PCMonitorAgent' -and (Get-ScheduledTask -TaskName $task).State -eq 'Running')}catch{}}}while(!$ok -and [DateTime]::UtcNow -lt $deadline)
  if(!$ok){Update-Step 'candidate-health-timeout';throw 'Updated task not verified'}
  Update-Step 'candidate-health-verified'
 }elseif($beforeState -ne 'Disabled'){Enable-ScheduledTask -TaskName $task -ErrorAction Stop|Out-Null;Update-Step 'previous-ready-restored'}else{Update-Step 'previous-disabled-preserved'}
 Write-Host 'Update verified or intentionally remains stopped. Local protected config unchanged.'
}catch{
 $failure=$_
 Update-Step 'update-failure'
 # No overwrite until disabled and exact native image unlocked; preserve original task state.
 try{
  if($taskMutation){
   if($copyStarted){
    Disable-ScheduledTask -TaskName $task -ErrorAction Stop|Out-Null
    if($startedCandidate){try{Stop-ScheduledTask -TaskName $task -ErrorAction Stop}catch{Update-Step 'rollback-stop-rejected'}}
    Wait-TargetQuiescent 'rollback'
    Update-Step 'rollback-target-quiescent'
    foreach($f in $files){if((Get-FileHash -LiteralPath (Join-Path $backup $f) -Algorithm SHA256).Hash -ne $priorHashes[$f]){throw 'Rollback backup no longer exact'}}
    foreach($f in $files){Copy-Item -LiteralPath (Join-Path $backup $f) -Destination (Join-Path $target $f) -Force}
    foreach($f in $files){if((Get-FileHash -LiteralPath (Join-Path $target $f) -Algorithm SHA256).Hash -ne $priorHashes[$f]){throw 'Rollback target byte mismatch'}}
    Update-Step 'rollback-bytes-restored'
   }else{Update-Step 'rollback-no-files-changed'}
   if($beforeState -ne 'Disabled'){Enable-ScheduledTask -TaskName $task -ErrorAction Stop|Out-Null}
   if($beforeState -eq 'Running' -and !$copyStarted -and (Get-ScheduledTask -TaskName $task).State -eq 'Running'){Update-Step 'rollback-original-still-running'}
   elseif($beforeState -eq 'Running'){
    $sfile=Join-Path $target 'status.json'
    if(Test-Path -LiteralPath $sfile){Move-Item -LiteralPath $sfile -Destination (Join-Path $backup ('failed-status-'+[Guid]::NewGuid().ToString('N')+'.json'))}
    Start-ScheduledTask -TaskName $task -ErrorAction Stop
    $until=[DateTime]::UtcNow.AddSeconds(90);$restored=$false
    do{Start-Sleep -Seconds 3;if(Test-Path -LiteralPath $sfile){try{$s=Get-Content -LiteralPath $sfile -Raw|ConvertFrom-Json;$restored=($s.success -eq $true -and $s.startup_verified -eq $true -and $s.channel_verified -eq $true -and $s.process -eq 'PCMonitorAgent' -and (Get-ScheduledTask -TaskName $task).State -eq 'Running')}catch{}}}while(!$restored -and [DateTime]::UtcNow -lt $until)
    if(!$restored){throw 'Prior task health unconfirmed'}
    Update-Step 'rollback-prior-health-verified'
   }else{Update-Step 'rollback-prior-state-restored'}
  }
 }catch{
  try{Disable-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue|Out-Null;Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue}catch{}
  Update-Step 'rollback-failed-closed'
  throw 'Recovery not confirmed; previous verified bytes retained, task held disabled'
 }
 Write-Warning 'Update failed; previous exact source and task state verified or no mutation occurred. Recovery source retained.'
 throw $failure
}
