#!/usr/bin/env python3
"""Check cached replay and per-device chart writes using the popup methods."""
from pathlib import Path
import runpy
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
block = runpy.run_path(str(root / "Kit/scripts/run-fan-speed-tests.py"))["swift_block"]
pieces = ["""
import Foundation
struct CPU_Load { let totalUsage: Double }
struct RAM_Usage { let usage: Double }
struct GPU_Info { let id: String; let utilization: Double?; let memory: Double? }
struct Network_Usage { var bandwidth = Bandwidth(), total = Bandwidth(), status = false }
struct DispatchQueue {
    static let main = DispatchQueue()
    func async(_ body: () -> Void) { body() }
    func sync<T>(_ body: () -> T) -> T { body() }
}
class Chart {
    var key = ""
    func enableHistory(key: String) { self.key = key }
    func historyUpdated() {}
    func setBase(_ value: Int) {}
    func setSpeedUnit(_ value: Int) {}
}
class ChartHistoryStore {
    static let shared = ChartHistoryStore()
    var points: [String: Double] = [:]
    func append(key: String, value: Double, date: Date) {
        precondition(date == stamp && points[key] == nil)
        points[key] = value
    }
}
class Popup {
    let loadCache = 0, usageCache = 0, base = 0, speedUnit = 0
    var chart: Chart? = Chart(), memoryChart: Chart? = Chart(), lineChart: Chart? = Chart()
    var historyGPU: String?
    var applied = 0
    func renderLoad(_ value: Any) {}
    func renderUsage(_ value: Any) {}
    func apply(_ value: Any, to: Int, render: (Any) -> Void) { applied += 1 }
"""]
for module, reader, value in [("CPU", "loadReader", "value"), ("RAM", "usageReader", "value"),
                              ("GPU", "infoReader", "selectedGPU")]:
    folder = root / "Modules" / module
    call = f"self.popupView.loadCallback({value}, observedAt: self.{reader} == nil ? nil : Date())"
    if call not in (folder / "main.swift").read_text():
        raise RuntimeError(f"Review {module} reader initialization and the cached replay boundary")
    pieces.append(block((folder / "popup.swift").read_text(), "public func loadCallback("))

net = root / "Modules/Net"
main = (net / "main.swift").read_text()
popup = (net / "popup.swift").read_text()
reader = block((net / "readers.swift").read_text(), "internal class UsageReader:")
pieces.extend([block(popup, "public func usageCallback("), block(popup, "func recordBandwidth(")])
fan = block((root / "Modules/Sensors/values.swift").read_text(), "public struct Fan:")
pieces.append("}\nstruct Fan { var value: Double; var maxSpeed: Double")
for name in ["public var percentage:", "public var formattedValue:", "public var formattedMiniValue:",
             "public var formattedPopupValue:", "private var measuredRPM:"]:
    pieces.append(block(fan, name))
pieces.append("""
}
let stamp = Date(timeIntervalSince1970: 60)
let popup = Popup(), store = ChartHistoryStore.shared
func replay(_ time: Date?) {
    popup.loadCallback(CPU_Load(totalUsage: 0.5), observedAt: time)
    popup.loadCallback(RAM_Usage(usage: 0.7), observedAt: time)
    popup.usageCallback(Network_Usage())
    popup.loadCallback(GPU_Info(id: "a", utilization: 0.1, memory: 500), observedAt: time)
}
replay(nil)
precondition(popup.applied == 4 && store.points.isEmpty)
replay(stamp)
precondition(popup.applied == 8 && store.points == ["cpu.usage": 0.5, "ram.usage": 0.7,
    "gpu.a.usage": 0.1, "gpu.a.memory": 500])
popup.loadCallback(GPU_Info(id: "b", utilization: 0.8, memory: nil), observedAt: stamp)
precondition(popup.chart?.key == "gpu.b.usage" && popup.memoryChart?.key == "gpu.b.memory")
precondition(store.points["gpu.b.usage"] == 0.8 && store.points["gpu.b.memory"] == nil)
for invalid in [Double.nan, .infinity, -.infinity, -1, 1, 30001] {
    let fan = Fan(value: invalid, maxSpeed: 6000)
    precondition(fan.percentage == 0 && fan.formattedPopupValue == "—" && fan.formattedMiniValue == "—")
}
for limit in [Double.nan, 0.5, 1, -2, .infinity] {
    precondition(Fan(value: 3000, maxSpeed: limit).percentage == 0)
}
precondition(Fan(value: 3200, maxSpeed: 6400).percentage == 50)
precondition(Fan(value: 8000, maxSpeed: 6400).percentage == 100)
precondition(Fan(value: 0, maxSpeed: 6400).formattedValue == "0 RPM")
print("PASS cached display, acquisition dates, GPU series selection and invalid RPM handling")
""")
pieces.extend([
    block(main, "public struct Bandwidth:"),
    "extension UsageReader {",
    block(reader, "public override func read()").replace("override ", "").replace("Date()", "stamp"),
    block(reader, "private static func observedDelta("),
    "}",
    "extension Network { func connectHistory() {",
    block(main, "self.usageReader?.bandwidthSample ="),
    "} }",
    (root / "tools/tests/network-history-fixtures.swift").read_text(),
])
with tempfile.TemporaryDirectory(prefix="stats-popup-history-") as directory:
    source = Path(directory) / "main.swift"
    binary = source.with_suffix("")
    source.write_text("\n".join(pieces))
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(source), "-o", str(binary)],
                   check=True, timeout=180)
    subprocess.run([str(binary)], check=True, timeout=30)
