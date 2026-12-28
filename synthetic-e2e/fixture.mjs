// Local-only disposable Windows CI fixture. No third-party dependencies or persistent telemetry.
import https from 'node:https';
import crypto from 'node:crypto';
import fs from 'node:fs';
const [keyPath,certPath,adminPath,portArg='443',mode='pem']=process.argv.slice(2);
const port=Number(portArg);if(!Number.isInteger(port)||port<0||port>65535)throw Error('Bad loopback port');
const expectedHost=()=>server.address().port===443?'localhost':'localhost:'+server.address().port;
if(!keyPath||!certPath||!adminPath) throw Error('Usage: node fixture.mjs <key> <cert> <admin-token-file>');
const admin=fs.readFileSync(adminPath,'utf8').trim();
if(!/^[A-Za-z0-9_-]{43}$/.test(admin)) throw Error('Invalid ephemeral admin token');
const rand=()=>crypto.randomBytes(32).toString('base64url');
const grants=new Map(), devices=new Map(), pending=new Map();
// One synthetic loopback run. Only boolean transport evidence, no request values.
const evidence={reportSeen:false,reportAuthRejected:false,reportSchemaRejected:false,reportAccepted:false,channelSeen:false,channelAccepted:false};
const UUID=/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const json=(res,status,data)=>{res.writeHead(status,{'Content-Type':'application/json','Cache-Control':'no-store'});res.end(JSON.stringify(data));};
const bearer=(req)=>{const h=req.headers.authorization;return typeof h==='string'&&/^Bearer [A-Za-z0-9_-]{43}$/.test(h)?h.slice(7):null};
const auth=(req)=>[...devices.values()].find(d=>d.token===bearer(req)&&!d.revoked);
const limitedBody=async(req)=>{let n=0,chunks=[];for await(const chunk of req){n+=chunk.length;if(n>128000)throw Error('size');chunks.push(chunk);}return JSON.parse(Buffer.concat(chunks).toString());};
// Preserve only the boolean result of a runner-hardware check, not actual inventory values.
const validHardware=(h)=>!!h && typeof h.os==='string' && h.os.length>0 && typeof h.cpu?.model==='string' && h.cpu.model.length>0 && Number.isInteger(h.cpu.cores) && h.cpu.cores>0 && Number.isInteger(h.cpu.logical) && h.cpu.logical>=h.cpu.cores && Number.isFinite(h.ram_mb) && h.ram_mb>0 && Array.isArray(h.disks) && h.disks.length>0 && h.disks.every(d=>['SSD','HDD','Unknown'].includes(d.type)&&Number.isFinite(d.size_gb)&&d.size_gb>0);
const snapshot=(d,x,kind)=>x?.device_id===d.id&&UUID.test(x.snapshot_id||'')&&x.kind===kind&&Number.isInteger(x.collected_at)&&Math.abs(Date.now()/1000-x.collected_at)<120&&Array.isArray(x.metrics?.top_processes)&&x.metrics.top_processes.every(p=>p.name==='redacted')&&(!x.software||x.software.length===0)&&(!x.startup||x.startup.length===0);
function frame(data,opcode=1){const b=Buffer.from(data),head=b.length<126?Buffer.from([0x80|opcode,b.length]):Buffer.from([0x80|opcode,126,b.length>>8,b.length&255]);if(b.length>65535)throw Error('length');return Buffer.concat([head,b]);}
const tlsOptions=mode==='--pfx'?{pfx:fs.readFileSync(keyPath),passphrase:fs.readFileSync(certPath,'utf8').trim()}:{key:fs.readFileSync(keyPath),cert:fs.readFileSync(certPath)};
const server=https.createServer({...tlsOptions,minVersion:'TLSv1.2'},async(req,res)=>{
 try{
  if(!['127.0.0.1','::ffff:127.0.0.1'].includes(req.socket.remoteAddress)||req.headers.host!==expectedHost()) return json(res,403,{error:'local-only'});
  const path=req.url;
  if(path==='/fixture/health'&&req.method==='GET'&&bearer(req)===admin)return json(res,200,{test_only:true});
  if(path.startsWith('/fixture/')){
   if(bearer(req)!==admin)return json(res,401,{error:'unauthorized'});
   if(path==='/fixture/grant'&&req.method==='POST'){const g=rand();grants.set(g,Date.now()+300000);return json(res,201,{grant:g});}
   if(path==='/fixture/state'&&req.method==='GET')return json(res,200,{devices:[...devices.values()].map(({id,startup,manual,receipt,revoked,socket})=>({id,startup,manual,receipt,revoked,connected:!!socket&&!socket.destroyed})),evidence});
   if(path==='/fixture/diagnostic'&&req.method==='POST'){const {id}=await limitedBody(req),d=devices.get(id);if(pending.get(id)?.expires<=Date.now()/1000)pending.delete(id);if(!d||d.revoked||!d.socket||d.socket.destroyed||pending.has(id))return json(res,409,{error:'unavailable'});const cmd={type:'diagnostic',id:crypto.randomUUID(),action:'snapshot',expires:Math.floor(Date.now()/1000)+120};pending.set(id,cmd);d.socket.write(frame(JSON.stringify(cmd)));return json(res,202,{command_id:cmd.id});}
   if(path==='/fixture/revoke'&&req.method==='POST'){const {id}=await limitedBody(req),d=devices.get(id);if(!d)return json(res,404,{error:'unknown'});d.revoked=true;pending.delete(id);d.socket?.destroy();return json(res,200,{revoked:true});}
   // Reject next startup for a single device, for a bounded rollback failure scenario.
   if(path==='/fixture/reject-next-startup'&&req.method==='POST'){const {id}=await limitedBody(req),d=devices.get(id);if(!d)return json(res,404,{error:'unknown'});d.rejectNextStartup=true;return json(res,200,{armed:true});}
   return json(res,404,{error:'not-found'});
  }
  if(path==='/v2/enroll'&&req.method==='POST'){const {grant}=await limitedBody(req);if(!grants.has(grant)||grants.get(grant)<=Date.now())return json(res,401,{error:'invalid-grant'});grants.delete(grant);const id=crypto.randomUUID(),token=rand();devices.set(id,{id,token,startup:null,manual:null,receipt:null,revoked:false,seen:new Set()});return json(res,201,{device_id:id,device_token:token});}
  if(path==='/v2/report'&&req.method==='POST'){evidence.reportSeen=true;const d=auth(req);if(!d){evidence.reportAuthRejected=true;return json(res,401,{error:'unauthorized'});}const x=await limitedBody(req);if(!['startup','manual','emergency'].includes(x.kind)||!snapshot(d,x,x.kind)){evidence.reportSchemaRejected=true;return json(res,400,{error:'invalid-redaction-or-schema'});}if(x.kind==='startup'&&d.rejectNextStartup){d.rejectNextStartup=false;return json(res,503,{error:'synthetic-startup-failure'});}if(d.seen.has(x.snapshot_id))return json(res,409,{error:'replayed-snapshot'});if(d.seen.size>=128)return json(res,429,{error:'fixture-bound'});d.seen.add(x.snapshot_id);evidence.reportAccepted=true;if(x.kind!=='emergency')d[x.kind]={snapshot_id:x.snapshot_id,received_at:Date.now(),agent_version:x.agent_version??null,hardware_verified:x.kind==='startup'?validHardware(x.hardware):null};return json(res,200,{ok:true,snapshot_id:x.snapshot_id});}
  return json(res,404,{error:'not-found'});
 }catch{return json(res,400,{error:'invalid'});}
});
server.on('upgrade',(req,socket,head)=>{
 if(req.url==='/v2/channel')evidence.channelSeen=true;
 const d=auth(req);if(req.url!=='/v2/channel'||req.headers.host!==expectedHost()||!['127.0.0.1','::ffff:127.0.0.1'].includes(socket.remoteAddress)||!d||d.socket&&!d.socket.destroyed||req.headers.upgrade?.toLowerCase()!=='websocket'||req.headers['sec-websocket-version']!=='13'||!req.headers['sec-websocket-key'])return socket.destroy();
 const accept=crypto.createHash('sha1').update(req.headers['sec-websocket-key']+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
 socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: '+accept+'\r\n\r\n');d.socket=socket;evidence.channelAccepted=true;
 let buf=Buffer.alloc(0),fragments=[],size=0,inMessage=false;
 const consume=(chunk)=>{try{buf=Buffer.concat([buf,chunk]);if(buf.length>130000)throw Error('bound');
 while(buf.length>=2){const fin=!!(buf[0]&128),op=buf[0]&15,masked=!!(buf[1]&128);let len=buf[1]&127,off=2;if(!masked||buf[0]&112)throw Error('malformed');if(len===126){if(buf.length<4)return;len=buf.readUInt16BE(2);off=4;}else if(len===127){if(buf.length<10)return;const n=buf.readBigUInt64BE(2);if(n>128000n)throw Error('bound');len=Number(n);off=10;}if(buf.length<off+4+len)return;const mask=buf.subarray(off,off+4),p=Buffer.from(buf.subarray(off+4,off+4+len));buf=buf.subarray(off+4+len);for(let i=0;i<p.length;i++)p[i]^=mask[i%4];
 if(op===8){socket.end(frame('',8));return;}if(op===9){socket.write(frame(p,10));continue;}if(op===10)continue;
 if(op===1&&!inMessage){inMessage=true;}else if(op!==0||!inMessage)throw Error('opcode');
 fragments.push(p);size+=p.length;if(size>128000)throw Error('bound');if(!fin)continue;
 const x=JSON.parse(Buffer.concat(fragments).toString('utf8'));fragments=[];size=0;inMessage=false;
 const cmd=pending.get(d.id);if(d.revoked||!cmd||cmd.expires<=Date.now()/1000||x.command_id!==cmd.id||!snapshot(d,x,'diagnostic')||d.seen.has(x.snapshot_id)||d.seen.size>=128)throw Error('invalid');d.seen.add(x.snapshot_id);
 d.receipt={command_id:cmd.id,snapshot_id:x.snapshot_id,received_at:Date.now(),agent_version:x.agent_version??null};pending.delete(d.id);socket.write(frame(JSON.stringify({type:'receipt',command_id:cmd.id,status:200,ok:true,snapshot_id:x.snapshot_id})));
 }}catch{socket.destroy();}};
 socket.on('data',consume);socket.on('error',()=>socket.destroy());socket.on('close',()=>{if(d.socket===socket){d.socket=null;pending.delete(d.id);}});if(head.length)consume(head);
});
server.listen(port,'127.0.0.1',()=>console.log('READY '+server.address().port));
