#if !STATS_HISTORY_ONLY
import Cocoa
import Darwin
import Kit

// The monitor carries activity only, never narration text or audio. It reuses
// the fan controller's timer and watches render leases without an idle worker.
internal final class VoiceboxCoolingMonitor: NSObject {
    static let enabledKey = "Sensors_voiceboxCooling"
    private let changed: (Bool, Bool) -> Void
    private let queue = DispatchQueue(label: "eu.exelban.Stats.voicebox.activity", qos: .utility)
    private let directory: URL
    private var watcher: DispatchSourceFileSystemObject?
    private var scanPending = false
    private var scanAgain = false
    private var leases = Set<String>()
    private var backendRunning = false
    private var backendBusy = false
    private var publishedBusy = false
    private var restorationSafe = true
    private var suspended = false
    private var stopped = false
    private var generation = UUID()
    private var request: VoiceboxTaskRequest?
    private var lastRequest: TimeInterval = -.infinity
    private var lastGoodResponse: TimeInterval = -.infinity
    private var lastLeaseCheck: TimeInterval = -.infinity
    private var lastWatchAttempt: TimeInterval = -.infinity
    private var enabled: Bool { Store.shared.bool(key: Self.enabledKey, defaultValue: true) }

    init(changed: @escaping (Bool, Bool) -> Void) {
        self.changed = changed
        self.directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Stats Local Repair/RenderCooling/leases", isDirectory: true)
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(appChanged), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appChanged), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        self.refreshBackendRunning()
        self.tick()
    }

    deinit {
        self.request?.cancel()
        self.watcher?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func settingsDidChange() {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.settingsDidChange() }; return }
        if !self.enabled {
            self.generation = UUID()
            self.request?.cancel(); self.request = nil
            self.watcher?.cancel(); self.watcher = nil
            self.backendBusy = false; self.leases.removeAll()
            self.publish()
        } else {
            self.lastRequest = -.infinity
            self.lastLeaseCheck = -.infinity
            self.tick()
        }
    }

    func shutdown() {
        self.stopped = true
        self.generation = UUID()
        self.request?.cancel(); self.request = nil
        self.watcher?.cancel(); self.watcher = nil
        self.backendBusy = false; self.leases.removeAll()
        self.publish(unsafe: true)
    }

    func tick() {
        guard !self.stopped, !self.suspended, self.enabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if self.watcher == nil && now - self.lastWatchAttempt >= 30 {
            self.installWatcher()
            self.scanLeases()
        }
        if !self.leases.isEmpty && now - self.lastLeaseCheck >= 4 { self.scanLeases() }
        if self.backendRunning && self.request == nil && now - self.lastRequest >= 4 { self.pollBackend() }
        // A lost backend must not hold a temporary profile forever or replay a
        // saved Manual target. Brief connection failures get a bounded grace.
        if self.backendBusy && now - self.lastGoodResponse > 15 {
            self.backendBusy = false
            self.publish(unsafe: true)
        }
    }

    @objc private func appChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == "sh.voicebox.app" else { return }
        self.refreshBackendRunning()
        if !self.backendRunning {
            self.generation = UUID()
            self.request?.cancel(); self.request = nil
            let wasBusy = self.backendBusy
            self.backendBusy = false
            self.publish(unsafe: wasBusy)
        }
        self.lastRequest = -.infinity
        self.tick()
    }

    private func refreshBackendRunning() {
        self.backendRunning = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "sh.voicebox.app" &&
                $0.bundleURL?.resolvingSymlinksInPath().path == "/Applications/Voicebox.app" && !$0.isTerminated
        }
    }

    @objc private func willSleep() {
        self.suspended = true
        self.generation = UUID()
        self.request?.cancel(); self.request = nil
        self.backendBusy = false; self.leases.removeAll()
        self.publish(unsafe: true)
    }

    @objc private func didWake() {
        self.suspended = false
        self.lastRequest = -.infinity
        self.lastLeaseCheck = -.infinity
        self.refreshBackendRunning()
        self.scanLeases()
        self.tick()
    }

    private func publish(unsafe: Bool = false) {
        let busy = self.backendBusy || !self.leases.isEmpty
        if self.publishedBusy && unsafe { self.restorationSafe = false }
        guard busy != self.publishedBusy else { return }
        if busy { self.restorationSafe = !unsafe }
        self.publishedBusy = busy
        self.changed(busy, self.restorationSafe)
        if !busy { self.restorationSafe = true }
    }

    private func pollBackend() {
        let token = self.generation
        self.lastRequest = ProcessInfo.processInfo.systemUptime
        let request = VoiceboxTaskRequest { [weak self] active in
            guard let self, self.generation == token else { return }
            self.request = nil
            guard !self.stopped, !self.suspended, self.enabled, self.backendRunning else { return }
            if let active {
                self.lastGoodResponse = ProcessInfo.processInfo.systemUptime
                self.backendBusy = active
                self.publish()
            }
            self.tick()
        }
        self.request = request
        request.start()
    }

    private func installWatcher() {
        self.lastWatchAttempt = ProcessInfo.processInfo.systemUptime
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return }
        let fd = open(self.directory.path, O_EVTONLY | O_NOFOLLOW)
        guard fd >= 0 else { return }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_mode & 0o777 == 0o700 else { close(fd); return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                              eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if let source, !source.data.intersection([.delete, .rename]).isEmpty {
                self.watcher?.cancel(); self.watcher = nil
            }
            self.scanLeases()
        }
        source.setCancelHandler { close(fd) }
        self.watcher = source
        source.resume()
    }

    private func scanLeases() {
        guard !self.stopped, !self.suspended, self.enabled else { return }
        guard !self.scanPending else { self.scanAgain = true; return }
        self.scanPending = true
        self.lastLeaseCheck = ProcessInfo.processInfo.systemUptime
        let token = self.generation, directory = self.directory
        self.queue.async { [weak self] in
            let result = VoiceboxRenderLeases.read(directory: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanPending = false
                if self.generation == token, !self.stopped, !self.suspended, self.enabled {
                    let lost = self.leases.subtracting(result.active).subtracting(result.finished)
                    self.leases = result.active
                    self.publish(unsafe: !lost.isEmpty)
                }
                if self.scanAgain { self.scanAgain = false; self.scanLeases() }
            }
        }
    }
}

