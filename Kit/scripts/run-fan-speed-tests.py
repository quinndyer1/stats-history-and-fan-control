#!/usr/bin/env python3
"""Run the actual FanView queue logic with fake UI, time and fan hardware.

Requires macOS Command Line Tools and Python 3; Xcode/XCTest is not required.
Use --source-root PATH to run these regressions against an older checkout.
No SMC driver, installed app, fan helper, settings or hardware is accessed.
"""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def swift_block(source, declaration):
    if source.count(declaration) != 1:
        raise RuntimeError(f"Missing or ambiguous declaration: {declaration}")
    start = source.index(declaration)
    opening = source.rfind("{", start, source.index("\n", start))
    if opening < start:
        raise RuntimeError(f"Declaration must open on its first line: {declaration}")
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise RuntimeError(f"Unbalanced declaration: {declaration}")


def fan_source(root):
    source = (root / "Modules/Sensors/popup.swift").read_text()
    fan = swift_block(source, "internal class FanView:")
    declarations = [
        "private var speed: Double", "private var manualDisplaySpeed: Double",
        "private func formattedRPM(", "private func formattedPercentage(",
        "deinit {", "private func mode()",
        "private func control()", "private func toggleControlView(",
        "private func setSpeed(", "@objc private func sliderCallback(",
        "@objc func setMin()", "@objc func setMax()",
        "@objc private func wakeListener()", "@objc private func sleepListener()",
        "private func resetFixedFanPolicy()", "@objc private func fixedFanReset(",
        "public func update(_ value: Fan)",
        "private func setupControls(", "@objc private func changeHelperState(",
        "@objc private func controlCallback(",
    ]
    if "private func cancelPendingFanChanges()" in fan:
        declarations.append("private func cancelPendingFanChanges()")
    if "private func startEarlyCooling()" in fan:
        declarations += ["private var earlyCooling: Bool", "internal var earlyCoolingEnabled: Bool", "private func startEarlyCooling()",
                         "private func stopEarlyCooling(",
                         "@objc private func earlyCoolingStopped(", "@objc private func syncFanSpeed("]
    if "private var audioCoolingActive: Bool" in fan:
        declarations += ["private var audioCoolingActive: Bool", "private var effectiveCooling: Bool",
                         "private func beginUserPolicyChange(", "@objc private func audioCoolingChanged("]
    if "private func updateCoolingBadge()" in fan:
        declarations += ["private func updateCoolingBadge()", "@objc private func earlyCoolingStatusChanged("]
    methods = "\n".join(swift_block(fan, item) for item in declarations)
    startup = swift_block(fan, "if let fanMode = self.fan.customMode, self.speedState")
    methods += "\nfunc restoreOnStartup() {\n" + startup + "\n}\n"
    methods = methods.replace("@objc ", "").replace("private func", "func")
    methods = methods.replace("private var speed:", "var speed:")
    methods = methods.replace("private var earlyCooling:", "var earlyCooling:")
    methods = re.sub(r"#selector\(self\.(sliderCallback|setMin|setMax)\)", "nil", methods)
    if "#selector" in methods:
        raise RuntimeError("An unexpected AppKit selector remains")
    # Replace scheduling boundaries in a disposable copy only. Tests exercise
    # real production methods, with deterministic time and no worker threads.
    for actual, fake in (
        ("DispatchQueue", "FakeDispatchQueue"),
        ("DispatchWorkItem", "FakeDispatchWorkItem"),
        ("DispatchTime", "FakeDispatchTime"),
    ):
        methods = methods.replace(actual, fake)
    buttons = swift_block(source, "private class ModeButtons:")
    button_method = swift_block(buttons, "public func setMode(")
    if "public func setEarlyCooling(" in buttons:
        button_method += "\n" + swift_block(buttons, "public func setEarlyCooling(")
    popup_check = swift_block(source, "@objc private func checkFanModesAndResetFtst()")
    popup_check = popup_check.replace("@objc ", "").replace("private func", "func")
    return ("import Foundation\nimport CoreGraphics\nfinal class TestFanView: FanViewFixture {\n" +
            methods + "\n}\nextension ModeButtons {\n" + button_method + "\n}\n" +
            "typealias FanView = TestFanView\nfinal class TestPopup {\nvar list: [String: NSView] = [:]\n" +
            "enum Kind { case fan }\nstruct Sensor { let type = Kind.fan; var isComputed = false }\n" +
            "var sensors = [Sensor(), Sensor()]\n" + popup_check + "\n}\n")


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, default=ROOT)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="stats-fan-speed-tests-") as directory:
        build = Path(directory)
        production = build / "FanViewUnderTest.swift"
        production.write_text(fan_source(args.source_root.resolve()))
        main = build / "main.swift"
        main.write_text("import Foundation\nexit(runFanSpeedQueueTests() ? 0 : 1)\n")
        executable = build / "fan-speed-tests"
        fixtures = build / "Fixtures.swift"
        fixtures.write_text((ROOT / "Tests/FanSpeedQueue.swift").read_text())
        env = dict(os.environ)
        env.setdefault("SWIFT_MODULECACHE_PATH", str(build / "cache"))
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "5",
            "-module-cache-path", os.environ.get("SWIFT_MODULECACHE_PATH", str(build / "cache")),
            str(fixtures), str(production), str(main),
            "-o", str(executable),
        ], check=True, env=env, timeout=120)
        subprocess.run([str(executable)], check=True, env=env, timeout=30)


if __name__ == "__main__":
    run()
