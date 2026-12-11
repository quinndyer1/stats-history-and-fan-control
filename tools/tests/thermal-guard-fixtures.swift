import Cocoa
import Carbon

var total = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    total += 1
    guard condition() else { fatalError("FAIL: " + message) }
}

func step(_ policy: inout ThermalGuardPolicy, _ level: Int, _ from: Int, _ through: Int) -> ThermalGuardPolicy.Decision {
    var decision = ThermalGuardPolicy.Decision.none
    for time in stride(from: from, through: through, by: 2) {
        let value = policy.evaluate(level: level, now: Double(time), enabled: true)
        if value != .none { decision = value }
    }
    return decision
}

var policy = ThermalGuardPolicy()
check(step(&policy, 2, 0, 20) == .none, "Serious pressure alone does not trigger an invented damage threshold")
check(step(&policy, 3, 22, 30) == .none, "Brief critical pressure waits for continuous dwell")
check(policy.evaluate(level: 2, now: 32, enabled: true) == .none, "A moderate reading interrupts critical dwell")
check(step(&policy, 3, 34, 44) == .trigger, "Continuous OS critical pressure triggers")
check(step(&policy, 3, 46, 100) == .none, "A hot episode is latched")
check(step(&policy, 2, 102, 240) == .none, "Serious pressure does not rearm")
check(step(&policy, 1, 242, 360) == .none, "Cooldown must reach its full duration")
check(policy.evaluate(level: 1, now: 362, enabled: true) == .rearm, "Fair or nominal for 120 seconds rearms")
check(step(&policy, 3, 364, 374) == .trigger, "A later episode can alert")
var gap = ThermalGuardPolicy()
check(step(&gap, 3, 0, 8) == .none, "Gap test starts critical dwell")
check(gap.evaluate(level: 3, now: 60, enabled: true) == .none, "Sleep or process suspension does not count as observed critical dwell")
check(step(&gap, 3, 62, 70) == .trigger, "Fresh continuous observation after suspension can trigger")
var off = ThermalGuardPolicy()
_ = step(&off, 3, 0, 8)
check(off.evaluate(level: 3, now: 10, enabled: false) == .none, "Disabled guard cannot trigger")
check(off.evaluate(level: 3, now: 12, enabled: true) == .none, "Re-enabling starts a fresh dwell")
var reverse = ThermalGuardPolicy()
_ = step(&reverse, 3, 0, 8)
check(reverse.evaluate(level: 3, now: 1, enabled: true) == .none, "Backwards clock resets dwell")
check(reverse.evaluate(level: 3, now: .nan, enabled: true) == .none, "Invalid clocks cannot trigger")

final class FakeAmphetamine: ThermalAmphetamineClient {
    var pid: Int32? = 123
    var access = true
    var queries: [UInt32] = []
    var triggers = false
    var active = true
    var rejectEnd = false
    var rejectDisable = false
    func runningPID() -> Int32? { self.pid }
    func permitted(pid: Int32, ask: Bool) -> Bool { check(!ask, "Critical action never requests TCC interactively"); return self.access }
    func event(_ id: UInt32, pid: Int32) throws -> Bool? {
        check(pid == self.pid, "All events target the existing process")
        self.queries.append(id)
        switch id {
        case AmphetamineThermalStopper.triggersEnabled: return self.triggers
        case AmphetamineThermalStopper.disableTriggers: if !self.rejectDisable { self.triggers = false }; return nil
        case AmphetamineThermalStopper.sessionActive: return self.active
        case AmphetamineThermalStopper.endSession: if !self.rejectEnd { self.active = false }; return nil
        default: fatalError("Unexpected event")
        }
    }
}

let amp = FakeAmphetamine()
let stopper = AmphetamineThermalStopper(client: amp)
amp.pid = nil
check(stopper.stop() == .notRunning && amp.queries.isEmpty, "Absent Amphetamine is never launched")
amp.pid = 123; amp.access = false
check(stopper.stop().needsRetry && amp.queries.isEmpty, "Denied automation never sends an event")
amp.access = true; amp.triggers = true
check(stopper.stop() == .stopped(pausedTriggers: true), "Trigger sessions stop and remain paused")
check(amp.queries == [0x5472456e, 0x44735472, 0x5472456e, 0x63416374, 0x634f6666, 0x63416374], "Documented event IDs execute in safe order")
amp.queries = []; amp.active = false
check(stopper.stop() == .inactive, "Inactive sessions are reported honestly")
check(!amp.queries.contains(AmphetamineThermalStopper.endSession), "Inactive sessions need no end event")
amp.active = true; amp.rejectEnd = true
check(stopper.stop().needsRetry, "A rejected end command is not claimed successful")
amp.triggers = true; amp.rejectDisable = true; amp.queries = []
check(stopper.stop().needsRetry && amp.queries.contains(AmphetamineThermalStopper.endSession), "Unconfirmed trigger pause still attempts the core session release without claiming full success")

