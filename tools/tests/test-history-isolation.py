#!/usr/bin/env python3
"""Test the standalone build with an in-memory substitute for user preferences."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
plugins = root / "Kit/plugins"
network = (root / "Modules/Net/main.swift").read_text()
defaults = network[network.index("enum NetworkDefaults {"):network.index("public enum Network_t:")]
store = (plugins / "Store.swift").read_text().replace("UserDefaults", "TestDefaults")
fixture = """
extension String: @retroactive LocalizedError {
    public var errorDescription: String? { self }
    func condenseWhitespace() -> String { self }
}

final class TestDefaults {
    static var domains: [String: [String: Any]] = [:]
    let suite: String
    init?(suiteName: String) { suite = suiteName }
    func persistentDomain(forName id: String) -> [String: Any]? { Self.domains[id] }
    func setPersistentDomain(_ values: [String: Any], forName id: String) { Self.domains[id] = values }
    func removePersistentDomain(forName id: String) { Self.domains[id] = nil }
    func object(forKey key: String) -> Any? { Self.domains[suite]?[key] }
    func set(_ value: Any, forKey key: String) { Self.domains[suite, default: [:]][key] = value }
    func removeObject(forKey key: String) { Self.domains[suite]?[key] = nil }
}
func restartApp(_ sender: Any) {}

let history = "com.quinndyer.stats-history"
let official = "eu.exelban.Stats"
TestDefaults.domains[official] = ["marker": true]
let local = Store()
precondition(!local.exist(key: "marker"))
local.set(key: "example", value: true)
precondition(TestDefaults.domains[history]?["example"] as? Bool == true)
let settings = URL(fileURLWithPath: CommandLine.arguments[1])
let values: [String: Any] = ["CPU_state": true, "Network_publicIP": true,
    "Network_ICMPHost": "example.invalid", "Network_HTTPHost": "example.invalid",
    "Clock_ntpSync": true, "remote_monitoring": true, "telemetry_id": "example",
    "Sensors_thermalEmailRecipient": "example", "access_token": "example", "refresh_token": "example"]
try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: settings)
local.import(from: settings)
precondition(TestDefaults.domains[history]?.count == 1 && local.bool(key: "CPU_state", defaultValue: false))
local.reset()
precondition(TestDefaults.domains[history] == nil && TestDefaults.domains[official]?["marker"] as? Bool == true)

let remote = SystemStats.shared
remote.monitoring = true
remote.control = true
remote.update = true
precondition(!remote.monitoring && !remote.control && !remote.update)
precondition(!remote.auth.hasCredentials() && !remote.isAuthorized)
precondition(!NetworkDefaults.publicIP && NetworkDefaults.icmpHost.isEmpty && NetworkDefaults.httpHost.isEmpty)
precondition(NetworkDefaults.scheduler.hasPrefix(history + "."))
let updater = Updater(github: "example/test", url: "https://example.invalid")
precondition(Updater.isLocallyMaintained)
var blocked = 0
for forced in [true, false] {
    updater.check(force: forced) { version, error in
        precondition(version == nil && error?.localizedDescription == Updater.maintenanceMessage)
        blocked += 1
    }
}
updater.install(path: "unused") { message in
    precondition(message == Updater.maintenanceMessage)
    blocked += 1
}
precondition(blocked == 3)
print("PASS standalone settings, import, reset, remote, updater and connectivity defaults")
"""
with tempfile.TemporaryDirectory(prefix="stats-isolation-") as directory:
    folder = Path(directory)
    source = folder / "main.swift"
    source.write_text("\n".join([store, defaults, fixture]))
    binary = folder / "checks"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-D", "STATS_HISTORY_ONLY",
                    str(plugins / "SystemStats.swift"), str(plugins / "Updater.swift"), str(source), "-o", str(binary)],
                   check=True, timeout=120)
    subprocess.run([str(binary), str(folder / "settings.plist")], check=True, timeout=30)
