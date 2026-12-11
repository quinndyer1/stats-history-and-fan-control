//
// Thermal protection coordinates with Amphetamine through its documented API.
// It does not replace macOS thermal protection or write fan/power settings.
//

#if !STATS_HISTORY_ONLY
import Cocoa
import Carbon
import UserNotifications

internal struct ThermalGuardPolicy {
    enum Decision: Equatable { case none, trigger, rearm }
    private(set) var latched: Bool
    private var criticalSince: TimeInterval?
    private var coolSince: TimeInterval?
    private var lastTime: TimeInterval?
    static let criticalDwell: TimeInterval = 10
    static let coolDwell: TimeInterval = 120

    init(latched: Bool = false) { self.latched = latched }

    mutating func resetDwell() {
        self.criticalSince = nil
        self.coolSince = nil
        self.lastTime = nil
    }

    mutating func evaluate(level: Int, now: TimeInterval, enabled: Bool) -> Decision {
        guard now.isFinite else { self.resetDwell(); return .none }
        if let previous = self.lastTime, now < previous || now - previous > 8 {
            self.resetDwell() // A suspended process is not a continuous observation.
        }
        self.lastTime = now
        guard enabled else { self.criticalSince = nil; self.coolSince = nil; return .none }
        if self.latched {
            self.criticalSince = nil
            if level == 0 || level == 1 {
                if self.coolSince == nil { self.coolSince = now }
                if now - (self.coolSince ?? now) >= Self.coolDwell {
                    self.latched = false
                    self.coolSince = nil
                    return .rearm
                }
            } else { self.coolSince = nil }
            return .none
        }
        self.coolSince = nil
        guard level == 3 else { self.criticalSince = nil; return .none }
        if self.criticalSince == nil { self.criticalSince = now }
        guard now - (self.criticalSince ?? now) >= Self.criticalDwell else { return .none }
        self.latched = true
        self.criticalSince = nil
        return .trigger
    }
}

internal struct ThermalGuardConfiguration {
    var enabled: Bool
    var emailEnabled: Bool
    var recipient: String

    static func validRecipient(_ text: String) -> Bool {
        // One mailbox only; no headers, display names, or multiple recipients.
        guard text.count <= 254, !text.contains(where: { $0.isWhitespace || $0.isNewline }),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !text.contains(where: { ",;<>\"\\".contains($0) }) else { return false }
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") &&
            !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".")
    }
}

internal enum ThermalGuardMitigation: Equatable {
    case notRunning, inactive, stopped(pausedTriggers: Bool), blocked(String)
    var description: String {
        switch self {
        case .notRunning: return "Amphetamine is not running."
        case .inactive: return "Amphetamine has no active keep-awake session."
        case .stopped(let paused):
            return paused ? "Amphetamine's session ended and its triggers were paused. Re-enable triggers when you are ready."
                : "Amphetamine reports that its keep-awake session has ended."
        case .blocked(let reason): return reason
        }
    }
    var needsRetry: Bool { if case .blocked = self { return true }; return false }
}

internal protocol ThermalAmphetamineClient {
    func runningPID() -> Int32?
    func permitted(pid: Int32, ask: Bool) -> Bool
    func event(_ id: UInt32, pid: Int32) throws -> Bool?
}

internal final class AmphetamineThermalStopper {
    // Event class is 'amph'. These IDs come from Amphetamine.sdef.
    static let sessionActive: UInt32 = 0x63416374 // cAct
    static let triggersEnabled: UInt32 = 0x5472456e // TrEn
    static let disableTriggers: UInt32 = 0x44735472 // DsTr
    static let endSession: UInt32 = 0x634f6666 // cOff
    let client: ThermalAmphetamineClient
    init(client: ThermalAmphetamineClient) { self.client = client }

