#!/usr/bin/env python3
"""Hardware-free fan failure regressions; requires macOS Command Line Tools.

Run: python3 Kit/scripts/run-fan-failure-tests.py
Use --source-root PATH to run these checks against an unmodified source tree.
Compiles actual SMC/CLI/helper/restoration code with all IOKit and trust/XPC
boundaries replaced. Does not execute the installed Stats app or fan helper.
"""
import argparse
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile

HERE = Path(__file__).resolve().parents[2]
BOUNDARIES = (
    "IOServiceMatching", "IOServiceGetMatchingServices", "IOIteratorNext",
    "IOObjectRelease", "IOServiceOpen", "IOServiceClose",
    "IOConnectCallStructMethod", "usleep",
)


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, default=HERE)
    args = parser.parse_args()
    source_root = args.source_root.resolve()
    block = runpy.run_path(str(HERE / "Kit/scripts/run-smc-tests.py"))["swift_block"]
    source = (source_root / "SMC/smc.swift").read_text()
    for name in BOUNDARIES:
        source, count = re.subn(r"\b" + name + r"(?=\()", "mock" + name, source)
        if not count:
            raise RuntimeError(f"Missing hardware boundary: {name}")
    if re.search(r"\b(?:" + "|".join(BOUNDARIES) + r")\s*\(", source):
        raise RuntimeError("Unmocked hardware call remains")
    source = source.replace("#if arch(arm64)", "#if TEST_ARM64")
    fixture = (HERE / "Tests/SMC.swift").read_text().split("import XCTest")[0]
    fixture = fixture.replace("static var current = FakeSMC()", "static var current = configuredFakeSMC()")
    fixture += (HERE / "Tests/SMCFailure.swift").read_text()
    cli = (source_root / "SMC/main.swift").read_text().replace("#if arch(arm64)", "#if TEST_ARM64")
    failures = []
    checks = 0

    def check(condition, label):
        nonlocal checks
        checks += 1
        print(f"{'PASS' if condition else 'FAIL'} {label}")
        if not condition:
            failures.append(label)

    with tempfile.TemporaryDirectory(prefix="stats-fan-failure-tests-") as directory:
        build = Path(directory)
        env = dict(os.environ)
        env.setdefault("SWIFT_MODULECACHE_PATH", str(build / "cache"))
        (build / "SMCUnderTest.swift").write_text(source)
        (build / "Fixtures.swift").write_text(fixture)
        (build / "main.swift").write_text(cli)
        for branch in ("intel", "arm64"):
            executable = build / branch
            command = ["xcrun", "swiftc", "-swift-version", "5", "-module-cache-path", os.environ.get("SWIFT_MODULECACHE_PATH", str(build / "cache"))]
            if branch == "arm64":
                command += ["-D", "TEST_ARM64"]
            command += [str(build / "SMCUnderTest.swift"), str(build / "Fixtures.swift"),
                        str(build / "main.swift"), "-o", str(executable)]
            subprocess.run(command, check=True, env=env, timeout=180)
            cases = [
                ("mode-read-failure", ["fan", "0", "-m", "0"], False),
                ("mode-write-failure", ["fan", "0", "-m", "0"], False),
                ("target-write-failure", ["fan", "0", "-v", "2500"], False),
                ("unsupported-target", ["fan", "0", "-v", "2500"], False),
                ("success", ["fan", "0", "-m", "0"], True),
                ("success", ["fan", "0", "-v", "2500"], True),
                ("success", ["fan", "0", "-v", "9000"], True),
                ("success", ["fan", "-1", "-m", "0"], False),
                ("success", ["fan", "0", "-v", "-1"], False),
                ("mode-read-failure", ["fans"], False),
                ("invalid-count", ["fans"], False),
                ("unknown-mode", ["fans"], False),
                ("three-automatic", ["fans"], True),
            ]
            if branch == "arm64":
                cases += [("reset-failure", ["reset"], False), ("success", ["reset"], True),
                          ("mode-probe-failure", ["fans"], False),
                          ("mode-probe-failure", ["fan", "0", "-m", "0"], False),
                          ("uppercase-success", ["fan", "0", "-m", "0"], True)]
            else:
                cases.append(("legacy-mode", ["fans"], True))
            for scenario, arguments, success in cases:
                result = subprocess.run([str(executable), *arguments], capture_output=True, text=True,
                                        env=dict(env, STATS_FAKE_SMC_CASE=scenario), timeout=5)
                check((result.returncode == 0) == success and (success or bool(result.stderr.strip())),
                      f"{branch} {scenario}: {' '.join(arguments)} reports {'success' if success else 'failure'}")
                if scenario == "three-automatic":
                    check(result.stdout.count("Mode: automatic") == 3, f"{branch} all fan IDs preserve Automatic")
                if scenario == "legacy-mode":
                    check("Mode: forced" in result.stdout, f"{branch} reads the legacy fan bitmask")
            fanless = subprocess.run([str(executable), "fans"], capture_output=True, text=True,
                                     env=dict(env, STATS_FAKE_SMC_CASE="fanless"), timeout=5)
            check("Number of fans: 0.0" in fanless.stdout, f"{branch} zero fans is a valid count")

        helper = (source_root / "SMC/Helper/main.swift").read_text()
        methods = "\n".join(block(helper, declaration) for declaration in (
            "func setFanMode(id:", "public func callSMC(_ arguments:"
        ))
        helper_lease_declarations = ""
        helper_lease_members = ""
        reset_checks = ""
        if "internal struct EarlyCoolingLeaseState {" in helper:
            helper_lease_declarations = "\n".join(block(helper, declaration) for declaration in (
                "internal struct EarlyCoolingLeaseState {", "internal enum EarlyCoolingLeaseClock {",
                "internal enum EarlyCoolingPhysicalFanState {"))
            helper_lease_members = "var earlyCooling = EarlyCoolingLeaseState()\nvar earlyCoolingGlobalResetPending = false\n" + "\n".join(
                block(helper, declaration) for declaration in (
                    "func stopEarlyCooling(id:", "private func restoreExpiredEarlyCoolingLeases()"))
            # Exercise the Apple Silicon global reset path on either host.
            reset_methods = "\n".join((helper_lease_members, block(helper, "func setFanMode(id:"),
                                       block(helper, "func resetFanControl(completion:")))
            reset_checks = r'''
final class ResetFixture {
    let smcQueue = DispatchQueue(label: "test.reset")
    var calls = [[String]]()
    var inventory: String?
    var resetFails = false
    var modeFails = false
    func callSMC(_ arguments: [String], timeout: TimeInterval? = 8) -> (output: String?, error: String?) {
        calls.append(arguments)
        if arguments == ["fans"] { return (inventory, nil) }
        if arguments == ["reset"], !resetFails { return ("", nil) }
        if arguments == ["fan", "0", "-m", "0"], !modeFails { return ("", nil) }
        return (nil, "failed")
    }
    RESET_METHODS
    func tick() { restoreExpiredEarlyCoolingLeases() }
}
let fixture = ResetFixture()
let inventory = "Number of fans: 2.0\n0: Left\nMode: automatic\n1: Right\nMode: "
fixture.earlyCooling.recordSuccessfulWrite(id: 1, now: EarlyCoolingLeaseClock.now())
fixture.resetFanControl { check($0 == nil, "reset refuses active lease") }
check(fixture.calls.isEmpty && fixture.earlyCooling.fanIDs == [1], "global reset preserves active Cooler")
fixture.earlyCooling.relinquish(id: 1)
fixture.inventory = inventory + "forced"
fixture.resetFanControl { _ in }
check(fixture.calls == [["fans"]] && !fixture.earlyCoolingGlobalResetPending, "hidden Manual prevents global reset")
fixture.inventory = inventory + "unknown"
fixture.resetFanControl { check($0 == nil, "unverified inventory must not report success") }
check(fixture.calls.last == ["fans"] && fixture.earlyCoolingGlobalResetPending, "unknown mode keeps reset pending")
fixture.inventory = inventory + "auto3"
fixture.resetFails = true
fixture.tick()
check(fixture.calls.last == ["reset"] && fixture.earlyCoolingGlobalResetPending, "failed global reset remains pending")
fixture.resetFails = false
fixture.tick()
check(Array(fixture.calls.suffix(2)) == [["fans"], ["reset"]] && !fixture.earlyCoolingGlobalResetPending,
      "retry verifies all physical modes before releasing global control")
let settled = fixture.calls
fixture.tick()
check(fixture.calls == settled, "idle watchdog does not repeat a successful reset")
fixture.modeFails = true
fixture.setFanMode(id: 0, mode: 0) { check($0 == nil, "failed Manual release reports failure") }
check(fixture.earlyCooling.fanIDs == [0], "watchdog retains failed Manual release")
fixture.modeFails = false
fixture.tick()
check(Array(fixture.calls.suffix(3)) == [["fan", "0", "-m", "0"], ["fans"], ["reset"]] &&
      !fixture.earlyCooling.hasLeases, "Manual release retry checks physical modes before global reset")
fixture.earlyCooling.recordSuccessfulWrite(id: 1, now: EarlyCoolingLeaseClock.now())
fixture.setFanMode(id: 0, mode: 0) { check($0 != nil, "releasing a separate Manual fan succeeds") }
check(fixture.calls.last == ["fan", "0", "-m", "0"] && fixture.earlyCooling.fanIDs == [1] &&
      !fixture.earlyCoolingGlobalResetPending, "Automatic leaves a different fan's lease active")
'''.replace("RESET_METHODS", reset_methods.replace("#if arch(arm64)", "#if true"))
        restoration = block((source_root / "Kit/helpers.swift").read_text(), "private func restoreFanModes(completion:")
        restoration = restoration.replace("private func", "func").replace(
            'SMC.shared.getValue("FNum")', "self.count")
        runner = r'''
import Foundation
import Darwin
HELPER_LEASE_DECLARATIONS
struct CodesignCheck { static func matchesSelf(path: String) -> Bool { true } }
enum FanMode: Int { case automatic = 0 }
final class ProcessHelper {
    HELPER_LEASE_MEMBERS
    var smc: String?
    let smcQueue = DispatchQueue(label: "test.only")
    init(_ path: String) { smc = path }
    METHODS
}
final class RestorationFixture {
    var count: Double?
    var helperReplies: String? = ""
    var requests = 0
    init(_ count: Double?) { self.count = count }
    func helper(_ completion: ((Bool) -> Void)?) -> RestorationFixture? { self }
    func setFanMode(id: Int, mode: Int, completion: (String?) -> Void) {
        requests += 1
        completion(helperReplies)
    }
    RESTORATION
}
setbuf(stdout, nil)
var failures = 0
func check(_ okay: Bool, _ message: String) {
    print("\(okay ? "PASS" : "FAIL") \(message)")
    if !okay { failures += 1 }
}
let successful = ProcessHelper("/usr/bin/true").callSMC([])
check(successful.output != nil && successful.error == "", "helper accepts successful empty output")
let unsuccessful = ProcessHelper("/usr/bin/false").callSMC([])
check(unsuccessful.output == nil && !(unsuccessful.error ?? "").isEmpty,
      "helper rejects unsuccessful child exit even without stderr")
ProcessHelper("/usr/bin/false").setFanMode(id: 0, mode: 0) { reply in
    check(reply == nil, "failed child produces nil fan-restoration reply")
}
let cases: [(Double?, Bool)] = [(nil, false), (.nan, false), (.infinity, false),
    (-1, false), (1.5, false), (11, false), (0, true), (2, true)]
for (count, expected) in cases {
    let fixture = RestorationFixture(count)
    var outcome: Bool?
    fixture.restoreFanModes { outcome = $0 }
    let deadline = Date(timeIntervalSinceNow: 2)
    while outcome == nil && Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
    }
    check(outcome == expected, "restore rejects unavailable/invalid counts and accepts zero or two: \(String(describing: count))")
    check(fixture.requests == (count == 2 ? 2 : 0), "invalid/fanless counts send no fan commands")
    // Stop a failing baseline before it can trap converting NaN or infinity to Int.
    if count == nil && outcome != expected { exit(EXIT_FAILURE) }
}
let failedReply = RestorationFixture(2)
failedReply.helperReplies = nil
var restored: Bool?
failedReply.restoreFanModes { restored = $0 }
let deadline = Date(timeIntervalSinceNow: 2)
while restored == nil && Date() < deadline {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
}
check(restored == false, "restoration fails when a helper reports a failed fan operation")
RESET_CHECKS
exit(failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
'''
        (build / "main.swift").write_text(runner.replace("METHODS", methods).replace("RESTORATION", restoration)
                                        .replace("HELPER_LEASE_DECLARATIONS", helper_lease_declarations)
                                        .replace("HELPER_LEASE_MEMBERS", helper_lease_members)
                                        .replace("RESET_CHECKS", reset_checks))
        executable = build / "helper-failures"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", str(build / "main.swift"),
                        "-o", str(executable)], check=True, env=env, timeout=180)
        # Older restoration code crashes converting invalid counts to Int. Keep
        # that safely inside this mock-only subprocess when verifying a baseline.
        result = subprocess.run([str(executable)], capture_output=True, text=True, env=env, timeout=10)
        print(result.stdout, end="")
        check(result.returncode == 0, "helper/restoration failure propagation")
    print(f"\n{checks} process checks; {len(failures)} failed")
    raise SystemExit(bool(failures))


if __name__ == "__main__":
    run()
