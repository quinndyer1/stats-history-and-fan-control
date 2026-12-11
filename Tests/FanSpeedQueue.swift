import Foundation
import CoreGraphics

// Standalone fixtures for run-fan-speed-tests.py. No AppKit, SMC, XPC, settings,
// or real dispatch queues are linked to the methods under test.
struct FakeDispatchTime {
    let seconds: Double
    static func now() -> Self { Self(seconds: FanTestScheduler.now) }
    static func + (lhs: Self, rhs: Double) -> Self { Self(seconds: lhs.seconds + rhs) }
}

final class FakeDispatchWorkItem {
    var isCancelled = false
    let block: () -> Void
    init(block: @escaping () -> Void) { self.block = block }
    func cancel() { self.isCancelled = true }
    func perform() { if !self.isCancelled { self.block() } }
}

enum FanTestScheduler {
    struct Task {
        let deadline: Double
        let order: Int
        let queue: String
        let item: FakeDispatchWorkItem
    }
    static var now = 0.0
    static var sequence = 0
    static var currentQueue = "main"
    static var tasks: [Task] = []
    static func enqueue(_ item: FakeDispatchWorkItem, deadline: Double, queue: String) {
        sequence += 1
        tasks.append(Task(deadline: deadline, order: sequence, queue: queue, item: item))
    }
    static func advance(_ seconds: Double) {
        let end = now + seconds
        while let next = tasks.filter({ $0.deadline <= end }).min(by: {
            $0.deadline == $1.deadline ? $0.order < $1.order : $0.deadline < $1.deadline
        }) {
            tasks.removeAll { $0.order == next.order }
            now = next.deadline
            currentQueue = next.queue
            next.item.perform()
        }
        now = end
        currentQueue = "main"
    }
    static func reset() {
        tasks = []
        now = 0
        sequence = 0
        currentQueue = "main"
    }
}

struct FakeDispatchQueue {
    enum QoS { case userInteractive }
    let name: String
    static let main = Self(name: "main")
    static func global(qos: QoS) -> Self { Self(name: "global") }
    func async(execute block: @escaping () -> Void) {
        asyncAfter(deadline: .now(), execute: FakeDispatchWorkItem(block: block))
    }
    func asyncAfter(deadline: FakeDispatchTime, execute item: FakeDispatchWorkItem) {
        FanTestScheduler.enqueue(item, deadline: deadline.seconds, queue: name)
    }
    func asyncAfter(deadline: FakeDispatchTime, execute block: @escaping () -> Void) {
        asyncAfter(deadline: deadline, execute: FakeDispatchWorkItem(block: block))
    }
}

enum FanMode: Int {
    case automatic = 0, forced = 1, auto3 = 3
    var isAutomatic: Bool { self == .automatic || self == .auto3 }
}
struct Fan {
    var id = 0
    var minSpeed = 1000.0
    var maxSpeed = 6000.0
    var value = 2400.0
    var mode = FanMode.forced
    var customMode: FanMode? = .forced
    var customSpeed: Int? = 2400
    var percentage: Int { Int(100 * value / maxSpeed) }
    var formattedValue: String { "\(Int(value)) RPM" }
}
enum FanValue { case percentage }
struct ColorValue { init(_ value: Double) {} }
final class FakeBarView { func setValue(_ value: ColorValue) {} }
final class SMCHelper {
    static var shared = SMCHelper()
    var isInstalled = true
    var active = true
    var commands: [String] = []
    var queues: [String] = []
    var restoreAttemptsWithoutConnection = 0
    func isActive() -> Bool { active }
    func setFanMode(_ id: Int, mode: Int) {
        commands.append("mode:\(mode)")
        queues.append(FanTestScheduler.currentQueue)
    }
    func setFanSpeed(_ id: Int, speed: Int) {
        commands.append("speed:\(speed)")
        queues.append(FanTestScheduler.currentQueue)
    }
    func stopEarlyCooling(_ id: Int, restoreAutomatic: Bool, completion: (Bool) -> Void = { _ in }) {
        if !active { restoreAttemptsWithoutConnection += 1 }
        commands.append(restoreAutomatic ? "restore:auto" : "restore:held")
        queues.append(FanTestScheduler.currentQueue)
    }
    func resetFanControl() { commands.append("reset") }
}

