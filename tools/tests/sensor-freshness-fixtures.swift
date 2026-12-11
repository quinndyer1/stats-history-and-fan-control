enum FreshnessClock {
    static var date = Date(timeIntervalSince1970: 1000)
    static var uptime = 100.0
    static func advance(_ seconds: Double = 2) { date += seconds; uptime += seconds }
}
public enum SensorGroup { case CPU, GPU, system, sensor, hid, unknown }
public enum SensorType: String { case temperature, voltage, current, power, energy, fan }
public protocol Sensor_p {
    var key: String { get }
    var name: String { get }
    var value: Double { get set }
    var group: SensorGroup { get }
    var type: SensorType { get }
    var isComputed: Bool { get }
    var average: Bool { get }
    var unit: String { get }
    var formattedPopupValue: String { get }
}
extension Sensor_p { var formattedPopupValue: String { "\(value) \(unit)" } }
struct Sensor: Sensor_p {
    let key: String
    var value: Double = 50
    var group = SensorGroup.sensor
    var type = SensorType.temperature
    var isComputed = false
    var average = false
    var unit = "°C"
    var name: String { key }
}
struct Fan: Sensor_p {
    var id = 0
    var value = 2000.0
    var minSpeed = 1000.0
    var maxSpeed = 6000.0
    var isComputed = false
    var key: String { isComputed ? "Fastest fan" : "F\(id)Ac" }
    var name: String { key }
    let group = SensorGroup.sensor
    let type = SensorType.fan
    let average = false
    let unit = "RPM"
    var percentage: Int { Int(value / maxSpeed * 100) }
    var formattedValue: String { "\(value) RPM" }
}
// Serialization is outside this harness; the real list's atomic state methods
// are unchanged, while this wrapper satisfies its unused Codable entry points.
struct Sensor_w: Codable {
    let sensor: Sensor_p
    init(_ sensor: Sensor_p) { self.sensor = sensor }
    init(from decoder: Decoder) throws { self.sensor = Sensor(key: "unused") }
    func encode(to encoder: Encoder) throws {}
}
final class SMC {
    static let shared = SMC()
    static var values: [String: Double] = [:]
    func getValue(_ key: String) -> Double? { Self.values[key] }
}
enum HIDFixture { static var temperatures: [String: Double] = [:]; static var voltages: [String: Double] = [:] }
let kIOHIDEventTypeTemperature: Int32 = 15
let kIOHIDEventTypePower: Int32 = 25
func AppleSiliconSensors(_ page: Int32, _ usage: Int32, _ type: Int32) -> NSDictionary {
    (type == kIOHIDEventTypeTemperature ? HIDFixture.temperatures : HIDFixture.voltages) as NSDictionary
}
enum ReportFixture { static var channels: [[String: Any]]? }
func IOReportCreateSamples(_ subscription: Int?, _ channels: CFMutableDictionary?, _ unused: Any?) -> Unmanaged<CFDictionary>? {
    guard let samples = ReportFixture.channels else { return nil }
    let dictionary: NSDictionary = ["IOReportChannels": samples]
    return Unmanaged.passRetained(unsafeBitCast(dictionary, to: CFDictionary.self))
}
func reportString(_ item: CFDictionary, _ key: String) -> Unmanaged<CFString>? {
    let dictionary = unsafeBitCast(item, to: NSDictionary.self)
    guard let string = dictionary[key] as? String else { return nil }
    return Unmanaged.passRetained(unsafeBitCast(string as NSString, to: CFString.self))
}
func IOReportChannelGetGroup(_ item: CFDictionary) -> Unmanaged<CFString>? { reportString(item, "group") }
func IOReportChannelGetChannelName(_ item: CFDictionary) -> Unmanaged<CFString>? { reportString(item, "name") }
func IOReportChannelGetUnitLabel(_ item: CFDictionary) -> Unmanaged<CFString>? { reportString(item, "unit") }
func IOReportSimpleGetIntegerValue(_ item: CFDictionary, _ channel: Int) -> Int64 {
    let dictionary = unsafeBitCast(item, to: NSDictionary.self)
    return (dictionary["value"] as? NSNumber)?.int64Value ?? 0
}
func energy(_ name: String, _ value: Int) -> [String: Any] {
    ["group": "Energy Model", "name": name, "unit": "mJ", "value": value]
}
enum FanValue { case percentage }
struct DoubleValue { var value: Double; var ts = FreshnessClock.date; init(_ value: Double) { self.value = value } }
final class FakeLineChart {
    var points: [DoubleValue] = []
    var suffix = ""
    func setSuffix(_ suffix: String) { self.suffix = suffix }
    func addValue(_ point: DoubleValue) { self.points.append(point) }
}
struct FakeColor: Equatable {
    let name: String
    static let secondaryLabelColor = FakeColor(name: "neutral")
    static let labelColor = FakeColor(name: "label")
    static let hot = FakeColor(name: "hot")
    func blended(withFraction: Double, of: FakeColor) -> FakeColor? { self }
}
final class FakeValueField {
    var stringValue = ""
    var textColor: FakeColor? = .hot
    var toolTip: String?
    var accessibility = ""
    func setAccessibilityValue(_ value: String) { accessibility = value }
}
enum ChartTemperatureAppearance {
    enum Component { case storage, battery, other, ambient, processor }
    struct Appearance {
        let color = FakeColor.hot
        let description = "warm"
        func displayColor(darkMode: Bool) -> FakeColor { color }
    }
    static var evaluations = 0
    static func evaluate(celsius: Double, baseline: Double?, component: Component) -> Appearance? {
        evaluations += 1
        return Appearance()
    }
}
enum Kit { static func temperature(_ value: Double) -> String { "\(value)°C" } }
final class ChartHistoryStore {
    struct Point { let key: String; let value: Double; let date: Date }
    static var shared = ChartHistoryStore()
    var points: [Point] = []
    func append(key: String, value: Double, date: Date) { points.append(Point(key: key, value: value, date: date)) }
    func baseline(key: String) -> Double? { nil }
}
final class Store {
    static let shared = Store()
    var interval = 3
    func int(key: String, defaultValue: Int) -> Int { interval }
}
enum QueuedMain {
    static let main = Main()
    static var tasks: [() -> Void] = []
    struct Main { func async(execute block: @escaping () -> Void) { QueuedMain.tasks.append(block) } }
    static func drain() { while !tasks.isEmpty { tasks.removeFirst()() } }
}
final class FakeWindow { var isVisible: Bool; init(_ visible: Bool) { isVisible = visible } }
final class FakeSensorCache {
    var values: [Sensor_p] = []
    func apply(_ values: [Sensor_p], visible: Bool, render: ([Sensor_p]) -> Void) {
        self.values = values
        if visible { render(values) }
    }
}
final class FanSpeedView {
    var measured: Double?
    func update(_ fan: Fan, format: FanValue) { measured = fan.value }
}
final class FanView {
    var historyRefreshes = 0
    var measured = 0.0
    func refreshHistory() { historyRefreshes += 1 }
    func update(_ fan: Fan) { measured = fan.value }
}
struct Failure: Error, CustomStringConvertible { let description: String }
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(description: message) }
}
func reader(_ sensors: [Sensor_p], hid: Bool = false) -> SensorsReader {
    let reader = SensorsReader()
    reader.list.sensors = sensors
    reader.HIDState = hid
    return reader
}
func sensorValue(_ snapshot: (sensors: [Sensor_p], observations: [String: Date]), _ key: String) -> Double {
    snapshot.sensors.first { $0.key == key }!.value
}
var total = 0, failures = 0
func test(_ name: String, _ body: () throws -> Void) {
    total += 1
    FreshnessClock.date = Date(timeIntervalSince1970: 1000); FreshnessClock.uptime = 100
    SMC.values = [:]; HIDFixture.temperatures = [:]; HIDFixture.voltages = [:]
    ReportFixture.channels = nil; QueuedMain.tasks = []; ChartHistoryStore.shared = ChartHistoryStore()
    ChartTemperatureAppearance.evaluations = 0; Store.shared.interval = 3
    do { try body(); print("PASS \(name)") } catch { failures += 1; print("FAIL \(name): \(error)") }
}

