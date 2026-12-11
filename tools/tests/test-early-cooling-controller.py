#!/usr/bin/env python3
"""Exercise the actual Early cooling curve/controller with deterministic boundaries.

The production structs/classes are extracted from Sensors/coolerController.swift. Only OS
interfaces (clock, dispatch, timers, notifications, alerts), settings, sensor
models/reads, and fan-helper calls are replaced. Selection, generation, curve,
sampling, validation, lifecycle and command-order logic are unchanged. This
never loads the installed app, opens SMC, sends XPC or changes fan settings.
"""
from pathlib import Path
import os
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "Modules/Sensors/coolerController.swift"


def swift_block(source, declaration):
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


def main():
    source = SOURCE.read_text()
    production = "\n".join(swift_block(source, declaration) for declaration in (
        "internal struct EarlyCoolingCurve {", "internal enum FanClamshellState {",
        "internal final class EarlyCoolingController: NSObject {"))
    quit_method = swift_block((SOURCE.parent / "main.swift").read_text(), "public override func willTerminate()")
    quit_method = quit_method.replace("public override func", "func", 1)
    production += "\nfinal class TestSensorsLifecycle {\n" + \
        "var sensorsReader: TestSensorReader?\nvar earlyCooling: EarlyCoolingController?\n" + \
        "var thermalGuard: TestThermalShutdown? = TestThermalShutdown()\nvar voiceboxCooling: TestThermalShutdown? = nil\n" + quit_method + "\n}\n"
    production = production.replace("private ", "internal ")
    production = production.replace("ProcessInfo.processInfo.systemUptime", "TestClock.now")
    for actual, fake in (
        ("DispatchQueue", "TestDispatchQueue"), ("NotificationCenter", "TestNotificationCenter"),
        ("NSWorkspace", "TestWorkspace"), ("NSAlert", "TestAlert"),
        ("RunLoop", "TestRunLoop"), ("Timer", "TestTimer"),
        ("ProcessInfo", "TestProcessInfo"),
    ):
        production = re.sub(r"\b" + actual + r"\b", fake, production)
    with tempfile.TemporaryDirectory(prefix="stats-early-cooling-tests-") as directory:
        temporary = Path(directory)
        main_file = temporary / "main.swift"
        fixtures = (HERE / "early-cooling-controller-fixtures.swift").read_text()
        audio_tests = HERE / "audio-cooling-controller-fixtures.swift"
        summary = fixtures.index('print("\\(total - failures)/')
        fixtures = fixtures[:summary] + audio_tests.read_text() + "\n" + fixtures[summary:]
        main_file.write_text("import Foundation\nimport IOKit\n" + production + "\n" + fixtures)
        executable = temporary / "early-cooling-tests"
        environment = dict(os.environ)
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-module-cache-path", os.environ.get("SWIFT_MODULECACHE_PATH", str(temporary / "cache")),
                        str(main_file), "-o", str(executable)], env=environment, check=True, timeout=120)
        subprocess.run([str(executable)], env=environment, check=True, timeout=30)


if __name__ == "__main__":
    main()