    func stop() -> ThermalGuardMitigation {
        guard let pid = self.client.runningPID() else { return .notRunning }
        guard self.client.permitted(pid: pid, ask: false) else {
            return .blocked("Allow Stats to control Amphetamine in Privacy & Security → Automation. The keep-awake session could not be ended.")
        }
        var paused = false
        do {
            guard let triggers = try self.client.event(Self.triggersEnabled, pid: pid) else {
                throw NSError(domain: "StatsThermalGuard", code: 1)
            }
            if triggers {
                _ = try self.client.event(Self.disableTriggers, pid: pid)
                guard try self.client.event(Self.triggersEnabled, pid: pid) == false else {
                    throw NSError(domain: "StatsThermalGuard", code: 2)
                }
                paused = true
            }
            guard let active = try self.client.event(Self.sessionActive, pid: pid) else {
                throw NSError(domain: "StatsThermalGuard", code: 3)
            }
            if active { _ = try self.client.event(Self.endSession, pid: pid) }
            guard try self.client.event(Self.sessionActive, pid: pid) == false else {
                throw NSError(domain: "StatsThermalGuard", code: 4)
            }
            return active || paused ? .stopped(pausedTriggers: paused) : .inactive
        } catch {
            // A failed trigger/query operation must not prevent the core
            // attempt to release the existing keep-awake session.
            _ = try? self.client.event(Self.endSession, pid: pid)
            if (try? self.client.event(Self.sessionActive, pid: pid)) == false {
                return .blocked("Amphetamine reports that its session ended, but its trigger state could not be confirmed. Check Amphetamine before starting another unattended session.")
            }
            return .blocked(paused
                ? "Amphetamine's triggers were paused, but ending its keep-awake session could not be confirmed. Open Amphetamine to check."
                : "Ending Amphetamine's keep-awake session could not be confirmed. Open Amphetamine to check.")
        }
    }
}

internal enum ThermalGuardMailResult {
    case accepted, blocked(String), uncertain(String)
}

internal final class ThermalGuardOnce {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        self.lock.lock(); defer { self.lock.unlock() }
        guard !self.claimed else { return false }
        self.claimed = true
        return true
    }
}

internal struct ThermalGuardMail: Codable {
    enum State: String, Codable { case queued, attempting, accepted, uncertain, cancelled, expired }
    var id: String
    var created: Date
    var recipient: String
    var subject: String
    var body: String
    var isTest: Bool
    var state: State = .queued
    var attempts = 0
    var nextAttempt: Date
    var detail = "Queued"
}

internal final class ThermalGuardMailSpool {
    private let url: URL?
    private(set) var records: [ThermalGuardMail] = []
    private(set) var persistenceAvailable = true

    init(url: URL?) {
        self.url = url
        guard let url = url else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      (values.fileSize ?? 0) <= 262144 else { throw CocoaError(.fileReadCorruptFile) }
                self.records = Array(try JSONDecoder().decode([ThermalGuardMail].self, from: Data(contentsOf: url)).suffix(32))
                for index in self.records.indices where self.records[index].state == .attempting {
                    self.records[index].state = .uncertain
                    self.records[index].detail = "Mail submission was interrupted. It will not be resent automatically."
                }
                self.save()
            }
        } catch { self.persistenceAvailable = false }
    }

    @discardableResult func append(_ record: ThermalGuardMail) -> Bool {
        guard self.persistenceAvailable else { return false }
        if self.records.contains(where: { $0.id == record.id }) { return true }
        self.records.append(record)
        if self.records.count > 32 { self.records.removeFirst(self.records.count - 32) }
        return self.save()
    }

    func update(_ id: String, _ change: (inout ThermalGuardMail) -> Void) {
        guard let index = self.records.firstIndex(where: { $0.id == id }) else { return }
        change(&self.records[index])
        self.save()
    }

    func due(now: Date, configuration: ThermalGuardConfiguration) -> ThermalGuardMail? {
        var changed = false
        for index in self.records.indices where self.records[index].state == .queued {
            if now.timeIntervalSince(self.records[index].created) > 86400 || self.records[index].attempts >= 10 {
                self.records[index].state = .expired
                self.records[index].detail = "Email expired before it could be submitted."
                changed = true
            } else if !self.records[index].isTest && (!configuration.emailEnabled || self.records[index].recipient != configuration.recipient) {
                self.records[index].state = .cancelled
                self.records[index].detail = "Cancelled after email settings changed."
                changed = true
            }
        }
        if changed { self.save() }
        return self.records.first(where: { $0.state == .queued && $0.nextAttempt <= now })
    }

    @discardableResult private func save() -> Bool {
        guard let url = self.url else { return true }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(self.records)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch { self.persistenceAvailable = false; return false }
    }
}