internal enum VoiceboxRenderLeases {
    struct Scan { var active = Set<String>(); var finished = Set<String>() }

    static func processMatches(pid: Int32, uid: UInt32, seconds: UInt64, microseconds: UInt64) -> Bool {
        guard pid > 1, uid == getuid() else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size &&
            info.pbi_uid == uid && info.pbi_status != 5 &&
            info.pbi_start_tvsec == seconds && info.pbi_start_tvusec == microseconds
    }

    static func read(directory: URL) -> Scan {
        var result = Scan()
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directoryFD >= 0 else { return result }
        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0, directoryInfo.st_uid == getuid(),
              directoryInfo.st_mode & S_IFMT == S_IFDIR, directoryInfo.st_mode & 0o777 == 0o700,
              let stream = fdopendir(directoryFD) else { close(directoryFD); return result }
        defer { closedir(stream) }
        var count = 0, entries = 0
        while let entry = readdir(stream) {
            entries += 1
            guard entries <= 1024 else { return Scan() }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard name.hasSuffix(".json"), UUID(uuidString: String(name.dropLast(5))) != nil else { continue }
            count += 1
            guard count <= 256 else { return Scan() }
            let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
                  metadata.st_mode & S_IFMT == S_IFREG, metadata.st_mode & 0o777 == 0o600,
                  metadata.st_size > 0, metadata.st_size <= 4096 else { close(fd); continue }
            var bytes = [UInt8](repeating: 0, count: Int(metadata.st_size))
            let size = Darwin.read(fd, &bytes, bytes.count)
            close(fd)
            guard size == bytes.count,
                  let object = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
                  let version = object["schemaVersion"] as? NSNumber,
                  CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
                  object["producer"] as? String == "voicebox-external-mlx",
                  let id = object["leaseID"] as? String, name == id + ".json",
                  let pid = object["pid"] as? Int32, let uid = object["uid"] as? UInt32,
                  let seconds = object["processStartSec"] as? UInt64,
                  let microseconds = object["processStartUsec"] as? UInt64,
                  let beganAt = object["beganAt"] as? Double, beganAt.isFinite, beganAt > 0,
                  let state = object["status"] as? String else { continue }
            let alive = processMatches(pid: pid, uid: uid, seconds: seconds, microseconds: microseconds)
            if state == "active" && alive { result.active.insert(id); continue }
            if state == "finished" { result.finished.insert(id) }
            // Only delete our validated terminal/dead records, never another
            // producer's files. Confirm the inode has not changed since read.
            if state == "finished" || state == "failed" || (state == "active" && !alive) {
                var current = stat()
                if fstatat(directoryFD, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_ino == metadata.st_ino,
                   current.st_uid == getuid() { _ = unlinkat(directoryFD, name, 0) }
            }
        }
        return result
    }
}

// Ephemeral, loopback-only requests: no cookies, credentials, redirects or disk
// cache. Stream the tiny registry response with a hard byte/time bound.
private final class VoiceboxTaskRequest: NSObject, URLSessionDataDelegate {
    private let completion: (Bool?) -> Void
    private let url: URL
    private var session: URLSession?
    private var data = Data()
    private let lock = NSLock()
    private var finished = false
    init(url: URL = URL(string: "http://127.0.0.1:17493/tasks/active")!, completion: @escaping (Bool?) -> Void) {
        self.url = url
        self.completion = completion
    }
    func start() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 1.5; config.timeoutIntervalForResource = 2
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        session.dataTask(with: self.url).resume()
    }
    func cancel() { self.finish(nil) }
    private func finish(_ active: Bool?) {
        self.lock.lock()
        guard !self.finished else { self.lock.unlock(); return }
        self.finished = true
        let session = self.session; self.session = nil
        self.lock.unlock()
        session?.invalidateAndCancel()
        DispatchQueue.main.async { self.completion(active) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.expectedContentLength <= 65536 else { completionHandler(.cancel); self.finish(nil); return }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard self.data.count + data.count <= 65536 else { self.finish(nil); return }
        self.data.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error == nil, let object = try? JSONSerialization.jsonObject(with: self.data) as? [String: Any],
              let generations = object["generations"] as? [Any], generations.count <= 256 else { self.finish(nil); return }
        self.finish(!generations.isEmpty)
    }
}
#endif
