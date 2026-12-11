// Fakes terminate at OS, settings, sensor or helper boundaries. Production
// EarlyCoolingCurve/EarlyCoolingController are extracted without logic changes.
enum TestClock { static var now: Double = 100 }
extension Notification.Name {
    static let syncFansControl = Notification.Name("syncFansControl")
    static let toggleFanControl = Notification.Name("toggleFanControl")
}

final class TestProcessInfo {
    enum ThermalState: Int { case nominal, fair, serious, critical }
    typealias ActivityOptions = ProcessInfo.ActivityOptions
    static var processInfo = TestProcessInfo()
    var active: Set<ObjectIdentifier> = []
    var options: [ActivityOptions] = []
    var ended = 0
    var thermalState = ThermalState.nominal
    func beginActivity(options: ActivityOptions, reason: String) -> NSObjectProtocol {
        let token = NSObject()
        active.insert(ObjectIdentifier(token))
        self.options.append(options)
        return token
    }
    func endActivity(_ token: NSObjectProtocol) {
        active.remove(ObjectIdentifier(token as AnyObject))
        ended += 1
    }
}

final class TestDispatchQueue {
    enum QoS { case utility }
    static let main = TestDispatchQueue(kind: "main")
    static var samples: [() -> Void] = []
    static var mains: [() -> Void] = []
    let kind: String
    init(kind: String) { self.kind = kind }
    init(label: String, qos: QoS) { self.kind = "sample" }
    func async(execute block: @escaping () -> Void) {
        if kind == "main" { Self.mains.append(block) } else { Self.samples.append(block) }
    }
    static func runSample() {
        guard !samples.isEmpty else { return }
        samples.removeFirst()()
    }
    static func runMain() {
        guard !mains.isEmpty else { return }
        mains.removeFirst()()
    }
    static func drain() {
        while !samples.isEmpty || !mains.isEmpty {
            runSample()
            runMain()
        }
    }
}

final class TestTimer {
    var valid = true
    let block: (TestTimer) -> Void
    init(timeInterval: Double, repeats: Bool, block: @escaping (TestTimer) -> Void) { self.block = block }
    func invalidate() { valid = false }
}
final class TestRunLoop {
    enum Mode { case common }
    static let main = TestRunLoop()
    func add(_ timer: TestTimer, forMode: Mode) {}
}
final class TestNotificationCenter {
    static var `default` = TestNotificationCenter()
    var posted: [Notification] = []
    var onPost: ((Notification) -> Void)?
    func addObserver(_ observer: Any, selector: Selector, name: Notification.Name?, object: Any?) {}
    func removeObserver(_ observer: Any) {}
    func post(name: Notification.Name, object: Any?, userInfo: [AnyHashable: Any]?) {
        let notification = Notification(name: name, object: object, userInfo: userInfo)
        posted.append(notification)
        onPost?(notification)
    }
}
final class TestWorkspace {
    static let shared = TestWorkspace()
    static let willSleepNotification = Notification.Name("testWillSleep")
    static let didWakeNotification = Notification.Name("testDidWake")
    let notificationCenter = TestNotificationCenter()
}
final class TestAlert {
    static var messages: [String] = []
    var messageText = ""
    var informativeText = ""
    func addButton(withTitle: String) {}
    @discardableResult func runModal() -> Int { Self.messages.append(informativeText); return 0 }
}
enum SensorType { case temperature, fan }
enum deviceType { case unknown, macMini, macPro, iMac, iMacPro, macStudio, macbook, macbookAir, macbookPro, macbookNeo }
enum SystemKit {
    struct Model { let type: deviceType }
    struct Device { let model: Model }
    struct Mock { let device: Device }
    static let shared = Mock(device: Device(model: Model(type: .unknown)))
}
enum SensorGroup { case CPU, GPU, sensor }
protocol Sensor_p {
    var type: SensorType { get }
    var group: SensorGroup { get }
    var key: String { get }
    var isComputed: Bool { get }
}
struct Temperature: Sensor_p {
    let key: String
    let group: SensorGroup
    var isComputed = false
    let type = SensorType.temperature
}
enum FanMode: Int {
    case automatic = 0, forced = 1, auto3 = 3
    var isAutomatic: Bool { self == .automatic || self == .auto3 }
}
struct Fan: Sensor_p {
    let id: Int
    var minSpeed = 1000.0
    var maxSpeed = 6000.0
    var isComputed = false
    var mode = FanMode.automatic
    var value = 2000.0
    var customSpeed: Int? {
        get { Store.shared.values["fan_\(id)_speed"] as? Int }
        set { Store.shared.values["fan_\(id)_speed"] = newValue }
    }
    var customMode: FanMode? {
        get { Store.shared.values["fan_\(id)_mode"].flatMap { ($0 as? Int).flatMap(FanMode.init(rawValue:)) } }
        set { Store.shared.values["fan_\(id)_mode"] = newValue?.rawValue }
    }
    let type = SensorType.fan
    let group = SensorGroup.sensor
    var key: String { "F\(id)Ac" }
}
final class Store {
    static var shared = Store()
    var values: [String: Any] = [:]
    func bool(key: String, defaultValue: Bool) -> Bool { (values[key] as? Bool) ?? defaultValue }
    func set(key: String, value: Bool) { values[key] = value }
}
final class SMC {
    static var instances = 0
    static var readings: [String: Double] = [:]
    static var readTime = 0.0
    static var keys: [String] = []
    init() { Self.instances += 1 }
    func getValue(_ key: String) -> Double? {
        Self.keys.append(key)
        TestClock.now += Self.readTime
        return Self.readings[key]
    }
}
final class SMCHelper {
    struct FixedRestore {
        let id: Int
        let speed: Int
        let isCurrent: () -> Bool
        let completion: (Bool) -> Void
    }
    struct Command: Equatable, CustomStringConvertible {
        let id: Int
        let speed: Int?
        let automatic: Bool?
        var mode: Int? = nil
        var description: String {
            if let speed { return "speed(\(id),\(speed))" }
            return "stop(\(id),auto=\(automatic == true))"
        }
    }
    static var shared = SMCHelper()
    var isInstalled = true
    var active = false
    var restoresAttemptedWithoutConnection = 0
    func isActive() -> Bool { self.active }
    var commands: [Command] = []
    var completions: [(Bool) -> Void] = []
    var automaticReplies = true
    var fixedRestores: [FixedRestore] = []
    func restoreFixedFan(_ id: Int, speed: Int, isCurrent: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        fixedRestores.append(FixedRestore(id: id, speed: speed, isCurrent: isCurrent, completion: completion))
    }
    func completeFixed(_ index: Int = 0, success: Bool = true) {
        let request = fixedRestores.remove(at: index)
        let current = request.isCurrent()
        if success && current { commands.append(Command(id: request.id, speed: request.speed, automatic: nil, mode: 1)) }
        request.completion(success && current)
    }
    func setFanMode(_ id: Int, mode: Int) {
        commands.append(Command(id: id, speed: nil, automatic: mode == 0, mode: mode))
    }
    func stopEarlyCooling(_ id: Int, restoreAutomatic: Bool, isCurrent: @escaping () -> Bool = { true }, completion: ((Bool) -> Void)? = nil) {
        if !self.active { self.restoresAttemptedWithoutConnection += 1 }
        commands.append(Command(id: id, speed: nil, automatic: restoreAutomatic))
        if let completion {
            let guarded: (Bool) -> Void = { success in if isCurrent() { completion(success) } }
            if self.automaticReplies { guarded(true) } else { completions.append(guarded) }
        }
    }
    func setEarlyCoolingSpeed(_ id: Int, speed: Int, isCurrent: @escaping () -> Bool = { true }, completion: @escaping (Bool) -> Void) {
        commands.append(Command(id: id, speed: speed, automatic: nil))
        completions.append { success in if isCurrent() { completion(success) } }
    }
    func complete(_ success: Bool) {
        guard !completions.isEmpty else { return }
        completions.removeFirst()(success)
    }
}

