// Genuine Windows PowerShell 5.1 in-process host. LAB_BUILD intentionally disables agent execution.
using System;
using System.IO;
using System.Security.Cryptography;
using System.Management.Automation;
using System.Management.Automation.Language;
using System.Reflection;
[assembly:AssemblyTitle("PCMonitorAgent")]
[assembly:AssemblyDescription("PCMonitor Windows PowerShell host — native release candidate")]
[assembly:AssemblyVersion("0.6.3.0")]
[assembly:AssemblyFileVersion("0.6.3.0")]
public static class PCMonitorAgent {
 static bool HashOk(string path) {
  using(var sha=SHA256.Create()) using(var file=File.OpenRead(path)) {
   string got=BitConverter.ToString(sha.ComputeHash(file)).Replace("-","").ToLowerInvariant();
   return String.Equals(got,BuildInfo.AgentSha256,StringComparison.Ordinal);
  }
 }
 public static int Main(string[] args) {
  string script=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"pcmonitor-agent.ps1");
  if(!File.Exists(script)||!HashOk(script)) { Console.Error.WriteLine("Agent source integrity failure.");return 2; }
  try {
   if(args.Length==1 && args[0]=="--lab-selftest"){
    Token[] tokens;ParseError[] errors;Parser.ParseFile(script,out tokens,out errors);
    if(errors.Length!=0){Console.Error.WriteLine("PowerShell parser failed.");return 3;}
    using(PowerShell ps=PowerShell.Create()){
     ps.AddScript("'PCMonitor in-process PowerShell lab'");
     var result=ps.Invoke();
     if(ps.HadErrors||result.Count!=1||result[0].ToString()!="PCMonitor in-process PowerShell lab")return 4;
    }
    Console.WriteLine("LAB SELFTEST PASS");return 0;
   }
   if(args.Length==1 && args[0]=="--lab-hold"){
    using(PowerShell ps=PowerShell.Create()){ps.AddCommand("Start-Sleep").AddParameter("Seconds",5);ps.Invoke();return ps.HadErrors?4:0;}
   }
#if LAB_BUILD
   Console.Error.WriteLine("LAB build: operational agent disabled.");return 20;
#else
   // Future operational build only after separate native/Windows/identity/edge security gate.
   if(File.Exists(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"LAB_ONLY.txt")))return 20;
   foreach(string arg in args)if(arg!="--once"&&arg!="--inventory")return 2;
   using(PowerShell ps=PowerShell.Create()){
    ps.AddCommand(script);
    if(Array.IndexOf(args,"--once")>=0)ps.AddParameter("Once",true);
    if(Array.IndexOf(args,"--inventory")>=0)ps.AddParameter("Inventory",true);
    ps.Invoke();return ps.HadErrors?1:0;
   }
#endif
  } catch {Console.Error.WriteLine("Host failed.");return 1;}
 }
}
