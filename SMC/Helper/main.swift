//
//  main.swift
//  Helper
//
//  Created by Serhiy Mytrovtsiy on 17/11/2022
//  Using Swift 5.0
//  Running on macOS 13.0
//
//  Copyright © 2022 Serhiy Mytrovtsiy. All rights reserved.
//

import Foundation
import Security
import Darwin

let helper = Helper()
helper.run()

#if STATS_LOCAL_ADMIN_HELPER
internal enum LocalAdminSMCToolPolicy {
    static let toolPath = "/Library/PrivilegedHelperTools/eu.exelban.Stats.SMC.Tool"
    static let requestedPath = "/Applications/Stats.app/Contents/Resources/smc"

    static func acceptsAttributes(_ attributes: [FileAttributeKey: Any], directory: Bool) -> Bool {
        guard let owner = attributes[.ownerAccountID] as? NSNumber,
              let mode = attributes[.posixPermissions] as? NSNumber,
              let type = attributes[.type] as? FileAttributeType else { return false }
        return owner.uint32Value == 0 && mode.uint32Value & 0o022 == 0 &&
            type == (directory ? .typeDirectory : .typeRegular)
    }

    static func permitsRequestedPath(_ path: String) -> Bool {
        return path == self.requestedPath
    }

    static func protectedToolIsRootControlled() -> Bool {
        let manager = FileManager.default
        for path in ["/", "/Library", "/Library/PrivilegedHelperTools", self.toolPath] {
            guard let attributes = try? manager.attributesOfItem(atPath: path),
                  self.acceptsAttributes(attributes, directory: path != self.toolPath) else { return false }
        }
        return manager.isExecutableFile(atPath: self.toolPath)
    }
}
#endif

// The helper owns the deadline, independently of the app's connection and timers.
// A failed restore remains pending; the helper must not exit while it is pending.
internal struct EarlyCoolingLeaseState {
    static let duration: TimeInterval = 15
    private struct Lease {
        let deadline: TimeInterval
        var restoring: Bool
    }
    private var leases = [Int: Lease]()

    var hasLeases: Bool { !self.leases.isEmpty }
    var fanIDs: [Int] { self.leases.keys.sorted() }

    mutating func recordSuccessfulWrite(id: Int, now: TimeInterval) {
        self.leases[id] = Lease(deadline: now + Self.duration, restoring: false)
    }

    mutating func requireRestoration(id: Int) {
        self.leases[id] = Lease(deadline: 0, restoring: true)
    }

    mutating func relinquish(id: Int) {
        self.leases.removeValue(forKey: id)
    }

    func needsRestoration(id: Int, now: TimeInterval) -> Bool {
        guard let lease = self.leases[id] else { return false }
        return lease.restoring || !now.isFinite || now >= lease.deadline
    }

    func restorationIDs(now: TimeInterval) -> [Int] {
        self.fanIDs.filter { self.needsRestoration(id: $0, now: now) }
    }
}

internal enum EarlyCoolingLeaseClock {
    // mach_continuous_time advances through sleep and does not follow wall-clock edits.
    static func now() -> TimeInterval {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom) / 1_000_000_000
    }
}

internal enum EarlyCoolingPhysicalFanState {
    case allAutomatic, someManual, unavailable

    static func read(_ output: String) -> EarlyCoolingPhysicalFanState {
        let lines = output.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let prefix = "Number of fans: "
        guard let first = lines.first, first.hasPrefix(prefix),
              let count = Double(first.dropFirst(prefix.count)), count.isFinite,
              count >= 1, count <= 10, count.rounded(.towardZero) == count else { return .unavailable }
        let expected = Set(0..<Int(count))
        var headings = Set<Int>()
        var modes = [Int: String]()
        var current: Int?
        for line in lines.dropFirst() {
            if line.hasPrefix("Mode: ") {
                guard let id = current, modes[id] == nil else { return .unavailable }
                let mode = String(line.dropFirst("Mode: ".count))
                guard ["automatic", "auto3", "forced"].contains(mode) else { return .unavailable }
                modes[id] = mode
            } else if let separator = line.firstIndex(of: ":"), let id = Int(line[..<separator]) {
                guard expected.contains(id), !headings.contains(id) else { return .unavailable }
                headings.insert(id)
                current = id
            }
        }
        guard headings == expected, Set(modes.keys) == expected else { return .unavailable }
        return modes.values.allSatisfy { $0 == "automatic" || $0 == "auto3" } ? .allAutomatic : .someManual
    }
}