final class TestThermalShutdown {
    var stopped = false
    func shutdown() { self.stopped = true }
}
final class TestSensorReader {
    struct List { var sensors: [Sensor_p] }
    var list: List
    init(_ sensors: [Sensor_p]) { self.list = List(sensors: sensors) }
}

struct CheckFailure: Error, CustomStringConvertible { let description: String }
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(description: message) }
}
func approximately(_ actual: Double, _ expected: Double) -> Bool { abs(actual - expected) < 0.000001 }
final class Scenario {
    var sensors: [Sensor_p] = [Fan(id: 0), Fan(id: 1), Temperature(key: "cpu", group: .CPU), Temperature(key: "gpu", group: .GPU)]
    var enabled = true
    var lidClosed: Bool? = false
    lazy var controller = EarlyCoolingController(sensors: { [unowned self] in self.sensors }, moduleEnabled: { [unowned self] in self.enabled }, lidClosed: { [unowned self] in self.lidClosed })
    func choose(_ id: Int = 0, enabled: Bool = true, mode: String = "automatic") {
        let liveController = self.controller
        Store.shared.set(key: "fan_\(id)_earlyCooling", value: enabled)
        liveController.changed(Notification(name: Notification.Name("StatsEarlyCoolingChanged"), userInfo: ["id": id, "enabled": enabled, "mode": mode]))
    }
    func sample(cpu: Double = 65, gpu: Double = 55) {
        SMC.readings = ["cpu": cpu, "gpu": gpu]
        TestDispatchQueue.drain()
    }
    func tick(cpu: Double = 65, gpu: Double = 55, advance: Double = 2) {
        TestClock.now += advance
        controller.tick()
        sample(cpu: cpu, gpu: gpu)
    }
}

var failures = 0
var total = 0
func test(_ name: String, _ block: () throws -> Void) {
    total += 1
    TestClock.now = 100
    TestDispatchQueue.samples = []
    TestDispatchQueue.mains = []
    TestNotificationCenter.default = TestNotificationCenter()
    Store.shared = Store()
    SMCHelper.shared = SMCHelper()
    SMC.readings = ["cpu": 65, "gpu": 55]
    SMC.readTime = 0
    SMC.keys = []
    SMC.instances = 0
    TestAlert.messages = []
    TestProcessInfo.processInfo = TestProcessInfo()
    EarlyCoolingController.recoverAudioRenderingBeforeSetup(sensors: [])
    do {
        try block()
        print("PASS \(name)")
    } catch {
        failures += 1
        print("FAIL \(name): \(error)")
    }
}

test("only recognized desktop models bypass the lid-state check") {
    for model: deviceType in [.macMini, .macPro, .iMac, .iMacPro, .macStudio] {
        try expect(FanClamshellState.hasNoLid(model), "desktop was treated as an unreadable laptop lid")
    }
    for model: deviceType in [.macbook, .macbookPro, .macbookAir, .macbookNeo, .unknown] {
        try expect(!FanClamshellState.hasNoLid(model), "unknown or portable Mac bypassed its lid check")
    }
}