internal protocol ThermalGuardEnvironment: AnyObject {
    var now: TimeInterval { get }
    var date: Date { get }
    var level: Int { get }
    var configuration: ThermalGuardConfiguration { get }
    var latched: Bool { get set }
    func context() -> [(String, Double)]
    func status(_ text: String)
    func notify(id: String, body: String)
    func mitigate(_ completion: @escaping (ThermalGuardMitigation) -> Void)
    func send(_ mail: ThermalGuardMail, completion: @escaping (ThermalGuardMailResult) -> Void)
    func preparePermissions(includeMail: Bool, completion: @escaping (String) -> Void)
}

internal protocol ThermalMailEventClient {
    func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor
}

internal final class NativeThermalMailEventClient: ThermalMailEventClient {
    func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout)
    }
}

internal final class ThermalMailSender {
    let client: ThermalMailEventClient
    init(client: ThermalMailEventClient) { self.client = client }

    static func event(_ eventClass: UInt32, _ eventID: UInt32, pid: Int32) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: eventClass, eventID: eventID,
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    static func record(_ type: UInt32, fields: [(UInt32, NSAppleEventDescriptor)]) -> NSAppleEventDescriptor {
        let result = NSAppleEventDescriptor.record()
        for (keyword, value) in fields { result.setDescriptor(value, forKeyword: keyword) }
        return result.coerce(toDescriptorType: type)!
    }

    static func messageEvent(_ mail: ThermalGuardMail, pid: Int32) -> NSAppleEventDescriptor {
        let event = Self.event(0x636f7265, 0x6372656c, pid: pid) // core/crel: make
        event.setParam(NSAppleEventDescriptor(typeCode: 0x62636b65), forKeyword: AEKeyword(keyAEObjectClass)) // bcke
        let properties = Self.record(DescType(typeAERecord), fields: [
            (0x7375626a, NSAppleEventDescriptor(string: mail.subject)), // subj
            (0x63746e74, NSAppleEventDescriptor(string: mail.body)), // ctnt
            (0x70766973, NSAppleEventDescriptor(boolean: false)) // pvis
        ])
        event.setParam(properties, forKeyword: AEKeyword(keyAEPropData))
        return event
    }

    static func recipientEvent(_ mail: ThermalGuardMail, message: NSAppleEventDescriptor, pid: Int32) -> NSAppleEventDescriptor {
        let event = Self.event(0x636f7265, 0x6372656c, pid: pid)
        event.setParam(NSAppleEventDescriptor(typeCode: 0x74726370), forKeyword: AEKeyword(keyAEObjectClass)) // trcp
        let all = NSAppleEventDescriptor(descriptorType: DescType(typeAbsoluteOrdinal),
            data: NSAppleEventDescriptor(enumCode: OSType(kAEAll)).data)!
        let recipients = Self.record(DescType(typeObjectSpecifier), fields: [
            (AEKeyword(keyAEDesiredClass), NSAppleEventDescriptor(typeCode: 0x74726370)),
            (AEKeyword(keyAEContainer), message),
            (AEKeyword(keyAEKeyForm), NSAppleEventDescriptor(enumCode: OSType(formAbsolutePosition))),
            (AEKeyword(keyAEKeyData), all)
        ])
        let insertion = Self.record(DescType(typeInsertionLoc), fields: [
            (AEKeyword(keyAEObject), recipients),
            (AEKeyword(keyAEPosition), NSAppleEventDescriptor(enumCode: OSType(kAEEnd)))
        ])
        event.setParam(insertion, forKeyword: AEKeyword(keyAEInsertHere))
        event.setParam(Self.record(DescType(typeAERecord), fields: [
            (0x72616464, NSAppleEventDescriptor(string: mail.recipient)) // radd
        ]), forKeyword: AEKeyword(keyAEPropData))
        return event
    }