final class HelperConnectionState {
    private let lock = NSLock()
    private var connections = [NSXPCConnection]()
    private var hadConnection = false
    private var stopping = false
    
    func accept(_ connection: NSXPCConnection) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.stopping else { return false }
        self.connections.append(connection)
        self.hadConnection = true
        return true
    }
    
    func remove(_ connection: NSXPCConnection) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.connections.removeAll { $0 === connection }
    }
    
    func beginShutdownIfIdle() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.hadConnection && self.connections.isEmpty else { return false }
        self.stopping = true
        return true
    }
}

class Helper: NSObject, NSXPCListenerDelegate, HelperProtocol {
    private let listener: NSXPCListener
    private let smcQueue = DispatchQueue(label: "eu.exelban.Stats.SMC.Helper.smcQueue")
    
    private let connectionState = HelperConnectionState()
    private var shouldQuitCheckInterval = 1.0
    
    private var smc: String? = nil
    private var earlyCooling = EarlyCoolingLeaseState()
    private var earlyCoolingGlobalResetPending = false
    private var earlyCoolingTimer: DispatchSourceTimer?
    
    override init() {
        self.listener = NSXPCListener(machServiceName: "eu.exelban.Stats.SMC.Helper")
        super.init()
        self.listener.delegate = self
        let timer = DispatchSource.makeTimerSource(queue: self.smcQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.restoreExpiredEarlyCoolingLeases()
        }
        self.earlyCoolingTimer = timer
        timer.resume()
    }
    
    public func run() {
        let args = CommandLine.arguments.dropFirst()
        if !args.isEmpty && args.first == "uninstall" {
            NSLog("detected uninstall command")
            if let val = args.last, let pid: pid_t = Int32(val) {
                while kill(pid, 0) == 0 {
                    usleep(50000)
                }
            }
            self.uninstallHelper()
            exit(0)
        }
        
        self.listener.resume()
        while !self.beginShutdownIfIdle() {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: self.shouldQuitCheckInterval))
        }
        self.listener.invalidate()
    }

    private func beginShutdownIfIdle() -> Bool {
        self.smcQueue.sync {
            !self.earlyCooling.hasLeases && !self.earlyCoolingGlobalResetPending && self.connectionState.beginShutdownIfIdle()
        }
    }
    
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        do {
            guard let token = CodesignCheck.auditToken(for: newConnection) else {
                NSLog("unable to read audit token, dropping")
                return false
            }
            let isValid = try CodesignCheck.codeSigningMatches(auditToken: token)
            if !isValid {
                NSLog("invalid connection, dropping")
                return false
            }
        } catch {
            NSLog("error checking code signing: \(error)")
            return false
        }
        
        newConnection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        newConnection.exportedObject = self
        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            guard let connection = newConnection else { return }
            self?.connectionState.remove(connection)
        }
        
        guard self.connectionState.accept(newConnection) else { return false }
        newConnection.resume()
        
        return true
    }
    
    private func uninstallHelper() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.qualityOfService = QualityOfService.userInitiated
        process.arguments = ["unload", "/Library/LaunchDaemons/eu.exelban.Stats.SMC.Helper.plist"]
        do {
            try process.run()
            process.waitUntilExit()
            
            if process.terminationStatus != .zero {
                NSLog("termination code: \(process.terminationStatus)")
            }
            NSLog("unloaded from launchctl")
        } catch let err {
            NSLog("launchctl unload: \(err)")
        }
        
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: "/Library/LaunchDaemons/eu.exelban.Stats.SMC.Helper.plist"))
        } catch let err {
            NSLog("plist deletion: \(err)")
        }
        NSLog("property list deleted")
        
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: "/Library/PrivilegedHelperTools/eu.exelban.Stats.SMC.Helper"))
        } catch let err {
            NSLog("helper deletion: \(err)")
        }
        NSLog("smc helper deleted")
        #if STATS_LOCAL_ADMIN_HELPER
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: LocalAdminSMCToolPolicy.toolPath))
        } catch let err {
            NSLog("protected smc tool deletion: \(err)")
        }
        #endif
    }
}