check(ThermalGuardConfiguration.validRecipient("test@example.com"), "One ordinary recipient accepted")
check(!ThermalGuardConfiguration.validRecipient("a@example.com\r\nBcc:other@example.com"), "Header injection rejected")
check(!ThermalGuardConfiguration.validRecipient("a@example.com,b@example.com"), "Multiple recipients rejected")
check(!ThermalGuardConfiguration.validRecipient(""), "No baked-in recipient")
check(!ThermalGuardConfiguration.validRecipient("a@.example.com"), "Malformed recipient rejected")
check(!ThermalGuardConfiguration.validRecipient("a\0@example.com"), "Control characters rejected")
let completionGate = ThermalGuardOnce()
check(completionGate.claim() && !completionGate.claim(), "A late Mail launch completion cannot submit twice")

let base = URL(fileURLWithPath: CommandLine.arguments[1])
let spoolURL = base.appendingPathComponent("spool/alerts.json")
let initialDate = Date(timeIntervalSince1970: 1_000_000)
let configuration = ThermalGuardConfiguration(enabled: true, emailEnabled: true, recipient: "test@example.com")
func record(_ id: String, test: Bool = false) -> ThermalGuardMail {
    ThermalGuardMail(id: id, created: initialDate, recipient: "test@example.com", subject: "Test", body: "Body", isTest: test, nextAttempt: initialDate)
}
let spool = ThermalGuardMailSpool(url: spoolURL)
check(spool.append(record("one")), "An alert is durably queued")
check(spool.append(record("one")) && spool.records.count == 1, "Episode IDs deduplicate emails")
check(spool.due(now: initialDate, configuration: configuration)?.id == "one", "Due mail is offered")
spool.update("one") { $0.state = .attempting }
let resumed = ThermalGuardMailSpool(url: spoolURL)
check(resumed.records.first?.state == .uncertain, "Interrupted submission is never automatically duplicated")
check(resumed.due(now: initialDate, configuration: configuration) == nil, "Uncertain mail is not retried")
_ = resumed.append(record("old"))
check(resumed.due(now: initialDate.addingTimeInterval(86401), configuration: configuration) == nil, "Stale email expires")
_ = resumed.append(record("settings"))
var changedRecipient = configuration; changedRecipient.recipient = "new@example.com"
check(resumed.due(now: initialDate, configuration: changedRecipient) == nil, "Changing recipient cancels unsent old alerts")
check(resumed.records.last?.state == .cancelled, "Cancelled alerts remain auditable")
for n in 0..<40 { _ = resumed.append(record("bounded-\(n)")) }
check(resumed.records.count == 32, "Persistent spool is bounded")
let attributes = try FileManager.default.attributesOfItem(atPath: spoolURL.path)
check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "Email spool is owner-readable only")
let corrupt = base.appendingPathComponent("corrupt.json")
try Data("broken".utf8).write(to: corrupt)
let broken = ThermalGuardMailSpool(url: corrupt)
check(!broken.persistenceAvailable && !broken.append(record("fail")), "Corrupt storage prevents untracked mail submissions")

final class FakeEnvironment: ThermalGuardEnvironment {
    var now: TimeInterval = 0
    var date: Date { initialDate.addingTimeInterval(self.now) }
    var level = 3
    var configuration = ThermalGuardConfiguration(enabled: true, emailEnabled: true, recipient: "test@example.com")
    var latched = false
    var statuses: [String] = []
    var notices: [(String, String)] = []
    var mitigationCount = 0
    var sent: [ThermalGuardMail] = []
    var mailResult = ThermalGuardMailResult.accepted
    func context() -> [(String, Double)] { [("CPU", 80), ("invalid", .nan), ("invalid2", 1000)] }
    func status(_ text: String) { self.statuses.append(text) }
    func notify(id: String, body: String) { self.notices.append((id, body)) }
    func mitigate(_ completion: @escaping (ThermalGuardMitigation) -> Void) { self.mitigationCount += 1; completion(.stopped(pausedTriggers: false)) }
    func send(_ mail: ThermalGuardMail, completion: @escaping (ThermalGuardMailResult) -> Void) { self.sent.append(mail); completion(self.mailResult) }
    func preparePermissions(includeMail: Bool, completion: @escaping (String) -> Void) { completion("Prepared") }
}