final class FakeConstraint { var isActive = false }
final class FakeAnchor {
    func constraint(equalToConstant: Double) -> FakeConstraint { FakeConstraint() }
    func constraint(equalTo: FakeAnchor, constant: Double) -> FakeConstraint { FakeConstraint() }
}
enum FakeOrientation { case vertical, horizontal }
enum FakeDistribution { case fill }
enum FakePriority { case defaultLow, defaultHigh }
struct NSUserInterfaceItemIdentifier { let rawValue: String }
struct NSEdgeInsets { let top, left, bottom, right: Double }
enum Constants { enum Popup { static let margins = 8.0; static let radius = 6.0 } }
class NSView {
    var frame: NSRect
    var bounds: NSRect { frame }
    let heightAnchor = FakeAnchor()
    let widthAnchor = FakeAnchor()
    var identifier: NSUserInterfaceItemIdentifier?
    var isHidden = false
    var window: FakeWindow? = FakeWindow()
    init(frame: NSRect = .zero) { self.frame = frame }
    func addSubview(_ view: NSView) {}
    func removeFromSuperview() {}
}
final class FakeWindow { var isVisible = true }
class NSStackView: NSView {
    var orientation = FakeOrientation.vertical
    var distribution = FakeDistribution.fill
    var spacing = 0.0
    var edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    var arrangedSubviews: [NSView] = []
    func addArrangedSubview(_ view: NSView) { self.arrangedSubviews.append(view) }
    func setFrameSize(_ size: NSSize) { self.frame.size = size }
}
enum FakeColor { case secondaryLabelColor, systemBlue }
enum FakeAlignment { case center }
struct NSFont {
    enum Weight { case light, regular }
    static func systemFont(ofSize: Double, weight: Weight) -> Self { Self() }
    static func monospacedDigitSystemFont(ofSize: Double, weight: Weight) -> Self { Self() }
}
final class NSTextField: NSView {
    var stringValue = ""
    var textColor = FakeColor.secondaryLabelColor
    var font: NSFont?
    var alignment = FakeAlignment.center
    var toolTip: String?
    func setContentHuggingPriority(_ priority: FakePriority, for axis: FakeOrientation) {}
    func setContentCompressionResistancePriority(_ priority: FakePriority, for axis: FakeOrientation) {}
}
typealias TextView = NSTextField
final class NSSlider: NSView {
    var doubleValue = 2400.0
    var minValue = 0.0
    var maxValue = 6000.0
    var isContinuous = false
    var action: String?
    weak var target: AnyObject?
    var tag = 0
    var intValue: Int32 {
        get { Int32(doubleValue) }
        set { doubleValue = Double(newValue) }
    }
}
class NSButton: NSView {
    enum State { case on, off }
    enum ButtonType { case toggle }
    var state = State.off
    var horizontalPadding = 0.0
    var title = ""
    var font: NSFont?
    var contentTintColor = FakeColor.secondaryLabelColor
    var toolTip: String?
    var isBordered = true
    var wantsLayer = false
    var layer: FakeLayer? = FakeLayer()
    var action: String?
    weak var target: AnyObject?
    func setButtonType(_ type: ButtonType) {}
    func setContentHuggingPriority(_ priority: FakePriority, for axis: FakeOrientation) {}
}
typealias NSButtonWithPadding = NSButton
final class FakeLayer {
    var cornerRadius = 0.0
    var borderWidth = 0.0
    var borderColor = 0
}
enum NSColor {
    case lightGray
    var cgColor: Int { 0 }
}
func localizedString(_ text: String) -> String { text }
final class FakeModeSwitch {
    var earlyCoolingSelected = false
    func change(auto: Bool = false, manual: Bool = false, earlyCooling: Bool = false) {
        self.earlyCoolingSelected = earlyCooling
    }
}
final class ModeButtons: NSView {
    var callback: (FanMode) -> Void = { _ in }
    var off: () -> Void = {}
    var turbo: () -> Void = {}
    var earlyCooling: () -> Void = {}
    var history: () -> Void = {}
    var historyIsVisible: () -> Bool = { false }
    let modes = FakeModeSwitch()
    let offBtn = NSButton()
    let turboBtn = NSButton()
    init(frame: NSRect, mode: FanMode) { super.init(frame: frame) }
    // setMode is extracted from production, including its callback behavior.
}
final class NSWorkspace {
    static let shared = NSWorkspace()
    let notificationCenter = NotificationCenter()
}
enum NSApplication {
    static let didBecomeActiveNotification = Notification.Name("didBecomeActive")
}
extension Notification.Name {
    static let syncFansControl = Self("syncFansControl")
    static let fanHelperState = Self("fanHelperState")
    static let toggleFanControl = Self("toggleFanControl")
}