test("computed fan rows display speed without creating a physical fan history") {
    let row = FanSpeedView()
    let fan = Fan(value: 2800, isComputed: true)
    let popup = Popup()
    popup.window = FakeWindow(true)
    popup.list = [fan.key: row]
    popup.usageCallback([fan], observations: [fan.key: FreshnessClock.date])
    QueuedMain.drain()
    try expect(row.measured == 2800, "computed fan was not displayed")
    try expect(ChartHistoryStore.shared.points.isEmpty, "computed speed duplicated physical history")
}
test("zero RPM is a measured observation and missing or sentinel fans are not") {
    let reader = reader([Fan(id: 0), Fan(id: 1), Fan(id: 2)])
    SMC.values = ["F0Ac": 0, "F1Ac": 1]
    reader.read()
    let observed = reader.list.observedSnapshot
    try expect(observed.observations["F0Ac"] == FreshnessClock.date && sensorValue(observed, "F0Ac") == 0, "zero RPM was rejected")
    try expect(observed.observations["F1Ac"] == nil && observed.observations["F2Ac"] == nil, "unavailable fan became fresh")
    let popup = Popup(); popup.usageCallback(observed.sensors, observations: observed.observations); QueuedMain.drain()
    try expect(ChartHistoryStore.shared.points.count == 1 && ChartHistoryStore.shared.points[0].value == 0, "zero RPM history was omitted or invalid fans were recorded")
}
test("read-only fan rows distinguish missing samples from measured zero and recover") {
    let popup = Popup()
    popup.window = FakeWindow(true)
    let sensor = SensorView()
    let portal = Portal()
    portal.window = FakeWindow(true)
    let value = ValueSensorView()
    let fan = Fan(value: 0)
    popup.list = [fan.key: sensor]
    portal.list = [fan.key: value]
    let field = sensor.valueView.valueView
    func render(_ observations: [String: Date]) {
        popup.usageCallback([fan], observations: observations)
        portal.usageCallback([fan], observations: observations)
        QueuedMain.drain()
    }
    for missing in [[:], [fan.key: FreshnessClock.date.addingTimeInterval(-16)]] {
        render(missing)
        try expect(field.stringValue == "—" && value.valueView.stringValue == "—", "missing fan sample displayed as zero")
        try expect(field.toolTip != nil && field.accessibility.contains("unavailable"), "missing fan status was inaccessible")
        render([fan.key: FreshnessClock.date])
        try expect(field.stringValue == "0%" && value.valueView.stringValue == fan.formattedPopupValue, "measured zero hidden")
        try expect(field.toolTip == nil && field.accessibility == "0%", "stale warning did not clear")
    }
}
test("missing CPU and HID retain display values without new history observations") {
    let reader = reader([Sensor(key: "cpu", value: 58, group: .CPU), Sensor(key: "pACC MTR Temp1", value: 66, group: .hid)], hid: true)
    reader.read()
    let observed = reader.list.observedSnapshot
    try expect(sensorValue(observed, "cpu") == 58 && sensorValue(observed, "pACC MTR Temp1") == 66, "retained values changed")
    try expect(observed.observations.isEmpty, "retained value gained a fresh timestamp")
    let popup = Popup(); let cpu = SensorView(); let hid = SensorView(); popup.list = ["cpu": cpu, "pACC MTR Temp1": hid]
    popup.usageCallback(observed.sensors, observations: observed.observations); QueuedMain.drain()
    try expect(cpu.chartView.chart!.points.isEmpty && hid.chartView.chart!.points.isEmpty, "retained value entered history")
}
test("invalid SMC and HID readings do not become fresh") {
    for invalid in [Double.nan, .infinity, -.infinity, 0, 126] {
        let reader = reader([Sensor(key: "cpu", value: 60, group: .CPU), Sensor(key: "hid", value: 61, group: .hid)], hid: true)
        SMC.values = ["cpu": invalid]; HIDFixture.temperatures = ["hid": invalid]
        reader.read()
        try expect(reader.list.observedSnapshot.observations.isEmpty, "invalid temperature \(invalid) became fresh")
    }
}
test("computed CPU and GPU use only fresh contributing sensors") {
    let reader = reader([Sensor(key: "c1", value: 100, group: .CPU, average: true), Sensor(key: "c2", value: 100, group: .CPU, average: true),
                         Sensor(key: "g1", value: 100, group: .GPU, average: true), Sensor(key: "g2", value: 100, group: .GPU, average: true),
                         Sensor(key: "Average CPU", value: 100, group: .CPU, isComputed: true), Sensor(key: "Hottest CPU", value: 100, group: .CPU, isComputed: true),
                         Sensor(key: "Average GPU", value: 100, group: .GPU, isComputed: true), Sensor(key: "Hottest GPU", value: 100, group: .GPU, isComputed: true)])
    SMC.values = ["c1": 50, "g1": 70]
    reader.read(); let observed = reader.list.observedSnapshot
    try expect(sensorValue(observed, "Average CPU") == 50 && sensorValue(observed, "Hottest CPU") == 50, "retained CPU contaminated aggregate")
    try expect(sensorValue(observed, "Average GPU") == 70 && sensorValue(observed, "Hottest GPU") == 70, "missing GPU contaminated aggregate")
    try expect(observed.observations["Average CPU"] != nil && observed.observations["Average GPU"] != nil, "fresh aggregate was not observed")
    SMC.values = [:]; FreshnessClock.advance(); reader.read()
    try expect(reader.list.observedSnapshot.observations.isEmpty, "unmeasured aggregates became fresh on the next read")
}
test("computed HID CPU and SOC use only fresh contributors") {
    let reader = reader([Sensor(key: "pACC MTR Temp1", value: 100, group: .hid), Sensor(key: "pACC MTR Temp2", value: 100, group: .hid),
                         Sensor(key: "SOC MTR Temp1", value: 100, group: .hid), Sensor(key: "SOC MTR Temp2", value: 100, group: .hid),
                         Sensor(key: "Average CPU", value: 100, group: .CPU, isComputed: true), Sensor(key: "Hottest CPU", value: 100, group: .CPU, isComputed: true),
                         Sensor(key: "Average SOC", value: 100, group: .system, isComputed: true), Sensor(key: "Hottest SOC", value: 100, group: .system, isComputed: true)], hid: true)
    HIDFixture.temperatures = ["pACC MTR Temp1": 55, "SOC MTR Temp1": 60]
    reader.read(); let observed = reader.list.observedSnapshot
    try expect(sensorValue(observed, "Average CPU") == 55 && sensorValue(observed, "Average SOC") == 60, "stale HID values contaminated aggregate")
    try expect(observed.observations["pACC MTR Temp2"] == nil && observed.observations["SOC MTR Temp2"] == nil, "missing HID gained timestamps")
}
test("the first IOReport cumulative sample is not a fresh power rate") {
    let reader = reader([Sensor(key: "CPU Power", value: 9, group: .system, type: .power, isComputed: true, unit: "W")])
    ReportFixture.channels = [energy("CPU Energy", 10000)]
    reader.read(); try expect(reader.list.observedSnapshot.observations["CPU Power"] == nil, "cumulative baseline became fresh power")
    FreshnessClock.advance(); ReportFixture.channels = [energy("CPU Energy", 20000)]; reader.read()
    let observed = reader.list.observedSnapshot
    try expect(observed.observations["CPU Power"] != nil && sensorValue(observed, "CPU Power") == 5, "second contiguous sample was not measured at five watts")
}
test("an IOReport channel first appearing later needs its own baseline") {
    let reader = reader([Sensor(key: "CPU Power", group: .system, type: .power, isComputed: true)])
    ReportFixture.channels = [energy("GPU Energy", 1000)]; reader.read()
    FreshnessClock.advance(); ReportFixture.channels = [energy("GPU Energy", 2000), energy("CPU Energy", 100000)]; reader.read()
    try expect(reader.list.observedSnapshot.observations["CPU Power"] == nil, "first CPU channel counter was mislabeled as a measured rate")
    FreshnessClock.advance(); ReportFixture.channels = [energy("CPU Energy", 110000)]; reader.read()
    let observed = reader.list.observedSnapshot
    try expect(observed.observations["CPU Power"] != nil && sensorValue(observed, "CPU Power") == 5, "contiguous CPU readings did not recover")
}
test("an IOReport channel after a missing report needs a new baseline") {
    let reader = reader([Sensor(key: "CPU Power", group: .system, type: .power, isComputed: true)])
    ReportFixture.channels = [energy("CPU Energy", 100000)]; reader.read()
    FreshnessClock.advance(); ReportFixture.channels = [energy("GPU Energy", 2000)]; reader.read()
    FreshnessClock.advance(); ReportFixture.channels = [energy("CPU Energy", 120000)]; reader.read()
    try expect(reader.list.observedSnapshot.observations["CPU Power"] == nil, "counter gap became an inflated fresh rate")
}
test("a failed IOReport sample invalidates its next rate baseline") {
    let reader = reader([Sensor(key: "CPU Power", group: .system, type: .power, isComputed: true)])
    ReportFixture.channels = [energy("CPU Energy", 100000)]; reader.read()
    FreshnessClock.advance(); ReportFixture.channels = nil; reader.read()
    FreshnessClock.advance(); ReportFixture.channels = [energy("CPU Energy", 120000)]; reader.read()
    try expect(reader.list.observedSnapshot.observations["CPU Power"] == nil, "failed report did not break observation continuity")
}
test("delayed popup delivery keeps original acquisition timestamps and pairs") {
    let popup = Popup(); let sensor = SensorView(); popup.list = ["cpu": sensor]
    let firstDate = FreshnessClock.date
    popup.usageCallback([Sensor(key: "cpu", value: 50), Fan(id: 0, value: 2000)], observations: ["cpu": firstDate, "F0Ac": firstDate])
    FreshnessClock.advance(20); let secondDate = FreshnessClock.date
    popup.usageCallback([Sensor(key: "cpu", value: 70), Fan(id: 0, value: 3000)], observations: ["cpu": secondDate, "F0Ac": secondDate])
    FreshnessClock.advance(100); QueuedMain.drain()
    let points = sensor.chartView.chart!.points
    try expect(points.count == 2 && points[0].value == 0.5 && points[0].ts == firstDate && points[1].value == 0.7 && points[1].ts == secondDate, "sensor points mixed snapshots or used delivery time")
    let fans = ChartHistoryStore.shared.points
    try expect(fans.count == 2 && fans[0].value == 20 && fans[0].date == firstDate && fans[1].value == 30 && fans[1].date == secondDate, "fan history mixed value/timestamp pairs")
}
test("popup and portal use neutral appearance for stale or absent acquisition time") {
    let popup = Popup(); popup.window = FakeWindow(true); let sensor = SensorView(); popup.list = ["cpu": sensor]
    let portal = Portal(); portal.window = FakeWindow(true); let value = ValueSensorView(); portal.list = ["cpu": value]
    let old = FreshnessClock.date.addingTimeInterval(-16)
    let readings: [Sensor_p] = [Sensor(key: "cpu", value: 70)]
    popup.usageCallback(readings, observations: ["cpu": old]); portal.usageCallback(readings, observations: ["cpu": old]); QueuedMain.drain()
    try expect(sensor.valueView.valueView.textColor == .secondaryLabelColor && value.valueView.textColor == .secondaryLabelColor, "stale reading retained thermal color")
    try expect(ChartTemperatureAppearance.evaluations == 0, "stale reading entered temperature evaluation")
    popup.usageCallback(readings); portal.usageCallback(readings); QueuedMain.drain()
    try expect(ChartTemperatureAppearance.evaluations == 0, "missing acquisition time entered thermal evaluation")
}
test("fresh readings may use color while future acquisition times remain neutral") {
    let portal = Portal(); portal.window = FakeWindow(true); let value = ValueSensorView(); portal.list = ["cpu": value]
    let readings: [Sensor_p] = [Sensor(key: "cpu", value: 70)]
    portal.usageCallback(readings, observations: ["cpu": FreshnessClock.date]); QueuedMain.drain()
    try expect(value.valueView.textColor == .hot && ChartTemperatureAppearance.evaluations == 1, "fresh reading was not evaluated")
    portal.usageCallback(readings, observations: ["cpu": FreshnessClock.date.addingTimeInterval(1)]); QueuedMain.drain()
    try expect(value.valueView.textColor == .secondaryLabelColor && ChartTemperatureAppearance.evaluations == 1, "future timestamp gained fresh appearance")
}
test("replacing the sensor list clears old observation metadata atomically") {
    let list = Sensors_List()
    list.update(observations: ["x": FreshnessClock.date]) { _ in [Sensor(key: "x", value: 50)] }
    list.sensors = [Sensor(key: "x", value: 70)]
    let snapshot = list.observedSnapshot
    try expect(snapshot.sensors[0].value == 70 && snapshot.observations.isEmpty, "replacement paired new values with old dates")
}
test("atomic snapshots never pair observations and values from different updates") {
    let list = Sensors_List()
    list.update(observations: ["x": Date(timeIntervalSince1970: 0)]) { _ in [Sensor(key: "x", value: 0)] }
    let lock = NSLock(); var mixed = false
    DispatchQueue.concurrentPerform(iterations: 2) { worker in
        for index in 1...1000 {
            if worker == 0 {
                list.update(observations: ["x": Date(timeIntervalSince1970: Double(index))]) { _ in [Sensor(key: "x", value: Double(index))] }
            } else {
                let snapshot = list.observedSnapshot
                if snapshot.sensors[0].value != snapshot.observations["x"]!.timeIntervalSince1970 {
                    lock.lock(); mixed = true; lock.unlock()
                }
            }
        }
    }
    try expect(!mixed, "concurrent reader observed a mismatched value/date pair")
}
print("\(total - failures)/\(total) actual sensor freshness pipeline tests passed")
exit(failures == 0 ? 0 : 1)
