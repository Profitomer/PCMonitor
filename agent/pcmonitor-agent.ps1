# PCMonitor v0.6 candidate. Windows PowerShell 5.1+. Read-only diagnostics; no remote process control.
param([switch]$Once,[switch]$Inventory)
$ErrorActionPreference='Stop'
$root=Join-Path $env:LOCALAPPDATA 'PCMonitor\v6'
$configFile=Join-Path $root 'config.json'
$statusFile=Join-Path $root 'status.json'
$eventFile=Join-Path $root 'emergency-state.json'
$spoolFile=Join-Path $root 'emergency-pending.json'
$replayFile=Join-Path $root 'diagnostic-ids.json'
$script:startupVerified=$false
$script:channelVerified=$false
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::ServerCertificateValidationCallback=$null
function UnixNow { return [int64]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) }
function Write-Atomic($path,$value) {
 $tmp=$path+'.tmp-'+[Guid]::NewGuid().ToString('N')
 $value | ConvertTo-Json -Depth 9 -Compress | Set-Content -LiteralPath $tmp -Encoding UTF8
 if(Test-Path -LiteralPath $path){[IO.File]::Replace($tmp,$path,[System.Management.Automation.Language.NullString]::Value)}else{[IO.File]::Move($tmp,$path)}
}
function Read-Local($path,$default) { try{return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)}catch{return $default} }
function Status($message,$ok=$true){try{Write-Atomic $statusFile @{timestamp=[DateTime]::UtcNow.ToString('o');success=$ok;message=$message;version='0.6.1';startup_verified=$script:startupVerified;channel_verified=$script:channelVerified;process=[Diagnostics.Process]::GetCurrentProcess().ProcessName}}catch{}}
Status 'Agent script entered' $false
function Get-SecretFromDpapi([string]$cipherText) {
 $secure=ConvertTo-SecureString -String $cipherText
 $ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
 try{return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)}finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)}
}
function Clean-Name($s,$n) {
 $v=[string]$s; if($v -match '[\\/\x00-\x1f\x7f]'){return $null};if($v.Length -gt $n){$v=$v.Substring(0,$n)};return $v
}
function Read-Metric([scriptblock]$block){try{return & $block}catch{return $null}}
# Small local P/Invoke (no recurring WMI inventory or process scans).
$nativeReady=$false
try {
 if(-not ('PCMonitor.NativeSample' -as [type])){
 Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
namespace PCMonitor {
 public static class NativeSample {
  [StructLayout(LayoutKind.Sequential)] public struct FT { public uint lo,hi; public ulong Value {get {return ((ulong)hi<<32)|lo;}} }
  [StructLayout(LayoutKind.Sequential)] public struct MS {public uint length,load; public ulong total,avail,tf,pf,tv,av,ae;}
  [DllImport("kernel32.dll")] static extern bool GetSystemTimes(out FT idle,out FT kernel,out FT user);
  [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx(ref MS m);
  public static ulong[] Times(){FT i,k,u;if(!GetSystemTimes(out i,out k,out u))return null;return new[]{i.Value,k.Value,u.Value};}
  public static ulong[] Memory(){MS m=new MS();m.length=(uint)Marshal.SizeOf(typeof(MS));if(!GlobalMemoryStatusEx(ref m))return null;return new[]{(ulong)m.load,m.total,m.avail};}
 }
}
'@ -ErrorAction Stop
 };$nativeReady=$true
}catch{Status 'Native counters unavailable; emergency detector disabled' $false}
$script:lastTimes=$null
$script:lastEmergencyCheck=0
$script:nextSpoolAttempt=0
function Cheap-Sample {
 $cpu=$null;$ram=$null;$used=$null
 if($nativeReady){
  $v=[PCMonitor.NativeSample]::Times();$m=[PCMonitor.NativeSample]::Memory()
  if($v -and $script:lastTimes){$d=([double]$v[1]-[double]$script:lastTimes[1])+([double]$v[2]-[double]$script:lastTimes[2]);$idle=[double]$v[0]-[double]$script:lastTimes[0];if($d -gt 0){$cpu=[Math]::Round([Math]::Min(100,[Math]::Max(0,100*($d-$idle)/$d)),1)}}
  if($v){$script:lastTimes=$v};if($m){$ram=[int]$m[0];$used=[Math]::Round(([double]$m[1]-[double]$m[2])/1MB)}
 }
 return @{cpu_percent=$cpu;memory_percent=$ram;memory_used_mb=$used}
}
# From v0.4.0: two-point bounded process sampling; no command lines or paths.
function Snapshot-Processes {
 $before=@{};$start=[DateTime]::UtcNow
 foreach($x in @(Get-Process -ErrorAction SilentlyContinue)){try{if($x.Id -gt 0 -and $null -ne $x.CPU){$before[[string]$x.Id]=@([double]$x.CPU,$x.StartTime.Ticks)}}catch{}}
 Start-Sleep -Seconds 2
 $elapsed=[Math]::Max(0.1,([DateTime]::UtcNow-$start).TotalSeconds);$cores=[Math]::Max(1,[Environment]::ProcessorCount)
 $items=@(foreach($x in @(Get-Process -ErrorAction SilentlyContinue)){try{$name=if($cfg.scopes.process_names){Clean-Name $x.ProcessName 100}else{'redacted'};if(!$name -or $x.Id -le 0){continue};$cpu=$null;$old=$before[[string]$x.Id];if($old -and $old[1] -eq $x.StartTime.Ticks -and $null -ne $x.CPU){$cpu=[Math]::Round([Math]::Min(100,[Math]::Max(0,100*([double]$x.CPU-$old[0])/$elapsed/$cores)),1)};[pscustomobject]@{name=$name;pid=[int]$x.Id;cpu_percent=$cpu;memory_mb=[Math]::Round([double]$x.WorkingSet64/1MB,1)}}catch{}})
 $byCpu=@($items|Sort-Object cpu_percent -Descending|Select-Object -First 12);$byMem=@($items|Sort-Object memory_mb -Descending|Select-Object -First 12)
 return @($byCpu+$byMem|Sort-Object pid -Unique|Select-Object -First 24)
}
function Hardware {
 $cpu=Read-Metric {Get-CimInstance Win32_Processor -OperationTimeoutSec 5 | Select-Object -First 1}
 $os=Read-Metric {Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 5}
 $cs=Read-Metric {Get-CimInstance Win32_ComputerSystem -OperationTimeoutSec 5}
 $disks=@(try{Get-PhysicalDisk -ErrorAction Stop|Select-Object -First 16|ForEach-Object{$type=[string]$_.MediaType;if($type -notin @('SSD','HDD')){$type='Unknown'};@{type=$type;size_gb=[Math]::Round([double]$_.Size/1GB,1)}}}catch{try{Get-CimInstance Win32_DiskDrive -OperationTimeoutSec 5|Select-Object -First 16|ForEach-Object{@{type='Unknown';size_gb=[Math]::Round([double]$_.Size/1GB,1)}}}catch{}})
 return @{os=(Clean-Name ($os.Caption+' '+$os.Version) 120);cpu=@{model=(Clean-Name $cpu.Name 120);cores=$cpu.NumberOfCores;logical=$cpu.NumberOfLogicalProcessors;max_mhz=$cpu.MaxClockSpeed;current_mhz=$cpu.CurrentClockSpeed};ram_mb=if($cs){[Math]::Round([double]$cs.TotalPhysicalMemory/1MB)}else{$null};disks=$disks}
}
function Software {
 $paths=@('HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*')
 $items=@(foreach($path in $paths){try{Get-ItemProperty $path -ErrorAction SilentlyContinue | Select-Object -First 300 | ForEach-Object{$n=Clean-Name $_.DisplayName 120;if($n){[pscustomobject]@{name=$n;version=(Clean-Name $_.DisplayVersion 60)}}}}catch{}})
 return @($items|Sort-Object name,version -Unique|Select-Object -First 300)
}
function Startup {
 $sources=@(@{type='run_hkcu';path='HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'},@{type='run_hklm';path='HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'},@{type='run_hklm32';path='HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'})
 $items=@(foreach($s in $sources){try{$k=Get-Item -LiteralPath $s.path;foreach($n in @($k.GetValueNames()|Select-Object -First 50)){$name=Clean-Name $n 100;if($name){@{type=$s.type;name=$name;enabled=$null}}}}catch{}}
 foreach($s in @(@{type='startup_user';path=[Environment]::GetFolderPath('Startup')},@{type='startup_common';path=[Environment]::GetFolderPath('CommonStartup')})){try{Get-ChildItem -LiteralPath $s.path -File|Select-Object -First 40|ForEach-Object{$n=Clean-Name $_.Name 100;if($n){@{type=$s.type;name=$n;enabled=$null}}}}catch{}}
 try{Get-ScheduledTask -ErrorAction Stop|Where-Object {$_.TaskPath -notlike '\Microsoft\*'}|Select-Object -First 50|ForEach-Object{$n=Clean-Name $_.TaskName 100;if($n){@{type='scheduled_task';name=$n;enabled=($_.State -ne 'Disabled')}}}}catch{}
 try{Get-CimInstance Win32_Service -Filter "StartMode='Auto'" -OperationTimeoutSec 5|Select-Object -First 50|ForEach-Object{$n=Clean-Name $_.Name 100;if($n){@{type='service_auto';name=$n;enabled=$true}}}}catch{})
 return @($items|Select-Object -First 180)
}
function Snapshot($kind,$withInventory=$false,$commandId=$null,$sample=$null){
 if(!$sample){$sample=Cheap-Sample};$top=@(Snapshot-Processes);if($null -eq $sample.cpu_percent){$sample=Cheap-Sample}
 $disk=Read-Metric {[double](Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -OperationTimeoutSec 5|Select-Object -First 1 -ExpandProperty PercentDiskTime)}
 if($null -ne $disk){$disk=[Math]::Min(100,[Math]::Max(0,$disk))}
 $r=[ordered]@{device_id=$cfg.device_id;snapshot_id=[Guid]::NewGuid().ToString();kind=$kind;collected_at=(UnixNow);agent_version='0.6.1';metrics=@{cpu_percent=$sample.cpu_percent;memory_percent=$sample.memory_percent;memory_used_mb=$sample.memory_used_mb;disk_busy_percent=$disk;top_processes=$top}}
 if($withInventory){$r.hardware=Hardware;$r.software=@(if($cfg.scopes.software){Software});$r.startup=@(if($cfg.scopes.startup){Startup});$r.inventory_scopes=@{software=[bool]$cfg.scopes.software;startup=[bool]$cfg.scopes.startup}}
 if($commandId){$r.command_id=$commandId};return $r
}
function Send-Report($x){$json=$x|ConvertTo-Json -Depth 9 -Compress;if([Text.Encoding]::UTF8.GetByteCount($json)-gt 128000){throw 'report too large'}
 return Invoke-RestMethod -Uri ($cfg.base_url+'/v2/report') -Method Post -Body $json -ContentType 'application/json' -Headers @{Authorization='Bearer '+$token} -MaximumRedirection 0 -TimeoutSec 15 -ErrorAction Stop}
function Read-Spool {
 try{$x=Read-Local $spoolFile $null;if(!$x -or !$x.protected){return $null};return ((Get-SecretFromDpapi ([string]$x.protected))|ConvertFrom-Json)}catch{return $null}
}
function Save-Spool($x){
 $raw=$x|ConvertTo-Json -Depth 9 -Compress
 $secure=ConvertTo-SecureString $raw -AsPlainText -Force
 Write-Atomic $spoolFile @{protected=(ConvertFrom-SecureString $secure)}
}
function Try-Spool {
 if(!(Test-Path -LiteralPath $spoolFile) -or (UnixNow)-lt $script:nextSpoolAttempt){return}
 $script:nextSpoolAttempt=(UnixNow)+300
 $x=Read-Spool;if(!$x -or $x.collected_at -lt ((UnixNow)-86400)){Remove-Item -LiteralPath $spoolFile -ErrorAction SilentlyContinue;return}
 try{$r=Send-Report $x;if($r.ok -and $r.snapshot_id -eq $x.snapshot_id){Remove-Item -LiteralPath $spoolFile -ErrorAction SilentlyContinue}}catch{Status 'Emergency report retained; no immediate retry' $false}
}
function Emergency-Check {
 if(!$nativeReady){return};$n=UnixNow;if($n-$script:lastEmergencyCheck -lt 15){return};$script:lastEmergencyCheck=$n;$sample=Cheap-Sample;$today=[DateTime]::UtcNow.ToString('yyyy-MM-dd')
 $s=Read-Local $eventFile ([pscustomobject]@{day=$today;count=0;high=0;latched=$false;lowSince=$null})
 if($s.day -ne $today){$s.day=$today;$s.count=0}
 $high=(($null -ne $sample.cpu_percent -and $sample.cpu_percent -ge 95)-or($null -ne $sample.memory_percent -and $sample.memory_percent -ge 94))
 $low=($null -ne $sample.cpu_percent -and $null -ne $sample.memory_percent -and $sample.cpu_percent -lt 85 -and $sample.memory_percent -lt 85)
 $old=($s|ConvertTo-Json -Compress)
 if($high){$s.high=[Math]::Min(3,([int]$s.high+1))}else{$s.high=0}
 $emit=$false
 if($s.latched){if($low){if($null -eq $s.lowSince){$s.lowSince=$n};if($n-[int64]$s.lowSince -ge 60){$s.latched=$false;$s.high=0;$s.lowSince=$null}}else{$s.lowSince=$null}}
 elseif($s.high -ge 3){$s.latched=$true;$s.lowSince=$null;if($s.count -lt 3){$s.count++;$emit=$true}}
 if(($s|ConvertTo-Json -Compress)-ne $old){Write-Atomic $eventFile $s}
 if($emit){
  # At most one bounded pending file; retain earliest episode when offline.
  if(Test-Path -LiteralPath $spoolFile){$oldPending=Read-Spool;if($oldPending -and $oldPending.collected_at -ge ($n-86400)){return};Remove-Item -LiteralPath $spoolFile -ErrorAction SilentlyContinue}
  try{$x=Snapshot 'emergency' $false $null $sample;Save-Spool $x;Try-Spool}catch{Status 'Emergency snapshot incomplete' $false}
 }
}
function Send-WS($ws,$data){
 $bytes=[Text.Encoding]::UTF8.GetBytes(($data|ConvertTo-Json -Depth 9 -Compress));if($bytes.Length -gt 128000){throw 'report too large'}
 $cts=[Threading.CancellationTokenSource]::new(15000);try{$ws.SendAsync([ArraySegment[byte]]::new($bytes),[Net.WebSockets.WebSocketMessageType]::Text,$true,$cts.Token).GetAwaiter().GetResult()}finally{$cts.Dispose()}
}
function Handle-Command($ws,$raw){
 $c=$raw|ConvertFrom-Json;if($c.type -ne 'diagnostic' -or $c.action -notin @('snapshot','inventory') -or [string]$c.id -notmatch '^[a-f0-9-]{36}$' -or [int64]$c.expires -le (UnixNow) -or [int64]$c.expires -gt ((UnixNow)+120)){return}
 $seen=@(Read-Local $replayFile @()|Where-Object {$_.expires -gt (UnixNow)}|Select-Object -First 31)
 if($seen.id -contains $c.id){return}
 # Reserve before collection; no retries of a command even if outcome unknown.
 Write-Atomic $replayFile @($seen+@(@{id=$c.id;expires=$c.expires}))
 $x=Snapshot 'diagnostic' ($c.action -eq 'inventory') $c.id
 if([int64]$c.expires -gt (UnixNow)){Send-WS $ws $x}
}
function Wait-Local([int]$seconds){
 $end=(UnixNow)+$seconds;while((UnixNow)-lt $end){Start-Sleep -Seconds ([Math]::Min(15,[Math]::Max(1,$end-(UnixNow))));Emergency-Check}
}
function Run-Channel {
 $delay=15;$attempt=0
 while($attempt -lt 6){
  $ws=[Net.WebSockets.ClientWebSocket]::new();$cts=[Threading.CancellationTokenSource]::new(15000)
  try{
   Status 'Diagnostic channel connecting' $false
   $ws.Options.SetRequestHeader('Authorization','Bearer '+$token);$ws.Options.KeepAliveInterval=[TimeSpan]::Zero
   $ws.ConnectAsync([Uri]($cfg.base_url.Replace('https://','wss://')+'/v2/channel'),$cts.Token).GetAwaiter().GetResult();$script:channelVerified=$true;Status 'Diagnostic channel connected (not a live response guarantee)'
   Try-Spool
   $buffer=New-Object byte[] 8192;$receive=$null;$stream=[IO.MemoryStream]::new()
   try{
    while($ws.State -eq [Net.WebSockets.WebSocketState]::Open){
     if(!$receive){$receive=$ws.ReceiveAsync([ArraySegment[byte]]::new($buffer),[Threading.CancellationToken]::None)}
     if(!$receive.Wait(15000)){Emergency-Check;continue}
     $r=$receive.GetAwaiter().GetResult();$receive=$null
     if($r.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close){break}
     if($r.MessageType -ne [Net.WebSockets.WebSocketMessageType]::Text -or $stream.Length+$r.Count -gt 16000){throw 'invalid message'}
     $stream.Write($buffer,0,$r.Count)
     if($r.EndOfMessage){$raw=[Text.Encoding]::UTF8.GetString($stream.ToArray());$stream.SetLength(0);try{Handle-Command $ws $raw}catch{Status 'Read-only diagnostic failed' $false}}
     Emergency-Check
    }
   }finally{$stream.Dispose()}
  }catch{$script:channelVerified=$false;Status 'Diagnostic channel unavailable; bounded reconnect' $false}
  finally{$script:channelVerified=$false;$cts.Dispose();$ws.Dispose()}
  $attempt++;if($attempt -lt 6){Wait-Local $delay;$delay=[Math]::Min(300,$delay*2)}
 }
 Status 'Channel offline; restart agent manually to reconnect. Local emergency detection active.' $false
 while($true){Wait-Local 15}
}
Status 'Enrollment config checking' $false
if(!(Test-Path -LiteralPath $configFile)){Status 'Enrollment config missing' $false;throw 'v0.6 enrollment missing; no old token imported'}
$record=Read-Local $configFile $null
if(!$record -or $record.version -ne '0.6.1' -or !$record.protected){Status 'Enrollment config invalid' $false;throw 'Invalid v0.6.1 enrollment'}
try{$cfg=(Get-SecretFromDpapi ([string]$record.protected))|ConvertFrom-Json}catch{Status 'Enrollment DPAPI unavailable' $false;throw}
$uri=$null;if(![Uri]::TryCreate([string]$cfg.base_url,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.Port -ne 443 -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/' -or $uri.GetLeftPart([UriPartial]::Authority) -ne [string]$cfg.base_url -or [string]$cfg.device_id -notmatch '^[a-f0-9-]{36}$'){throw 'Invalid pinned origin or enrollment'}
$token=[string]$cfg.device_token;$cfg.device_token=$null
if($token -notmatch '^[A-Za-z0-9_-]{43}$'){Status 'Enrollment credential invalid' $false;throw 'Invalid device credential'}
Status 'Enrollment config validated' $false
$null=Cheap-Sample
if($Once){try{$x=Snapshot 'manual' $Inventory;$r=Send-Report $x;if(!$r.ok -or $r.snapshot_id -ne $x.snapshot_id){throw 'Manual report receipt missing'};Status 'Manual snapshot accepted';exit 0}catch{Status 'Manual snapshot not confirmed' $false;exit 1}}
$mutex=[Threading.Mutex]::new($false,'Local\PCMonitorAgent-v6')
if(!$mutex.WaitOne(0)){Status 'Existing agent mutex' $false;exit 0}
try{
 Try-Spool
 try{Status 'Startup collection beginning' $false;$startup=Snapshot 'startup' $true;Status 'Startup report sending' $false;$r=Send-Report $startup;if(!$r.ok -or $r.snapshot_id -ne $startup.snapshot_id){throw 'Start receipt unknown'};$script:startupVerified=$true;Status 'Startup snapshot accepted'}catch{Status 'Startup snapshot not confirmed; no periodic resend' $false}
 Run-Channel
}finally{$mutex.ReleaseMutex();$mutex.Dispose();$token=$null}
