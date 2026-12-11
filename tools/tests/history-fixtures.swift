
var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    checks += 1; if !condition() { fatalError(message) }
}
let boot: Double = 10000
var fresh = ChartHistorySeries()
for index in 0...100000 {
    if index > 40000 && index < 41000 { continue }
    fresh.append(value: index == 39999 ? 140 : 30 + 15*sin(Double(index)/100), time: boot + Double(index), bootTime: boot)
}
let points = fresh.query(start: boot, end: boot+100001, limit: 600)
check(fresh.bucketWidth > 5, "Archive compacted multiple times")
check(fresh.buckets.count <= 512 && fresh.raw.count <= 7200, "Archive/raw bounds unchanged")
check(points.count <= 600, "Drawing sample cap unchanged")
check(points.contains { $0.time == 49999 && $0.value == 140 }, "Compaction retains real peak")
check(points.filter { $0.gapBefore }.count == 1, "One real sleep creates one gap, not whole-bucket floating dots")
check(points.filter { $0.runID == 0 }.allSatisfy { !$0.gapBefore }, "Earlier uninterrupted run stays connected")
for (before, after) in zip(points, points.dropFirst()) {
    check(after.gapBefore == (before.runID != after.runID), "Draw samples never bridge disjoint measured runs")
}
let gapPair = zip(points, points.dropFirst()).first { $0.runID != $1.runID }!
check(gapPair.0.time <= 50000 && gapPair.1.time >= 51000, "Blank gap surrounds actual missing interval")
var archived = fresh; archived.raw = []
let encoded = try JSONEncoder().encode(archived)
let restored = try JSONDecoder().decode(ChartHistorySeries.self, from: encoded)
let restoredPoints = restored.query(start: boot, end: boot+100001, limit: 600)
check(fresh.rollingBuckets!.count <= ChartHistorySeries.rollingBucketLimit && fresh.rollingBucketWidth == 120, "Rolling day archive remains bounded at 2min")
check(fresh.rollingBuckets!.first!.first.time >= boot+100000-86400-120, "Rolling archive trims earlier than last24h")
check(restored.isValid && restoredPoints.filter { $0.gapBefore }.count == 1, "Cache relaunch retains continuity IDs")
check(restoredPoints.contains { $0.value == 140 }, "Relaunch retains extrema")
var continued = restored
continued.append(value: 35, time: boot+100001, bootTime: boot)
check(continued.currentRunID == restored.currentRunID, "Normal app relaunch does not change run")
continued.append(value: 35, time: boot+101000, bootTime: boot)
check(continued.currentRunID == (restored.currentRunID!+1), "Long relaunch gap starts new run")
// The old cache contains no continuity IDs and may have discarded gap position.
let legacyObject: [String: Any] = ["index":0, "first":["time":10000,"value":10,"gapBefore":false],"last":["time":10100,"value":30,"gapBefore":false],"low":["time":10020,"value":5,"gapBefore":false],"high":["time":10070,"value":50,"gapBefore":false],"hasGap":true]
let legacy = try JSONDecoder().decode(ChartHistoryBucket.self, from: JSONSerialization.data(withJSONObject: legacyObject))
check(legacy.samples.count == 4 && legacy.samples.allSatisfy { $0.gapBefore }, "Unknown old gap topology stays conservative")
let legacyNoGap = try JSONDecoder().decode(ChartHistoryBucket.self, from: JSONSerialization.data(withJSONObject: legacyObject.merging(["hasGap":false]) { _,new in new }))
check(legacyNoGap.samples.allSatisfy { !$0.gapBefore }, "Known continuous old archive remains connected")
var mixed = ChartHistorySeries(); mixed.buckets = [legacy]; mixed.lastTime = 10100
for index in 10200...10300 { mixed.append(value: 15, time: Double(index), bootTime: boot) }
let mixedPoints = mixed.query(start: 10000,end:10400,limit:600)
check(mixedPoints.first(where: { $0.runID != nil })?.gapBefore == true, "Legacy/new boundary remains disconnected")
check(mixedPoints.suffix(20).allSatisfy { !$0.gapBefore }, "Old unknown gaps do not poison new known readings")
// Extreme representable numbers still respect the existing 64MiB cache budget.
var maximum = ChartHistorySeries(); maximum.currentRunID = 315_360_000
for index in 0..<512 {
 let sample = ChartHistorySample(time:1792494000.1234568+Double(index),value:Double.greatestFiniteMagnitude,runID:315_360_000)
 maximum.buckets.append(ChartHistoryBucket(index:Int64(index),sample:sample))
}
let maxBytes = try JSONEncoder().encode(maximum).count
check((maxBytes + 1024) * 256 < 64*1024*1024, "Worst-case continuity metadata stays within existing checkpoint budget")
var pressured = maximum
pressured.rollingBuckets = (0...720).map { index in
    let point = ChartHistorySample(time:1792494000.1234568+Double(index*120),value:Double.greatestFiniteMagnitude,runID:315_360_000)
    return ChartHistoryBucket(index:Int64(index),sample:point)
}
pressured.rollingBucketWidth = 120
let allBootBefore = pressured.buckets.map { $0.samples }
let budget = (64*1024*1024-65536)/256
var pressureBytes = try JSONEncoder().encode(pressured).count
var compactions = 0
while pressureBytes > budget && pressured.compactRollingCheckpoint() {
    compactions += 1; pressureBytes = try JSONEncoder().encode(pressured).count
}
check(compactions > 0 && pressureBytes <= budget, "Maximum256series checkpoint compacts rolling copy to fixed budget")
check(pressured.buckets.map { $0.samples } == allBootBefore, "Checkpoint budget never alters allboot archive")
check(pressured.isValid, "Budgetcompacted rolling archive remains valid")
let escapedKey = "sensor.\"\\\n東京"
let escapedBootID = "boot.\"\\\n🧊"
let checkpoint = ChartHistoryCacheCodec.checkpoint(bootID: escapedBootID, series: [escapedKey: archived])!
try checkpoint.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
let checkpointObject = try JSONSerialization.jsonObject(with: checkpoint) as! [String: Any]
check(checkpointObject["bootID"] as? String == escapedBootID, "Checkpoint envelope escapes arbitrary boot IDs")
let checkpointSeries = checkpointObject["series"] as! [String:Any]
check(checkpointSeries.keys.first == escapedKey && checkpointObject["version"] as? Int == 1, "Checkpoint envelope keeps escapedkeys and original schema")
let decodedCheckpointSeries = try JSONDecoder().decode(ChartHistorySeries.self,from:JSONSerialization.data(withJSONObject:checkpointSeries[escapedKey]!))
check(decodedCheckpointSeries.query(start:boot,end:boot+100001,limit:600) == archived.query(start:boot,end:boot+100001,limit:600), "Single-pass checkpoint retains exact observed data and continuity")
check(decodedCheckpointSeries.rollingBucketWidth == archived.rollingBucketWidth, "Normal checkpoint keeps2min rolling resolution")
// Nonuniform measured times, abrupt peaks, flat runs and reversals.
for samplePoints in [
 [CGPoint(x:0,y:30),CGPoint(x:2,y:40),CGPoint(x:40,y:35),CGPoint(x:41,y:85),CGPoint(x:70,y:30)],
 [CGPoint(x:0,y:5),CGPoint(x:0.1,y:5),CGPoint(x:4,y:5)],
 [CGPoint(x:0,y:90),CGPoint(x:10,y:40),CGPoint(x:100,y:1)],
 [CGPoint(x:0,y:0),CGPoint(x:1,y:100)],
 [CGPoint(x:0,y:40)]
] {
 let segments = ChartHistoryCurve.segments(samplePoints)
 check(segments.count == max(0,samplePoints.count-1), "One curve interval per measured interval")
 for (index,segment) in segments.enumerated() {
   let first = samplePoints[index], last = samplePoints[index+1]
   check(segment.end == last, "Curve passes through actual observation exactly")
   check(first.x <= segment.control1.x && segment.control1.x <= segment.control2.x && segment.control2.x <= last.x, "Control times stay ordered")
   for step in 0...100 {
      let t = CGFloat(step)/100, inverse = 1-t
      let y = inverse*inverse*inverse*first.y + 3*inverse*inverse*t*segment.control1.y + 3*inverse*t*t*segment.control2.y + t*t*t*last.y
      check(y >= min(first.y,last.y)-0.000001 && y <= max(first.y,last.y)+0.000001, "Smoothing cannot invent overshoot or erase peak")
   }
 }
}
print("PASS: \(checks) continuity, legacy migration, bounds and shape-preserving curve checks")
