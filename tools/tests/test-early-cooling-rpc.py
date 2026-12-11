#!/usr/bin/env python3
"""Exercise actual client RPC deadlines with an entirely fake XPC transport.

No installed app, helper, daemon, hardware, trust policy or GUI is contacted.
Only the deadline duration and main-bundle SMC resource context are substituted.
"""
from pathlib import Path
import re
import subprocess
import tempfile

HERE=Path(__file__).resolve().parent
source=(HERE.parents[1]/'Kit/helpers.swift').read_text()
def swift_method(declaration):
    if source.count(declaration) != 1:
        raise RuntimeError("Missing or ambiguous declaration: " + declaration)
    start=source.index(declaration)
    masked=re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*.*?\*/',lambda m:' '*len(m.group()),source,flags=re.DOTALL)
    parentheses=0;opening=None;depth=0
    for index in range(start,len(masked)):
        c=masked[index]
        if opening is None:
            if c=='(':parentheses+=1
            elif c==')':parentheses-=1
            elif c=='{' and parentheses==0:opening=index;depth=1
        elif c=='{':depth+=1
        elif c=='}':
            depth-=1
            if depth==0:return source[start:index+1]
    raise RuntimeError('Unbalanced method: '+declaration)
declarations=('private func performEarlyCoolingRequest(', 'public func setEarlyCoolingSpeed(',
              'public func stopEarlyCooling(', 'private func helperConnection()', 'private func helper(_ completion:')
methods='\n'.join(swift_method(d) for d in declarations)
if methods.count('.now() + 12') != 1:
    raise RuntimeError("Expected exactly one production RPC deadline")
if methods.count('Bundle.main.path(forResource: "smc", ofType: nil)') != 2:
    raise RuntimeError("Expected both SMC tool lookups before replacing them")