enum EarlyCoolingController {
    static var audioCoolingIDs: Set<Int> = []
    static var pausedCoolingIDs: Set<Int> = []
}
class FanViewFixture: NSStackView {
    func keepHistoryLast() {}
    var historyVisible = false
    func toggleHistory() { historyVisible.toggle() }
    var fan = Fan()
    var sizeCallback: () -> Void = {}
    var slider: NSSlider? = NSSlider()
    var sliderValueField: NSTextField? = NSTextField()
    var valueField: NSTextField? = NSTextField()
    var percentageField: NSTextField? = NSTextField()
    var audioBadge: NSTextField? = NSTextField()
    var ready = false
    var fanValue = FanValue.percentage
    var barView = FakeBarView()
    var modeButtons: ModeButtons?
    var actionsButton: NSButton? = NSButton()
    var debouncer: FakeDispatchWorkItem?
    var wakeRestore: FakeDispatchWorkItem?
    var minBtn: NSButton? = NSButton()
    var maxBtn: NSButton? = NSButton()
    var controlView: NSView? = NSView()
    var helperView: NSView? = NSView()
    var buttonsView: NSView?
    var earlyCoolingView: NSView? = NSView()
    var syncState = false
    var speedState = false
    var controlState = true
    var helperInstalled = true
    var horizontalMargin = 0.0
    var resetModeAfterSleep = false
    var willSleepMode: FanMode?
    var willSleepSpeed: Int?
    var approvalPollTimer: Timer?
}

final class Store {
    static var shared = Store()
    var values: [String: Bool] = [:]
    func bool(key: String, defaultValue: Bool) -> Bool { values[key] ?? defaultValue }
    func set(key: String, value: Bool) { values[key] = value }
}

struct FanTestFailure: Error, CustomStringConvertible {
    let description: String
}
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw FanTestFailure(description: message) }
}
func makeView(_ configure: (TestFanView) -> Void = { _ in }) -> TestFanView {
    let view = TestFanView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    configure(view)
    view.buttonsView = view.mode()
    view.controlView = view.control()
    return view
}
func queueSlider(_ view: TestFanView, speed: Int = 2200) {
    let slider = NSSlider()
    slider.intValue = Int32(speed)
    view.sliderCallback(slider)
}
func sleepAndWake(_ view: TestFanView) {
    view.speedState = true
    view.sleepListener()
    view.wakeListener()
    SMCHelper.shared.commands = []
    SMCHelper.shared.queues = []
}