    static func sendEvent(message: NSAppleEventDescriptor, pid: Int32) -> NSAppleEventDescriptor {
        let event = Self.event(0x656d7367, 0x73656e64, pid: pid) // emsg/send: one outgoing message
        event.setParam(message, forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    private func reply(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        let reply = try self.client.send(event, timeout: timeout)
        if let error = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)), error.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error.int32Value))
        }
        return reply
    }

    func submit(_ mail: ThermalGuardMail, pid: Int32) -> ThermalGuardMailResult {
        // After the first mutation attempt, ambiguous outcomes are never retried
        // automatically. This avoids duplicate sends and multiplying drafts.
        do {
            let created = try self.reply(Self.messageEvent(mail, pid: pid), timeout: 10)
            guard let message = created.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
                  message.descriptorType == DescType(typeObjectSpecifier),
                  message.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == 0x62636b65 else {
                return .uncertain("Mail did not return the new outgoing message. Check Mail for this alert's draft.")
            }
            _ = try self.reply(Self.recipientEvent(mail, message: message, pid: pid), timeout: 5)
            let sent = try self.reply(Self.sendEvent(message: message, pid: pid), timeout: 10)
            guard let result = sent.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
                  let value = result.coerce(toDescriptorType: DescType(typeBoolean)), value.booleanValue else {
                return .uncertain("Mail did not confirm accepting this alert. Check its outgoing message.")
            }
            return .accepted
        } catch {
            return .uncertain("Mail could not confirm this alert's submission. Check its outgoing message.")
        }
    }
}

internal final class NativeThermalGuard: NSObject {
    static let enabledKey = "Sensors_thermalGuardEnabled"
    static let emailEnabledKey = "Sensors_thermalEmailEnabled"
    static let emailRecipientKey = "Sensors_thermalEmailRecipient"
    static let statusKey = "Sensors_thermalGuardStatus"
    static var statusText: String { UserDefaults.standard.string(forKey: Self.statusKey) ?? "Ready" }
    private let environment: ThermalGuardEnvironment
    private let spool: ThermalGuardMailSpool
    private var policy: ThermalGuardPolicy
    private var timer: Timer?
    private var episodeID: String?
    private var lastMitigation: TimeInterval?
    private var mitigationPending = false
    private var mailPending = false
    private var stopped = false
    private var testCallbacks: [String: (String) -> Void] = [:]

    convenience init(sensors: @escaping () -> [(String, Double)] = { [] }) {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("eu.exelban.Stats/ThermalGuard", isDirectory: true)
        self.init(environment: NativeThermalGuardEnvironment(sensors: sensors),
                  spool: ThermalGuardMailSpool(url: directory?.appendingPathComponent("alerts.json")), monitor: true)
    }