methods=methods.replace('.now() + 12','.now() + TestTimeout.value')
methods=methods.replace('Bundle.main.path(forResource: "smc", ofType: nil)','TestContext.smcPath')
methods=methods.replace('private func helper(_ completion:', 'func helper(_ completion:')
fixture=r'''
import Foundation
import Dispatch

enum TestTimeout { static var value:Double = 0.04 }
enum TestContext { static var smcPath:String? = "/test-only/smc" }
protocol HelperProtocol {
 func setSMCPath(_ path:String)
 func setEarlyCoolingSpeed(id:Int,value:Int,completion:@escaping(String?)->Void)
 func stopEarlyCooling(id:Int,restoreAutomatic:Bool,completion:@escaping(String?)->Void)
}
final class Remote:HelperProtocol {
 var paths:[String]=[];var calls:[String]=[];var replies:[(String?)->Void]=[]
 func setSMCPath(_ path:String){paths.append(path)}
 func setEarlyCoolingSpeed(id:Int,value:Int,completion:@escaping(String?)->Void){calls.append("speed:\(id):\(value)");replies.append(completion)}
 func stopEarlyCooling(id:Int,restoreAutomatic:Bool,completion:@escaping(String?)->Void){calls.append("stop:\(id):\(restoreAutomatic)");replies.append(completion)}
}
final class NSXPCInterface {init(with type:Any.Type){}}
final class NSXPCConnection {
 struct Options {static let privileged=Options()}
 static var created:[NSXPCConnection]=[]
 let remote=Remote();var exportedObject:Any?;var remoteObjectInterface:NSXPCInterface?
 var invalidationHandler:(()->Void)?;var errorHandler:((Error)->Void)?
 var invalidations=0;var resumed=0;var proxyAvailable=true
 init(machServiceName:String,options:Options){Self.created.append(self)}
 func resume(){resumed+=1}
 func invalidate(){invalidations+=1;invalidationHandler?()}
 func remoteObjectProxyWithErrorHandler(_ handler:@escaping(Error)->Void)->Any{
  errorHandler=handler
  return proxyAvailable ? remote : "not a helper"
 }
}
final class Harness {
 var connection:NSXPCConnection?
 private var earlyCoolingSuccessGeneration:UInt64 = 0
 METHODS
}
var checks=0
func check(_ condition:@autoclosure()->Bool,_ label:String){checks+=1;if !condition(){fatalError(label)}}
func drain(_ duration:Double=0.01){RunLoop.main.run(until:Date(timeIntervalSinceNow:duration))}
func fresh()->Harness{TestContext.smcPath="/test-only/smc";TestTimeout.value=0.04;return Harness()}
let error=NSError(domain:"FakeTransport",code:1)

do {
 let h=fresh();var results:[Bool]=[]
 check(h.helper { results.append($0) } != nil,"helper available with a bundled SMC tool")
 check(h.connection?.remote.paths == ["/test-only/smc"] && results.isEmpty,"valid resource sets the path without failing")
 TestContext.smcPath=nil
 check(h.helper { results.append($0) } == nil,"helper unavailable without the bundled SMC tool")
 check(h.connection?.remote.paths == ["/test-only/smc"] && results == [false],"missing resource fails once without setting a path")
}
do {
 let h=fresh();var results:[Bool]=[]
 h.setEarlyCoolingSpeed(0,speed:2300){check(Thread.isMainThread,"success callback main");results.append($0)}
 let c=h.connection!;check(c.remote.calls==["speed:0:2300"],"correct speed request")
 check(c.remote.paths==["/test-only/smc"],"SMC path provided")
 let reply=c.remote.replies[0];reply("");reply(nil);drain(0.07)
 check(results==[true],"reply completes exactly once and cancels timeout")
 check(c.invalidations==0 && h.connection===c,"successful request keeps transport")
 c.errorHandler?(error);drain();check(results==[true] && c.invalidations==0,"late error cannot invalidate successful request")
}
for automatic in [true,false] {
 let h=fresh();var results:[Bool]=[]
 h.stopEarlyCooling(1,restoreAutomatic:automatic,completion:{check(Thread.isMainThread,"stop callback main");results.append($0)})
 let c=h.connection!;check(c.remote.calls==["stop:1:\(automatic)"],"correct stop request")
 c.remote.replies[0]("");drain(0.06)
 check(results==[true] && c.invalidations==0,"stop completes once")
}
do {
 let h=fresh();var results:[Bool]=[]
 h.setEarlyCoolingSpeed(0,speed:2400){check(Thread.isMainThread,"timeout callback main");results.append($0)}
 let c=h.connection!;drain(0.07)
 check(results==[false] && c.invalidations==1 && h.connection==nil,"lost reply bounded and invalidates its connection")
 c.remote.replies[0]("");c.errorHandler?(error);drain()
 check(results==[false] && c.invalidations==1,"late reply and error after timeout are inert")
 h.stopEarlyCooling(0,restoreAutomatic:true,completion:{results.append($0)})
 let newer=h.connection!;check(newer !== c,"next request gets new connection")
 newer.remote.replies[0]("");drain();check(results==[false,true],"request can recover on replacement")
}
do {
 let h=fresh();var results:[Bool]=[]
 h.stopEarlyCooling(1,restoreAutomatic:true,completion:{results.append($0)})
 let c=h.connection!;c.errorHandler?(error);c.remote.replies[0]("");drain(0.07)
 check(results==[false] && c.invalidations==1 && h.connection==nil,"transport error fails once before late success")
}
do {
 let h=fresh();var results:[Bool]=[]
 h.stopEarlyCooling(0,restoreAutomatic:true,completion:{results.append($0)})
 let c=h.connection!;c.remote.replies[0](nil);drain(0.07)
 check(results==[false] && c.invalidations==0,"semantic failure does not discard healthy transport")
}
do {
 let h=fresh();var results:[Bool]=[]
 h.setEarlyCoolingSpeed(0,speed:2000){results.append($0)}
 let old=h.connection!;let callback=old.invalidationHandler!
 h.connection=nil
 h.stopEarlyCooling(0,restoreAutomatic:true,completion:{results.append($0)})
 let newer=h.connection!;newer.remote.replies[0]("");drain()
 callback();old.remote.replies[0]("");drain(0.06)
 check(h.connection===newer && newer.invalidationHandler != nil && newer.invalidations==0,"stale invalidation preserves replacement connection and handler")
 check(results==[true,false],"reply from replaced connection cannot report success")
}
do {
 let h=fresh();var results:[Bool]=[]
 h.setEarlyCoolingSpeed(0,speed:2000){results.append($0)}
 let old=h.connection!;h.connection=nil
 h.stopEarlyCooling(0,restoreAutomatic:true,completion:{results.append($0)})
 let newer=h.connection!;newer.remote.replies[0]("");drain(0.07)
 check(old.invalidations==0 && newer.invalidations==0 && h.connection===newer,"old timeout never invalidates replacement")
 check(results==[true,false],"old timeout still releases its callback once")
}
do {
 let h=fresh();var current=true;var results:[Bool]=[]
 h.setEarlyCoolingSpeed(0,speed:2400,isCurrent:{current}){results.append($0)}
 let c=h.connection!;current=false;drain(0.07)
 check(results==[false] && c.invalidations==0 && h.connection===c,"obsolete policy timeout preserves same current connection")
 c.remote.replies[0]("");c.errorHandler?(error);drain()
 check(results==[false] && c.invalidations==0,"obsolete timeout completes once despite late reply and error")
}
do {
 let h=fresh();var current=true;var results:[Bool]=[]
 h.stopEarlyCooling(0,restoreAutomatic:true,isCurrent:{current},completion:{results.append($0)})
 let c=h.connection!;current=false;c.errorHandler?(error);drain(0.07)
 check(results==[false] && c.invalidations==0,"obsolete transport error cannot interrupt newer policy")
}
do {
 let h=fresh();var results:[Bool]=[]
 h.setEarlyCoolingSpeed(0,speed:2400,isCurrent:{false}){results.append($0)}
 check(results==[false] && h.connection==nil,"already obsolete request sends no fan command")
}
do {
 let h=fresh();var first:[Bool]=[];var second:[Bool]=[]
 h.setEarlyCoolingSpeed(0,speed:2400){first.append($0)}
 let c=h.connection!
 h.setEarlyCoolingSpeed(1,speed:2600){second.append($0)}
 c.remote.replies[1]("");drain(0.07)
 check(first==[false] && second==[true],"one fan lost reply does not erase other fan success")
 check(c.invalidations==0 && h.connection===c,"newer healthy reply prevents stale timeout disconnect")
 h.stopEarlyCooling(0,restoreAutomatic:true,completion:{first.append($0)});drain(0.07)
 check(first==[false,false] && c.invalidations==1 && h.connection==nil,"subsequent lost reply still disconnects when no newer success")
}
do {
 let h=fresh();var results:[Bool]=[]
 TestContext.smcPath=nil
 h.setEarlyCoolingSpeed(0,speed:2000){results.append($0)}
 let c=NSXPCConnection.created.last!
 check(results==[false] && c.remote.calls.isEmpty && c.invalidations==1,"missing SMC resource fails without fan command")
 drain(0.06);check(results==[false],"missing resource cancels deadline")
}
do {
 let h=fresh();let c=NSXPCConnection(machServiceName:"fake",options:.privileged)
 c.proxyAvailable=false;h.connection=c;var results:[Bool]=[]
 h.stopEarlyCooling(0,restoreAutomatic:true,completion:{results.append($0)})
 check(results==[false] && c.remote.calls.isEmpty && c.invalidations==1,"unavailable typed proxy fails without request")
}
do {
 let h=fresh();var results:[Bool]=[]
 DispatchQueue.global().async {
  h.setEarlyCoolingSpeed(1,speed:2700){check(Thread.isMainThread,"background request completion main");results.append($0)}
 }
 drain();let c=h.connection!;c.remote.replies[0]("");drain(0.07)
 check(results==[true] && c.invalidations==0,"background caller marshalled to main")
}
print("\(checks) production early-cooling RPC checks passed; no live helper or hardware contacted.")
'''.replace('METHODS',methods)
with tempfile.TemporaryDirectory(prefix='stats-early-cooling-rpc-') as directory:
    p=Path(directory);(p/'main.swift').write_text(fixture)
    subprocess.run(['xcrun','swiftc','-swift-version','5',str(p/'main.swift'),'-o',str(p/'test')],check=True,timeout=120)
    subprocess.run([str(p/'test')],check=True,timeout=15)
