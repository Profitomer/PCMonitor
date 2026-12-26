$ErrorActionPreference='Stop'
if($PSVersionTable.PSVersion.Major -ne 5 -or !$env:RUNNER_TEMP){throw 'Windows PowerShell 5.1 CI required'}
$repo=Split-Path -Parent $PSScriptRoot;$client=Join-Path $repo 'agent';$out=Join-Path $repo 'dist';$payload=Join-Path $env:RUNNER_TEMP ('pcmonitor-payload-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $payload,$out|Out-Null
try{
 foreach($f in Get-ChildItem $client -Filter '*.ps1'){$t=$null;$e=$null;$null=[System.Management.Automation.Language.Parser]::ParseFile($f.FullName,[ref]$t,[ref]$e);if($e.Count){throw ('Parser failure '+$f.Name+': '+($e|Out-String))};Copy-Item $f.FullName $payload}
 $csc=Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe';$sma=[System.Management.Automation.PowerShell].Assembly.Location
 $info=Join-Path $payload 'BuildInfo.cs';('internal static class BuildInfo { internal const string AgentSha256 = "'+(Get-FileHash (Join-Path $payload 'pcmonitor-agent.ps1')).Hash.ToLowerInvariant()+'"; }')|Set-Content $info -Encoding ASCII
 $agent=Join-Path $payload 'PCMonitorAgent.exe';& $csc /nologo /target:exe /platform:x64 /optimize+ ("/out:$agent") ("/reference:$sma") (Join-Path $repo 'native\PCMonitorAgent.cs') $info
 if($LASTEXITCODE -ne 0){throw 'Agent compiler failure'}
 & $agent --lab-selftest;if($LASTEXITCODE -ne 0){throw 'Native parser/host failure'}
 & $agent --invalid;if($LASTEXITCODE -ne 2){throw 'Invalid argument accepted'}
 $files=@('pcmonitor-agent.ps1','INSTALL.ps1','VERIFY-PACKAGE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UPDATE.ps1','UNINSTALL.ps1');$manifest=Join-Path $payload 'AGENT_SHA256.txt'
 @($files|ForEach-Object{((Get-FileHash (Join-Path $payload $_)).Hash.ToLowerInvariant()+'  '+$_)})|Set-Content $manifest -Encoding ASCII
 $si=Join-Path $payload 'SetupBuild.cs';('internal static class SetupBuild { internal const string AgentHash = "'+(Get-FileHash $agent).Hash.ToLowerInvariant()+'"; internal const string ManifestHash = "'+(Get-FileHash $manifest).Hash.ToLowerInvariant()+'"; }')|Set-Content $si -Encoding ASCII
 $setup=Join-Path $out 'PCMonitorSetup-x64.exe';$res=@(($files+@('PCMonitorAgent.exe','AGENT_SHA256.txt'))|ForEach-Object{'/resource:'+(Join-Path $payload $_)+','+$_})
 & $csc /nologo /target:exe /platform:x64 /optimize+ ("/out:$setup") @res (Join-Path $repo 'native\PCMonitorSetup.cs') $si
 if($LASTEXITCODE -ne 0){throw 'Setup compiler failure'}
 & $setup --verify-package;if($LASTEXITCODE -ne 0){throw 'Embedded payload verification failed'}
 # Actual Windows DPAPI round-trip of synthetic secret; no actual enrollment, task, or external network.
 $s=ConvertTo-SecureString 'synthetic-only' -AsPlainText -Force;$r=ConvertTo-SecureString (ConvertFrom-SecureString $s);$ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($r);try{if([Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) -ne 'synthetic-only'){throw 'DPAPI mismatch'}}finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)}
 Add-Content (Join-Path $payload 'pcmonitor-agent.ps1') '# tamper';& $agent --lab-selftest;if($LASTEXITCODE -ne 2){throw 'Tampered agent accepted'}
 # This artifact is an operational-capable CANDIDATE, not a released product; no live endpoint or secret embedded.
 'CI verified: x64 compilation, native host, PowerShell parser, setup extraction and manifest, DPAPI, tamper rejection. NOT verified: live installation/enrollment/WSS, rollback and runtime overhead.'|Set-Content (Join-Path $out 'CI_EVIDENCE.txt') -Encoding UTF8
 ((Get-FileHash $setup).Hash.ToLowerInvariant()+'  PCMonitorSetup-x64.exe')|Set-Content (Join-Path $out 'SHA256SUMS.txt') -Encoding ASCII
}finally{Remove-Item $payload -Recurse -Force}
exit 0
