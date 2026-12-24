param([Parameter(Mandatory=$true)][string]$Dist)
$ErrorActionPreference='Stop'
$exe=Join-Path $Dist 'PCMonitorAgent.exe'
$marker=Join-Path $Dist 'LAB_ONLY.txt';if(!(Test-Path $marker)){throw 'Lab marker missing'}
& $exe --lab-selftest
if($LASTEXITCODE -ne 0){throw 'In-process PowerShell self-test failed'}
& $exe
if($LASTEXITCODE -ne 20){throw 'LAB executable did not block operational launch'}
# The actual executable process, not a renamed child process.
$p=Start-Process -FilePath $exe -ArgumentList '--lab-hold' -PassThru
try{
 Start-Sleep -Milliseconds 500
 $actual=Get-Process -Id $p.Id -ErrorAction Stop
 if($actual.ProcessName -ne 'PCMonitorAgent'){throw 'Wrong executable process name'}
 if(!$p.WaitForExit(15000)){throw 'Bounded host did not exit'}
 if($p.ExitCode -ne 0){throw 'In-process hold failed'}
}finally{if(!$p.HasExited){$p.Kill();$p.WaitForExit(5000)|Out-Null};$p.Dispose()}
# Package integrity and explicit install denial without touching Windows tasks or device config.
$manifestHash=(Get-FileHash (Join-Path $Dist 'AGENT_SHA256.txt')).Hash
& (Join-Path $Dist 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $manifestHash
$tmp=Join-Path $env:RUNNER_TEMP ('pcmonitor-test-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp|Out-Null
try{
 foreach($f in Get-ChildItem -LiteralPath $Dist -File){Copy-Item -LiteralPath $f.FullName -Destination $tmp}
 # Marker is only a human label. All eight operational scripts must deny even without it.
 Remove-Item -LiteralPath (Join-Path $tmp 'LAB_ONLY.txt')
 $oldLocal=$env:LOCALAPPDATA;$env:LOCALAPPDATA=Join-Path $tmp 'isolated-localappdata'
 try{
  # Shadow side-effect entry points in child scope; any accidental reach fails the test.
  function Invoke-RestMethod {throw 'UNEXPECTED NETWORK'}
  function Read-Host {throw 'UNEXPECTED PROMPT'}
  function Get-ScheduledTask {throw 'UNEXPECTED TASK ACCESS'}
  function Register-ScheduledTask {throw 'UNEXPECTED TASK ACCESS'}
  function Unregister-ScheduledTask {throw 'UNEXPECTED TASK ACCESS'}
  function Start-ScheduledTask {throw 'UNEXPECTED TASK ACCESS'}
  function Stop-ScheduledTask {throw 'UNEXPECTED TASK ACCESS'}
  function Enable-ScheduledTask {throw 'UNEXPECTED TASK ACCESS'}
  function Disable-ScheduledTask {throw 'UNEXPECTED TASK ACCESS'}
  function Get-CimInstance {throw 'UNEXPECTED DEVICE INSPECTION'}
  $checks=@('INSTALL.ps1','UPDATE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UNINSTALL.ps1','pcmonitor-agent.ps1')
  foreach($name in $checks){
   $argsFor=@{};if($name -eq 'INSTALL.ps1'){$argsFor.BaseUrl='https://fixture.invalid';$argsFor.ExpectedManifestSha256=$manifestHash}
   if($name -eq 'UPDATE.ps1'){$argsFor.ExpectedManifestSha256=$manifestHash}
   $refused=$false
   try{& (Join-Path $tmp $name) @argsFor}catch{if($_.Exception.Message -like 'LAB build:*'){$refused=$true}else{throw}}
   if(!$refused){throw ('Lab script allowed operational path: '+$name)}
  }
  if(Test-Path -LiteralPath $env:LOCALAPPDATA){throw 'Lab script touched isolated local data'}
  & (Join-Path $tmp 'PCMonitorAgent.exe')
  if($LASTEXITCODE -ne 20){throw 'LAB native host allowed operational launch without marker'}
 }finally{$env:LOCALAPPDATA=$oldLocal}
 Add-Content -LiteralPath (Join-Path $tmp 'pcmonitor-agent.ps1') -Value '# synthetic tamper'
 $tamper=$false
 try{& (Join-Path $tmp 'VERIFY-PACKAGE.ps1') -ExpectedManifestSha256 $manifestHash}catch{$tamper=$true}
 if(!$tamper){throw 'Tampered script passed verification'}
 & (Join-Path $tmp 'PCMonitorAgent.exe') --lab-selftest
 if($LASTEXITCODE -ne 2){throw 'Host accepted tampered agent'}
}finally{Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue}
Write-Host 'LAB PASS: actual Windows parser, in-process host, executable process name/lifecycle, operational lockout, package integrity and tamper rejection.'