    init(environment: ThermalGuardEnvironment, spool: ThermalGuardMailSpool, monitor: Bool) {
        self.environment = environment
        self.spool = spool
        self.policy = ThermalGuardPolicy(latched: environment.latched)
        super.init()
        if monitor {
            NotificationCenter.default.addObserver(self, selector: #selector(self.poll),
                name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.resetDwell),
                name: NSWorkspace.willSleepNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.resetDwell),
                name: NSWorkspace.didWakeNotification, object: nil)
            self.timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
            RunLoop.main.add(self.timer!, forMode: .common)
            self.poll()
        }
    }

    deinit {
        self.timer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func shutdown() { self.stopped = true; self.timer?.invalidate(); self.timer = nil }
    func settingsDidChange() { self.poll() }
    @objc private func resetDwell() { self.policy.resetDwell() }

    @objc func poll() {
        if !Thread.isMainThread { DispatchQueue.main.async { [weak self] in self?.poll() }; return }
        guard !self.stopped else { return }
        let config = self.environment.configuration
        let decision = self.policy.evaluate(level: self.environment.level, now: self.environment.now, enabled: config.enabled)
        switch decision {
        case .trigger:
            self.environment.latched = true
            self.episodeID = UUID().uuidString
            self.lastMitigation = nil
            self.beginEpisode(config)
        case .rearm:
            self.environment.latched = false
            self.episodeID = nil
            self.lastMitigation = nil
        case .none: break
        }
        // On restart, a persisted hot episode remains latched without another
        // email. Protection still acts if an awake session is started while hot.
        if config.enabled && self.policy.latched && self.environment.level == 3 && !self.mitigationPending &&
            (self.lastMitigation == nil || self.environment.now - self.lastMitigation! >= 30) {
            self.runMitigation()
        }
        self.processMail()
    }

    private func beginEpisode(_ config: ThermalGuardConfiguration) {
        guard let id = self.episodeID else { return }
        self.environment.notify(id: id, body: "macOS reports sustained critical thermal pressure. Stats is checking Amphetamine's keep-awake session. macOS thermal protection remains in control.")
        guard config.emailEnabled else { return }
        guard ThermalGuardConfiguration.validRecipient(config.recipient) else {
            self.environment.status("Thermal email needs a valid recipient address.")
            return
        }
        let context = self.environment.context().filter { $0.1.isFinite && (0...130).contains($0.1) }.prefix(8)
            .map { "\($0.0.prefix(60)): \(String(format: "%.1f", $0.1)) °C" }.joined(separator: "\n")
        let time = ISO8601DateFormatter().string(from: self.environment.date)
        let body = "macOS reported sustained critical thermal pressure at \(time).\n\nStats is attempting to end Amphetamine's keep-awake session and pause its triggers so normal sleep is permitted. Check the Mac before starting another unattended session. This alert does not mean hardware damage occurred. macOS thermal protection remains active.\n\n\(context.isEmpty ? "No fresh temperature context was available." : context)\n\nAlert ID: \(id)"
        let record = ThermalGuardMail(id: id, created: self.environment.date, recipient: config.recipient,
            subject: "Mac thermal alert", body: body, isTest: false, nextAttempt: self.environment.date)
        if !self.spool.append(record) {
            self.environment.status("Thermal alert email could not be saved. Open Stats to check its alert settings.")
        }
    }

    private func runMitigation() {
        self.mitigationPending = true
        self.lastMitigation = self.environment.now
        let id = self.episodeID ?? "persisted-critical-episode"
        self.environment.mitigate { [weak self] result in
            guard let self = self, !self.stopped else { return }
            self.mitigationPending = false
            self.environment.status(result.description)
            // The critical episode already generated one notification. Repeated
            // checks update Settings without producing another banner or sound.
            if self.episodeID == nil && result.needsRetry {
                self.environment.notify(id: id, body: "macOS reports critical thermal pressure. " + result.description)
                self.episodeID = id
            }
        }
    }

    func preparePermissions(includeMail: Bool, completion: @escaping (String) -> Void) {
        self.environment.preparePermissions(includeMail: includeMail, completion: completion)
    }

    func sendTestEmail(completion: @escaping (String) -> Void) {
        guard Thread.isMainThread, !self.stopped else { completion("Open Stats to test the thermal alert email."); return }
        let recipient = self.environment.configuration.recipient
        guard ThermalGuardConfiguration.validRecipient(recipient) else { completion("Enter one valid email address first."); return }
        guard self.testCallbacks.isEmpty else { completion("An email test is already in progress."); return }
        let id = UUID().uuidString
        let record = ThermalGuardMail(id: id, created: self.environment.date, recipient: recipient,
            subject: "Stats thermal alert test", body: "This is a test of Stats's Mac thermal alert email. No critical temperature was detected by this test.\n\nTest ID: \(id)",
            isTest: true, nextAttempt: self.environment.date)
        guard self.spool.append(record) else { completion("The test could not be saved. Check Stats's alert storage."); return }
        self.testCallbacks[id] = completion
        self.processMail()
    }

    private func processMail() {
        guard !self.mailPending, let mail = self.spool.due(now: self.environment.date, configuration: self.environment.configuration) else { return }
        self.spool.update(mail.id) { $0.state = .attempting; $0.attempts += 1 }
        guard self.spool.persistenceAvailable else {
            self.testCallbacks.removeValue(forKey: mail.id)?("The email could not be saved and was not sent.")
            return
        }
        self.mailPending = true
        self.environment.send(mail) { [weak self] result in
            guard let self = self else { return }
            self.mailPending = false
            let message: String
            switch result {
            case .accepted:
                message = "Accepted by Mail. Check your phone's inbox; delivery may be delayed."
                self.spool.update(mail.id) { $0.state = .accepted; $0.detail = message }
            case .blocked(let reason):
                message = (mail.isTest ? "Test not sent: " : "Email queued: ") + reason
                self.spool.update(mail.id) {
                    // Explicit tests stop after one attempt. A real alert can
                    // retry safe pre-submission failures with bounded backoff.
                    $0.state = mail.isTest ? .cancelled : .queued
                    $0.detail = message
                    $0.nextAttempt = self.environment.date.addingTimeInterval(min(900, 30 * pow(2, Double($0.attempts - 1))))
                }
            case .uncertain(let reason):
                message = "Email submission could not be confirmed. " + reason + " It will not be resent automatically."
                self.spool.update(mail.id) { $0.state = .uncertain; $0.detail = message }
            }
            self.environment.status(message)
            self.testCallbacks.removeValue(forKey: mail.id)?(message)
        }
    }
}