test("curve anchors and interpolation use each fan's reported range") {
    for (temperature, fraction) in [(45.0, 0.0), (50, 0.175), (55, 0.35), (60, 0.5), (65, 0.65), (70, 0.825), (75, 1), (100, 1)] {
        var curve = EarlyCoolingCurve()
        let target = curve.target(temperature: temperature, minimum: 1499, maximum: 4296, now: 100)
        let expected = Int((1499 + 2797 * fraction).rounded())
        try expect(target == expected, "\(temperature)°C: \(String(describing: target)) != \(expected)")
    }
}
test("curve enters at 45 degrees and releases to Apple control at 40") {
    var curve = EarlyCoolingCurve()
    try expect(curve.target(temperature: 44.9, minimum: 1000, maximum: 6000, now: 100) == nil, "engaged too early")
    try expect(curve.target(temperature: 45, minimum: 1000, maximum: 6000, now: 102) == 1000, "did not engage at entry")
    try expect(curve.target(temperature: 42, minimum: 1000, maximum: 6000, now: 104) == 1000, "hysteresis did not hold")
    try expect(curve.target(temperature: 40, minimum: 1000, maximum: 6000, now: 106) == nil && !curve.engaged, "did not release at 40")
    try expect(curve.target(temperature: 44, minimum: 1000, maximum: 6000, now: 108) == nil, "reengaged inside hysteresis band")
}
test("curve ramps up immediately and falls at two percentage points per second") {
    var curve = EarlyCoolingCurve()
    _ = curve.target(temperature: 55, minimum: 1000, maximum: 6000, now: 100)
    try expect(curve.target(temperature: 75, minimum: 1000, maximum: 6000, now: 102) == 6000, "ramp up lagged")
    try expect(curve.target(temperature: 45, minimum: 1000, maximum: 6000, now: 104) == 5800, "ramp down did not limit rate")
    try expect(approximately(curve.fraction, 0.96), "unexpected fraction \(curve.fraction)")
    try expect(curve.target(temperature: 45, minimum: 1000, maximum: 6000, now: 1000) == 5300, "long pause skipped the five-second ramp cap")
    try expect(curve.target(temperature: 45, minimum: 1000, maximum: 6000, now: 999) == 5300, "backward clock accelerated decline")
}
test("a single moderate spike is attenuated without changing curve anchors") {
    var curve = EarlyCoolingCurve()
    _ = curve.target(temperature: 55, minimum: 1000, maximum: 6000, now: 100)
    let spike = curve.target(temperature: 67, minimum: 1000, maximum: 6000, now: 102)
    let unfiltered = Int((1000 + 5000 * EarlyCoolingCurve.requestedFraction(67)).rounded())
    try expect(spike != nil && spike! > 2750 && spike! < unfiltered - 500, "two-second spike was not meaningfully reduced: \(String(describing: spike))")
    let settled = curve.target(temperature: 55, minimum: 1000, maximum: 6000, now: 104)
    try expect(settled != nil && settled! < spike!, "falling temperature was delayed by a second filter")
}
test("sustained moderate heat converges instead of staying at the old demand") {
    var curve = EarlyCoolingCurve()
    _ = curve.target(temperature: 50, minimum: 1000, maximum: 6000, now: 100)
    var previous = 1875
    for step in 1...6 {
        let target = curve.target(temperature: 65, minimum: 1000, maximum: 6000, now: 100 + Double(step * 2))!
        try expect(target > previous, "sustained rising heat stopped increasing demand")
        previous = target
    }
    try expect(previous >= 4100 && previous <= 4250, "twelve-second response did not reach near steady demand: \(previous)")
}
test("70-degree and hotter readings immediately bypass moderate smoothing") {
    for temperature in [70.0, 74.9, 75, 95] {
        var curve = EarlyCoolingCurve()
        _ = curve.target(temperature: 45, minimum: 1000, maximum: 6000, now: 100)
        let target = curve.target(temperature: temperature, minimum: 1000, maximum: 6000, now: 102)
        let expected = Int((1000 + 5000 * EarlyCoolingCurve.requestedFraction(temperature)).rounded())
        try expect(target == expected, "strong heat was filtered at \(temperature): \(String(describing: target))")
    }
}
test("first fresh warm reading and re-created post-sleep curve have no cold-start filter delay") {
    var curve = EarlyCoolingCurve()
    try expect(curve.target(temperature: 65, minimum: 1000, maximum: 6000, now: 100) == 4250, "first reading was filtered against an artificial cold baseline")
    curve = EarlyCoolingCurve()
    try expect(curve.target(temperature: 69, minimum: 1000, maximum: 6000, now: 1000) == 4950, "fresh post-sleep curve carried old filtering state")
}
test("curve rejects invalid temperatures, limits and time") {
    for temperature in [Double.nan, .infinity, -.infinity, 9.9, 125.1] {
        var curve = EarlyCoolingCurve()
        try expect(curve.target(temperature: temperature, minimum: 1000, maximum: 6000, now: 100) == nil, "accepted invalid temperature \(temperature)")
    }
    for (minimum, maximum) in [(Double.nan, 6000.0), (1000, Double.infinity), (-1, 6000), (1000, 1000), (6000, 1000), (1000, 30001)] {
        var curve = EarlyCoolingCurve()
        try expect(curve.target(temperature: 65, minimum: minimum, maximum: maximum, now: 100) == nil, "accepted invalid limits")
    }
    var curve = EarlyCoolingCurve()
    try expect(curve.target(temperature: 65, minimum: 1000, maximum: 6000, now: .nan) == nil, "accepted invalid time")
}
test("selecting Early releases the old fixed target before the first fresh sample") {
    let scenario = Scenario()
    scenario.choose()
    try expect(SMCHelper.shared.commands == [.init(id: 0, speed: nil, automatic: true)], "\(SMCHelper.shared.commands)")
    try expect(SMC.keys.isEmpty, "read outside sampling queue")
    scenario.sample(cpu: 55, gpu: 75)
    try expect(Set(SMC.keys) == Set(["cpu", "gpu"]), "did not freshly sample both processor groups")
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: 6000, automatic: nil), "did not use hotter GPU")
}
test("late queued sample after Manual cannot send a curve command") {
    let scenario = Scenario()
    scenario.choose()
    scenario.choose(enabled: false, mode: "forced")
    let before = SMCHelper.shared.commands
    scenario.sample(cpu: 90, gpu: 90)
    try expect(SMCHelper.shared.commands == before, "late sample reactivated the profile")
    try expect(before.last == .init(id: 0, speed: nil, automatic: false), "Manual stop unexpectedly requested Auto")
    try expect(scenario.controller.selections.isEmpty, "Manual retained the curve selection")
}
test("late sampling-main handoff after Auto is discarded") {
    let scenario = Scenario()
    scenario.choose()
    TestDispatchQueue.runSample()
    scenario.choose(enabled: false, mode: "automatic")
    let before = SMCHelper.shared.commands
    TestDispatchQueue.runMain()
    try expect(SMCHelper.shared.commands == before && scenario.controller.selections.isEmpty, "main handoff undid Auto")
}
test("late failed helper completion after Manual cannot restore Auto over the user's new mode") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    scenario.choose(enabled: false, mode: "forced")
    let before = SMCHelper.shared.commands
    SMCHelper.shared.complete(false)
    try expect(SMCHelper.shared.commands == before, "old failure requested Auto after Manual")
    try expect(!TestNotificationCenter.default.posted.contains { $0.name == Notification.Name("StatsEarlyCoolingStopped") }, "old completion erased the selected policy")
}
test("old helper completion cannot clear a newly selected profile's pending command") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    scenario.choose(enabled: false, mode: "forced")
    scenario.choose()
    scenario.sample(cpu: 75, gpu: 75)
    try expect(scenario.controller.selections[0]?.pending == true, "new command was not pending")
    SMCHelper.shared.complete(false)
    try expect(scenario.controller.selections[0]?.pending == true, "old completion mutated the new generation")
    SMCHelper.shared.complete(true)
    try expect(scenario.controller.selections[0]?.pending == false, "current completion did not clear pending")
}
test("sleep releases fans, freezes the profile and rejects pre-sleep samples") {
    let scenario = Scenario()
    scenario.choose()
    TestDispatchQueue.runSample()
    scenario.controller.willSleep()
    let before = SMCHelper.shared.commands
    TestDispatchQueue.runMain()
    scenario.controller.tick()
    try expect(SMCHelper.shared.commands == before, "suspended profile changed fan speed")
    try expect(before.last == .init(id: 0, speed: nil, automatic: true), "sleep did not restore Apple control")
    try expect(scenario.controller.selections[0] != nil && scenario.controller.suspended, "sleep lost profile selection")
    TestClock.now += 100
    scenario.controller.didWake()
    try expect(SMCHelper.shared.commands == before, "wake reused a pre-sleep temperature")
    scenario.sample(cpu: 55, gpu: 55)
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: 2750, automatic: nil), "wake did not use fresh readings")
}
test("disabling control returns hidden fixed and Cooler fans to Automatic without replaying queued samples") {
    let scenario = Scenario()
    var fixed = Fan(id: 0)
    fixed.customMode = .forced
    fixed.customSpeed = 0
    scenario.choose(1)
    SMCHelper.shared.commands = []
    Store.shared.set(key: "Sensors_fanControl", value: false)
    scenario.controller.fanControlChanged(Notification(name: .toggleFanControl, userInfo: ["state": false]))
    scenario.sample()
    try expect(fixed.customMode == .automatic && fixed.customSpeed == 0, "disable did not end the fixed session and preserve the remembered target")
    try expect(scenario.controller.selections.isEmpty && !Store.shared.bool(key: "fan_1_earlyCooling", defaultValue: true), "hidden Cooler remained selected")
    try expect(SMCHelper.shared.commands.map { $0.id }.sorted() == [0, 1] && SMCHelper.shared.commands.allSatisfy { $0.automatic == true }, "disable did not restore exactly the two affected fans")
    try expect(TestProcessInfo.processInfo.active.isEmpty, "sampling activity survived disable")
}
test("awake lid-close resets Manual without any Cooler selection or popup") {
    let scenario = Scenario()
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    var notificationBeforeCommand = false
    TestNotificationCenter.default.onPost = { notification in
        if notification.name == Notification.Name("StatsFixedFanReset") {
            notificationBeforeCommand = SMCHelper.shared.commands.isEmpty
        }
    }
    scenario.lidClosed = true
    scenario.controller.tick()
    try expect(notificationBeforeCommand, "queued-work cancellation notification did not precede hardware Auto")
    try expect(manual.customMode == .automatic, "closed-lid policy did not persist Automatic")
    try expect(SMCHelper.shared.commands == [.init(id: 0, speed: nil, automatic: true)], "Manual did not use tracked Auto restoration independently of curve activity")
    let before = SMCHelper.shared.commands
    scenario.lidClosed = false
    scenario.controller.tick()
    try expect(manual.customMode == .automatic && SMCHelper.shared.commands == before, "opening lid restored the old fixed target")
}
test("startup with closed lid resets fixed modes even when Sensors display is disabled") {
    let scenario = Scenario()
    scenario.enabled = false
    scenario.lidClosed = true
    for id in [0, 1] { var fan = scenario.sensors[id] as! Fan; fan.customMode = .forced }
    _ = scenario.controller
    try expect(SMCHelper.shared.commands.count == 2 && SMCHelper.shared.commands.allSatisfy { $0.automatic == true && $0.mode == nil }, "closed-lid startup missed tracked restoration for a fixed fan")
}
test("unknown lid state does not invent a close event, and a later real close is handled") {
    let scenario = Scenario()
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    scenario.lidClosed = nil
    _ = scenario.controller
    scenario.controller.tick()
    try expect(SMCHelper.shared.commands.isEmpty && manual.customMode == .forced, "unknown lid status changed a mode")
    scenario.lidClosed = true
    scenario.controller.tick()
    try expect(manual.customMode == .automatic && SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "later valid close event was lost")
}
test("Cooler keeps ramping with lid closed while another Manual fan returns to Auto") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample(cpu: 55, gpu: 55)
    SMCHelper.shared.complete(true)
    var manual = scenario.sensors[1] as! Fan
    manual.customMode = .forced
    scenario.lidClosed = true
    scenario.tick(cpu: 75, gpu: 55)
    try expect(scenario.controller.selections[0] != nil && !scenario.controller.suspended, "lid close suspended Cooler without actual sleep")
    try expect(Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "lid close deselected Cooler")
    try expect(SMCHelper.shared.commands.contains(.init(id: 1, speed: nil, automatic: true)), "other Manual fan did not use tracked Auto restoration")
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: 6000, automatic: nil), "awake closed-lid Cooler did not respond to heat")
}
test("sampling activity prevents App Nap but permits both idle system sleep and display sleep") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    try expect(TestProcessInfo.processInfo.active.count == 1, "selected Cooler did not keep its sampling activity")
    let options = TestProcessInfo.processInfo.options[0]
    try expect(!options.contains(.idleSystemSleepDisabled) && !options.contains(.idleDisplaySleepDisabled), "Cooler acquired a keep-awake activity")
    scenario.lidClosed = true
    scenario.controller.tick()
    try expect(TestProcessInfo.processInfo.active.count == 1 && TestProcessInfo.processInfo.ended == 0, "lid-only close ended sampling activity")
}
test("Manual-only monitoring starts at initialization and ends immediately on Automatic policy notification") {
    let scenario = Scenario()
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    try expect(TestProcessInfo.processInfo.active.count == 1, "Manual-only lid monitoring did not prevent App Nap")
    let options = TestProcessInfo.processInfo.options[0]
    try expect(!options.contains(.idleSystemSleepDisabled) && !options.contains(.idleDisplaySleepDisabled), "Manual monitoring blocks actual sleep")
    manual.customMode = .automatic
    scenario.controller.fanPolicyChanged(Notification(name: .syncFansControl, userInfo: ["mode": "automatic"]))
    try expect(TestProcessInfo.processInfo.active.isEmpty && TestProcessInfo.processInfo.ended == 1, "Automatic did not end Manual monitoring activity")
    try expect(SMCHelper.shared.commands.isEmpty, "activity refresh unexpectedly wrote fan settings")
}
test("Manual policy notifications begin monitoring immediately and timer detects otherwise changed policies") {
    let scenario = Scenario()
    _ = scenario.controller
    try expect(TestProcessInfo.processInfo.active.isEmpty, "Automatic acquired activity")
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    scenario.controller.fanPolicyChanged(Notification(name: .syncFansControl, userInfo: ["mode": "forced"]))
    try expect(TestProcessInfo.processInfo.active.count == 1, "Manual selection waited for popup visibility")
    manual.customMode = .automatic
    scenario.controller.tick()
    try expect(TestProcessInfo.processInfo.active.isEmpty, "timer did not release activity for a changed policy")
    manual.customMode = .forced
    scenario.controller.tick()
    try expect(TestProcessInfo.processInfo.active.count == 1, "timer did not detect a new fixed policy")
}
test("Manual and Cooler share one activity until both policies return to Automatic") {
    let scenario = Scenario()
    var manual = scenario.sensors[1] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    scenario.choose()
    scenario.sample()
    try expect(TestProcessInfo.processInfo.active.count == 1 && TestProcessInfo.processInfo.options.count == 1, "mixed policies acquired duplicate activities")
    scenario.choose(enabled: false, mode: "automatic")
    try expect(TestProcessInfo.processInfo.active.count == 1 && TestProcessInfo.processInfo.ended == 0, "ending Cooler abandoned Manual lid monitoring")
    manual.customMode = .automatic
    scenario.controller.fanPolicyChanged(Notification(name: .syncFansControl))
    try expect(TestProcessInfo.processInfo.active.isEmpty && TestProcessInfo.processInfo.ended == 1, "all-Auto mixed policy leaked activity")
}
test("awake lid close ends Manual-only activity after tracked Auto restoration") {
    let scenario = Scenario()
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    scenario.lidClosed = true
    scenario.controller.tick()
    try expect(manual.customMode == .automatic && TestProcessInfo.processInfo.active.isEmpty, "lid-close Auto kept Manual monitoring activity")
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "Manual activity cleanup omitted tracked hardware restoration")
}
test("pausing only the Sensors display does not abandon an existing fixed fan's lid monitor") {
    let scenario = Scenario()
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    scenario.enabled = false
    scenario.controller.tick()
    try expect(TestProcessInfo.processInfo.active.count == 1, "display pause abandoned a fixed hardware policy")
    scenario.lidClosed = true
    scenario.controller.tick()
    try expect(manual.customMode == .automatic && TestProcessInfo.processInfo.active.isEmpty, "paused display did not end fixed monitoring on lid-close Auto")
}
test("actual sleep ends Manual monitoring and waking does not recreate a fixed policy") {
    let scenario = Scenario()
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    scenario.controller.willSleep()
    try expect(manual.customMode == .automatic && TestProcessInfo.processInfo.active.isEmpty, "sleep did not release Manual activity and policy")
    scenario.controller.didWake()
    try expect(TestProcessInfo.processInfo.active.isEmpty && TestProcessInfo.processInfo.options.count == 1, "wake recreated Manual monitoring or target")
}
test("shutdown ends Manual-only activity even with a hidden panel") {
    let scenario = Scenario()
    var manual = scenario.sensors[0] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    scenario.controller.shutdown()
    try expect(TestProcessInfo.processInfo.active.isEmpty && TestProcessInfo.processInfo.ended == 1, "Manual-only shutdown leaked activity")
}
test("sampling activity is shared by Cooler fans and ends after the final selection") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    scenario.choose(1)
    scenario.sample()
    try expect(TestProcessInfo.processInfo.options.count == 1, "two fans acquired duplicate activities")
    scenario.choose(enabled: false, mode: "forced")
    try expect(TestProcessInfo.processInfo.active.count == 1, "deselecting one fan ended the other fan's activity")
    scenario.choose(1, enabled: false, mode: "automatic")
    try expect(TestProcessInfo.processInfo.active.isEmpty && TestProcessInfo.processInfo.ended == 1, "final selection leaked its activity")
}
test("actual sleep ends sampling activity and fresh wake recreates it for Cooler") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    scenario.controller.willSleep()
    try expect(TestProcessInfo.processInfo.active.isEmpty && TestProcessInfo.processInfo.ended == 1, "sleep retained an activity")
    scenario.controller.didWake()
    try expect(TestProcessInfo.processInfo.active.count == 1 && TestProcessInfo.processInfo.options.count == 2, "wake did not recreate the selected profile's activity")
}
test("failure, module pause and shutdown release the sampling activity") {
    for transition in ["failure", "pause", "shutdown"] {
        let scenario = Scenario()
        scenario.choose()
        scenario.sample()
        switch transition {
        case "failure": SMCHelper.shared.complete(false)
        case "pause": scenario.enabled = false; scenario.controller.tick()
        default: scenario.controller.shutdown()
        }
        try expect(TestProcessInfo.processInfo.active.isEmpty == (transition != "failure"), "\(transition) sampling activity did not match retained policy")
        TestDispatchQueue.drain()
    }
}
test("controller destruction releases its sampling activity") {
    var scenario: Scenario? = Scenario()
    scenario!.choose()
    scenario!.sample()
    try expect(TestProcessInfo.processInfo.active.count == 1, "setup did not acquire activity")
    // A pending fake helper callback captures the controller weakly.
    scenario = nil
    try expect(TestProcessInfo.processInfo.active.isEmpty && TestProcessInfo.processInfo.ended == 1, "deinit leaked sampling activity")
}
test("actual sleep persistently resets fixed fan policy without requiring any fan views") {
    let scenario = Scenario()
    var manual = scenario.sensors[1] as! Fan
    manual.customMode = .forced
    _ = scenario.controller
    scenario.controller.willSleep()
    let before = SMCHelper.shared.commands
    scenario.controller.didWake()
    TestDispatchQueue.drain()
    try expect(manual.customMode == .automatic && before.last == .init(id: 1, speed: nil, automatic: true), "actual sleep retained a fixed policy")
    try expect(SMCHelper.shared.commands == before, "wake restarted a fixed target")
}
test("Cooler resumes after actual sleep while lid stays closed only after a fresh reading") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample(cpu: 55, gpu: 55)
    SMCHelper.shared.complete(true)
    scenario.lidClosed = true
    scenario.controller.tick()
    TestDispatchQueue.drain()
    SMCHelper.shared.complete(true)
    scenario.controller.willSleep()
    let before = SMCHelper.shared.commands
    scenario.controller.didWake()
    try expect(SMCHelper.shared.commands == before, "wake sent a cached curve target")
    scenario.sample(cpu: 75, gpu: 55)
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: 6000, automatic: nil), "fresh closed-lid post-wake heat did not resume Cooler")
}
test("sleep invalidates a pending helper completion before wake resumes") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    scenario.controller.willSleep()
    scenario.controller.didWake()
    scenario.sample(cpu: 75, gpu: 75)
    SMCHelper.shared.complete(false)
    try expect(scenario.controller.selections[0]?.pending == true, "pre-sleep callback stopped current profile")
    SMCHelper.shared.complete(true)
    try expect(scenario.controller.selections[0]?.pending == false, "fresh helper callback was discarded")
}
test("module pause retains desired selection while restoring Apple automatic control") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    scenario.enabled = false
    scenario.controller.tick()
    let before = SMCHelper.shared.commands
    SMCHelper.shared.complete(false)
    try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0), "paused module lost desired profile")
    try expect(before.last == .init(id: 0, speed: nil, automatic: true) && SMCHelper.shared.commands == before, "pause or late callback did not preserve Auto")
    try expect(Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "module pause erased the preference")
}
test("module pause during sampling cannot submit a late curve target") {
    let scenario = Scenario()
    scenario.choose()
    TestDispatchQueue.runSample()
    scenario.enabled = false
    TestDispatchQueue.runMain()
    try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0), "in-flight pause lost selected curve")
    try expect(!SMCHelper.shared.commands.contains(where: { $0.speed != nil }), "in-flight sample wrote a target after pause")
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "in-flight pause did not restore Auto")
}
for invalid in [Double.nan, .infinity, 0, 126] {
    test("invalid fresh temperature \(invalid) falls back to Auto") {
        let scenario = Scenario()
        scenario.choose()
        scenario.sample(cpu: invalid, gpu: 70)
        try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0), "invalid reading erased selection or failed to pause")
        try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "invalid reading did not request Auto")
        try expect(!SMCHelper.shared.commands.contains(where: { $0.speed != nil }), "invalid sample wrote a fan target")
    }
}
for missing in ["cpu", "gpu"] {
    test("missing fresh \(missing) value cannot be replaced by cached or other-group temperature") {
        let scenario = Scenario()
        scenario.choose()
        SMC.readings.removeValue(forKey: missing)
        TestDispatchQueue.drain()
        try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0), "missing required group was accepted or erased preference")
        try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "missing group did not restore Auto")
    }
    test("missing physical \(missing) sensor model prevents profile activation") {
        let scenario = Scenario()
        scenario.sensors.removeAll { $0.key == missing }
        scenario.choose()
        try expect(scenario.controller.selections[0] != nil && (missing == "gpu" || TestDispatchQueue.samples.isEmpty), "missing required CPU group was accepted or selection erased")
    }
}
test("computed processor sensors cannot satisfy the physical reading requirement") {
    let scenario = Scenario()
    scenario.sensors = [Fan(id: 0), Temperature(key: "cpu", group: .CPU), Temperature(key: "gpu", group: .GPU, isComputed: true)]
    scenario.choose()
    try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0) && !SMCHelper.shared.commands.contains { $0.speed != nil }, "computed GPU satisfied physical coverage")
}
test("below 40 degrees releases an overriding fan once and retains Early selection") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample(cpu: 75, gpu: 75)
    SMCHelper.shared.complete(true)
    scenario.tick(cpu: 39, gpu: 39)
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "cooling release did not request Auto")
    SMCHelper.shared.complete(true)
    let before = SMCHelper.shared.commands
    scenario.tick(cpu: 38, gpu: 38)
    try expect(SMCHelper.shared.commands == before && scenario.controller.selections[0] != nil, "idle curve repeatedly released or disappeared")
    scenario.tick(cpu: 45, gpu: 42)
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: 1000, automatic: nil), "curve did not restart at 45")
}
test("an unsuccessful current helper write pauses Early and restores Auto") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    SMCHelper.shared.complete(false)
    try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0), "failed helper command erased desired selection")
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "failed write did not restore Auto")
}
test("sampling that exceeds two seconds is rejected") {
    let scenario = Scenario()
    scenario.choose()
    SMC.readTime = 1.1
    TestDispatchQueue.drain()
    try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0), "slow sample was accepted or erased selection")
    try expect(!SMCHelper.shared.commands.contains(where: { $0.speed != nil }), "slow sample wrote a target")
}
test("fresh read waiting over three seconds on the main queue is rejected") {
    let scenario = Scenario()
    scenario.choose()
    TestDispatchQueue.runSample()
    TestClock.now += 3.1
    TestDispatchQueue.runMain()
    try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.pausedCoolingIDs.contains(0) && !SMCHelper.shared.commands.contains { $0.speed != nil }, "stale result was accepted or erased selection")
}
test("an eight-second scheduling gap requests Auto then resumes only from fresh data") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(); SMCHelper.shared.complete(true)
    let speedCount = SMCHelper.shared.commands.filter { $0.speed != nil }.count
    TestClock.now += 8.1
    scenario.controller.tick()
    try expect(EarlyCoolingController.pausedCoolingIDs.contains(0), "delay did not pause hardware control")
    try expect(SMCHelper.shared.commands.filter { $0.speed != nil }.count == speedCount, "gap reused cached temperature")
    scenario.sample(cpu: 75, gpu: 75)
    try expect(scenario.controller.selections[0] != nil && SMCHelper.shared.commands.last == .init(id: 0, speed: 6000, automatic: nil), "fresh data did not resume retained selection")
}
test("invalid current fan limits pause safely and computed fan identities are rejected") {
    for fan in [Fan(id: 0, minSpeed: .nan), Fan(id: 0, maxSpeed: .infinity), Fan(id: 0, minSpeed: -1),
                Fan(id: 0, maxSpeed: 999), Fan(id: 0, maxSpeed: 30001), Fan(id: 0, isComputed: true)] {
        let scenario = Scenario()
        scenario.sensors[0] = fan
        scenario.choose(); scenario.sample()
        try expect(!SMCHelper.shared.commands.contains { $0.speed != nil }, "invalid fan submitted a target")
        try expect(fan.isComputed ? scenario.controller.selections.isEmpty : scenario.controller.selections[0] != nil, "invalid physical range lost preference or computed identity accepted")
        try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: nil, automatic: true), "invalid limits did not request Auto")
    }
}
test("shutdown requests Auto for every selection and invalidates late work") {
    let scenario = Scenario()
    scenario.choose()
    scenario.sample()
    scenario.choose(1)
    scenario.sample()
    scenario.controller.shutdown()
    let before = SMCHelper.shared.commands
    while !SMCHelper.shared.completions.isEmpty { SMCHelper.shared.complete(false) }
    TestDispatchQueue.drain()
    try expect(scenario.controller.selections.isEmpty && scenario.controller.suspended, "shutdown retained active profiles")
    try expect(SMCHelper.shared.commands == before, "late work after shutdown changed fan settings")
    for id in [0, 1] {
        try expect(before.last(where: { $0.id == id }) == .init(id: id, speed: nil, automatic: true), "fan \(id) not returned to Auto")
    }
}
test("reopening after a crash retains desired Cooler and requests Auto before fresh sampling") {
    let scenario = Scenario()
    Store.shared.set(key: "fan_0_earlyCooling", value: true)
    Store.shared.set(key: "fan_1_earlyCooling", value: true)
    _ = scenario.controller
    try expect(scenario.controller.selections.count == 2 && !SMCHelper.shared.commands.contains { $0.speed != nil }, "startup lost selection or reused old targets")
    for id in [0, 1] {
        try expect(Store.shared.bool(key: "fan_\(id)_earlyCooling", defaultValue: false), "restart erased preference")
        try expect(SMCHelper.shared.commands.contains(.init(id: id, speed: nil, automatic: true)), "startup did not request Auto")
    }
}
test("quit cancels fixed-fan UI work before tracked restoration and attempts a fresh connection") {
    let lifecycle = TestSensorsLifecycle()
    var fan0 = Fan(id: 0), fan1 = Fan(id: 1)
    fan0.customMode = .forced
    fan1.customMode = .forced
    lifecycle.sensorsReader = TestSensorReader([fan0, fan1])
    var cancelled = Set<Int>()
    var notificationsPrecededCommands = true
    TestNotificationCenter.default.onPost = { notification in
        if notification.name == Notification.Name("StatsFixedFanReset"), let id = notification.userInfo?["id"] as? Int {
            notificationsPrecededCommands = notificationsPrecededCommands && !SMCHelper.shared.commands.contains { $0.id == id }
            cancelled.insert(id)
        }
    }
    TestDispatchQueue.main.async {
        if !cancelled.contains(0) { SMCHelper.shared.setFanMode(0, mode: 1) }
    }
    lifecycle.willTerminate()
    TestDispatchQueue.drain()
    try expect(lifecycle.thermalGuard?.stopped == true, "quit did not stop thermal monitoring")
    try expect(notificationsPrecededCommands && cancelled == Set([0, 1]), "queued work was not cancelled before restoration")
    try expect(SMCHelper.shared.commands == [.init(id: 0, speed: nil, automatic: true), .init(id: 1, speed: nil, automatic: true)], "quit used a direct Auto write or a queued write resurrected Manual")
    try expect(SMCHelper.shared.restoresAttemptedWithoutConnection == 2, "disconnected helper suppressed quit restoration")
    try expect(fan0.customMode == .automatic && fan1.customMode == .automatic, "quit did not persist Automatic")
}
test("quit ignores computed fans and fans already on Automatic") {
    let lifecycle = TestSensorsLifecycle()
    var computed = Fan(id: -1, isComputed: true)
    computed.customMode = .forced
    lifecycle.sensorsReader = TestSensorReader([Fan(id: 0), computed])
    lifecycle.willTerminate()
    try expect(SMCHelper.shared.commands.isEmpty, "quit attempted to restore a computed or already-Auto fan")
    try expect(computed.customMode == .forced, "quit changed a computed fan preference")
}


