#if !STATS_HISTORY_ONLY
import Cocoa
import Kit
import IOKit

// Early cooling has its own fresh readings, independent of popup visibility and
// the user's display refresh interval. Only the helper can write fan settings.
internal struct EarlyCoolingCurve {
    private(set) var engaged = false
    private(set) var fraction: Double = 0
    private var lastUpdate: TimeInterval?
    private var filteredTemperature: Double?

    static func validTemperature(_ value: Double) -> Bool {
        value.isFinite && (10...125).contains(value)
    }

    static func requestedFraction(_ temperature: Double) -> Double {
        let points: [(Double, Double)] = [(45, 0), (55, 0.35), (65, 0.65), (75, 1)]
        if temperature <= points[0].0 { return 0 }
        for index in 1..<points.count where temperature <= points[index].0 {
            let left = points[index - 1], right = points[index]
            return left.1 + (right.1 - left.1) * (temperature - left.0) / (right.0 - left.0)
        }
        return 1
    }

    mutating func target(temperature: Double, minimum: Double, maximum: Double, now: TimeInterval) -> Int? {
        guard Self.validTemperature(temperature), minimum.isFinite, maximum.isFinite,
              minimum >= 0, maximum > minimum, maximum <= 30000, now.isFinite else { return nil }
        if (!self.engaged && temperature < 45) || temperature <= 40 {
            self.engaged = false
            self.fraction = 0
            self.lastUpdate = now
            self.filteredTemperature = temperature
            return nil
        }
        let elapsed = max(0, min(5, now - (self.lastUpdate ?? now)))
        // Smooth only moderate rises. A four-second time constant reduces a
        // single two-second spike; 70°C and hotter bypass the filter entirely.
        // Falling input follows the existing output slew limit, avoiding two
        // layers of delay. The first fresh reading never starts from a cold
        // synthetic value, including after a real sleep/wake transition.
        let filtered: Double
        if let previous = self.filteredTemperature, temperature < 70, temperature > previous {
            let weight = 1 - exp(-elapsed / 4)
            filtered = previous + (temperature - previous) * weight
        } else {
            filtered = temperature
        }
        self.filteredTemperature = filtered
        let desired = Self.requestedFraction(filtered)
        self.fraction = self.engaged ? max(desired, self.fraction - 0.02 * elapsed) : desired
        self.engaged = true
        self.lastUpdate = now
        return Int((minimum + (maximum - minimum) * self.fraction).rounded())
    }
}

// This is a read-only lid-state query, independent of display sleep and power
// assertions. A keep-awake app may prevent sleep without keeping the lid open.
internal enum FanClamshellState {
    static func hasNoLid(_ model: deviceType) -> Bool {
        switch model {
        case .macMini, .macPro, .iMac, .iMacPro, .macStudio: return true
        default: return false
        }
    }

    static func isClosed() -> Bool? {
        if hasNoLid(SystemKit.shared.device.model.type) { return false }
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString,
                                              kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }
}

internal final class EarlyCoolingController: NSObject {
    private struct AudioOverride {
        var fixedSpeed: Int?
    }
    // The saved fan policy remains untouched during a render. This set is only
    // presentation state for live views; it is never a saved Cooler selection.
    private(set) static var audioCoolingIDs: Set<Int> = []
    private(set) static var pausedCoolingIDs: Set<Int> = []
    var audioActivityPoll: (() -> Void)?
    private var audioRendering = false
    private var audioOverrides: [Int: AudioOverride] = [:]
    private var audioRestorations: [Int: UUID] = [:]
    private struct Selection {
        var fan: Fan
        var curve = EarlyCoolingCurve()
        var generation = UUID()
        var pending = false
        var overriding = false
        var needsAutomatic = false
        var restoring = false
        var lastRestorationAttempt: TimeInterval = -.infinity
        var commandStarted: TimeInterval = -.infinity
    }
    private let sensors: () -> [Sensor_p]
    private let moduleEnabled: () -> Bool
    private let lidClosed: () -> Bool?
    private let thermalLevel: () -> Int
    private var previousLidClosed: Bool?
    private var selections: [Int: Selection] = [:]
    private var generation = UUID()
    private var suspended = false
    private var sampling = false
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private var requiresGPU = false
    private var timer: Timer?
    private var samplingActivity: NSObjectProtocol?
    private let sampleQueue = DispatchQueue(label: "eu.exelban.Stats.earlyCooling.samples", qos: .utility)
    private lazy var temperatureSMC = SMC() // accessed only on sampleQueue
    private var lastTemperatureReconnect: TimeInterval = -.infinity // sampleQueue only