extension Helper {
    func version(completion: (String) -> Void) {
        completion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
    }
    func setSMCPath(_ path: String) {
        self.smcQueue.sync {
        #if STATS_LOCAL_ADMIN_HELPER
        guard LocalAdminSMCToolPolicy.permitsRequestedPath(path),
              LocalAdminSMCToolPolicy.protectedToolIsRootControlled() else {
            NSLog("rejected local smc request: expected the protected administrator-installed tool")
            self.smc = nil
            return
        }
        let path = LocalAdminSMCToolPolicy.toolPath
        #endif
        var isDirectory: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              fm.isExecutableFile(atPath: path),
              (try? fm.destinationOfSymbolicLink(atPath: path)) == nil else {
            NSLog("rejected smc path: \(path)")
            self.smc = nil
            return
        }
        guard CodesignCheck.matchesSelf(path: path) else {
            NSLog("rejected smc path (signature mismatch): \(path)")
            self.smc = nil
            return
        }
        self.smc = path
        }
    }
    
    func setFanMode(id: Int, mode: Int, completion: (String?) -> Void) {
        if mode == 0 || mode == 3 {
            // Manual-to-Automatic also needs a tracked retry on failure and
            // the physical mode check, even if the popup has hidden rows.
            self.stopEarlyCooling(id: id, restoreAutomatic: true, completion: completion)
            return
        }
        guard (0...9).contains(id), mode == 1 else {
            completion(nil)
            return
        }
        self.smcQueue.sync {
            let wasLeased = self.earlyCooling.fanIDs.contains(id)
            self.earlyCooling.relinquish(id: id)
            let result = self.callSMC(["fan", "\(id)", "-m", "\(mode)"])
            
            if let error = result.error, !error.isEmpty {
                if wasLeased {
                    self.earlyCooling.requireRestoration(id: id)
                    self.restoreExpiredEarlyCoolingLeases()
                }
                NSLog("error set fan mode: \(error)")
                completion(nil)
                return
            }

            completion(result.output)
        }
    }
    
    func setFanSpeed(id: Int, value: Int, completion: (String?) -> Void) {
        self.smcQueue.sync {
            let wasLeased = self.earlyCooling.fanIDs.contains(id)
            self.earlyCooling.relinquish(id: id)
            let result = self.callSMC(["fan", "\(id)", "-v", "\(value)"])
            
            if let error = result.error, !error.isEmpty {
                if wasLeased {
                    self.earlyCooling.requireRestoration(id: id)
                    self.restoreExpiredEarlyCoolingLeases()
                }
                NSLog("error set fan speed: \(error)")
                completion(nil)
                return
            }
            
            completion(result.output)
        }
    }

