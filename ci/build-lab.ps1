$ErrorActionPreference='Stop'
if($PSVersionTable.PSVersion.Major -ne 5 -or !$env:RUNNER_TEMP){throw 'Windows PowerShell 5.1 standard CI runner required'}
$repo=Split-Path -Parent $PSScriptRoot
$client=Join-Path $repo 'agent'
$out=Join-Path $repo 'dist'
if(Test-Path $out){throw 'Unexpected stale dist: refusing overwrite'}
New-Item -ItemType Directory -Path $out | Out-Null
$build=Join-Path $env:RUNNER_TEMP ('pcmonitor-build-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $build|Out-Null
try{
 # All local PS scripts parsed without execution.
 foreach($f in @(Get-ChildItem -LiteralPath $client -Filter '*.ps1')+@(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1')){
  $tokens=$null;$errors=$null
  $null=[System.Management.Automation.Language.Parser]::ParseFile($f.FullName,[ref]$tokens,[ref]$errors)
  if($errors.Count){$errors | ForEach-Object{Write-Host ($f.Name+': '+$_.Message)};throw "Parser failed: $($f.Name)"}
 }
 $csc=Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
 $sma=[System.Management.Automation.PowerShell].Assembly.Location
 if(!(Test-Path -LiteralPath $csc) -or !(Test-Path -LiteralPath $sma)){throw 'Preinstalled compiler/Windows PowerShell assembly missing; no toolchain download'}
 $hash=(Get-FileHash -LiteralPath (Join-Path $client 'pcmonitor-agent.ps1') -Algorithm SHA256).Hash.ToLowerInvariant()
 $info=Join-Path $build 'BuildInfo.cs'
 ('internal static class BuildInfo { internal const string AgentSha256 = "'+$hash+'"; }')|Set-Content -LiteralPath $info -Encoding ASCII
 $exe=Join-Path $out 'PCMonitorAgent.exe'
 & $csc /nologo /target:exe /platform:x64 /optimize+ /define:LAB_BUILD ("/out:$exe") ("/reference:$sma") (Join-Path $repo 'native\PCMonitorAgent.cs') $info
 if($LASTEXITCODE -ne 0 -or !(Test-Path $exe)){throw 'Windows native-host compilation failed'}
 foreach($f in Get-ChildItem -LiteralPath $client -File){Copy-Item -LiteralPath $f.FullName -Destination $out}
 Copy-Item -LiteralPath (Join-Path $repo 'LICENSE') -Destination $out
 Copy-Item -LiteralPath (Join-Path $repo 'README_LAB.md') -Destination $out
 $files=@('pcmonitor-agent.ps1','INSTALL.ps1','VERIFY-PACKAGE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UPDATE.ps1','UNINSTALL.ps1')
 $manifest=Join-Path $out 'AGENT_SHA256.txt'
 @($files|ForEach-Object{((Get-FileHash (Join-Path $out $_)).Hash.ToLowerInvariant()+'  '+$_)})|Set-Content -LiteralPath $manifest -Encoding ASCII
 & (Join-Path $PSScriptRoot 'test-lab.ps1') -Dist $out
 $sum=Join-Path $out 'SHA256SUMS.txt'
 @(Get-ChildItem -LiteralPath $out -File|Sort-Object Name|ForEach-Object{((Get-FileHash $_.FullName).Hash.ToLowerInvariant()+'  '+$_.Name)})|Set-Content -LiteralPath $sum -Encoding ASCII
 Write-Host ('LAB executable SHA256: '+(Get-FileHash $exe).Hash)
}finally{Remove-Item -LiteralPath $build -Recurse -Force -ErrorAction Stop}
# Expected negative native tests leave LASTEXITCODE nonzero. Only a fully successful
# build, assertions, artifact hashing and cleanup reach this explicit success exit.
exit 0
