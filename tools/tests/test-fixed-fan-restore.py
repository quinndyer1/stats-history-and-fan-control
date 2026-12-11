#!/usr/bin/env python3
"""Production XPC restoration chain with mocked transport; no hardware or GUI.
Only the twelve-second deadline is scaled for the timeout scenario.
"""
from pathlib import Path
import importlib.util, subprocess, tempfile
HERE=Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location('extract', HERE/'test-early-cooling-controller.py')
extract=importlib.util.module_from_spec(spec);spec.loader.exec_module(extract)
source=(HERE.parents[1]/'Kit/helpers.swift').read_text()
method=extract.swift_block(source,'public func restoreFixedFan(').replace('public func','func',1).replace('.now() + 12','.now() + TestTimeout.value')
fixture=r'''
import Foundation
import Dispatch
enum FanMode:Int {case forced=1}
enum TestTimeout {static var value:Double=12}
final class Remote {
 var calls:[String]=[];var replies:[(String?)->Void]=[]
 func stopEarlyCooling(id:Int,restoreAutomatic:Bool,completion:@escaping(String?)->Void){calls.append("stop:\(restoreAutomatic)");replies.append(completion)}
 func setFanSpeed(id:Int,value:Int,completion:@escaping(String?)->Void){calls.append("speed:\(value)");replies.append(completion)}
 func setFanMode(id:Int,mode:Int,completion:@escaping(String?)->Void){calls.append("mode:\(mode)");replies.append(completion)}
}
final class Harness {
 let remote=Remote();var available=true;var automatic=0
 func helper(_ connected:((Bool)->Void)?) -> Remote? {if !available {connected?(false);return nil};return remote}
 func stopEarlyCooling(_ id:Int,restoreAutomatic:Bool){if restoreAutomatic {automatic+=1}}
 METHOD
}
var checks=0
func check(_ condition:@autoclosure()->Bool,_ label:String){checks+=1;if !condition(){fatalError(label)}}
func drain(_ seconds:Double=0.015){RunLoop.main.run(until:Date(timeIntervalSinceNow:seconds))}
func success(_ stage:Int=3){
 let h=Harness();var current=true;var results:[Bool]=[]
 h.restoreFixedFan(0,speed:2300,isCurrent:{current}) {results.append($0);check(Thread.isMainThread,"main callback")}
 check(h.remote.calls==["stop:false"],"lease before fixed command")
 for index in 0..<stage {h.remote.replies[index]("");drain()}
 if stage==3 {check(h.remote.calls==["stop:false","speed:2300","mode:1"],"ordered restored commands");check(results==[true] && h.automatic==0,"clean success")}
 else {current=false;h.remote.replies[stage]("");drain();check(h.remote.calls.count==stage+1,"cancel skips next request");check(results==[false] && h.automatic==0,"cancel never resets newer user policy")}
}
success();success(0);success(1);success(2)
for failureStage in 0..<3 {
 let h=Harness();var results:[Bool]=[]
 h.restoreFixedFan(1,speed:2800,isCurrent:{true}){results.append($0)}
 for index in 0..<failureStage {h.remote.replies[index]("");drain()}
 let callback=h.remote.replies[failureStage];callback(nil);callback(nil);drain()
 check(results==[false] && h.automatic==1,"failure once and tracked Auto")
 check(h.remote.calls.count==failureStage+1,"failure stops chain")
 callback("");drain();check(results.count==1 && h.remote.calls.count==failureStage+1,"late success cannot resume failed chain")
}
do {
 let h=Harness();var results:[Bool]=[];h.available=false
 h.restoreFixedFan(0,speed:2000,isCurrent:{true}){results.append($0)};drain()
 check(results==[false] && h.automatic==1,"unavailable helper safe failure")
}
do {
 let h=Harness();var results:[Bool]=[]
 h.restoreFixedFan(0,speed:2000,isCurrent:{false}){results.append($0)}
 check(h.remote.calls.isEmpty && results==[false] && h.automatic==0,"already canceled no writes")
}
do {
 TestTimeout.value=0.025;let h=Harness();var results:[Bool]=[]
 h.restoreFixedFan(0,speed:2000,isCurrent:{true}){results.append($0)};drain(0.08)
 check(results==[false] && h.automatic==1,"bounded no-reply failure")
 h.remote.replies[0]("");drain();check(h.remote.calls.count==1 && results.count==1,"late timeout reply cannot issue fixed writes")
 TestTimeout.value=12
}
print("\(checks) production fixed-fan restoration checks passed; no fan hardware touched.")
'''.replace('METHOD',method)
with tempfile.TemporaryDirectory(prefix='stats-fixed-restore-') as directory:
 p=Path(directory);(p/'main.swift').write_text(fixture)
 subprocess.run(['xcrun','swiftc','-swift-version','5',str(p/'main.swift'),'-o',str(p/'test')],check=True,timeout=120)
 subprocess.run([str(p/'test')],check=True,timeout=10)