    func setEarlyCoolingSpeed(id: Int, value: Int, completion: (String?) -> Void) {
        let frameReceived = EarlyCoolingLeaseClock.now()
        self.smcQueue.sync {
            guard (0...9).contains(id), (1...16383).contains(value) else {
                completion(nil)
                return
            }
            // An expired lease must return to Auto before a later frame can acquire it.
            self.restoreExpiredEarlyCoolingLeases()
            guard !self.earlyCoolingGlobalResetPending,
                  EarlyCoolingLeaseClock.now() - frameReceived < EarlyCoolingLeaseState.duration,
                  !self.earlyCooling.needsRestoration(id: id, now: EarlyCoolingLeaseClock.now()) else {
                completion(nil)
                return
            }
            // A command can partially enable forced mode before reporting failure.
            self.earlyCooling.requireRestoration(id: id)
            let result = self.callSMC(["fan", "\(id)", "-v", "\(value)", "-m", "1"], timeout: 8)
            guard result.error?.isEmpty != false, result.output != nil,
                  EarlyCoolingLeaseClock.now() - frameReceived < EarlyCoolingLeaseState.duration else {
                self.restoreExpiredEarlyCoolingLeases()
                completion(nil)
                return
            }
            // Renew from receipt of the valid frame, not the end of a slow SMC write.
            self.earlyCooling.recordSuccessfulWrite(id: id, now: frameReceived)
            completion(result.output)
        }
    }

    func stopEarlyCooling(id: Int, restoreAutomatic: Bool, completion: (String?) -> Void) {
        self.smcQueue.sync {
            guard (0...9).contains(id) else {
                completion(nil)
                return
            }
            guard restoreAutomatic else {
                // Keep the old deadline until the following Manual command succeeds.
                // If the app stops between the two requests, the watchdog still owns it.
                completion("")
                return
            }
            self.earlyCooling.relinquish(id: id)
            self.earlyCooling.requireRestoration(id: id)
            self.restoreExpiredEarlyCoolingLeases()
            completion(self.earlyCooling.fanIDs.contains(id) || self.earlyCoolingGlobalResetPending ? nil : "")
        }
    }

    private func restoreExpiredEarlyCoolingLeases() {
        let hadLeases = self.earlyCooling.hasLeases
        for id in self.earlyCooling.restorationIDs(now: EarlyCoolingLeaseClock.now()) {
            let result = self.callSMC(["fan", "\(id)", "-m", "0"], timeout: 5)
            if result.error?.isEmpty != false && result.output != nil {
                self.earlyCooling.relinquish(id: id)
            } else {
                self.earlyCooling.requireRestoration(id: id)
                NSLog("early cooling: Auto restore pending for fan \(id): \(result.error ?? "no reply")")
            }
        }
        #if arch(arm64)
        if hadLeases && !self.earlyCooling.hasLeases { self.earlyCoolingGlobalResetPending = true }
        guard !self.earlyCooling.hasLeases, self.earlyCoolingGlobalResetPending else { return }
        // Ftst is global. Only release it after checking every physical fan, including
        // fans hidden in the popup. A different fan may intentionally remain Manual.
        let fans = self.callSMC(["fans"], timeout: 5)
        guard fans.error?.isEmpty != false, let output = fans.output else { return }
        switch EarlyCoolingPhysicalFanState.read(output) {
        case .unavailable:
            return
        case .someManual:
            self.earlyCoolingGlobalResetPending = false
        case .allAutomatic:
            let reset = self.callSMC(["reset"], timeout: 5)
            if reset.error?.isEmpty != false && reset.output != nil {
                self.earlyCoolingGlobalResetPending = false
            }
        }
        #endif
    }
    
    func resetFanControl(completion: (String?) -> Void) {
        self.smcQueue.sync {
            // A popup's snapshot can be incomplete or out of date. Never
            // revoke another fan's lease to satisfy a global reset request.
            guard !self.earlyCooling.hasLeases else {
                completion(nil)
                return
            }
            #if arch(arm64)
            // Use the watchdog's physical inventory check. An unreadable
            // mode or failed reset remains pending for the next timer tick.
            self.earlyCoolingGlobalResetPending = true
            self.restoreExpiredEarlyCoolingLeases()
            #endif
            completion(self.earlyCoolingGlobalResetPending ? nil : "")
        }
    }
    
