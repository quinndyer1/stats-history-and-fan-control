#!/usr/bin/env python3
"""Exercise actual sensor acquisition, atomic publication and UI history methods.

Only OS sensor providers, acquisition clock, settings and presentation/storage
boundaries are faked. No installed app, hardware, XPC, Mail or preferences run.
"""
from pathlib import Path
import os
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1]


def block(source, declaration):
    if source.count(declaration) != 1:
        raise RuntimeError("Missing or ambiguous declaration: " + declaration)
    start = source.index(declaration)
    opening = source.index("{", start)
    masked = re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*.*?\*/',
                    lambda match: " " * len(match.group()), source, flags=re.DOTALL)
    depth = 0
    for index in range(opening, len(source)):
        if masked[index] == "{":
            depth += 1
        elif masked[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise RuntimeError("Unbalanced declaration: " + declaration)


def clock(source):
    return source.replace("Date()", "FreshnessClock.date").replace(
        "ProcessInfo.processInfo.systemUptime", "FreshnessClock.uptime")


values = (SOURCE / "Modules/Sensors/values.swift").read_text()
reader = (SOURCE / "Modules/Sensors/readers.swift").read_text()
popup = (SOURCE / "Modules/Sensors/popup.swift").read_text()
portal = (SOURCE / "Modules/Sensors/portal.swift").read_text()
extensions = (SOURCE / "Kit/extensions.swift").read_text()

production = block((SOURCE / "Kit/plugins/SystemStats.swift").read_text(), "public protocol RemoteType") + "\n"
production += block(values, "public enum SensorType:") + "\n"
production += block(values, "public class Sensors_List:") + "\n"
reader_methods = "\n".join(block(reader, declaration) for declaration in (
    "public override func read()", "private func m1Preset(",
    "private static func appleSiliconPower(", "private func IOSensors()"))
reader_methods = clock(reader_methods).replace("public override func read", "func read").replace("private ", "")
hid_types = re.search(r"    static let HIDtypes:.*", reader).group()
production += "\nclass SensorsReader {\n" + hid_types + "\n" + """
    var list = Sensors_List()
    var lastRead = FreshnessClock.uptime
    let firstRead = FreshnessClock.uptime
    var lastIOSensorsRead: Date?
    var latestPowerKeys: Set<String> = []
    var previousPowerReportKeys: Set<String> = []
    var HIDState = false
    var unknownSensorsState = false
    var subscription: Int? = 1
    var channels: CFMutableDictionary?
    var powers: (CPU: Double, GPU: Double, ANE: Double, RAM: Double, PCI: Double) = (0, 0, 0, 0, 0)
    var callback: (Sensors_List?) -> Void = { _ in }
""" + reader_methods + "\n}\n"
production += "\nextension Double {\n" + block(extensions, "func power(_ unit: String)") + "\n}\n"

def methods(owner, declarations):
    body = block(popup, owner)
    return "\n".join(clock(block(body, declaration)) for declaration in declarations)

production += "\nclass ChartSensorView {\nvar chart: FakeLineChart? = FakeLineChart()\nvar currentSuffix = \"°C\"\n" + methods(
    "internal class ChartSensorView:", ["public func update(_ value: Double"]) + "\n}\n"
production += "\nclass ValueSensorView {\nvar valueView = FakeValueField()\nvar isDarkMode = true\n" + methods(
    "internal class ValueSensorView:", ["public func update(_ value: String", "internal static func temperatureComponent("]) + "\n}\n"
production += "\nclass SensorView {\nvar valueView = ValueSensorView()\nvar chartView = ChartSensorView()\nvar fanValueState = FanValue.percentage\n" + methods(
    "internal class SensorView:", ["public func update(_ sensor: Sensor_p", "public func addHistoryPoint("]) + "\n}\n"
popup_methods = methods("internal class Popup:", ["internal func usageCallback(", "private func renderSensors("])
production += "\nclass Popup {\nvar fanValueState = FanValue.percentage\nvar observationDates: [String: Date] = [:]\nvar list: [String: AnyObject] = [:]\nvar sensorsCache = FakeSensorCache()\nvar window: FakeWindow?\n" + popup_methods.replace("DispatchQueue", "QueuedMain").replace("private func", "func") + "\n}\n"
portal_method = clock(block(portal, "public func usageCallback(")).replace("DispatchQueue", "QueuedMain")
production += "\nclass Portal {\nvar list: [String: AnyObject] = [:]\nvar window: FakeWindow?\nfunc formattedValue(_ sensor: Sensor_p) -> String { sensor.formattedPopupValue }\n" + portal_method + "\n}\n"

with tempfile.TemporaryDirectory(prefix="stats-sensor-freshness-tests-") as directory:
    temporary = Path(directory)
    main = temporary / "main.swift"
    main.write_text("import Foundation\nimport CoreFoundation\n" + production + "\n" +
                    (HERE / "sensor-freshness-fixtures.swift").read_text().replace(
                        "public enum SensorType: String { case temperature, voltage, current, power, energy, fan }\n", ""))
    environment = dict(os.environ)
    executable = temporary / "sensor-freshness-tests"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-module-cache-path", os.environ.get("SWIFT_MODULECACHE_PATH", str(temporary / "cache")),
                    str(main), "-o", str(executable)], check=True, env=environment, timeout=120)
    subprocess.run([str(executable)], check=True, env=environment, timeout=30)
