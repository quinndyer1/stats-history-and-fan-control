
var total = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    total += 1
    if !condition() { fatalError("FAIL: \(message)") }
}
check(ChartHistoryRange.recent.seconds == 300, "Recent is five actual minutes")
check(ChartHistoryRange.fifteenMinutes.seconds == 900, "15m is fifteen actual minutes")
check(ChartHistoryRange.hour.seconds == 3600, "Hour is actual elapsed hour")
check(ChartHistoryRange.sixHours.seconds == 21600, "6h is six actual hours")
check(ChartHistoryRange.day.seconds == 86400, "24h is twenty-four actual hours")
check(ChartHistoryRange.boot.seconds == nil, "Since boot has no arbitrary window")
check(ChartHistoryRange.allCases.map { $0.title } == ["5m", "15m", "1h", "6h", "24h", "Since boot"], "All six ranges have explicit ordered labels")
check(ChartHistoryRange(rawValue: "recent") == .recent && ChartHistoryRange(rawValue: "hour") == .hour && ChartHistoryRange(rawValue: "boot") == .boot, "Original saved range keys remain compatible")
var series = ChartHistorySeries()
for time in stride(from: 10000.0, through: 14000.0, by: 1) {
    series.append(value: time == 12567 ? 99 : 4, time: time, bootTime: 10000)
}
let hour = series.query(start: 10400, end: 14000, limit: 600)
check(hour.allSatisfy { $0.time >= 10400 && $0.time <= 14000 }, "Window uses timestamps")
check(hour.contains { $0.value == 99 && $0.time == 12567 }, "Downsampling preserves peaks and their actual time")
check(hour.count <= 600, "Draw query is bounded")
let recent = series.query(start: 13700, end: 14000, limit: 800)
check(recent.count == 301, "Recent does not reinterpret sample-count as duration")
check(series.query(start: 15000, end: 16000, limit: 10).isEmpty, "No invented future readings")
let oldCount = series.raw.count
series.append(value: .nan, time: 14001, bootTime: 10000)
series.append(value: .infinity, time: 14001, bootTime: 10000)
series.append(value: 1, time: .infinity, bootTime: 10000)
series.append(value: 1, time: 13999, bootTime: 10000)
series.append(value: 1, time: 14000, bootTime: 10000)
check(series.raw.count == oldCount, "Invalid, backwards and duplicate samples rejected")
series.append(value: 7, time: 15000, bootTime: 10000)
let gap = series.query(start: 13995, end: 15001, limit: 600)
check(gap.last?.gapBefore == true, "Sleep/missing measurements break the plotted line")
check(!gap.contains { $0.time > 14000 && $0.time < 15000 }, "Sleep gap contains no synthetic values")
var slow = ChartHistorySeries()
for time in stride(from: 10000.0, through: 10200.0, by: 10) { slow.append(value: 2, time: time, bootTime: 10000) }
check(slow.expectedInterval == 10 && slow.raw.suffix(10).allSatisfy { !$0.gapBefore }, "Saved slower sensor intervals are learned instead of drawn as permanent gaps")
slow.append(value: 3, time: 11200, bootTime: 10000)
check(slow.raw.last?.gapBefore == true && slow.expectedInterval == 10, "A long sleep does not redefine the sampling interval")
var compressed = ChartHistorySeries()
for index in 0..<50000 { compressed.append(value: index == 7777 ? 123 : Double(index % 17), time: 10000 + Double(index), bootTime: 10000) }
check(compressed.raw.count <= ChartHistorySeries.rawLimit, "Recent memory is bounded")
check(compressed.buckets.count <= ChartHistorySeries.bucketLimit, "All-boot memory is bounded")
check(compressed.bucketWidth > 5, "Older boot history compacts adaptively")
let boot = compressed.query(start: 10000, end: 60000, limit: 500)
check(boot.contains { $0.value == 123 && $0.time == 17777 }, "All-boot aggregation retains earlier peak")
check(boot.first?.time == 10000, "All-boot aggregation retains start")
check(boot.last?.time == 59999, "All-boot aggregation retains most recent reading")
check(compressed.isValid, "Valid produced state passes cache checks")
var maximumArchive = ChartHistorySeries()
for index in 0..<ChartHistorySeries.bucketLimit {
    let sample = ChartHistorySample(time: 1792494000.1234568 + Double(index), value: Double.greatestFiniteMagnitude, gapBefore: false)
    maximumArchive.buckets.append(ChartHistoryBucket(index: Int64(index), sample: sample))
}
let maximumSeriesBytes = try JSONEncoder().encode(maximumArchive).count
check((maximumSeriesBytes + 1024) * 256 < 64 * 1024 * 1024, "Maximum archive cardinality fits checkpoint budget even with long numeric values")
let path = FileManager.default.temporaryDirectory.appendingPathComponent("stats-history-tests-\(UUID().uuidString)/cache.json")
defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
let store = ChartHistoryStore(file: path, bootID: "test-boot", bootTime: 10000, schedulesSave: false)
for index in 0..<20 { store.append(key: "sensor.cpu", value: Double(index), date: Date(timeIntervalSince1970: 11000 + Double(index))) }
check(store.baseline(key: "sensor.cpu", now: Date(timeIntervalSince1970: 11020)) == nil, "Twenty seconds is insufficient baseline coverage")
store.flush()
check(FileManager.default.fileExists(atPath: path.path), "Cache persisted")
let restored = ChartHistoryStore(file: path, bootID: "test-boot", bootTime: 10000, schedulesSave: false)
let restorePoints = restored.snapshot(key: "sensor.cpu", range: .boot, now: Date(timeIntervalSince1970: 11020)).samples
check(restorePoints.first?.time == 11000 && restorePoints.last?.time == 11019, "App relaunch restores same-boot history")
check(restorePoints.contains { $0.time == 11010 && $0.value == 10 },
      "A short boot keeps five-second detail when reloading without raw samples")