    public func callSMC(_ arguments: [String], timeout: TimeInterval? = 8) -> (output: String?, error: String?) {
        guard let smc = self.smc else {
            return (nil, "missing smc tool")
        }
        #if STATS_LOCAL_ADMIN_HELPER
        guard smc == LocalAdminSMCToolPolicy.toolPath,
              LocalAdminSMCToolPolicy.protectedToolIsRootControlled() else {
            return (nil, "local smc tool is not at the protected administrator-installed path")
        }
        #endif
        guard CodesignCheck.matchesSelf(path: smc) else {
            return (nil, "smc tool failed signature validation")
        }
        
        let task = Process()
        task.executableURL = URL(fileURLWithPath: smc)
        task.arguments = arguments
        
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        
        defer {
            outputPipe.fileHandleForReading.closeFile()
            errorPipe.fileHandleForReading.closeFile()
        }
        
        task.standardOutput = outputPipe
        task.standardError = errorPipe
        
        do {
            try task.run()
        } catch let err {
            return (nil, "runSMC: \(err.localizedDescription)")
        }

        // Every SMC child is bounded: another fan's Manual command must not block recovery.
        let deadlineLock = NSLock()
        var completed = false
        var timedOut = false
        var deadlineWork: DispatchWorkItem?
        if let timeout = timeout {
            let work = DispatchWorkItem {
                deadlineLock.lock()
                guard !completed else { deadlineLock.unlock(); return }
                timedOut = true
                if task.isRunning { task.terminate() }
                deadlineLock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    deadlineLock.lock()
                    if !completed && task.isRunning { kill(task.processIdentifier, SIGKILL) }
                    deadlineLock.unlock()
                }
            }
            deadlineWork = work
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: work)
        }
        
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        deadlineLock.lock()
        completed = true
        let exceededDeadline = timedOut
        deadlineLock.unlock()
        deadlineWork?.cancel()
        let output = String(data: outputData, encoding: .utf8)
        let error = String(data: errorData, encoding: .utf8)

        if exceededDeadline { return (nil, "smc operation timed out") }
        
        guard task.terminationReason == .exit, task.terminationStatus == EXIT_SUCCESS else {
            let details = [error, output].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            return (nil, "smc exited with status \(task.terminationStatus): \(details)")
        }
        return (output, error)
    }
    
    private func restoreEarlyCoolingBeforeUninstall() -> Bool {
        self.smcQueue.sync {
            for id in self.earlyCooling.fanIDs { self.earlyCooling.requireRestoration(id: id) }
            self.restoreExpiredEarlyCoolingLeases()
            return !self.earlyCooling.hasLeases && !self.earlyCoolingGlobalResetPending
        }
    }

    func uninstall() {
        guard self.restoreEarlyCoolingBeforeUninstall() else {
            NSLog("early cooling: refusing uninstall while an Auto restore is pending")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/eu.exelban.Stats.SMC.Helper")
        process.qualityOfService = QualityOfService.userInitiated
        process.arguments = ["uninstall", String(getpid())]
        do {
            try process.run()
        } catch let err {
            NSLog("uninstall: \(err)")
        }
        exit(0)
    }
}

// https://github.com/duanefields/VirtualKVM/blob/master/VirtualKVM/CodesignCheck.swift
enum CodesignCheckError: Error {
    case message(String)
}

struct CodesignCheck {
    public static func auditToken(for connection: NSXPCConnection) -> audit_token_t? {
        let raw = connection.value(forKey: "auditToken")
        var token = audit_token_t()
        if let value = raw as? NSValue {
            withUnsafeMutableBytes(of: &token) { value.getValue($0.baseAddress!, size: $0.count) }
            return token
        }
        if let data = raw as? Data, data.count == MemoryLayout<audit_token_t>.size {
            _ = withUnsafeMutableBytes(of: &token) { data.copyBytes(to: $0) }
            return token
        }
        return nil
    }
    