internal final class NativeThermalAmphetamineClient: ThermalAmphetamineClient {
    func runningPID() -> Int32? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.if.Amphetamine")
            .filter { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == "/Applications/Amphetamine.app" }
        return apps.count == 1 ? apps[0].processIdentifier : nil
    }

    func permitted(pid: Int32, ask: Bool) -> Bool {
        NativeThermalGuardEnvironment.permission(NSAppleEventDescriptor(processIdentifier: pid), ask: ask) == noErr
    }

    func event(_ id: UInt32, pid: Int32) throws -> Bool? {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let event = NSAppleEventDescriptor(eventClass: 0x616d7068, eventID: id, targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 5)
        if let error = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)), error.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error.int32Value))
        }
        guard let value = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              let boolean = value.coerce(toDescriptorType: DescType(typeBoolean)) else { return nil }
        return boolean.booleanValue
    }
}

internal final class NativeThermalGuardEnvironment: ThermalGuardEnvironment {
    private let sensors: () -> [(String, Double)]
    private let mitigationQueue = DispatchQueue(label: "eu.exelban.Stats.thermalGuard.amphetamine", qos: .userInitiated)
    private let mailQueue = DispatchQueue(label: "eu.exelban.Stats.thermalGuard.email", qos: .utility)
    private let defaults = UserDefaults.standard
    init(sensors: @escaping () -> [(String, Double)]) { self.sensors = sensors }
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var date: Date { Date() }
    var level: Int { ProcessInfo.processInfo.thermalState.rawValue }
    var configuration: ThermalGuardConfiguration {
        ThermalGuardConfiguration(enabled: self.defaults.object(forKey: NativeThermalGuard.enabledKey) as? Bool ?? true,
            emailEnabled: self.defaults.bool(forKey: NativeThermalGuard.emailEnabledKey),
            recipient: self.defaults.string(forKey: NativeThermalGuard.emailRecipientKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }
    var latched: Bool {
        get { self.defaults.bool(forKey: "Sensors_thermalGuardEpisodeLatched") }
        set { self.defaults.set(newValue, forKey: "Sensors_thermalGuardEpisodeLatched") }
    }
    func context() -> [(String, Double)] { self.sensors() }
    func status(_ text: String) {
        self.defaults.set(text, forKey: NativeThermalGuard.statusKey)
        NotificationCenter.default.post(name: Notification.Name("StatsThermalGuardStatusChanged"), object: nil,
            userInfo: ["status": text])
    }
    func notify(id: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "Mac thermal alert"
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "StatsThermalGuard-" + id, content: content, trigger: nil))
        }
    }
    func mitigate(_ completion: @escaping (ThermalGuardMitigation) -> Void) {
        self.mitigationQueue.async {
            let result = AmphetamineThermalStopper(client: NativeThermalAmphetamineClient()).stop()
            DispatchQueue.main.async { completion(result) }
        }
    }
    static func permission(_ target: NSAppleEventDescriptor, ask: Bool) -> OSStatus {
        guard let descriptor = target.aeDesc else { return OSStatus(errAEEventNotPermitted) }
        return AEDeterminePermissionToAutomateTarget(descriptor, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
    }
    func preparePermissions(includeMail: Bool, completion: @escaping (String) -> Void) {
        // Only call from a deliberate Settings action, never from heat polling.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { notificationsAllowed, _ in
            self.mitigationQueue.async {
                let amp = Self.permission(NSAppleEventDescriptor(bundleIdentifier: "com.if.Amphetamine"), ask: true)
                let mail = includeMail ? Self.permission(NSAppleEventDescriptor(bundleIdentifier: "com.apple.mail"), ask: true) : noErr
                var message = amp == noErr && mail == noErr ? "Automation access is ready. Send a test email to check phone delivery."
                    : "Automation access is incomplete. Open Amphetamine and Mail, then allow Stats in Privacy & Security → Automation and try again."
                if !notificationsAllowed { message += " Mac notifications are disabled in System Settings." }
                DispatchQueue.main.async { completion(message) }
            }
        }
    }
    func send(_ mail: ThermalGuardMail, completion: @escaping (ThermalGuardMailResult) -> Void) {
        self.mailQueue.async {
            if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").contains(where: { !$0.isTerminated }) {
                self.submitToRunningMail(mail, completion: completion)
            } else {
                let once = ThermalGuardOnce()
                self.mailQueue.asyncAfter(deadline: .now() + 15) {
                    guard once.claim() else { return }
                    DispatchQueue.main.async { completion(.blocked("Mail could not be opened in time. Open Mail to retry.")) }
                }
                DispatchQueue.main.async {
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") else {
                        guard once.claim() else { return }
                        completion(.blocked("Mail could not be found. Configure Mail before using email alerts."))
                        return
                    }
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    configuration.hides = true
                    configuration.addsToRecentItems = false
                    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { application, error in
                        guard once.claim() else { return }
                        guard application != nil && error == nil else {
                            DispatchQueue.main.async { completion(.blocked("Mail could not be opened. Open Mail to retry.")) }
                            return
                        }
                        self.mailQueue.async { self.submitToRunningMail(mail, completion: completion) }
                    }
                }
            }
        }
    }

    private func submitToRunningMail(_ mail: ThermalGuardMail, completion: @escaping (ThermalGuardMailResult) -> Void) {
        let canonical = URL(fileURLWithPath: "/System/Applications/Mail.app").resolvingSymlinksInPath()
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").filter {
            !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath() == canonical
        }
        guard apps.count == 1 else {
            DispatchQueue.main.async { completion(.blocked("The installed Mail app is not running. Open Mail to retry.")) }
            return
        }
        let pid = apps[0].processIdentifier
        guard Self.permission(NSAppleEventDescriptor(processIdentifier: pid), ask: false) == noErr else {
            DispatchQueue.main.async { completion(.blocked("Allow Stats to control Mail in Privacy & Security → Automation.")) }
            return
        }
        let outcome = ThermalMailSender(client: NativeThermalMailEventClient()).submit(mail, pid: pid)
        DispatchQueue.main.async { completion(outcome) }
    }
}
#endif
