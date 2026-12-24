param([Parameter(Mandatory=$true)][string]$ExpectedManifestSha256)
$ErrorActionPreference='Stop'
if($ExpectedManifestSha256 -notmatch '^[a-fA-F0-9]{64}$'){throw 'Expected owner-verified manifest SHA256 required'}
$manifest=Join-Path $PSScriptRoot 'AGENT_SHA256.txt'
if((Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ne $ExpectedManifestSha256){throw 'Manifest hash mismatch'}
$required=@('pcmonitor-agent.ps1','INSTALL.ps1','VERIFY-PACKAGE.ps1','START.ps1','STOP.ps1','STATUS.ps1','SNAPSHOT.ps1','UPDATE.ps1','UNINSTALL.ps1')
$seen=@{}
foreach($line in Get-Content -LiteralPath $manifest){
 if($line -notmatch '^([a-fA-F0-9]{64})  ([A-Za-z0-9.-]+\.ps1)$'){throw 'Invalid manifest'}
 $hash=$Matches[1];$name=$Matches[2];if($seen.ContainsKey($name) -or $name -notin $required){throw 'Unexpected file'}
 if((Get-FileHash -LiteralPath (Join-Path $PSScriptRoot $name) -Algorithm SHA256).Hash -ne $hash){throw 'Package integrity failure'}
 $seen[$name]=$true
}
if($seen.Count -ne $required.Count){throw 'Incomplete package'}