    public static func codeSigningMatches(auditToken token: audit_token_t) throws -> Bool {
        let selfCerts = try self.codeSigningCertificatesForSelf()
        guard !selfCerts.isEmpty else { return false }
        let clientCerts = try self.codeSigningCertificates(forAuditToken: token)
        return selfCerts == clientCerts
    }
    
    public static func matchesSelf(path: String) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        do {
            let selfCerts = try self.codeSigningCertificatesForSelf()
            let fileCerts = try self.codeSigningCertificates(forStaticCode: code)
            return !selfCerts.isEmpty && selfCerts == fileCerts
        } catch {
            return false
        }
    }
    
    private static func codeSigningCertificatesForSelf() throws -> [SecCertificate] {
        guard let secStaticCode = try secStaticCodeSelf() else { return [] }
        return try codeSigningCertificates(forStaticCode: secStaticCode)
    }
    
    private static func codeSigningCertificates(forAuditToken token: audit_token_t) throws -> [SecCertificate] {
        guard let secStaticCode = try secStaticCode(forAuditToken: token) else { return [] }
        return try codeSigningCertificates(forStaticCode: secStaticCode)
    }
    
    private static func executeSecFunction(_ secFunction: () -> (OSStatus) ) throws {
        let osStatus = secFunction()
        guard osStatus == errSecSuccess else {
            throw CodesignCheckError.message(String(describing: SecCopyErrorMessageString(osStatus, nil)))
        }
    }
    
    private static func secStaticCodeSelf() throws -> SecStaticCode? {
        var secCodeSelf: SecCode?
        try executeSecFunction { SecCodeCopySelf(SecCSFlags(rawValue: 0), &secCodeSelf) }
        guard let secCode = secCodeSelf else {
            throw CodesignCheckError.message("SecCode returned empty from SecCodeCopySelf")
        }
        return try secStaticCode(forSecCode: secCode)
    }
    
    private static func secStaticCode(forAuditToken token: audit_token_t) throws -> SecStaticCode? {
        let tokenData = withUnsafeBytes(of: token) { Data($0) } as CFData
        var secCodeToken: SecCode?
        try executeSecFunction { SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &secCodeToken) }
        guard let secCode = secCodeToken else {
            throw CodesignCheckError.message("SecCode returned empty from SecCodeCopyGuestWithAttributes")
        }
        return try secStaticCode(forSecCode: secCode)
    }
    
    private static func secStaticCode(forSecCode secCode: SecCode) throws -> SecStaticCode? {
        var secStaticCodeCopy: SecStaticCode?
        try executeSecFunction { SecCodeCopyStaticCode(secCode, [], &secStaticCodeCopy) }
        guard let secStaticCode = secStaticCodeCopy else {
            throw CodesignCheckError.message("SecStaticCode returned empty from SecCodeCopyStaticCode")
        }
        return secStaticCode
    }
    
    private static func isValid(secStaticCode: SecStaticCode) throws {
        try executeSecFunction { SecStaticCodeCheckValidity(secStaticCode, SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSCheckNestedCode), nil) }
    }
    
    private static func secCodeInfo(forStaticCode secStaticCode: SecStaticCode) throws -> [String: Any]? {
        try isValid(secStaticCode: secStaticCode)
        var secCodeInfoCFDict: CFDictionary?
        try executeSecFunction { SecCodeCopySigningInformation(secStaticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &secCodeInfoCFDict) }
        guard let secCodeInfo = secCodeInfoCFDict as? [String: Any] else {
            throw CodesignCheckError.message("CFDictionary returned empty from SecCodeCopySigningInformation")
        }
        return secCodeInfo
    }
    
    private static func codeSigningCertificates(forStaticCode secStaticCode: SecStaticCode) throws -> [SecCertificate] {
        guard
            let secCodeInfo = try secCodeInfo(forStaticCode: secStaticCode),
            let secCertificates = secCodeInfo[kSecCodeInfoCertificates as String] as? [SecCertificate] else { return [] }
        return secCertificates
    }
}