test("an unavailable optional per-core sensor does not abandon fresh processor coverage") {
    let scenario = Scenario()
    scenario.sensors.append(Temperature(key: "cpu_optional", group: .CPU))
    scenario.sensors.append(Temperature(key: "gpu_optional", group: .GPU))
    scenario.choose()
    SMC.readings = ["cpu": 65, "gpu": 75, "cpu_optional": .nan]
    TestDispatchQueue.drain()
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: 6000, automatic: nil), "optional invalid sensor stopped valid fresh CPU and GPU")
    try expect(Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "optional sensor erased preference")
}
test("essential sensor outage uses Auto and resumes the retained curve after recovery") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(cpu: 0, gpu: 75)
    try expect(EarlyCoolingController.pausedCoolingIDs.contains(0), "missing CPU group was accepted")
    try expect(!SMCHelper.shared.commands.contains { $0.speed != nil }, "unknown temperatures wrote a target")
    let count = SMCHelper.shared.commands.count
    for _ in 0..<10 { scenario.tick(cpu: 0, gpu: 75) }
    try expect(SMCHelper.shared.commands.count == count, "Auto-safe outage repeatedly issued restoration commands")
    scenario.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.last == .init(id: 0, speed: 6000, automatic: nil), "fresh recovered readings did not restart curve")
    SMCHelper.shared.complete(true)
    try expect(!EarlyCoolingController.pausedCoolingIDs.contains(0), "verified recovery stayed paused")
}
test("hardware with CPU readings and no GPU group can use fresh CPU coverage") {
    let scenario = Scenario()
    scenario.sensors.removeAll { $0.group == .GPU }
    scenario.choose(); scenario.sample(cpu: 65)
    try expect(SMC.keys == ["cpu"] && SMCHelper.shared.commands.last?.speed == 4250, "invented nonexistent GPU requirement")
}
test("a previously known GPU group cannot disappear and silently lower demand") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(); SMCHelper.shared.complete(true)
    scenario.sensors.removeAll { $0.group == .GPU }
    scenario.tick(cpu: 55)
    try expect(EarlyCoolingController.pausedCoolingIDs.contains(0), "known GPU disappearance accepted CPU-only data")
    let speeds = SMCHelper.shared.commands.filter { $0.speed != nil }.count
    scenario.sensors.append(Temperature(key: "gpu", group: .GPU))
    scenario.tick(cpu: 55, gpu: 75)
    try expect(SMCHelper.shared.commands.filter { $0.speed != nil }.count == speeds + 1 && SMCHelper.shared.commands.last?.speed == 6000, "restored GPU group did not restart from fresh hottest data")
}
test("no initial forced target is sent before Auto restoration is acknowledged") {
    let scenario = Scenario(); SMCHelper.shared.automaticReplies = false
    scenario.choose(); scenario.sample(cpu: 75, gpu: 75)
    try expect(!SMCHelper.shared.commands.contains { $0.speed != nil }, "curve raced unacknowledged Auto")
    SMCHelper.shared.complete(true)
    try expect(!SMCHelper.shared.commands.contains { $0.speed != nil }, "Auto acknowledgement replayed a cached target")
    scenario.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.last?.speed == 6000, "new fresh sample after Auto did not acquire curve")
}
test("failed Auto restoration retries on the timer and blocks forced writes until acknowledgement") {
    let scenario = Scenario(); SMCHelper.shared.automaticReplies = false
    scenario.choose(); scenario.sample(); SMCHelper.shared.complete(false)
    scenario.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.count == 2 && !SMCHelper.shared.commands.contains { $0.speed != nil }, "restore failure forced a target or was not retried")
    SMCHelper.shared.complete(true)
    scenario.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.last?.speed == 6000 && Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "verified restoration failed to resume intent")
}
test("explicit Manual while an Auto acknowledgement is pending wins over the late reply") {
    let scenario = Scenario(); SMCHelper.shared.automaticReplies = false
    scenario.choose(); scenario.sample(); scenario.choose(enabled: false, mode: "forced")
    let before = SMCHelper.shared.commands
    SMCHelper.shared.complete(true); scenario.tick(cpu: 95, gpu: 95)
    try expect(SMCHelper.shared.commands == before && scenario.controller.selections.isEmpty, "late Auto reply reacquired a canceled curve")
    try expect(!EarlyCoolingController.pausedCoolingIDs.contains(0), "explicit mode left paused status behind")
}
test("a lost helper write reply times out and late old failure cannot stop recovery") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample()
    for _ in 0..<8 { scenario.tick(cpu: 75, gpu: 75) }
    try expect(SMCHelper.shared.commands.suffix(2).map { $0 } == [.init(id: 0, speed: nil, automatic: true), .init(id: 0, speed: 6000, automatic: nil)], "lost reply did not restore Auto before a new curve frame")
    SMCHelper.shared.complete(false)
    try expect(scenario.controller.selections[0]?.pending == true, "old timeout callback overtook new request")
    SMCHelper.shared.complete(true)
    try expect(scenario.controller.selections[0]?.pending == false && !EarlyCoolingController.pausedCoolingIDs.contains(0), "current recovery acknowledgement was ignored")
}
test("the first recovery forced-write failure rearms Auto instead of bypassing the gate") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(); SMCHelper.shared.complete(false)
    scenario.tick(cpu: 75, gpu: 75)
    let before = SMCHelper.shared.commands.count
    SMCHelper.shared.complete(false)
    try expect(SMCHelper.shared.commands.count == before + 1 && SMCHelper.shared.commands.last?.automatic == true, "already-paused recovery failure skipped Auto restoration")
    scenario.tick(cpu: 75, gpu: 75); SMCHelper.shared.complete(true)
    try expect(!EarlyCoolingController.pausedCoolingIDs.contains(0), "second recovery could not complete")
}
test("a lost first recovery forced-write reply cannot leave a paused fan pending forever") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(); SMCHelper.shared.complete(false)
    scenario.tick(cpu: 75, gpu: 75)
    for _ in 0..<8 { scenario.tick(cpu: 75, gpu: 75) }
    try expect(SMCHelper.shared.commands.suffix(2).first?.automatic == true && SMCHelper.shared.commands.last?.speed == 6000, "already-paused timeout never restored Auto and retried")
    SMCHelper.shared.complete(false); SMCHelper.shared.complete(true)
    try expect(!EarlyCoolingController.pausedCoolingIDs.contains(0), "late old reply undid successful recovery")
}
test("lost Auto replies have one in-flight attempt and stale restoration callbacks are discarded") {
    let scenario = Scenario(); SMCHelper.shared.automaticReplies = false
    scenario.choose(); scenario.sample()
    for _ in 0..<7 { scenario.tick() }
    try expect(SMCHelper.shared.commands.count == 1, "pending Auto attempts accumulated on every timer tick")
    scenario.tick()
    try expect(SMCHelper.shared.commands.count == 2 && !SMCHelper.shared.commands.contains { $0.speed != nil }, "lost Auto reply did not retry safely after deadline")
    SMCHelper.shared.complete(false)
    try expect(scenario.controller.selections[0]?.restoring == true, "old Auto callback cleared new restoration")
    SMCHelper.shared.complete(true); scenario.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.last?.speed == 6000, "current Auto acknowledgement did not permit fresh recovery")
}
test("fan-control disable between sampling and main handoff cannot submit a forced target") {
    let scenario = Scenario()
    scenario.choose(); TestDispatchQueue.runSample()
    Store.shared.set(key: "Sensors_fanControl", value: false)
    TestDispatchQueue.runMain()
    try expect(!SMCHelper.shared.commands.contains { $0.speed != nil } && EarlyCoolingController.pausedCoolingIDs.contains(0), "late sample ignored disabled fan control")
    Store.shared.set(key: "Sensors_fanControl", value: true)
    scenario.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.last?.speed == 6000, "reenabled control did not resume retained curve")
}
test("recovery validates fresh fan bounds instead of a stale copied range") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(cpu: 0, gpu: 0)
    var replacement = Fan(id: 0); replacement.minSpeed = 2000; replacement.maxSpeed = 7000
    scenario.sensors[0] = replacement
    scenario.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.last?.speed == 7000, "recovery used old fan limits")
}
test("quitting releases hardware but retains Cooler intent for the next process") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(); SMCHelper.shared.complete(true)
    scenario.controller.shutdown()
    try expect(Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "quit erased user's curve preference")
    try expect(SMCHelper.shared.commands.last?.automatic == true, "quit retained hardware override")
    let restart = Scenario(); _ = restart.controller
    try expect(restart.controller.selections[0] != nil && SMCHelper.shared.commands.last?.automatic == true, "next process forgot intent or reused an old target")
    restart.tick(cpu: 75, gpu: 75)
    try expect(SMCHelper.shared.commands.last?.speed == 6000, "next process did not resume from fresh readings")
}


