#!/usr/bin/env python3
"""Exercise actual monitor/lease/request code without app jobs, audio reads or fan writes."""
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import contextlib, json, subprocess, threading, time, urllib.parse, tempfile
BASE = Path(__file__).resolve().parent
SOURCE = BASE.parents[1]/'Modules/Sensors/voiceboxCooling.swift'
temporary = tempfile.TemporaryDirectory(prefix='stats-voicebox-checks-')
HERE = Path(temporary.name)
requests = []
class Server(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *args): pass
    def do_GET(self):
        requests.append({'path':self.path, 'cookie':self.headers.get('Cookie'), 'authorization':self.headers.get('Authorization')})
        path=urllib.parse.urlsplit(self.path).path
        if path == '/timeout': time.sleep(3)
        if path == '/redirect':
            self.send_response(302);self.send_header('Location','/redirect-target');self.send_header('Content-Length','0');self.end_headers();return
        if path == '/declared-oversize':
            self.send_response(200);self.send_header('Content-Length','65537');self.end_headers();self.close_connection=True;return
        if path == '/stream-oversize':
            self.send_response(200);self.send_header('Transfer-Encoding','chunked');self.end_headers()
            try:
                for _ in range(9):
                    chunk=b' ' * 8192;self.wfile.write(f'{len(chunk):x}\r\n'.encode()+chunk+b'\r\n');self.wfile.flush()
                self.wfile.write(b'0\r\n\r\n')
            except (BrokenPipeError,ConnectionResetError): pass
            return
        bodies={'/active':{'generations':[{'id':'test'}]}, '/idle':{'generations':[]},'/cookie':{'generations':[]},'/inspect':{'generations':[]},'/timeout':{'generations':[]},'/scalar':{'generations':'invalid'},'/missing':{},'/too-many':{'generations':[{}]*257},'/server-error':{'generations':[{}]},'/redirect-target':{'generations':[{}]},'/unauthorized':{}}
        body=b'{' if path=='/malformed' else json.dumps(bodies.get(path,{})).encode()
        if path=='/exact-limit': body=b'{"generations":[]}' + b' ' * (65536-len(b'{"generations":[]}'))
        self.send_response(500 if path=='/server-error' else 401 if path=='/unauthorized' else 200)
        if path=='/cookie': self.send_header('Set-Cookie','stats-test=do-not-store; Path=/')
        if path=='/unauthorized': self.send_header('WWW-Authenticate','Basic realm="local test"')
        self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(body)));self.end_headers()
        with contextlib.suppress(BrokenPipeError,ConnectionResetError): self.wfile.write(body)