func runFanSpeedQueueTests() -> Bool {
    var failures = 0
    var total = 0
    func test(_ name: String, _ body: () throws -> Void) {
        total += 1
        FanTestScheduler.reset()
        EarlyCoolingController.audioCoolingIDs = []
        EarlyCoolingController.pausedCoolingIDs = []
        SMCHelper.shared = SMCHelper()
        Store.shared = Store()
        do {
            try body()
            print("PASS \(name)")
        } catch {
            failures += 1
            print("FAIL \(name): \(error)")
        }
    }

    test("rapid slider input submits only the last speed and completion") {
        let view = makeView()
        var completions: [Int] = []
        view.setSpeed(value: 1800, then: { completions.append(1800) })
        FanTestScheduler.advance(0.1)
        view.setSpeed(value: 2600, then: { completions.append(2600) })
        FanTestScheduler.advance(0.4)
        try expect(SMCHelper.shared.commands == ["speed:2600"], "\(SMCHelper.shared.commands)")
        try expect(completions == [2600], "stale completion ran: \(completions)")
    }
    for saved in [false, true] {
        test("Auto to Manual uses \(saved ? "saved" : "live") RPM consistently") {
            let view = makeView {
                $0.fan.minSpeed = 1499
                $0.fan.maxSpeed = 4296
                $0.fan.value = 2000
                $0.fan.customSpeed = 3216
                $0.fan.mode = .automatic
                $0.speedState = saved
            }
            let expected = saved ? 3216 : 2000
            let expectedLabel = saved ? "Target 3,216 RPM" : "Target 2,000 RPM"
            try expect(view.slider?.doubleValue == Double(expected), "initial slider used the wrong source")
            try expect(view.sliderValueField?.stringValue == expectedLabel, "initial label differs from slider")
            try expect(SMCHelper.shared.commands.isEmpty, "opening controls changed the fan")
            view.modeButtons?.callback(.forced)
            try expect(view.slider?.doubleValue == Double(expected), "manual slider differs from displayed target")
            try expect(view.sliderValueField?.stringValue == expectedLabel, "manual label differs from slider")
            try expect(SMCHelper.shared.commands == ["mode:1"], "manual mode must be submitted first")
            FanTestScheduler.advance(0.5)
            try expect(SMCHelper.shared.commands == ["mode:1", "speed:\(expected)"], "\(SMCHelper.shared.commands)")
            try expect(SMCHelper.shared.queues == ["main", "main"], "mode/speed submission order is not serialized")
        }
    }
    test("opening an existing Manual fan shows its remembered target without writing hardware") {
        let view = makeView {
            $0.fan.minSpeed = 1499
            $0.fan.maxSpeed = 4296
            $0.fan.mode = .forced
            $0.fan.customMode = .forced
            $0.fan.value = 2000
            $0.fan.customSpeed = 4000
            $0.speedState = false
        }
        try expect(view.slider?.doubleValue == 4000, "existing Manual slider drifted to measured RPM")
        try expect(view.sliderValueField?.stringValue == "Target 4,000 RPM", "existing Manual label differs from remembered target")
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "opening existing Manual controls wrote to the fan: \(SMCHelper.shared.commands)")
        try expect(view.fan.customSpeed == 4000, "opening controls overwrote the remembered Manual target")
    }
    for (saved, value, expected, expectedLabel) in [(false, 0, 1499, "Target 1,499 RPM"), (false, 900, 1499, "Target 1,499 RPM"),
                                    (false, 6000, 4296, "Target 4,296 RPM"), (true, 9999, 4296, "Target 4,296 RPM")] {
        test("\(saved ? "saved" : "live") RPM \(value) clamps to \(expected) on Manual") {
            let view = makeView {
                $0.fan.minSpeed = 1499
                $0.fan.maxSpeed = 4296
                $0.fan.value = Double(value)
                $0.fan.customSpeed = saved ? value : 3216
                $0.fan.mode = .automatic
                $0.speedState = saved
            }
            view.modeButtons?.callback(.forced)
            FanTestScheduler.advance(0.5)
            try expect(view.slider?.doubleValue == Double(expected), "slider was not clamped")
            try expect(view.sliderValueField?.stringValue == expectedLabel, "label was not clamped")
            try expect(SMCHelper.shared.commands.last == "speed:\(expected)", "\(SMCHelper.shared.commands)")
        }
    }
    for (input, expected, expectedLabel) in [(0, 1499, "Target 1,499 RPM"), (9000, 4296, "Target 4,296 RPM")] {
        test("slider RPM \(input) clamps to the reported fan range") {
            let view = makeView {
                $0.fan.minSpeed = 1499
                $0.fan.maxSpeed = 4296
            }
            queueSlider(view, speed: input)
            FanTestScheduler.advance(0.5)
            try expect(view.slider?.intValue == Int32(expected), "slider did not track clamped RPM")
            try expect(view.sliderValueField?.stringValue == expectedLabel, "label did not track clamped RPM")
            try expect(SMCHelper.shared.commands == ["speed:\(expected)"], "\(SMCHelper.shared.commands)")
        }
    }
    test("opening, setting up, and selecting Auto do not submit a speed") {
        let view = makeView { $0.fan.mode = .automatic }
        view.setupControls()
        try expect(SMCHelper.shared.commands.isEmpty, "opening/setup submitted a command")
        view.modeButtons?.callback(.automatic)
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands == ["mode:0"], "\(SMCHelper.shared.commands)")
    }
    test("saved Off survives startup while an explicit Manual selection clamps to minimum") {
        let view = makeView {
            $0.fan.minSpeed = 1499
            $0.fan.maxSpeed = 4296
            $0.fan.customSpeed = 0
            $0.speedState = true
        }
        view.restoreOnStartup()
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.last == "speed:0", "\(SMCHelper.shared.commands)")
        try expect(view.fan.customSpeed == 0, "saved Off was overwritten")
        view.modeButtons?.callback(.forced)
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.last == "speed:1499", "explicit Manual did not clamp to minimum")
    }
    for controlEnabled in [false, true] {
        test("disabled control or missing helper prevents startup and synchronized targets, control enabled \(controlEnabled)") {
            let view = makeView {
                $0.speedState = true
                $0.syncState = true
                $0.controlState = controlEnabled
                $0.helperInstalled = !controlEnabled
            }
            view.restoreOnStartup()
            view.syncFanSpeed(Notification(name: .syncFansControl, userInfo: ["speed": 4500]))
            FanTestScheduler.advance(0.5)
            try expect(SMCHelper.shared.commands.isEmpty, "disabled fan received a target")
            try expect(view.fan.customSpeed == 2400, "synchronization overwrote a saved target")
        }
    }
    test("startup never restores a fixed speed for the alternate Automatic mode") {
        let view = makeView { $0.speedState = true; $0.fan.customMode = .auto3 }
        view.restoreOnStartup()
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "Automatic received a saved target")
    }
    test("speed and completion submit on the main queue") {
        let view = makeView()
        var completionQueue = ""
        view.setSpeed(value: 2200, then: { completionQueue = FanTestScheduler.currentQueue })
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.queues == ["main"], "\(SMCHelper.shared.queues)")
        try expect(completionQueue == "main", "completion ran on \(completionQueue)")
    }
    for mode in [FanMode.forced, .automatic] {
        test("Auto cancels queued slider from \(mode)") {
            let view = makeView()
            view.fan.mode = mode
            queueSlider(view)
            view.modeButtons?.callback(.automatic)
            FanTestScheduler.advance(0.5)
            try expect(SMCHelper.shared.commands == ["mode:0"], "\(SMCHelper.shared.commands)")
        }
    }
    test("Off cancels queued slider") {
        let view = makeView()
        queueSlider(view)
        view.modeButtons?.off()
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands == ["speed:0"], "\(SMCHelper.shared.commands)")
    }
    test("Turbo cancels queued slider") {
        let view = makeView()
        queueSlider(view)
        view.modeButtons?.turbo()
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands == ["speed:6000"], "\(SMCHelper.shared.commands)")
    }
    test("sleep cancels slider before returning to Auto") {
        let view = makeView()
        queueSlider(view)
        view.sleepListener()
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands == ["restore:auto"], "sleep did not use tracked Auto restoration: \(SMCHelper.shared.commands)")
    }
    test("sleep cancels queued slider and attempts a fresh helper connection when disconnected") {
        let view = makeView()
        queueSlider(view)
        SMCHelper.shared.active = false
        view.sleepListener()
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands == ["restore:auto"], "disconnected helper suppressed restoration: \(SMCHelper.shared.commands)")
        try expect(SMCHelper.shared.restoreAttemptsWithoutConnection == 1, "a fresh connection was not attempted")
    }
    test("sleep ends a Manual session and wake preserves Automatic even with saved speeds enabled") {
        let view = makeView()
        sleepAndWake(view)
        FanTestScheduler.advance(3.5)
        try expect(SMCHelper.shared.commands.isEmpty, "wake restarted a fixed target: \(SMCHelper.shared.commands)")
        try expect(view.fan.mode == .automatic && view.fan.customMode == .automatic, "sleep did not persist Automatic")
        try expect(view.fan.customSpeed == 2400, "remembered target was unnecessarily discarded")
    }
    for choice in ["Auto", "Off", "Turbo", "slider", "Min", "Max"] {
        test("\(choice) overrides pending wake restoration") {
            let view = makeView()
            sleepAndWake(view)
            FanTestScheduler.advance(1)
            let expected: String
            switch choice {
            case "Auto":
                view.modeButtons?.callback(.automatic)
                expected = "mode:0"
            case "Off":
                view.modeButtons?.off()
                expected = "speed:0"
            case "Turbo":
                view.modeButtons?.turbo()
                expected = "speed:6000"
            case "Min":
                view.setMin()
                expected = "speed:1000"
            case "Max":
                view.setMax()
                expected = "speed:6000"
            default:
                queueSlider(view, speed: 3100)
                expected = "speed:3100"
            }
            FanTestScheduler.advance(3)
            try expect(SMCHelper.shared.commands.last == expected, "\(SMCHelper.shared.commands)")
            try expect(!SMCHelper.shared.commands.contains("speed:2400"), "stale wake speed was submitted")
        }
    }
    test("another sleep cancels pending wake restoration") {
        let view = makeView()
        sleepAndWake(view)
        FanTestScheduler.advance(1)
        view.sleepListener()
        FanTestScheduler.advance(3)
        try expect(SMCHelper.shared.commands.isEmpty, "\(SMCHelper.shared.commands)")
    }
    test("a stale forced reading after wake cannot undo the user's Auto choice") {
        let view = makeView()
        sleepAndWake(view)
        view.modeButtons?.callback(.automatic)
        SMCHelper.shared.commands = []
        var stale = view.fan
        stale.mode = .forced
        view.update(stale)
        FanTestScheduler.advance(4)
        try expect(SMCHelper.shared.commands.isEmpty, "\(SMCHelper.shared.commands)")
    }
    test("postwake display update retains the remembered target while keeping Automatic selected") {
        let view = makeView {
            $0.fan.customSpeed = 4000
            $0.fan.value = 2000
        }
        view.sleepListener()
        view.wakeListener()
        SMCHelper.shared.commands = []
        var current = view.fan
        current.mode = .forced
        view.update(current)
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "display update wrote to the fan: \(SMCHelper.shared.commands)")
        try expect(view.fan.customSpeed == 4000, "session target was overwritten")
        try expect(view.fan.mode == .automatic && view.fan.customMode == .automatic, "stale reading restored Manual")
        try expect(view.sliderValueField?.stringValue == "", "Automatic retained a visible Manual target")
    }
    test("lid reset cancels a queued slider before the coordinator sends Auto") {
        let view = makeView()
        queueSlider(view, speed: 4200)
        view.fixedFanReset(Notification(name: Notification.Name("StatsFixedFanReset"), userInfo: ["id": 0]))
        SMCHelper.shared.stopEarlyCooling(0, restoreAutomatic: true)
        FanTestScheduler.advance(4)
        try expect(SMCHelper.shared.commands == ["restore:auto"], "queued slider undid lid-close Auto: \(SMCHelper.shared.commands)")
        try expect(view.fan.mode == .automatic && view.fan.customMode == .automatic, "lid reset was not persistent")
        try expect(view.fan.customSpeed == 4200, "reset unnecessarily erased remembered Manual RPM")
    }
    test("lid reset cancels any old delayed wake restoration") {
        let view = makeView()
        view.willSleepMode = .forced
        view.willSleepSpeed = 2400
        let oldRestore = FakeDispatchWorkItem {
            SMCHelper.shared.setFanMode(0, mode: 1)
            SMCHelper.shared.setFanSpeed(0, speed: 2400)
        }
        view.wakeRestore = oldRestore
        FakeDispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: oldRestore)
        view.fixedFanReset(Notification(name: Notification.Name("StatsFixedFanReset"), userInfo: ["id": 0]))
        FanTestScheduler.advance(4)
        try expect(SMCHelper.shared.commands.isEmpty && oldRestore.isCancelled, "old wake work escaped reset")
        try expect(view.willSleepMode == nil && view.willSleepSpeed == nil, "old wake snapshot was retained")
    }
    test("a lid reset for the other fan leaves this Manual fan alone") {
        let view = makeView()
        queueSlider(view, speed: 3100)
        view.fixedFanReset(Notification(name: Notification.Name("StatsFixedFanReset"), userInfo: ["id": 1]))
        FanTestScheduler.advance(1)
        try expect(SMCHelper.shared.commands == ["speed:3100"] && view.fan.customMode == .forced, "unrelated fan was reset")
    }
    test("lid-only reset cannot clear Cooler or submit a fixed target") {
        let view = makeView()
        view.startEarlyCooling()
        view.fixedFanReset(Notification(name: Notification.Name("StatsFixedFanReset"), userInfo: ["id": 0]))
        FanTestScheduler.advance(4)
        try expect(view.earlyCooling && view.modeButtons?.modes.earlyCoolingSelected == true, "lid close cleared Cooler")
        try expect(SMCHelper.shared.commands.isEmpty, "lid-only Cooler reset wrote a fixed target")
    }
    for rememberedSpeed in [0, 2400, 6000] {
        test("actual sleep ends fixed target \(rememberedSpeed) without automatic wake restoration") {
            let view = makeView { $0.fan.customSpeed = rememberedSpeed; $0.speedState = true }
            view.sleepListener()
            try expect(view.fan.customMode == .automatic && view.fan.mode == .automatic, "fixed policy remained selected")
            view.wakeListener()
            FanTestScheduler.advance(4)
            try expect(SMCHelper.shared.commands == ["restore:auto"], "fixed target resumed after sleep: \(SMCHelper.shared.commands)")
            try expect(view.fan.customSpeed == rememberedSpeed, "remembered target changed")
        }
    }
    for disablingHelper in [false, true] {
        for waking in [false, true] {
            test("\(disablingHelper ? "helper removal" : "control disable") cancels \(waking ? "wake" : "slider") work") {
                let view = makeView()
                if waking { sleepAndWake(view) } else { queueSlider(view) }
                let event = Notification(name: .toggleFanControl, userInfo: ["state": false])
                if disablingHelper { view.changeHelperState(event) } else { view.controlCallback(event) }
                FanTestScheduler.advance(4)
                try expect(SMCHelper.shared.commands.isEmpty, "\(SMCHelper.shared.commands)")
            }
        }
    }
    test("Early cooling cancels pending slider and preserves the remembered Manual target") {
        let view = makeView()
        queueSlider(view, speed: 3100)
        view.startEarlyCooling()
        FanTestScheduler.advance(1)
        try expect(SMCHelper.shared.commands.isEmpty, "queued manual speed escaped into the curve: \(SMCHelper.shared.commands)")
        try expect(view.earlyCooling, "curve preference was not enabled")
        try expect(view.modeButtons?.modes.earlyCoolingSelected == true, "third mode is not selected")
        try expect(view.fan.customMode == .automatic, "curve was saved as a fixed-RPM mode")
        try expect(view.fan.customSpeed == 3100, "remembered Manual RPM was lost")
    }
    test("Early cooling overrides pending wake restoration") {
        let view = makeView()
        sleepAndWake(view)
        view.startEarlyCooling()
        FanTestScheduler.advance(4)
        try expect(SMCHelper.shared.commands.isEmpty, "wake restoration overtook the curve: \(SMCHelper.shared.commands)")
        try expect(view.willSleepMode == nil && view.willSleepSpeed == nil, "old wake snapshot remained")
    }
    for choice in ["Auto", "Manual", "Off", "Turbo"] {
        test("\(choice) exits Early cooling and explicitly reapplies its hardware mode") {
            let view = makeView { $0.fan.mode = .forced; $0.fan.customSpeed = 3300; $0.speedState = true }
            view.startEarlyCooling()
            switch choice {
            case "Auto": view.modeButtons?.callback(.automatic)
            case "Manual": view.modeButtons?.callback(.forced)
            case "Off": view.modeButtons?.off()
            default: view.modeButtons?.turbo()
            }
            FanTestScheduler.advance(1)
            try expect(!view.earlyCooling, "curve preference remained enabled")
            try expect(SMCHelper.shared.commands.first == (choice == "Auto" ? "mode:0" : "mode:1"), "\(SMCHelper.shared.commands)")
            if choice == "Manual" {
                try expect(SMCHelper.shared.commands.last == "speed:3300", "remembered Manual RPM did not resume: \(SMCHelper.shared.commands)")
                try expect(view.sliderValueField?.stringValue == "Target 3,300 RPM", "Manual slider label differs from its target")
            }
        }
    }
    test("Early cooling ignores synchronized fixed speeds and saved startup targets") {
        let view = makeView { $0.syncState = true; $0.speedState = true }
        view.startEarlyCooling()
        view.fan.customMode = .forced
        view.restoreOnStartup()
        view.syncFanSpeed(Notification(name: .syncFansControl, userInfo: ["speed": 4500]))
        view.sleepListener()
        view.wakeListener()
        FanTestScheduler.advance(4)
        try expect(SMCHelper.shared.commands.isEmpty, "fixed-RPM command interrupted the curve: \(SMCHelper.shared.commands)")
    }
    test("coordinator fallback selects Auto without sending another hardware command") {
        let view = makeView { $0.speedState = true }
        view.startEarlyCooling()
        view.earlyCoolingStopped(Notification(name: Notification.Name("StatsEarlyCoolingStopped"), userInfo: ["id": 0]))
        view.sleepListener()
        view.wakeListener()
        var stale = view.fan
        stale.mode = .forced
        view.update(stale)
        FanTestScheduler.advance(4)
        try expect(!view.earlyCooling && view.fan.mode == .automatic, "fallback did not stay Auto")
        try expect(view.modeButtons?.modes.earlyCoolingSelected == false, "curve remained selected")
        try expect(SMCHelper.shared.commands.isEmpty, "fallback or wake re-applied Manual: \(SMCHelper.shared.commands)")
    }
    test("Auto on another fan cannot globally reset an Early cooling fan waiting in hardware Auto") {
        let early = makeView { $0.fan.mode = .automatic }
        let other = makeView { $0.fan.id = 1; $0.fan.mode = .automatic }
        early.startEarlyCooling()
        let popup = TestPopup()
        popup.list = ["fan0": early, "fan1": other]
        popup.checkFanModesAndResetFtst()
        try expect(SMCHelper.shared.commands.isEmpty, "global reset cancelled the other fan's curve")
        early.earlyCoolingStopped(Notification(name: Notification.Name("StatsEarlyCoolingStopped"), userInfo: ["id": 0]))
        popup.checkFanModesAndResetFtst()
        try expect(SMCHelper.shared.commands == ["reset"], "all-Auto global reset stopped working")
    }
    test("missing physical fan blocks global reset, computed rows do not") {
        let visible = makeView { $0.fan.mode = .automatic }
        let popup = TestPopup()
        popup.list = ["fan0": visible]
        popup.checkFanModesAndResetFtst()
        try expect(SMCHelper.shared.commands.isEmpty, "a hidden physical fan was treated as Automatic")
        popup.sensors[1].isComputed = true
        popup.checkFanModesAndResetFtst()
        try expect(SMCHelper.shared.commands == ["reset"], "a computed row blocked an all-Auto reset")
    }
    test("queued slider does not retain a removed view") {
        var view: TestFanView? = makeView()
        weak var weakView: TestFanView?
        weakView = view
        queueSlider(view!)
        view = nil
        try expect(weakView == nil, "slider completion retained the view")
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "\(SMCHelper.shared.commands)")
    }
    test("view removal cancels pending wake work") {
        var view: TestFanView? = makeView()
        weak var weakView: TestFanView?
        weakView = view
        sleepAndWake(view!)
        view = nil
        try expect(weakView == nil, "wake restoration retained the view")
        try expect(FanTestScheduler.tasks.allSatisfy { $0.item.isCancelled }, "wake work was not cancelled")
        FanTestScheduler.advance(4)
        try expect(SMCHelper.shared.commands.isEmpty, "\(SMCHelper.shared.commands)")
    }
    print("\(total - failures)/\(total) fan queue tests passed")
    return failures == 0
}