restored.append(key: "sensor.cpu", value: 20, date: Date(timeIntervalSince1970: 11020))
let resumed = restored.snapshot(key: "sensor.cpu", range: .boot, now: Date(timeIntervalSince1970: 11020)).samples
check(resumed.dropLast() == restorePoints[...] && resumed.last?.time == 11020,
      "First live reading follows restored detail without duplicating or dropping the archive boundary")
let newBoot = ChartHistoryStore(file: path, bootID: "different-boot", bootTime: 10000, schedulesSave: false)
check(newBoot.snapshot(key: "sensor.cpu", range: .boot, now: Date(timeIntervalSince1970: 11020)).samples.isEmpty, "New boot does not reuse previous boot history")
let fresh = ChartHistoryStore(file: path.appendingPathExtension("fresh"), bootID: "test", bootTime: 10000, schedulesSave: false)
fresh.append(key: "sensor", value: 30, date: Date(timeIntervalSince1970: 11500))
let short = fresh.snapshot(key: "sensor", range: .boot, now: Date(timeIntervalSince1970: 12000))
check(short.start == 10000 && short.samples.count == 1 && short.samples[0].time == 11500, "No fabricated history before collection began")
for index in 0..<300 { fresh.append(key: "metric\(index)", value: 1, date: Date(timeIntervalSince1970: 11500)) }
check(fresh.snapshot(key: "metric299", range: .boot, now: Date(timeIntervalSince1970: 12000)).samples.isEmpty, "Series cardinality is bounded")
let multiDay = ChartHistoryStore(file: path.appendingPathExtension("long"), bootID: "test", bootTime: 10000, schedulesSave: false)
for index in 0...40000 {
    if index > 38000 && index < 38060 { continue }
    multiDay.append(key: "usage", value: index == 39000 ? 99 : 2, date: Date(timeIntervalSince1970: 10000 + Double(index * 10)))
}
for range in ChartHistoryRange.allCases {
    let snapshot = multiDay.snapshot(key: "usage", range: range, now: Date(timeIntervalSince1970: 410010), limit: 600)
    check(snapshot.start == (range.seconds.map { 410010 - $0 } ?? 10000), "\(range.title) uses its actual duration with multi-day boot history")
    check(snapshot.samples.count <= 600 && snapshot.samples.allSatisfy { $0.time >= snapshot.start && $0.time <= snapshot.end }, "\(range.title) remains bounded and within window")
    check(snapshot.samples.allSatisfy { $0.time.truncatingRemainder(dividingBy: 10) == 0 }, "\(range.title) never fabricates sample timestamps")
    check(!snapshot.samples.contains { $0.time > 390000 && $0.time < 390600 }, "\(range.title) preserves real missing-data gap")
}
let sixHours = multiDay.snapshot(key: "usage", range: .sixHours, now: Date(timeIntervalSince1970: 410010), limit: 600)
check(sixHours.samples.contains { $0.time == 400000 && $0.value == 99 }, "6h keeps an observed peak outside raw high-resolution retention")
check(sixHours.samples.contains { $0.gapBefore }, "6h keeps the archived sleep gap")
let cpu = ChartTemperatureAppearance.evaluate(celsius: 45, baseline: nil, component: .processor)!
let battery = ChartTemperatureAppearance.evaluate(celsius: 45, baseline: nil, component: .battery)!
check(cpu.fraction < battery.fraction, "Component type changes temperature display scale")
check(battery.fraction == 1, "Hot battery cannot look cool")
let hotCPU = ChartTemperatureAppearance.evaluate(celsius: 95, baseline: 100, component: .processor)!
check(hotCPU.fraction == 1 && hotCPU.description == "Hot", "A high personal baseline cannot normalize a hot CPU")
let usualCPU = ChartTemperatureAppearance.evaluate(celsius: 65, baseline: 65, component: .processor)!
let unusualCPU = ChartTemperatureAppearance.evaluate(celsius: 65, baseline: 35, component: .processor)!
check(unusualCPU.fraction > usualCPU.fraction, "Relative per-sensor warmth is visible")
check(ChartTemperatureAppearance.evaluate(celsius: .nan, baseline: nil, component: .processor) == nil, "Invalid sensor color omitted")
check(ChartTemperatureAppearance.evaluate(celsius: 500, baseline: nil, component: .processor) == nil, "Impossible sensor value cannot color as valid")
check(ChartTemperatureAppearance.evaluate(celsius: 40, baseline: nil, component: .ambient)!.fraction == 1, "Ambient has own display scale")
let fractions = stride(from: 20.0, through: 110.0, by: 1).map { ChartTemperatureAppearance.evaluate(celsius: $0, baseline: 50, component: .processor)!.fraction }
check(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 }, "Heatmap does not reverse as temperature rises")
print("PASS: \(total) production history and temperature policy checks")