test("essential-group outage reconnects only the private SMC port at a bounded rate") {
    let scenario = Scenario()
    scenario.choose(); scenario.sample(cpu: 0, gpu: 75)
    try expect(SMC.instances == 2, "failed private connection was not re-created")
    try expect(!SMCHelper.shared.commands.contains { $0.speed != nil }, "reconnect reused a failed-pass reading")
    for _ in 0..<4 { scenario.tick(cpu: 0, gpu: 75) }
    try expect(SMC.instances == 2, "unavailable group re-opened the port on every tick")
    scenario.tick(cpu: 0, gpu: 75)
    try expect(SMC.instances == 3, "persistent unavailable group never retried the port")
    scenario.tick(cpu: 75, gpu: 75); SMCHelper.shared.complete(true)
    try expect(SMC.instances == 3 && SMCHelper.shared.commands.last?.speed == 6000 && !EarlyCoolingController.pausedCoolingIDs.contains(0), "later fresh pass did not recover after reopening")
}
test("an optional missing sensor never churns a healthy private SMC connection") {
    let scenario = Scenario()
    scenario.sensors.append(Temperature(key: "optional", group: .GPU))
    scenario.choose(); scenario.sample()
    for _ in 0..<10 { SMCHelper.shared.complete(true); scenario.tick() }
    try expect(SMC.instances == 1, "healthy required group coverage repeatedly reopened the port")
}

print("\(total - failures)/\(total) Early cooling curve/controller tests passed")
exit(failures == 0 ? 0 : 1)
