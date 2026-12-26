param([Parameter(Mandatory=$true)][string]$BaseUrl,[Parameter(Mandatory=$true)][string]$ExpectedManifestSha256,[Parameter(Mandatory=$true)][string]$ExpectedExeSha256,[switch]$ReenrollLegacy,[switch]$IncludeSoftware,[switch]$IncludeStartup,[switch]$IncludeProcessNames)
$ErrorActionPreference='Stop'
$exeSource=Join-Path $PSScriptRoot 'PCMonitorAgent.exe'
if(!(Test-Path -LiteralPath $exeSource)){throw 'Native agent missing; do not install a source or LAB archive'}
if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'LAB_ONLY.txt')){throw 'LAB package cannot install'}
if($ExpectedExeSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $exeSource -Algorithm SHA256).Hash -ne $ExpectedExeSha256){throw 'Native executable integrity failure'}
& (Join-Path $PSScriptRoot 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
$uri=$null
if(![Uri]::TryCreate($BaseUrl,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.Port -ne 443 -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/' -or $uri.GetLeftPart([UriPartial]::Authority) -ne $BaseUrl){throw 'Owner-approved exact HTTPS origin required'}
if((Read-Host "Confirm owner-approved origin $BaseUrl by typing APPROVE") -ne 'APPROVE'){throw 'Cancelled'}
$parent=Join-Path $env:LOCALAPPDATA 'PCMonitor';$target=Join-Path $parent 'v6';$stage=Join-Path $parent ('v6-stage-'+[Guid]::NewGuid().ToString('N'))
if(Test-Path -LiteralPath $target){throw 'Existing v6 directory; use verified update or owner-reviewed recovery; no overwrite'}
$old=Get-ScheduledTask -TaskName 'PCMonitorAgent' -ErrorAction SilentlyContinue
if($old -and !$ReenrollLegacy){throw 'Owner-approved -ReenrollLegacy required; existing task stays intact until new agent confirmed'}
if($old -and (Read-Host 'Type REENROLL to make a new identity and later disable old task after verification')-ne 'REENROLL'){throw 'Cancelled'}
$secure=Read-Host 'Paste one-time 5-minute enrollment code (hidden)' -AsSecureString
$ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::ServerCertificateValidationCallback=$null
$task='PCMonitorAgent-v6';$registered=$false;$moved=$false;$newId=$null
try{
 New-Item -ItemType Directory -Path $stage -Force|Out-Null
 # Explicit current-user + SYSTEM ACL; no Everyone/inherited rights.
 $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User
 $acl=New-Object Security.AccessControl.DirectorySecurity
 $acl.SetOwner($sid);$acl.SetAccessRuleProtection($true,$false)
 foreach($who in @($sid,(New-Object Security.Principal.SecurityIdentifier('S-1-5-18')))){
  $rule=New-Object Security.AccessControl.FileSystemAccessRule($who,'FullControl','ContainerInherit,ObjectInherit','None','Allow');$acl.AddAccessRule($rule)
 };Set-Acl -LiteralPath $stage -AclObject $acl
 foreach($f in @('pcmonitor-agent.ps1','INSTALL.ps1','VERIFY-PACKAGE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UPDATE.ps1','UNINSTALL.ps1','AGENT_SHA256.txt')){Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination $stage}
 Copy-Item -LiteralPath $exeSource -Destination $stage
 if((Get-FileHash -LiteralPath (Join-Path $stage 'PCMonitorAgent.exe') -Algorithm SHA256).Hash -ne $ExpectedExeSha256){throw 'Staged executable integrity failure'}
 & (Join-Path $stage 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $ExpectedManifestSha256
 $grant=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
 if($grant -notmatch '^[A-Za-z0-9_-]{43}$'){throw 'Invalid grant'}
 $r=Invoke-RestMethod -Uri ($BaseUrl+'/v2/enroll') -Method Post -ContentType 'application/json' -Body (@{grant=$grant}|ConvertTo-Json -Compress) -MaximumRedirection 0 -TimeoutSec 15
 if([string]$r.device_id -notmatch '^[a-f0-9-]{36}$' -or [string]$r.device_token -notmatch '^[A-Za-z0-9_-]{43}$'){throw 'Enrollment unknown; owner must reconcile, no retry'}
 $newId=[string]$r.device_id
 $secret=@{base_url=$BaseUrl;device_id=$newId;device_token=[string]$r.device_token;scopes=@{software=[bool]$IncludeSoftware;startup=[bool]$IncludeStartup;process_names=[bool]$IncludeProcessNames}}|ConvertTo-Json -Depth 4 -Compress
 @{version='0.6.1';protected=(ConvertFrom-SecureString (ConvertTo-SecureString $secret -AsPlainText -Force))}|ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $stage 'config.json') -Encoding UTF8
 $r=$null;$secret=$null
 if(Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue){throw 'Existing task collision; refuse overwrite'}
 Move-Item -LiteralPath $stage -Destination $target;$moved=$true
 $user=[Security.Principal.WindowsIdentity]::GetCurrent().Name
 $action=New-ScheduledTaskAction -Execute (Join-Path $target 'PCMonitorAgent.exe') -WorkingDirectory $target
 $trigger=New-ScheduledTaskTrigger -AtLogOn -User $user
 $principal=New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
 $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
 Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'PCMonitor: read-only startup/on-demand diagnostics' -ErrorAction Stop|Out-Null;$registered=$true
 Start-ScheduledTask -TaskName $task
 # Bounded local confirmation, no repeated telemetry. Only disable legacy after verified new startup receipt and Running task.
 $deadline=[DateTime]::UtcNow.AddSeconds(90);$ok=$false
 do{Start-Sleep -Seconds 3;$statusPath=Join-Path $target 'status.json';if(Test-Path $statusPath){try{$status=Get-Content -LiteralPath $statusPath -Raw|ConvertFrom-Json;$ok=($status.success -eq $true -and $status.startup_verified -eq $true -and $status.channel_verified -eq $true -and $status.process -eq 'PCMonitorAgent' -and (Get-ScheduledTask -TaskName $task).State -eq 'Running')}catch{}}}while(!$ok -and [DateTime]::UtcNow -lt $deadline)
 if(!$ok){throw 'New task/startup not confirmed; old task untouched'}
 if($old){Disable-ScheduledTask -TaskName 'PCMonitorAgent' -ErrorAction Stop|Out-Null;try{Stop-ScheduledTask -TaskName 'PCMonitorAgent' -ErrorAction Stop}catch{Enable-ScheduledTask -TaskName 'PCMonitorAgent'|Out-Null;throw}}
 Write-Host 'New native task confirmed; startup and diagnostic channel receipt validated.'
}catch{
 if($registered){Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue;Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue}
 # Preserve protected recovery config locally if enrollment occurred; no task remains scheduled.
 if($newId){Write-Warning ('Enrollment may exist; owner revoke/reconcile device '+$newId+' before new grant. Protected staging folder retained for recovery.')}
 elseif(Test-Path -LiteralPath $stage){Remove-Item -LiteralPath $stage -Recurse -Force}
 throw
}finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr);$grant=$null}
