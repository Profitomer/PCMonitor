using System;
using System.IO;
using System.Diagnostics;
using System.Reflection;
using System.Security.Cryptography;
using System.Security.AccessControl;
using System.Security.Principal;
[assembly:AssemblyTitle("PCMonitor Setup")]
[assembly:AssemblyVersion("0.6.3.1")]
public static class PCMonitorSetup {
 static readonly string[] names = {"PCMonitorAgent.exe","pcmonitor-agent.ps1","INSTALL.ps1","UPDATE.ps1","VERIFY-PACKAGE.ps1","START.ps1","STOP.ps1","STATUS.ps1","SNAPSHOT.ps1","UNINSTALL.ps1","AGENT_SHA256.txt"};
 static string SHA(string path) {using(var sha=SHA256.Create())using(var f=File.OpenRead(path))return BitConverter.ToString(sha.ComputeHash(f)).Replace("-","").ToLowerInvariant();}
 static void Extract(string dir) {foreach(string name in names)using(Stream s=Assembly.GetExecutingAssembly().GetManifestResourceStream(name)){if(s==null)throw new IOException("Embedded file missing: "+name);using(var f=new FileStream(Path.Combine(dir,name),FileMode.CreateNew,FileAccess.Write,FileShare.None))s.CopyTo(f);}}
 static int Main(string[] args){
  string stage=Path.Combine(Path.GetTempPath(),"PCMonitorSetup-"+Guid.NewGuid().ToString("N"));
  try{
   var sid=WindowsIdentity.GetCurrent().User;var acl=new DirectorySecurity();acl.SetOwner(sid);acl.SetAccessRuleProtection(true,false);foreach(var identity in new SecurityIdentifier[]{sid,new SecurityIdentifier(WellKnownSidType.LocalSystemSid,null)})acl.AddAccessRule(new FileSystemAccessRule(identity,FileSystemRights.FullControl,InheritanceFlags.ContainerInherit|InheritanceFlags.ObjectInherit,PropagationFlags.None,AccessControlType.Allow));Directory.CreateDirectory(stage,acl);Extract(stage);
   if(SHA(Path.Combine(stage,"PCMonitorAgent.exe"))!=SetupBuild.AgentHash||SHA(Path.Combine(stage,"AGENT_SHA256.txt"))!=SetupBuild.ManifestHash)throw new IOException("Package integrity check failed");
   string ps=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"WindowsPowerShell\\v1.0\\powershell.exe");
   if(args.Length==1&&args[0]=="--verify-package"){
    return Run(ps,"-NoProfile -NonInteractive -File \""+Path.Combine(stage,"VERIFY-PACKAGE.ps1")+"\" -ExpectedManifestSha256 "+SetupBuild.ManifestHash);
   }
   if(args.Length!=0){Console.Error.WriteLine("Unsupported argument");return 2;}
   Console.WriteLine("PCMonitor 0.6.3.1 UNRELEASED — read-only diagnostics for your own Windows PC.");
   Console.WriteLine("Installs a current-user scheduled task; sends hardware and load metrics to an approved HTTPS service. Names of software, startup tasks and processes are OFF by default. No remote control. You can stop or uninstall the task.");
   Console.Write("Type INSTALL to continue: ");if(Console.ReadLine()!="INSTALL")return 0;
   Console.Write("Type NEW for first install or MIGRATE for explicit legacy re-enrollment: ");string mode=Console.ReadLine();if(mode!="NEW"&&mode!="MIGRATE")return 0;
   Console.Write("Approved PCMonitor HTTPS service address: ");string v=Console.ReadLine();Uri u;
   if(!Uri.TryCreate(v,UriKind.Absolute,out u)||u.Scheme!="https"||u.Port!=443||u.UserInfo!=""||u.Query!=""||u.Fragment!=""||u.AbsolutePath!="/"||u.GetLeftPart(UriPartial.Authority)!=v||v.IndexOf('"')>=0)throw new ArgumentException("Enter an exact HTTPS origin, no path or trailing slash.");
   string command="-NoProfile -File \""+Path.Combine(stage,"INSTALL.ps1")+"\" -BaseUrl \""+v+"\" -ExpectedManifestSha256 "+SetupBuild.ManifestHash+" -ExpectedExeSha256 "+SetupBuild.AgentHash+(mode=="MIGRATE"?" -ReenrollLegacy":"");
   int code=Run(ps,command);Console.WriteLine(code==0?"Setup script completed. Check status for confirmation.":"Installation was not confirmed. No success claimed.");return code;
  }catch(Exception e){Console.Error.WriteLine(e.Message);return 1;}
  finally{try{if(Directory.Exists(stage))Directory.Delete(stage,true);}catch{Console.Error.WriteLine("Temporary extraction cleanup failed.");}if(args.Length==0&&!Console.IsInputRedirected){Console.WriteLine("Press Enter to close.");Console.ReadLine();}}
 }
 static int Run(string file,string args){var p=new ProcessStartInfo(file,args);p.UseShellExecute=false;using(var child=Process.Start(p)){child.WaitForExit();return child.ExitCode;}}
}
