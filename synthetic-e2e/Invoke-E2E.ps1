# Source-only, never run on owner PC. Requires a disposable logged-on Windows user
# with empty PCMonitor paths and a local test-only trust store.
param(
 [Parameter(Mandatory=$true)][string]$SetupExe,
 [Parameter(Mandatory=$true)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$SetupSha256,
 [Parameter(Mandatory=$true)][switch]$DisposableWindowsLab,
 [Parameter(Mandatory=$true)][string]$StageFile
)
$ErrorActionPreference='Stop'
function Set-LabStage([string]$stage){$script:labStage=$stage;[IO.File]::AppendAllText($StageFile,('SYNTHETIC E2E STAGE BEGIN: '+$stage+[Environment]::NewLine))}
function Mark-LabStage([string]$kind,[string]$stage){[IO.File]::AppendAllText($StageFile,('SYNTHETIC E2E '+$kind+': '+$stage+[Environment]::NewLine))}
Set-LabStage 'preflight'
if(!$DisposableWindowsLab -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or !$env:RUNNER_TEMP){throw 'Disposable GitHub Windows lab only'}
if($env:OS -ne 'Windows_NT' -or $PSVersionTable.PSVersion.Major -ne 5){throw 'Requires Windows PowerShell 5.1'}
$expectedSetup=Join-Path $env:GITHUB_WORKSPACE 'dist\PCMonitorSetup-x64.exe'
if(!(Test-Path -LiteralPath $expectedSetup) -or (Resolve-Path -LiteralPath $SetupExe).Path -ne (Resolve-Path -LiteralPath $expectedSetup).Path){throw 'Only same-job checked-out build accepted'}
$setup=(Resolve-Path -LiteralPath $SetupExe).Path
if((Get-FileHash $setup).Hash -ne $SetupSha256){throw 'Wrong outer EXE hash'}
$target=Join-Path $env:LOCALAPPDATA 'PCMonitor\v6'
$task='PCMonitorAgent-v6'
if((Test-Path (Split-Path $target)) -or (Get-ScheduledTask -TaskName PCMonitorAgent,PCMonitorAgent-v6 -ErrorAction SilentlyContinue)){throw 'Existing installation: refuse to touch'}
if(Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue){throw 'Port 443 is occupied'}
$lab=Join-Path $env:RUNNER_TEMP ('PCMonitor-E2E-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $lab|Out-Null
$fixture=$null;$cert=$null;$ca=$null;$leaf=$null;$rootStore=$null;$testSucceeded=$false;$deviceId=$null;$legacyCreated=$false
function Assert($v,[string]$msg){if(!$v){throw $msg}}
function Wait-Check([scriptblock]$condition,[int]$seconds=120){
 $end=[DateTime]::UtcNow.AddSeconds($seconds)
 do{if(& $condition){return};Start-Sleep -Seconds 2}while([DateTime]::UtcNow -lt $end)
 throw 'Bounded assertion timed out'
}
function Assert-FreshReceipt([string]$id,[int64]$requestAt,[string]$cmd){
 Wait-Check {$d=@((Api GET state).devices|Where-Object {$_.id -eq $id})[0];$d.connected -and $d.receipt.command_id -eq $cmd -and $d.receipt.received_at -ge $requestAt -and $d.receipt.agent_version -eq '0.6.1'}
}
function Random-Token {
 $bytes=New-Object byte[] 32;$rng=[Security.Cryptography.RandomNumberGenerator]::Create()
 try{$rng.GetBytes($bytes);return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_')}finally{$rng.Dispose()}
}
function Api([string]$method,[string]$path,$data=$null){
 $args=@{Uri=('https://localhost/fixture/'+$path);Method=$method;Headers=@{Authorization='Bearer '+$script:admin};MaximumRedirection=0;TimeoutSec=8;UseBasicParsing=$true}
 if($null -ne $data){$args.ContentType='application/json';$args.Body=($data|ConvertTo-Json -Compress)}
 return Invoke-RestMethod @args
}
try{
 Set-LabStage 'atomic-replace-probe'
 # Mechanical regression on new temporary files, exact previous File.Replace call.
 $atomicSource=Join-Path $lab 'atomic-source.txt';$atomicDest=Join-Path $lab 'atomic-dest.txt'
 [IO.File]::WriteAllText($atomicSource,'new');[IO.File]::WriteAllText($atomicDest,'old')
 try{[IO.File]::Replace($atomicSource,$atomicDest,$null);Assert ([IO.File]::ReadAllText($atomicDest) -eq 'new') 'Old replacement unexpected';Mark-LabStage 'STAGE PASS' 'atomic-replace-old-succeeded'}catch{Mark-LabStage 'STAGE PASS' 'atomic-replace-old-rejected'}
 [IO.File]::WriteAllText($atomicSource,'new-fixed');[IO.File]::WriteAllText($atomicDest,'old-fixed')
 [IO.File]::Replace($atomicSource,$atomicDest,[System.Management.Automation.Language.NullString]::Value)
 Assert ([IO.File]::ReadAllText($atomicDest) -eq 'new-fixed' -and !(Test-Path -LiteralPath $atomicSource)) 'Atomic replace fix failed'
 Mark-LabStage 'STAGE PASS' 'atomic-replace-fixed'
 Set-LabStage 'certificate-ca'
 $ca=New-SelfSignedCertificate -Type Custom -Subject ('CN=PCMonitor Disposable CA '+[Guid]::NewGuid().ToString('N')) -CertStoreLocation 'Cert:\CurrentUser\My' -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 -KeyExportPolicy NonExportable -KeyUsage CertSign,CRLSign -TextExtension @('2.5.29.19={critical}{text}ca=1&pathlength=0') -NotBefore (Get-Date).AddMinutes(-5) -NotAfter (Get-Date).AddHours(2)
 Assert ($ca.HasPrivateKey) 'Temporary CA private key missing'
 Mark-LabStage 'STAGE PASS' 'certificate-ca'
 Set-LabStage 'certificate-leaf'
 $leaf=New-SelfSignedCertificate -Type Custom -Subject 'CN=localhost' -DnsName localhost -CertStoreLocation 'Cert:\CurrentUser\My' -Signer $ca -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 -KeyExportPolicy Exportable -KeyUsage DigitalSignature,KeyEncipherment -TextExtension @('2.5.29.19={critical}{text}ca=0','2.5.29.37={text}1.3.6.1.5.5.7.3.1') -NotBefore (Get-Date).AddMinutes(-5) -NotAfter (Get-Date).AddHours(1)
 Assert ($leaf.HasPrivateKey) 'Temporary leaf private key missing'
 Mark-LabStage 'STAGE PASS' 'certificate-leaf'
 Set-LabStage 'certificate-pfx'
 $pfx=Join-Path $lab 'tls.pfx';$passFile=Join-Path $lab 'fixture-pfx-password.txt';$pfxPass=Random-Token
 [IO.File]::WriteAllText($passFile,$pfxPass)
 $sec=ConvertTo-SecureString $pfxPass -AsPlainText -Force
 $null=Export-PfxCertificate -Cert $leaf -FilePath $pfx -Password $sec -ChainOption EndEntityCertOnly -CryptoAlgorithmOption AES256_SHA256
 $pfxPass=$null;$sec.Dispose()
 Mark-LabStage 'STAGE PASS' 'certificate-pfx'
 Set-LabStage 'certificate-export'
 $cer=Join-Path $lab 'ca-cert.cer'
 $null=Export-Certificate -Cert $ca -FilePath $cer -Type CERT
 $exported=New-Object Security.Cryptography.X509Certificates.X509Certificate2($cer)
 Assert ($exported.Thumbprint -eq $ca.Thumbprint -and !$exported.HasPrivateKey) 'Exported CA mismatch'
 $exported.Dispose()
 Mark-LabStage 'STAGE PASS' 'certificate-export'
 Set-LabStage 'certificate-admin-guard'
 $principal=New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
 Assert ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) 'Ephemeral runner administrator required'
 Assert (!(Test-Path -LiteralPath ('Cert:\LocalMachine\Root\'+$ca.Thumbprint))) 'Root unexpectedly exists'
 Mark-LabStage 'STAGE PASS' 'certificate-admin-guard'
 Set-LabStage 'certificate-root-open'
 $rootStore=New-Object System.Security.Cryptography.X509Certificates.X509Store('Root','LocalMachine')
 $rootStore.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
 Mark-LabStage 'STAGE PASS' 'certificate-root-open'
 Set-LabStage 'certificate-root-add'
 $publicCa=New-Object Security.Cryptography.X509Certificates.X509Certificate2($cer)
 try{
  Assert ($publicCa.Thumbprint -eq $ca.Thumbprint -and !$publicCa.HasPrivateKey) 'Public CA mismatch'
  $rootStore.Add($publicCa)
 }finally{$publicCa.Dispose();$rootStore.Close();$rootStore=$null}
 Mark-LabStage 'STAGE PASS' 'certificate-root-add'
 Set-LabStage 'certificate-root-readback'
 $cert=Get-Item -LiteralPath ('Cert:\LocalMachine\Root\'+$ca.Thumbprint)
 Assert ($cert -and $cert.Thumbprint -eq $ca.Thumbprint -and !$cert.HasPrivateKey) 'Temporary CA trust import failed'
 Mark-LabStage 'STAGE PASS' 'certificate-root-readback'
 Set-LabStage 'certificate-chain'
 $chain=New-Object Security.Cryptography.X509Certificates.X509Chain
 try{
  $chain.ChainPolicy.RevocationMode=[Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
  $null=$chain.ChainPolicy.ApplicationPolicy.Add((New-Object Security.Cryptography.Oid '1.3.6.1.5.5.7.3.1'))
  Assert ($chain.Build($leaf) -and $chain.ChainElements.Count -eq 2 -and $chain.ChainElements[1].Certificate.Thumbprint -eq $ca.Thumbprint) 'Temporary CA chain validation failed'
 }finally{$chain.Dispose()}
 Mark-LabStage 'STAGE PASS' 'certificate-chain'
 [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
 Set-LabStage 'certificate-fixture'
 $script:admin=Random-Token;$adminFile=Join-Path $lab 'fixture-admin.txt'
 [IO.File]::WriteAllText($adminFile,$script:admin)
 $node=(Get-Command node.exe).Source
 $fixture=Start-Process -FilePath $node -ArgumentList @('"'+(Join-Path $PSScriptRoot 'fixture.mjs')+'"','"'+$pfx+'"','"'+$passFile+'"','"'+$adminFile+'"','443','--pfx') -PassThru -RedirectStandardOutput (Join-Path $lab 'fixture.log') -RedirectStandardError (Join-Path $lab 'fixture.err')
 Wait-Check {if($fixture.HasExited){throw 'Fixture exited'};try{(Api GET health).test_only -eq $true}catch{$false}} 30
 Remove-Item -LiteralPath $passFile,$pfx -Force
 Mark-LabStage 'STAGE PASS' 'certificate-fixture'
 Set-LabStage 'package'
 & $setup --verify-package;Assert ($LASTEXITCODE -eq 0) 'Native setup verification failed'
 # Extract exact embedded bytes from the already hash-verified setup; do not
 # execute interactive installer UI automatically. Only synthetic prompt values
 # are injected into the actual INSTALL.ps1 process.
 $package=Join-Path $lab 'package';New-Item -ItemType Directory $package|Out-Null
 $assembly=[Reflection.Assembly]::LoadFile($setup)
 $names=@('PCMonitorAgent.exe','pcmonitor-agent.ps1','INSTALL.ps1','UPDATE.ps1','VERIFY-PACKAGE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UNINSTALL.ps1','AGENT_SHA256.txt')
 foreach($n in $names){$stream=$assembly.GetManifestResourceStream($n);Assert ($null -ne $stream) 'Embedded resource missing';$out=[IO.File]::Create((Join-Path $package $n));try{$stream.CopyTo($out)}finally{$stream.Dispose();$out.Dispose()}}
 $manifest=(Get-FileHash (Join-Path $package 'AGENT_SHA256.txt')).Hash
 $exeHash=(Get-FileHash (Join-Path $package 'PCMonitorAgent.exe')).Hash
 & (Join-Path $package 'PCMonitorAgent.exe') --lab-selftest
 Assert ($LASTEXITCODE -eq 0) 'Native host selftest failed'
 Set-LabStage 'legacy-guard'
 # Benign synthetic legacy task, only after the disposable runner guards passed.
 $legacyUser=[Security.Principal.WindowsIdentity]::GetCurrent().Name
 $legacyAction=New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\cmd.exe') -Argument '/d /c exit 0'
 $legacyTrigger=New-ScheduledTaskTrigger -AtLogOn -User $legacyUser
 $legacyPrincipal=New-ScheduledTaskPrincipal -UserId $legacyUser -LogonType Interactive -RunLevel Limited
 Register-ScheduledTask -TaskName 'PCMonitorAgent' -Action $legacyAction -Trigger $legacyTrigger -Principal $legacyPrincipal -ErrorAction Stop|Out-Null
 $legacyCreated=$true
 $denied=$false
 try{
  & {
   param($package,$manifest,$exeHash)
   function Read-Host { param([string]$Prompt,[switch]$AsSecureString);if($Prompt -like '*APPROVE*'){return 'APPROVE'};throw 'Unexpected prompt' }
   & (Join-Path $package 'INSTALL.ps1') -BaseUrl 'https://localhost' -ExpectedManifestSha256 $manifest -ExpectedExeSha256 $exeHash
  } $package $manifest $exeHash
 }catch{$denied=$_.Exception.Message -like '*ReenrollLegacy*'}
 Assert ($denied -and (Get-ScheduledTask 'PCMonitorAgent').State -ne 'Disabled' -and @((Api GET state).devices).Count -eq 0 -and !(Test-Path $target)) 'Legacy guard failed'
 Mark-LabStage 'STAGE PASS' 'legacy-guard'
 Set-LabStage 'install'
 $grant=(Api POST grant).grant
 & {
  param($package,$manifest,$exeHash,$grant)
  # Restrict test prompt injection to this invocation only.
  function Read-Host { param([string]$Prompt,[switch]$AsSecureString);if($AsSecureString){return ConvertTo-SecureString $grant -AsPlainText -Force};if($Prompt -like '*APPROVE*'){return 'APPROVE'};if($Prompt -like '*REENROLL*'){return 'REENROLL'};throw 'Unexpected prompt' }
  & (Join-Path $package 'INSTALL.ps1') -BaseUrl 'https://localhost' -ExpectedManifestSha256 $manifest -ExpectedExeSha256 $exeHash -ReenrollLegacy
 } $package $manifest $exeHash $grant
 $grant=$null
 Set-LabStage 'enrollment'
 $state=Api GET state;Assert (@($state.devices).Count -eq 1) 'Enrollment not unique'
 $d=@($state.devices)[0];$deviceId=$d.id
 Assert ($d.startup -and $d.startup.hardware_verified -eq $true -and $d.connected -and !$d.revoked) 'Hardware passport, startup receipt or channel missing'
 Assert ((Get-ScheduledTask 'PCMonitorAgent').State -eq 'Disabled') 'Legacy task not disabled after new receipt'
 # Baseline deliberately expects the actual reported legacy agent version; never label this a v0.6.4 result.
 Assert ($d.startup.agent_version -eq '0.6.1') 'Unexpected baseline wire version; dedicated compatibility test needed'
 Assert ((Get-ScheduledTask $task).State -eq 'Running') 'Scheduled task not running'
 $s=Get-Content (Join-Path $target 'config.json') -Raw | ConvertFrom-Json
 Assert ($s.protected -and !$s.device_token) 'Protected config missing or clear token present'
 $secure=ConvertTo-SecureString -String ([string]$s.protected)
 $ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
 try{$ownConfig=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)|ConvertFrom-Json;Assert ($ownConfig.device_id -eq $deviceId -and $ownConfig.base_url -eq 'https://localhost' -and $ownConfig.device_token -match '^[A-Za-z0-9_-]{43}$') 'DPAPI enrollment roundtrip mismatch'}finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr);$ownConfig=$null}
 $acl=Get-Acl $target
 Assert ($acl.AreAccessRulesProtected) 'Install ACL inherits permissions'
 $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
 foreach($a in $acl.Access){Assert (@($sid,'S-1-5-18') -contains $a.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value) 'Unexpected ACL principal'}
 Set-LabStage 'diagnostic'
 $requestAt=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
 $cmd=(Api POST diagnostic @{id=$deviceId}).command_id
 Assert-FreshReceipt $deviceId $requestAt $cmd
 # Successful same-version update: exercise the actual UPDATE.ps1 before failure injection.
 Set-LabStage 'update'
 $beforeUpdate=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
 $preUpdateConfig=(Get-FileHash (Join-Path $target 'config.json')).Hash
 & (Join-Path $package 'UPDATE.ps1') -ExpectedManifestSha256 $manifest -ExpectedExeSha256 $exeHash
 Assert ((Get-FileHash (Join-Path $target 'config.json')).Hash -eq $preUpdateConfig) 'Update changed enrollment'
 Wait-Check {$d=@((Api GET state).devices)[0];$d.connected -and $d.startup.hardware_verified -eq $true -and $d.startup.received_at -ge $beforeUpdate -and (Get-ScheduledTask $task).State -eq 'Running'}
 Mark-LabStage 'STAGE PASS' 'updated-passport-readback'
 $requestAt=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds();$cmd=(Api POST diagnostic @{id=$deviceId}).command_id
 Assert-FreshReceipt $deviceId $requestAt $cmd
 # Deliberate same-version rollback regression: reject first startup after update;
 # prior verified package must be restored; not proof of cross-version update safety.
 Set-LabStage 'rollback'
 $oldHashes=@{};foreach($n in $names){$oldHashes[$n]=(Get-FileHash (Join-Path $target $n)).Hash}
 $oldConfig=(Get-FileHash (Join-Path $target 'config.json')).Hash
 $null=Api POST reject-next-startup @{id=$deviceId}
 $beforeRollback=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
 $failed=$false
 try{& (Join-Path $package 'UPDATE.ps1') -ExpectedManifestSha256 $manifest -ExpectedExeSha256 $exeHash}catch{$failed=$true}
 Assert $failed 'Failure injection accepted update'
 foreach($n in $names){Assert ((Get-FileHash (Join-Path $target $n)).Hash -eq $oldHashes[$n]) ('Rollback file mismatch: '+$n)}
 Assert ((Get-FileHash (Join-Path $target 'config.json')).Hash -eq $oldConfig) 'Rollback changed enrollment'
 Wait-Check {$d=@((Api GET state).devices)[0];$d.connected -and $d.startup.hardware_verified -eq $true -and $d.startup.received_at -ge $beforeRollback -and (Get-ScheduledTask $task).State -eq 'Running'}
 Mark-LabStage 'STAGE PASS' 'rollback-passport-readback'
 $requestAt=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds();$cmd=(Api POST diagnostic @{id=$deviceId}).command_id
 Assert-FreshReceipt $deviceId $requestAt $cmd
 Set-LabStage 'stop'
 & (Join-Path $target 'STOP.ps1')
 Wait-Check {(Get-ScheduledTask $task).State -eq 'Disabled' -and -not @((Api GET state).devices)[0].connected}
 # Manual updater must preserve stopped/disabled state (not silently restart).
 & (Join-Path $package 'UPDATE.ps1') -ExpectedManifestSha256 $manifest -ExpectedExeSha256 $exeHash
 Assert ((Get-ScheduledTask $task).State -eq 'Disabled') 'Update silently enabled disabled task'
 Assert (-not @((Api GET state).devices)[0].connected) 'Update silently opened channel'
 $beforeRestart=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
 & (Join-Path $target 'START.ps1')
 Wait-Check {$d=@((Api GET state).devices)[0];$d.connected -and $d.startup.hardware_verified -eq $true -and $d.startup.received_at -ge $beforeRestart -and (Get-ScheduledTask $task).State -eq 'Running'}
 Mark-LabStage 'STAGE PASS' 'restart-passport-readback'
 $requestAt=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds();$cmd=(Api POST diagnostic @{id=$deviceId}).command_id
 Assert-FreshReceipt $deviceId $requestAt $cmd
 & (Join-Path $target 'STOP.ps1')
 Wait-Check {(Get-ScheduledTask $task).State -eq 'Disabled' -and -not @((Api GET state).devices)[0].connected}
 $null=Api POST revoke @{id=$deviceId}
 Assert (@((Api GET state).devices)[0].revoked) 'Revocation missing'
 $testSucceeded=$true
}catch{
 if($script:labStage -eq 'install' -and $fixture -and !$fixture.HasExited){
  try{
   $view=Api GET state;$e=$view.evidence;$ds=@($view.devices)
   if($ds.Count -eq 1){Write-Host 'PCM INSTALL fixture-one-enrolled'}else{Write-Host 'PCM INSTALL fixture-enrollment-other'}
   if(@($ds|Where-Object {$_.startup}).Count -gt 0){Write-Host 'PCM INSTALL fixture-startup-present'}else{Write-Host 'PCM INSTALL fixture-startup-absent'}
   if(@($ds|Where-Object {$_.startup.hardware_verified -eq $true}).Count -gt 0){Write-Host 'PCM INSTALL fixture-hardware-verified'}
   if($e.reportSeen){Write-Host 'PCM INSTALL fixture-report-seen'}else{Write-Host 'PCM INSTALL fixture-report-not-seen'}
   if($e.reportAuthRejected){Write-Host 'PCM INSTALL fixture-report-auth-rejected'}
   if($e.reportSchemaRejected){Write-Host 'PCM INSTALL fixture-report-schema-rejected'}
   if($e.reportAccepted){Write-Host 'PCM INSTALL fixture-report-accepted'}
   if($e.channelSeen){Write-Host 'PCM INSTALL fixture-channel-seen'}else{Write-Host 'PCM INSTALL fixture-channel-not-seen'}
   if($e.channelAccepted){Write-Host 'PCM INSTALL fixture-channel-accepted'}
  }catch{Write-Host 'PCM INSTALL fixture-evidence-unavailable'}
 }
 Mark-LabStage 'FAILURE STAGE' $script:labStage
 throw ('Synthetic E2E failed at '+$script:labStage+'; no sensitive details emitted')
}finally{
 Set-LabStage 'cleanup'
 $cleanupErrors=@()
 try{if($deviceId -and $fixture -and !$fixture.HasExited){$null=Api POST revoke @{id=$deviceId}}}catch{$cleanupErrors+='fixture revoke'}
 try{if(Get-ScheduledTask $task -ErrorAction SilentlyContinue){Stop-ScheduledTask $task -ErrorAction SilentlyContinue;Unregister-ScheduledTask $task -Confirm:$false}}catch{$cleanupErrors+='task'}
 try{if($legacyCreated){Unregister-ScheduledTask 'PCMonitorAgent' -Confirm:$false -ErrorAction Stop}}catch{$cleanupErrors+='synthetic legacy task'}
 try{if($rootStore){$rootStore.Close()}}catch{$cleanupErrors+='root handle'}
 try{if($fixture -and !$fixture.HasExited){Stop-Process -Id $fixture.Id -Force}}catch{$cleanupErrors+='fixture process'}
 try{if($ca -and (Test-Path -LiteralPath ('Cert:\LocalMachine\Root\'+$ca.Thumbprint))){Remove-Item -LiteralPath ('Cert:\LocalMachine\Root\'+$ca.Thumbprint) -Force;Assert (!(Test-Path -LiteralPath ('Cert:\LocalMachine\Root\'+$ca.Thumbprint))) 'Temporary root cleanup failed'}}catch{$cleanupErrors+='certificate'}
 try{foreach($item in @($leaf,$ca)){if($item){Remove-Item -LiteralPath ('Cert:\CurrentUser\My\'+$item.Thumbprint) -DeleteKey -Force}}}catch{$cleanupErrors+='certificate private keys'}
 try{if(Test-Path $target){Remove-Item -LiteralPath $target -Recurse -Force};if(Test-Path (Split-Path $target)){Remove-Item -LiteralPath (Split-Path $target) -Recurse -Force}}catch{$cleanupErrors+='synthetic install'}
 try{if(Test-Path $lab){Remove-Item -LiteralPath $lab -Recurse -Force}}catch{$cleanupErrors+='lab directory'}
 if($cleanupErrors.Count){throw ('Cleanup incomplete: '+($cleanupErrors -join ', '))}
 Mark-LabStage 'STAGE PASS' 'cleanup'
}
if(!$testSucceeded){throw 'E2E not verified'}
Mark-LabStage 'STAGE PASS' 'complete'
Write-Host 'LOCAL FIXTURE E2E PASS (not real backend or production authorization)'
# Explicit successful process exit only after all assertions and verified cleanup.
exit 0