let environment = FakeEnvironment()
let memorySpool = ThermalGuardMailSpool(url: nil)
let guardController = NativeThermalGuard(environment: environment, spool: memorySpool, monitor: false)
for n in stride(from: 0, through: 10, by: 2) { environment.now = Double(n); guardController.poll() }
check(environment.latched && environment.mitigationCount == 1, "Actual controller persists latch and mitigates after dwell")
check(environment.notices.count == 1, "One notification per episode")
check(environment.sent.count == 1 && memorySpool.records[0].state == .accepted, "Actual controller sends one queued episode email")
check(environment.sent[0].body.contains("CPU: 80.0") && !environment.sent[0].body.contains("invalid"), "Only validated sensor context is included")
check(environment.statuses.last?.contains("Accepted by Mail") == true, "Mail acceptance is not called delivery")
environment.now = 40; guardController.poll()
check(environment.mitigationCount == 2 && environment.sent.count == 1 && environment.notices.count == 1, "Ongoing critical checks do not duplicate alerts")
var callback = ""
environment.mailResult = .uncertain("timeout")
guardController.sendTestEmail { callback = $0 }
check(callback.contains("not be resent") && memorySpool.records.last?.state == .uncertain, "Ambiguous test result is surfaced and never resent")
environment.now = 100; guardController.poll()
check(environment.sent.count == 2, "Uncertain test is not resubmitted")
environment.mailResult = .blocked("no permission")
guardController.sendTestEmail { callback = $0 }
check(callback.contains("Test not sent") && memorySpool.records.last?.state == .cancelled, "Blocked explicit tests do not remain silently queued")
guardController.shutdown(); environment.now = 200; guardController.poll()
check(environment.mitigationCount == 3, "Shutdown stops all future polling actions")

let retryEnv = FakeEnvironment(); retryEnv.mailResult = .blocked("Mail is closed")
let retrySpool = ThermalGuardMailSpool(url: nil)
let retryGuard = NativeThermalGuard(environment: retryEnv, spool: retrySpool, monitor: false)
for n in stride(from: 0, through: 10, by: 2) { retryEnv.now = Double(n); retryGuard.poll() }
check(retrySpool.records[0].state == .queued && retryEnv.sent.count == 1, "Safe pre-submission failure queues a real alert")
retryEnv.now = 39; retryGuard.poll()
check(retryEnv.sent.count == 1, "Backoff prevents rapid mail retries")
retryEnv.now = 40; retryEnv.mailResult = .accepted; retryGuard.poll()
check(retryEnv.sent.count == 2 && retrySpool.records[0].state == .accepted, "Queued alert can retry after pre-submission failure")

let payload = ThermalGuardMail(id: "encoding", created: initialDate, recipient: "test@example.com", subject: "quote\" slash\\ newline\n🚀", body: "end tell\ndo shell script \"bad\"", isTest: true, nextAttempt: initialDate)
let event = ThermalMailSender.messageEvent(payload, pid: 456)
let properties = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))!
check(event.eventClass == 0x636f7265 && event.eventID == 0x6372656c, "Message creation uses standard core/crel")
check(event.paramDescriptor(forKeyword: AEKeyword(keyAEObjectClass))?.typeCodeValue == 0x62636b65, "Only an outgoing message is created")
check(properties.forKeyword(0x7375626a)?.stringValue == payload.subject && properties.forKeyword(0x63746e74)?.stringValue == payload.body, "Quotes, newlines, and Unicode remain descriptor data")
check(properties.forKeyword(0x70766973)?.booleanValue == false, "New message is hidden")