    init(sensors: @escaping () -> [Sensor_p], moduleEnabled: @escaping () -> Bool,
         lidClosed: @escaping () -> Bool? = FanClamshellState.isClosed,
         thermalLevel: @escaping () -> Int = { ProcessInfo.processInfo.thermalState.rawValue }) {
        self.sensors = sensors
        self.moduleEnabled = moduleEnabled
        self.lidClosed = lidClosed
        self.thermalLevel = thermalLevel
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(self.changed), name: Notification.Name("StatsEarlyCoolingChanged"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.fanPolicyChanged), name: .syncFansControl, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.fanControlChanged), name: .toggleFanControl, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.userFanPolicyChanged), name: Notification.Name("StatsFanUserPolicyChanged"), object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.didWake), name: NSWorkspace.didWakeNotification, object: nil)
        // Persist the user's curve choice, never its old hardware target. A new
        // process releases any previous override and only resumes from fresh data.
        Self.pausedCoolingIDs.removeAll()
        self.requiresGPU = sensors().contains { $0.type == .temperature && $0.group == .GPU }
        for fan in sensors().compactMap({ $0 as? Fan }).filter({ !$0.isComputed }) {
            if Store.shared.bool(key: "fan_\(fan.id)_earlyCooling", defaultValue: false) {
                self.selections[fan.id] = Selection(fan: fan)
                self.pause(fan.id, reason: "restarting curve from fresh readings")
            }
        }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        self.checkLidState()
        self.updateSamplingActivity()
    }

    deinit {
        self.timer?.invalidate()
        if let activity = self.samplingActivity { ProcessInfo.processInfo.endActivity(activity) }
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// Call before constructing fan views, which can otherwise restore a saved
    /// fixed target after an interrupted render. No deferred restoration command
    /// is persisted, and a new app process always starts without render leases.
    static func recoverAudioRenderingBeforeSetup(sensors: [Sensor_p]) {
        self.audioCoolingIDs.removeAll()
        for var fan in sensors.compactMap({ $0 as? Fan }).filter({ !$0.isComputed }) {
            let key = "fan_\(fan.id)_audioCoolingInterrupted"
            guard Store.shared.bool(key: key, defaultValue: false) else { continue }
            if !Store.shared.bool(key: "fan_\(fan.id)_earlyCooling", defaultValue: false) {
                fan.customMode = .automatic
            }
            SMCHelper.shared.stopEarlyCooling(fan.id, restoreAutomatic: true)
            Store.shared.set(key: key, value: false)
        }
    }

    /// The monitor reduces concurrent synthesis jobs to one busy interval.
    /// Duplicate busy notifications never recapture a policy or override a user.
    func setAudioRendering(_ active: Bool, restoreFixed: Bool = true) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.setAudioRendering(active, restoreFixed: restoreFixed) }
            return
        }
        guard active != self.audioRendering else { return }
        self.audioRendering = active
        self.generation = UUID()
        if active {
            guard !self.suspended, self.moduleEnabled(), SMCHelper.shared.isInstalled,
                  Store.shared.bool(key: "Sensors_fanControl", defaultValue: true) else { return }
            let fans = self.sensors().compactMap({ $0 as? Fan }).filter { !$0.isComputed }
            for fan in fans where !Store.shared.bool(key: "fan_\(fan.id)_earlyCooling", defaultValue: false) {
                guard fan.minSpeed.isFinite, fan.maxSpeed.isFinite, fan.minSpeed >= 0,
                      fan.maxSpeed > fan.minSpeed, fan.maxSpeed <= 30000 else { continue }
                // A measured speed may be zero during spin-up. Only an
                // explicitly saved target can represent a fixed policy.
                let speed = fan.customMode == .forced ? fan.customSpeed : nil
                self.audioRestorations.removeValue(forKey: fan.id)
                self.audioOverrides[fan.id] = AudioOverride(fixedSpeed: speed)
                Store.shared.set(key: "fan_\(fan.id)_audioCoolingInterrupted", value: true)
            }
            // Commit the safety marker before any app-controlled hardware write.
            UserDefaults.standard.synchronize()
            for id in self.audioOverrides.keys.sorted() {
                guard let fan = fans.first(where: { $0.id == id }) else { continue }
                Self.audioCoolingIDs.insert(id)
                self.postAudioChanged(id, active: true)
                self.selections[id] = Selection(fan: fan)
                self.pause(id, reason: "starting temporary render curve from fresh readings", revokeFixedRestoration: false)
            }
            self.lastSample = ProcessInfo.processInfo.systemUptime
        } else {
            self.checkLidState()
            let canRestore = restoreFixed && !self.suspended && self.lidClosed() == false && self.thermalLevel() < 2
            for id in Array(self.audioOverrides.keys) {
                guard let policy = self.audioOverrides.removeValue(forKey: id) else { continue }
                self.selections.removeValue(forKey: id)
                Self.audioCoolingIDs.remove(id)
                self.setPaused(id, false)
                self.postAudioChanged(id, active: false)
                if canRestore, let speed = policy.fixedSpeed,
                   let fan = self.sensors().compactMap({ $0 as? Fan }).first(where: { $0.id == id }),
                   Self.canRestoreFixedSpeed(speed, on: fan) {
                    self.restoreAudioFixedFan(id, speed: speed)
                } else {
                    self.finishAudioWithAutomatic(id)
                }
            }
        }
        self.updateSamplingActivity()
    }

    private func postAudioChanged(_ id: Int, active: Bool) {
        NotificationCenter.default.post(name: Notification.Name("StatsAudioCoolingChanged"), object: nil,
                                        userInfo: ["id": id, "active": active])
    }

    private func finishAudioWithAutomatic(_ id: Int) {
        self.audioRestorations.removeValue(forKey: id)
        if var fan = self.sensors().compactMap({ $0 as? Fan }).first(where: { $0.id == id }) {
            fan.customMode = .automatic
        }
        NotificationCenter.default.post(name: Notification.Name("StatsFixedFanReset"), object: nil,
                                        userInfo: ["id": id])
        SMCHelper.shared.stopEarlyCooling(id, restoreAutomatic: true)
        Store.shared.set(key: "fan_\(id)_audioCoolingInterrupted", value: false)
    }

    private static func canRestoreFixedSpeed(_ speed: Int, on fan: Fan) -> Bool {
        guard !fan.isComputed, fan.minSpeed.isFinite, fan.maxSpeed.isFinite, fan.value.isFinite,
              fan.minSpeed >= 0, fan.maxSpeed > fan.minSpeed, fan.maxSpeed <= 30000,
              fan.customMode == .forced, fan.customSpeed == speed else { return false }
        return speed == 0 || (fan.minSpeed...fan.maxSpeed).contains(Double(speed))
    }

    private func restoreAudioFixedFan(_ id: Int, speed: Int) {
        let token = UUID()
        self.audioRestorations[id] = token
        SMCHelper.shared.restoreFixedFan(id, speed: speed, isCurrent: { [weak self] in
            guard let self, self.audioRestorations[id] == token, !self.suspended,
                  self.lidClosed() == false, self.thermalLevel() < 2,
                  self.moduleEnabled(), Store.shared.bool(key: "Sensors_fanControl", defaultValue: true),
                  let fan = self.sensors().compactMap({ $0 as? Fan }).first(where: { $0.id == id }) else { return false }
            return Self.canRestoreFixedSpeed(speed, on: fan)
        }, completion: { [weak self] success in
            guard let self, self.audioRestorations[id] == token else { return }
            if success {
                self.audioRestorations.removeValue(forKey: id)
                Store.shared.set(key: "fan_\(id)_audioCoolingInterrupted", value: false)
            } else {
                self.finishAudioWithAutomatic(id)
            }
            self.updateSamplingActivity()
        })
    }

    @objc private func userFanPolicyChanged(_ notification: Notification) {
        guard let id = notification.userInfo?["id"] as? Int else { return }
        if self.audioRestorations.removeValue(forKey: id) != nil {
            Store.shared.set(key: "fan_\(id)_audioCoolingInterrupted", value: false)
        }
        guard self.audioRendering else { return }
        guard self.audioOverrides.removeValue(forKey: id) != nil else { return }
        self.generation = UUID()
        if notification.userInfo?["mode"] as? String != "earlyCooling" {
            self.selections.removeValue(forKey: id)
            self.setPaused(id, false)
            // Keep helper watchdog ownership until the user's next command wins.
            SMCHelper.shared.stopEarlyCooling(id, restoreAutomatic: false)
        }
        Self.audioCoolingIDs.remove(id)
        self.postAudioChanged(id, active: false)
        Store.shared.set(key: "fan_\(id)_audioCoolingInterrupted", value: false)
        self.updateSamplingActivity()
    }

    @objc private func changed(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.changed(notification) }
            return
        }
        guard let id = notification.userInfo?["id"] as? Int,
              let enabled = notification.userInfo?["enabled"] as? Bool else { return }
        self.generation = UUID()
        if !enabled {
            self.selections.removeValue(forKey: id)
            self.setPaused(id, false)
            self.updateSamplingActivity()
            let automatic = notification.userInfo?["mode"] as? String == "automatic"
            SMCHelper.shared.stopEarlyCooling(id, restoreAutomatic: automatic)
            return
        }
        guard let fan = self.sensors().compactMap({ $0 as? Fan }).first(where: { $0.id == id && !$0.isComputed }) else {
            self.fail(id, message: "Cooler is unavailable. Automatic fan control has been requested.")
            return
        }
        if self.selections[id] != nil {
            // Explicitly choosing Cooler during its temporary override makes it
            // permanent without resetting an already-running curve.
            self.updateSamplingActivity()
            return
        }
        self.selections[id] = Selection(fan: fan)
        self.updateSamplingActivity()
        self.lastSample = ProcessInfo.processInfo.systemUptime
        // Acknowledged Auto restoration also removes a previous fixed target.
        self.pause(id, reason: "starting selected curve from fresh readings", revokeFixedRestoration: false)
        self.tick()
    }

    private func postStopped(_ id: Int) {
        self.setPaused(id, false)
        NotificationCenter.default.post(name: Notification.Name("StatsEarlyCoolingStopped"), object: nil, userInfo: ["id": id])
    }

    private func setPaused(_ id: Int, _ paused: Bool) {
        let changed = paused ? Self.pausedCoolingIDs.insert(id).inserted : Self.pausedCoolingIDs.remove(id) != nil
        guard changed else { return }
        NotificationCenter.default.post(name: Notification.Name("StatsEarlyCoolingStatusChanged"), object: nil,
                                        userInfo: ["id": id, "paused": paused])
    }

    // A transient outage releases the hardware lease, not the user's preference.
    // Only the shared two-second timer retries, and a verified Auto restoration
    // must precede any subsequent curve frame.
    private func pause(_ id: Int, reason: String, revokeFixedRestoration: Bool = true) {
        guard var selection = self.selections[id] else { return }
        if !Self.pausedCoolingIDs.contains(id) || selection.pending || selection.overriding {
            selection.generation = UUID()
            selection.pending = false
            selection.restoring = false
            selection.curve = EarlyCoolingCurve()
            selection.overriding = false
            selection.needsAutomatic = true
            selection.lastRestorationAttempt = -.infinity
            self.selections[id] = selection
            self.setPaused(id, true)
            NSLog("Cooler fan %d paused: %@; Apple Automatic requested, selection retained", id, reason)
        }
        // A failed render interval must never replay a lower fixed RPM target.
        if revokeFixedRestoration, self.audioOverrides[id] != nil {
            self.audioOverrides[id]?.fixedSpeed = nil
            if var fan = self.sensors().compactMap({ $0 as? Fan }).first(where: { $0.id == id }) { fan.customMode = .automatic }
        }
        self.restorePausedFan(id)
    }

    private func restorePausedFan(_ id: Int) {
        guard var selection = self.selections[id], selection.needsAutomatic else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if selection.restoring && now - selection.commandStarted > 14 {
            selection.restoring = false
            selection.generation = UUID()
        }
        guard !selection.restoring, now - selection.lastRestorationAttempt >= 2 else {
            self.selections[id] = selection
            return
        }
        selection.restoring = true
        selection.commandStarted = now
        selection.lastRestorationAttempt = now
        let token = selection.generation
        self.selections[id] = selection
        SMCHelper.shared.stopEarlyCooling(id, restoreAutomatic: true, isCurrent: { [weak self] in
            guard let current = self?.selections[id] else { return false }
            return current.generation == token && current.restoring
        }) { [weak self] success in
            guard let self, var current = self.selections[id], current.generation == token else { return }
            current.restoring = false
            current.needsAutomatic = !success
            self.selections[id] = current
        }
    }

    @objc private func fanPolicyChanged(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.fanPolicyChanged(notification) }
            return
        }
        self.updateSamplingActivity()
    }

    @objc private func fanControlChanged(_ notification: Notification) {
        guard notification.userInfo?["state"] as? Bool == false else { return }
        // An explicit disable ends every override, including policies for
        // hidden rows that have no FanView. Losing helper access alone does
        // not send this event and must preserve the user's Cooler choice.
        self.setAudioRendering(false, restoreFixed: false)
        for id in Array(self.audioRestorations.keys) {
            self.finishAudioWithAutomatic(id)
        }
        self.restoreFixedFansToAutomatic()
        for id in Array(self.selections.keys) { self.fail(id) }
        self.updateSamplingActivity()
    }

    private func hasFixedFanPolicy() -> Bool {
        self.sensors().compactMap { $0 as? Fan }.contains { fan in
            !fan.isComputed && self.selections[fan.id] == nil &&
                !Store.shared.bool(key: "fan_\(fan.id)_earlyCooling", defaultValue: false) &&
                !(fan.customMode ?? fan.mode).isAutomatic
        }
    }

    private func updateSamplingActivity() {
        let needsCurveSampling = !self.selections.isEmpty && self.moduleEnabled()
        if !self.suspended && (needsCurveSampling || self.hasFixedFanPolicy()) {
            if self.samplingActivity == nil {
                // Avoid App Nap delaying a selected curve or Manual lid-close
                // monitoring. Fixed hardware policies still need monitoring
                // when only the Sensors display is paused. This option permits
                // actual idle system sleep; it does not keep the Mac awake.
                self.samplingActivity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep,
                    reason: "Maintain fan control and lid-close monitoring")
            }
        } else if let activity = self.samplingActivity {
            self.samplingActivity = nil
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    private func fail(_ id: Int, message: String? = nil) {
        if self.audioOverrides.removeValue(forKey: id) != nil {
            Self.audioCoolingIDs.remove(id)
            self.postAudioChanged(id, active: false)
            if var fan = self.sensors().compactMap({ $0 as? Fan }).first(where: { $0.id == id }) { fan.customMode = .automatic }
            Store.shared.set(key: "fan_\(id)_audioCoolingInterrupted", value: false)
        }
        self.selections.removeValue(forKey: id)
        self.updateSamplingActivity()
        self.generation = UUID()
        Store.shared.set(key: "fan_\(id)_earlyCooling", value: false)
        SMCHelper.shared.stopEarlyCooling(id, restoreAutomatic: true)
        self.postStopped(id)
        if let message {
            let alert = NSAlert()
            alert.messageText = "Cooler stopped"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    func shutdown() {
        self.setAudioRendering(false, restoreFixed: false)
        for id in Array(self.audioRestorations.keys) { self.finishAudioWithAutomatic(id) }
        self.suspended = true
        self.updateSamplingActivity()
        self.generation = UUID()
        self.timer?.invalidate()
        for id in Array(self.selections.keys) {
            self.selections.removeValue(forKey: id)
            self.setPaused(id, false)
            SMCHelper.shared.stopEarlyCooling(id, restoreAutomatic: true)
        }
    }

    @objc private func willSleep() {
        // Manual, Off and Maximum are fixed targets. Sleep always ends that
        // session, including when a lid-close event reaches us before polling.
        self.restoreFixedFansToAutomatic()
        self.suspended = true
        self.updateSamplingActivity()
        self.generation = UUID()
        for id in Array(self.selections.keys) {
            guard var selection = self.selections[id] else { continue }
            selection.generation = UUID()
            selection.pending = false
            selection.overriding = false
            selection.curve = EarlyCoolingCurve()
            selection.needsAutomatic = true
            selection.restoring = false
            selection.lastRestorationAttempt = -.infinity
            self.selections[id] = selection
            self.setPaused(id, true)
            self.restorePausedFan(id)
        }
    }

    @objc private func didWake() {
        self.generation = UUID()
        self.suspended = false
        self.updateSamplingActivity()
        self.lastSample = ProcessInfo.processInfo.systemUptime
        self.tick()
    }

    private func checkLidState() {
        guard let closed = self.lidClosed() else { return }
        let justClosed = closed && self.previousLidClosed != true
        self.previousLidClosed = closed
        if justClosed { self.restoreFixedFansToAutomatic() }
    }

    private func restoreFixedFansToAutomatic() {
        for var fan in self.sensors().compactMap({ $0 as? Fan }).filter({ !$0.isComputed }) {
            guard !Store.shared.bool(key: "fan_\(fan.id)_earlyCooling", defaultValue: false),
                  (self.selections[fan.id] == nil || self.audioOverrides[fan.id] != nil),
                  !(fan.customMode ?? fan.mode).isAutomatic else { continue }
            // Notification delivery is synchronous on the main thread. Every
            // live view cancels queued slider/wake work before the Auto request.
            NotificationCenter.default.post(name: Notification.Name("StatsFixedFanReset"), object: nil,
                                            userInfo: ["id": fan.id])
            fan.customMode = .automatic
            self.audioOverrides[fan.id]?.fixedSpeed = nil
            self.audioRestorations.removeValue(forKey: fan.id)
            // This restoration path also releases Ftst when every physical fan
            // is Auto, and keeps helper-owned retry responsibility on failure.
            SMCHelper.shared.stopEarlyCooling(fan.id, restoreAutomatic: true)
        }
        self.updateSamplingActivity()
    }

    private func tick() {
        self.audioActivityPoll?()
        // This runs even when the panel is hidden and no Cooler fan is selected.
        // Closing the lid alone never suspends Cooler; actual sleep does.
        self.checkLidState()
        if self.audioRendering && (!self.moduleEnabled() || !Store.shared.bool(key: "Sensors_fanControl", defaultValue: true)) {
            self.setAudioRendering(false, restoreFixed: false)
        }
        self.updateSamplingActivity()
        guard !self.suspended, !self.selections.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for id in Array(self.selections.keys) {
            if let selection = self.selections[id], selection.pending && now - selection.commandStarted > 14 {
                self.pause(id, reason: "fan helper reply timed out")
            }
            self.restorePausedFan(id)
        }
        guard self.moduleEnabled(), Store.shared.bool(key: "Sensors_fanControl", defaultValue: true) else {
            for id in Array(self.selections.keys) { self.pause(id, reason: "sensor monitoring is paused") }
            return
        }
        if now - self.lastSample > 8 {
            let active = self.selections.keys.filter { !Self.pausedCoolingIDs.contains($0) }
            if !active.isEmpty {
                self.generation = UUID()
                for id in active { self.pause(id, reason: "fresh temperature readings were delayed") }
            }
        }
        guard !self.sampling else { return }
        let models = self.sensors().filter { $0.type == .temperature && !$0.isComputed }
        let cpuKeys = Set(models.filter { $0.group == .CPU }.map { $0.key })
        let gpuKeys = Set(models.filter { $0.group == .GPU }.map { $0.key })
        if !gpuKeys.isEmpty { self.requiresGPU = true }
        let requiresGPU = self.requiresGPU
        guard !cpuKeys.isEmpty, !requiresGPU || !gpuKeys.isEmpty else {
            for id in Array(self.selections.keys) { self.pause(id, reason: "a required processor sensor group is unavailable") }
            return
        }
        self.sampling = true
        let generation = self.generation
        self.sampleQueue.async { [weak self] in
            guard let self else { return }
            let started = ProcessInfo.processInfo.systemUptime
            let readings = Dictionary(uniqueKeysWithValues: cpuKeys.union(gpuKeys).map { ($0, self.temperatureSMC.getValue($0)) })
            // Optional per-core sensors can disappear while a processor idles.
            // Every present processor group still needs a fresh valid reading;
            // no other group or cached value can stand in for missing coverage.
            let cpu = cpuKeys.compactMap { readings[$0] ?? nil }.filter(EarlyCoolingCurve.validTemperature).max()
            let gpu = gpuKeys.compactMap { readings[$0] ?? nil }.filter(EarlyCoolingCurve.validTemperature).max()
            let valid = ProcessInfo.processInfo.systemUptime - started <= 2 && cpu != nil && (!requiresGPU || gpu != nil)
            let hottest = valid ? [cpu, gpu].compactMap { $0 }.max() : nil
            // A sleep/driver reset can invalidate this private IOKit connection.
            // Re-open it at most once per ten seconds during an essential-group
            // outage; this failed pass still falls back to Auto. Only a later
            // fresh sampling round can resume the curve.
            if (cpu == nil || (requiresGPU && gpu == nil)), started - self.lastTemperatureReconnect >= 10 {
                self.lastTemperatureReconnect = started
                self.temperatureSMC = SMC()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sampling = false
                guard self.generation == generation, !self.suspended, !self.selections.isEmpty else { return }
                guard self.moduleEnabled(), Store.shared.bool(key: "Sensors_fanControl", defaultValue: true) else {
                    for id in Array(self.selections.keys) { self.pause(id, reason: "sensor monitoring is paused") }
                    return
                }
                guard let temperature = hottest, ProcessInfo.processInfo.systemUptime - started <= 3 else {
                    let ids = Array(self.selections.keys)
                    for id in ids { self.pause(id, reason: "fresh processor temperatures are unavailable") }
                    return
                }
                self.lastSample = ProcessInfo.processInfo.systemUptime
                self.apply(temperature)
            }
        }
    }

    private func apply(_ temperature: Double) {
        for id in Array(self.selections.keys) {
            guard var selection = self.selections[id], !selection.pending,
                  !selection.needsAutomatic, !selection.restoring else { continue }
            guard let fan = self.sensors().compactMap({ $0 as? Fan }).first(where: { $0.id == id && !$0.isComputed }),
                  fan.minSpeed.isFinite, fan.maxSpeed.isFinite, fan.minSpeed >= 0,
                  fan.maxSpeed > fan.minSpeed, fan.maxSpeed <= 30000 else {
                self.pause(id, reason: "fan limits are temporarily unavailable")
                continue
            }
            selection.fan = fan
            let target = selection.curve.target(temperature: temperature, minimum: selection.fan.minSpeed,
                                              maximum: selection.fan.maxSpeed, now: ProcessInfo.processInfo.systemUptime)
            guard target != nil || selection.overriding else {
                self.selections[id] = selection
                self.setPaused(id, false)
                continue
            }
            selection.pending = true
            selection.commandStarted = ProcessInfo.processInfo.systemUptime
            selection.overriding = target != nil
            self.selections[id] = selection
            let generation = selection.generation
            let isCurrent: () -> Bool = { [weak self] in
                guard let current = self?.selections[id] else { return false }
                return current.generation == generation && current.pending
            }
            let completion: (Bool) -> Void = { [weak self] success in
                guard let self, var current = self.selections[id], current.generation == generation else { return }
                current.pending = false
                self.selections[id] = current
                if success {
                    self.setPaused(id, false)
                } else {
                    self.pause(id, reason: "fan helper is temporarily unavailable")
                }
            }
            if let target {
                SMCHelper.shared.setEarlyCoolingSpeed(id, speed: target, isCurrent: isCurrent, completion: completion)
            } else {
                SMCHelper.shared.stopEarlyCooling(id, restoreAutomatic: true, isCurrent: isCurrent, completion: completion)
            }
        }
    }
}
#endif