server=ThreadingHTTPServer(('127.0.0.1',0),Server)
thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
production=SOURCE.read_text().replace('import Kit\n','')
mock=r'''
final class Store {
 static let shared = Store()
 var enabled = false
 func bool(key: String, defaultValue: Bool) -> Bool { enabled }
}
'''
fixtures=r'''
var checks = 0
var testChildren:[Process]=[]
func check(_ value: Bool, _ label: String) {
 checks += 1
 if !value { for child in testChildren where child.isRunning { child.terminate(); child.waitUntilExit() }; fatalError("FAIL: \(label)") }
}
func pump(_ seconds: TimeInterval) { let end=Date().addingTimeInterval(seconds); while Date()<end { RunLoop.main.run(mode:.default,before:min(end,Date().addingTimeInterval(0.01))) } }
func waitFor(_ predicate: () -> Bool, timeout: TimeInterval = 5) { let end=Date().addingTimeInterval(timeout);while !predicate() && Date()<end {pump(0.01)};check(predicate(),"Asynchronous callback arrived before deadline") }
func processInfo(_ pid: Int32) -> proc_bsdinfo {
 var info=proc_bsdinfo();let size=Int32(MemoryLayout<proc_bsdinfo>.size)
 check(proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,size)==size,"Read exact test process identity")
 return info
}
let directory=FileManager.default.temporaryDirectory.appendingPathComponent("stats-voicebox-tests-\(UUID().uuidString)")
try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
defer{try? FileManager.default.removeItem(at:directory)}
func lease(_ id:String,_ pid:Int32,_ info:proc_bsdinfo,status:String="active") -> [String:Any] {
 ["schemaVersion":1,"producer":"voicebox-external-mlx","leaseID":id,"pid":pid,"uid":getuid(),"processStartSec":info.pbi_start_tvsec,"processStartUsec":info.pbi_start_tvusec,"status":status,"beganAt":Date().timeIntervalSince1970]
}
@discardableResult
func save(_ object:[String:Any],_ id:String,_ folder:URL=directory,mode:Int=0o600) throws -> URL {
 let file=folder.appendingPathComponent(id+".json")
 try JSONSerialization.data(withJSONObject:object).write(to:file)
 try FileManager.default.setAttributes([.posixPermissions:mode],ofItemAtPath:file.path)
 return file
}
func clear() throws { for file in try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil){try FileManager.default.removeItem(at:file)} }
let child=Process();child.executableURL=URL(fileURLWithPath:"/bin/sleep");child.arguments=["30"];child.standardOutput=FileHandle.nullDevice;child.standardError=FileHandle.nullDevice;try child.run();testChildren.append(child)
defer{if child.isRunning{child.terminate();child.waitUntilExit()}}
let pid=child.processIdentifier, info=processInfo(child.processIdentifier), id=UUID().uuidString
check(VoiceboxRenderLeases.processMatches(pid:pid,uid:getuid(),seconds:info.pbi_start_tvsec,microseconds:info.pbi_start_tvusec),"Exact real child identity matches")
check(!VoiceboxRenderLeases.processMatches(pid:1,uid:getuid(),seconds:info.pbi_start_tvsec,microseconds:info.pbi_start_tvusec),"PID1 rejected")
check(!VoiceboxRenderLeases.processMatches(pid:pid,uid:getuid()+1,seconds:info.pbi_start_tvsec,microseconds:info.pbi_start_tvusec),"Different UID rejected")
check(!VoiceboxRenderLeases.processMatches(pid:pid,uid:getuid(),seconds:info.pbi_start_tvsec,microseconds:info.pbi_start_tvusec+1),"PID reuse/start mismatch rejected")
let original=lease(id,pid,info)
try save(original,id)
check(VoiceboxRenderLeases.read(directory:directory).active==[id],"Private active real-child lease read")
try clear()
var variants:[(String,Any)]=[("schemaVersion",2),("schemaVersion",true),("schemaVersion","1"),("producer","other"),("leaseID",UUID().uuidString),("pid",0),("pid",Double(pid)+0.5),("uid",getuid()+1),("processStartSec",info.pbi_start_tvsec+1),("processStartUsec",info.pbi_start_tvusec+1),("status","unknown"),("beganAt",0),("beganAt",-1),("beganAt","now")]
for (key,value) in variants {
 var object=original;object[key]=value;try save(object,id)
 check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"Invalid schema/value \(key)=\(value) rejected")
 try clear()
}
for key in original.keys {
 var object=original;object.removeValue(forKey:key);try save(object,id)
 check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"Missing field \(key) rejected")
 try clear()
}
let publicFile=try save(original,id,mode:0o644)
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"Public lease file rejected")
check(FileManager.default.fileExists(atPath:publicFile.path),"Rejected permission/schema files are not deleted")
try clear()
let secret=directory.appendingPathComponent("original-record")
try JSONSerialization.data(withJSONObject:original).write(to:secret);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:secret.path)
try FileManager.default.createSymbolicLink(at:directory.appendingPathComponent(id+".json"),withDestinationURL:secret)
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"Symlink lease file rejected")
check(FileManager.default.fileExists(atPath:secret.path),"Symlink target untouched")
try clear()
let oversized=directory.appendingPathComponent(id+".json");try Data(repeating:0x20,count:4097).write(to:oversized);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:oversized.path)
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"4097-byte lease rejected")
try clear()
try Data("{".utf8).write(to:oversized);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:oversized.path)
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"Malformed JSON rejected")
try clear()
let fifo=directory.appendingPathComponent(id+".json");check(mkfifo(fifo.path,0o600)==0,"Create isolated FIFO fixture")
let fifoStart=ProcessInfo.processInfo.systemUptime
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"FIFO lease rejected without blocking")
check(ProcessInfo.processInfo.systemUptime-fifoStart<0.5,"FIFO scan remains bounded")
try clear()
try save(original,id)
try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:directory.path)
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"Public directory rejected")
try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path)
let symlinkDir=directory.appendingPathExtension("symlink");try FileManager.default.createSymbolicLink(at:symlinkDir,withDestinationURL:directory)
check(VoiceboxRenderLeases.read(directory:symlinkDir).active.isEmpty,"Symlink directory rejected")
try FileManager.default.removeItem(at:symlinkDir)
try clear()
for _ in 0..<256 {let leaseID=UUID().uuidString;try save(lease(leaseID,pid,info),leaseID)}
check(VoiceboxRenderLeases.read(directory:directory).active.count==256,"256 valid leases supported")
let extra=UUID().uuidString;try save(lease(extra,pid,info),extra)
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"257th record fails closed rather than unbounded scan")
try clear()
let duplicateA=UUID().uuidString,duplicateB=UUID().uuidString
try save(lease(duplicateA,pid,info),duplicateA);try save(lease(duplicateB,pid,info),duplicateB)
check(VoiceboxRenderLeases.read(directory:directory).active==[duplicateA,duplicateB],"Overlapping leases from one process remain distinct")
try clear()
try save(lease(id,pid,info,status:"finished"),id)
let finished=VoiceboxRenderLeases.read(directory:directory)
check(finished.finished==[id] && finished.active.isEmpty,"Finished lease is safe terminal even before process exit")
check(!FileManager.default.fileExists(atPath:directory.appendingPathComponent(id+".json").path),"Finished terminal record cleaned")
try save(lease(id,pid,info,status:"failed"),id)
let failed=VoiceboxRenderLeases.read(directory:directory)
check(failed.finished.isEmpty && failed.active.isEmpty,"Failed lease cannot claim safe terminal")
check(!FileManager.default.fileExists(atPath:directory.appendingPathComponent(id+".json").path),"Failed terminal record cleaned")
let normalChild=Process();normalChild.executableURL=URL(fileURLWithPath:"/bin/sleep");normalChild.arguments=["0.2"];normalChild.standardOutput=FileHandle.nullDevice;normalChild.standardError=FileHandle.nullDevice;try normalChild.run();testChildren.append(normalChild);let normalInfo=processInfo(normalChild.processIdentifier),normalID=UUID().uuidString
try save(lease(normalID,normalChild.processIdentifier,normalInfo),normalID);normalChild.waitUntilExit()
check(VoiceboxRenderLeases.read(directory:directory).active.isEmpty,"Unfinished lease after clean process exit is not active")
check(!FileManager.default.fileExists(atPath:directory.appendingPathComponent(normalID+".json").path),"Dead active record cleaned")
try save(original,id);check(kill(pid,SIGKILL)==0,"Kill only our isolated child fixture");child.waitUntilExit()
let crashed=VoiceboxRenderLeases.read(directory:directory)
check(crashed.active.isEmpty && crashed.finished.isEmpty,"Crashed process cannot claim safe finish")
check(!FileManager.default.fileExists(atPath:directory.appendingPathComponent(id+".json").path),"Crashed lease record cleaned")

extension VoiceboxCoolingMonitor {
 func testFeed(backend:Bool,leases:Set<String>,unsafe:Bool=false){self.backendBusy=backend;self.leases=leases;self.publish(unsafe:unsafe)}
 func testExpiry(age:TimeInterval){self.backendBusy=true;self.backendRunning=false;self.lastGoodResponse=ProcessInfo.processInfo.systemUptime-age;self.lastWatchAttempt=ProcessInfo.processInfo.systemUptime;Store.shared.enabled=true;self.tick();Store.shared.enabled=false}
 func testSleep(){self.willSleep()}
}
var events:[(Bool,Bool)]=[]
let monitor=VoiceboxCoolingMonitor{events.append(($0,$1))}
check(events.isEmpty,"Disabled test monitor does not publish/start IO")
monitor.testFeed(backend:true,leases:[]);check(events.count==1 && events[0].0 && events[0].1,"Backend starts safe temporary interval")
monitor.testFeed(backend:true,leases:["a"]);monitor.testFeed(backend:false,leases:["a"])
check(events.count==1,"Union avoids end while one source remains busy")
monitor.testFeed(backend:false,leases:[])
check(events.count==2 && !events[1].0 && events[1].1,"Last clean source ends safely")
monitor.testFeed(backend:false,leases:["a","b"]);monitor.testFeed(backend:false,leases:["b"],unsafe:true)
check(events.count==3,"Lost overlapping lease does not interrupt remaining source")
monitor.testFeed(backend:false,leases:[])
check(events.count==4 && !events[3].0 && !events[3].1,"Failure latches until entire busy interval ends")
monitor.testFeed(backend:true,leases:[]);monitor.testFeed(backend:false,leases:[])
check(events.count==6 && events[4].1 && events[5].1,"New interval resets old failure latch")
monitor.testFeed(backend:true,leases:[]);let beforeGrace=events.count
monitor.testExpiry(age:14);check(events.count==beforeGrace,"Brief backend loss retains grace")
monitor.testExpiry(age:16);check(events.count==beforeGrace+1 && events.last?.0==false && events.last?.1==false,"Expired backend grace ends unsafely")
monitor.testFeed(backend:true,leases:[]);monitor.settingsDidChange()
check(events.last?.0==false && events.last?.1==true,"Explicit setting disable safely releases clean interval")
monitor.testFeed(backend:true,leases:[]);monitor.testSleep()
check(events.last?.0==false && events.last?.1==false,"Actual sleep never requests stale Manual restore")
var shutdownEvents:[(Bool,Bool)]=[]
let shutdownMonitor=VoiceboxCoolingMonitor{shutdownEvents.append(($0,$1))}
shutdownMonitor.testFeed(backend:true,leases:[]);shutdownMonitor.shutdown()
check(shutdownEvents.last?.0==false && shutdownEvents.last?.1==false,"Shutdown ends profile unsafely")

extension VoiceboxTaskRequest{var testByteCount:Int{self.data.count}}
let base=CommandLine.arguments[1]
var httpTimes:[String:Double]=[:]
func request(_ path:String,expected:Bool?,cancel:Bool=false){
 var calls=0,result:Bool?=nil
 let started=ProcessInfo.processInfo.systemUptime
 let task=VoiceboxTaskRequest(url:URL(string:base+path)!){result=$0;calls+=1}
 task.start();if cancel{task.cancel();task.cancel()}
 waitFor({calls>0});pump(0.05)
 let elapsed=ProcessInfo.processInfo.systemUptime-started;httpTimes[path]=elapsed
 check(calls==1,"HTTP \(path) completion occurs once")
 check(result==expected,"HTTP \(path) yields \(String(describing:expected))")
 check(task.testByteCount<=65536,"HTTP \(path) never buffers above64KiB")
 if path=="/timeout"{check(elapsed<3.5,"HTTP total timeout remains bounded near2seconds")}
}
request("/active",expected:true);request("/idle",expected:false)
for path in ["/malformed","/scalar","/missing","/too-many","/server-error","/unauthorized","/redirect","/declared-oversize","/stream-oversize","/timeout"]{request(path,expected:nil)}
request("/exact-limit",expected:false);request("/cookie",expected:false);request("/inspect",expected:false);request("/active?cancel",expected:nil,cancel:true)
pump(0.1)
let report:[String:Any]=["status":"PASS","checks":checks,"http_elapsed_seconds":httpTimes,"lease_limit":256,"response_limit_bytes":65536,"production_source":"Modules/Sensors/voiceboxCooling.swift","test_safety":"Only isolated child sleep processes, private temporary files, test-only monitor state and local HTTP fixture; no application jobs/audio reads/fan writes."]
print(String(data:try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]),encoding:.utf8)!)
'''
(HERE/'voicebox-cooling-tests.swift').write_text(production+'\n'+mock+'\n'+fixtures)
try:
    subprocess.run(['xcrun','swiftc','-swift-version','5',str(HERE/'voicebox-cooling-tests.swift'),'-o',str(HERE/'voicebox-cooling-tests')],check=True,timeout=180)
    result=subprocess.run([str(HERE/'voicebox-cooling-tests'),f'http://127.0.0.1:{server.server_address[1]}'],capture_output=True,text=True,timeout=90)
    if result.returncode:
        print(result.stdout);print(result.stderr);raise SystemExit(result.returncode)
    report=json.loads(result.stdout)
    if any(r['path']=='/redirect-target' for r in requests):
        raise AssertionError('HTTP redirect was followed')
    if any(r['cookie'] or r['authorization'] for r in requests):
        raise AssertionError('HTTP cookies/credentials leaked')
    report['server_request_count']=len(requests);report['redirect_followed']=False;report['cookies_or_credentials_sent']=False
    (HERE/'review.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(report,indent=2))
finally:
    server.shutdown();server.server_close();temporary.cleanup()