// Build the fake Mail reply independently, without the production record helper.
let expectedMessageRecord = NSAppleEventDescriptor.record()
expectedMessageRecord.setDescriptor(NSAppleEventDescriptor(typeCode: 0x62636b65), forKeyword: AEKeyword(keyAEDesiredClass))
expectedMessageRecord.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
expectedMessageRecord.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formUniqueID)), forKeyword: AEKeyword(keyAEKeyForm))
expectedMessageRecord.setDescriptor(NSAppleEventDescriptor(int32: 6789), forKeyword: AEKeyword(keyAEKeyData))
let newMessage = expectedMessageRecord.coerce(toDescriptorType: DescType(typeObjectSpecifier))!
check(newMessage.forKeyword(AEKeyword(keyAEKeyData))?.int32Value == 6789, "Independent fake Mail reply preserves the unique message ID")
let recipientEvent = ThermalMailSender.recipientEvent(payload, message: newMessage, pid: 456)
let insertion = recipientEvent.paramDescriptor(forKeyword: AEKeyword(keyAEInsertHere))!
let collection = insertion.forKeyword(AEKeyword(keyAEObject))!
check(recipientEvent.paramDescriptor(forKeyword: AEKeyword(keyAEObjectClass))?.typeCodeValue == 0x74726370, "Recipient creation uses to-recipient class trcp")
check(insertion.descriptorType == DescType(typeInsertionLoc) && insertion.forKeyword(AEKeyword(keyAEPosition))?.enumCodeValue == OSType(kAEEnd), "Recipient insertion goes to collection end")
check(collection.descriptorType == DescType(typeObjectSpecifier) && collection.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == 0x74726370, "Only the to-recipient collection is addressed")
check(collection.forKeyword(AEKeyword(keyAEContainer))?.data == newMessage.data, "Recipient container is the exact new message object")
check(collection.forKeyword(AEKeyword(keyAEKeyData))?.descriptorType == DescType(typeAbsoluteOrdinal), "All recipients use an absolute ordinal")
check(collection.forKeyword(AEKeyword(keyAEKeyData))?.enumCodeValue == OSType(kAEAll), "Recipient collection's ordinal value is all")
check(recipientEvent.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.forKeyword(0x72616464)?.stringValue == payload.recipient, "Recipient address is descriptor data")
let sendEvent = ThermalMailSender.sendEvent(message: newMessage, pid: 456)
check(sendEvent.eventClass == 0x656d7367 && sendEvent.eventID == 0x73656e64, "Send uses Mail's documented emsg/send event")
check(sendEvent.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.data == newMessage.data, "Send targets exactly the returned new message")

final class FakeMailEvents: ThermalMailEventClient {
    var events: [NSAppleEventDescriptor] = []
    var timeouts: [TimeInterval] = []
    var failureAt: Int?
    var replyErrorAt: Int?
    var malformedCreate = false
    var accepted = true
    func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        self.events.append(event); self.timeouts.append(timeout)
        if self.failureAt == self.events.count { throw NSError(domain: NSOSStatusErrorDomain, code: -1712) }
        let reply = NSAppleEventDescriptor(eventClass: 0x61657674, eventID: 0x616e7372,
            targetDescriptor: nil, returnID: 0, transactionID: 0)
        if self.replyErrorAt == self.events.count { reply.setParam(NSAppleEventDescriptor(int32: -1708), forKeyword: AEKeyword(keyErrorNumber)) }
        if self.events.count == 1 {
            reply.setParam(self.malformedCreate ? NSAppleEventDescriptor(int32: 0) : newMessage, forKeyword: AEKeyword(keyDirectObject))
        } else if self.events.count == 3 {
            reply.setParam(NSAppleEventDescriptor(boolean: self.accepted), forKeyword: AEKeyword(keyDirectObject))
        }
        return reply
    }
}
let mailClient = FakeMailEvents()
if case .accepted = ThermalMailSender(client: mailClient).submit(payload, pid: 456) { check(true, "All three successful native events report Mail acceptance") }
else { check(false, "Expected successful native submission") }
check(mailClient.events.count == 3 && mailClient.timeouts == [10, 5, 10], "Native commands have independent bounded waits")
let address = NSAppleEventDescriptor(processIdentifier: 456).data
check(mailClient.events.allSatisfy { $0.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))?.data == address }, "Every native command targets the same existing Mail PID")
for failure in 1...3 {
    let client = FakeMailEvents(); client.failureAt = failure
    if case .uncertain = ThermalMailSender(client: client).submit(payload, pid: 456) { check(true, "Timeout after a mutation is uncertain") }
    else { check(false, "Mutation timeout must not be retried") }
    check(client.events.count == failure, "No later commands follow a timeout")
}
let badCreate = FakeMailEvents(); badCreate.malformedCreate = true
if case .uncertain = ThermalMailSender(client: badCreate).submit(payload, pid: 456) { check(badCreate.events.count == 1, "Malformed message reference prevents recipient creation and sending") }
else { check(false, "Malformed reply must be uncertain") }
let replyError = FakeMailEvents(); replyError.replyErrorAt = 2
if case .uncertain = ThermalMailSender(client: replyError).submit(payload, pid: 456) { check(replyError.events.count == 2, "Recipient error prevents sending and automatic fresh-message retries") }
else { check(false, "Reply errors must be uncertain") }
let rejectedSend = FakeMailEvents(); rejectedSend.accepted = false
if case .uncertain = ThermalMailSender(client: rejectedSend).submit(payload, pid: 456) { check(true, "Unconfirmed send is not claimed accepted") }
else { check(false, "Expected uncertain send") }
print("PASS: \(total) thermal guard checks; no live apps, Apple events, notifications, fans, or power settings were touched.")
