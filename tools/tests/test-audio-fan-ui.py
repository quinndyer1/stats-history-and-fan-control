#!/usr/bin/env python3
"""Actual FanView queue regression methods plus transient audio presentation.

Extends the existing standalone fixture in a disposable build only. No AppKit,
settings, installed app, helper, or physical fan is used.
"""
from pathlib import Path
import importlib.util
import os
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("fan_queue", ROOT / "Kit/scripts/run-fan-speed-tests.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
production = module.fan_source(ROOT)
fixtures = (ROOT / "Tests/FanSpeedQueue.swift").read_text()
tests = r'''
    test("helper unavailable preserves selected Cooler and shows a pause") {
        let view = makeView()
        view.startEarlyCooling()
        SMCHelper.shared.commands = []
        SMCHelper.shared.isInstalled = false
        view.setupControls()
        try expect(view.earlyCooling, "helper discovery erased the user's Cooler choice")
        try expect(view.audioBadge?.stringValue == "Paused" && view.audioBadge?.isHidden == false, "missing helper did not show a pause")
        try expect(SMCHelper.shared.commands.isEmpty, "UI issued recovery writes owned by the coordinator")
        SMCHelper.shared.isInstalled = true
        view.setupControls()
        try expect(view.earlyCooling && view.modeButtons?.modes.earlyCoolingSelected == true, "helper recovery discarded Cooler")
    }
    test("pause notification preserves intent and never writes a fan target") {
        let view = makeView()
        view.startEarlyCooling()
        SMCHelper.shared.commands = []
        EarlyCoolingController.pausedCoolingIDs = [view.fan.id]
        view.earlyCoolingStatusChanged(Notification(name: Notification.Name("StatsEarlyCoolingStatusChanged"), userInfo: ["id": view.fan.id, "paused": true]))
        try expect(view.earlyCooling && view.modeButtons?.modes.earlyCoolingSelected == true, "pause selected Automatic or erased intent")
        try expect(view.audioBadge?.stringValue == "Paused" && view.audioBadge?.isHidden == false, "pause state is invisible")
        try expect(SMCHelper.shared.commands.isEmpty, "UI raced the recovery coordinator")
        EarlyCoolingController.pausedCoolingIDs = []
        view.earlyCoolingStatusChanged(Notification(name: Notification.Name("StatsEarlyCoolingStatusChanged"), userInfo: ["id": view.fan.id, "paused": false]))
        try expect(view.audioBadge?.isHidden == true && view.earlyCooling, "successful recovery kept paused UI or lost intent")
    }
    test("explicit fan control disable still clears Cooler") {
        let view = makeView()
        view.startEarlyCooling()
        view.controlState = false
        view.setupControls()
        try expect(!view.earlyCooling, "explicit disable retained an enabled curve")
    }
    test("temporary audio change cancels pending slider before rendering") {
        let view = makeView()
        queueSlider(view, speed: 2900)
        EarlyCoolingController.audioCoolingIDs = [view.fan.id]
        view.audioCoolingChanged(Notification(name: Notification.Name("StatsAudioCoolingChanged"), userInfo: ["id": view.fan.id, "active": true]))
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "temporary curve was overwritten by queued Manual speed")
        try expect(view.modeButtons?.modes.earlyCoolingSelected == true && view.audioBadge?.isHidden == false, "temporary Cooler UI was not selected")
        try expect(view.fan.customMode == .forced && view.fan.customSpeed == 2900, "UI discarded saved Manual policy")
    }
    test("temporary end shows Manual target without issuing a UI hardware write") {
        let view = makeView()
        EarlyCoolingController.audioCoolingIDs = [view.fan.id]
        view.audioCoolingChanged(Notification(name: Notification.Name("StatsAudioCoolingChanged"), userInfo: ["id": view.fan.id, "active": true]))
        EarlyCoolingController.audioCoolingIDs = []
        view.audioCoolingChanged(Notification(name: Notification.Name("StatsAudioCoolingChanged"), userInfo: ["id": view.fan.id, "active": false]))
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "UI raced coordinator restoration")
        try expect(view.modeButtons?.modes.earlyCoolingSelected == false && view.audioBadge?.isHidden == true, "UI kept temporary badge")
    }
    test("synchronized speed changes preserve temporary Cooler and its saved Manual target") {
        let view = makeView { $0.syncState = true }
        view.fan.customSpeed = 2900
        EarlyCoolingController.audioCoolingIDs = [view.fan.id]
        view.audioCoolingChanged(Notification(name: Notification.Name("StatsAudioCoolingChanged"), userInfo: ["id": view.fan.id, "active": true]))
        view.syncFanSpeed(Notification(name: .syncFansControl, userInfo: ["speed": 4000]))
        view.syncFanSpeed(Notification(name: .syncFansControl, userInfo: ["percentage": 50]))
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "synchronized RPM interrupted temporary Cooler")
        try expect(view.modeButtons?.modes.earlyCoolingSelected == true, "synchronized RPM changed the selected mode")
        try expect(view.fan.customMode == .forced && view.fan.customSpeed == 2900, "synchronized RPM erased the saved Manual target")
    }
    test("recreated view cannot restore saved Manual over temporary Cooler") {
        let view = makeView()
        view.speedState = true
        EarlyCoolingController.audioCoolingIDs = [view.fan.id]
        view.restoreOnStartup()
        FanTestScheduler.advance(0.5)
        try expect(SMCHelper.shared.commands.isEmpty, "new view replayed Manual during rendering")
    }
    test("global reset guard treats temporary Cooler as an active curve") {
        let view = makeView()
        view.fan.mode = .automatic
        EarlyCoolingController.audioCoolingIDs = [view.fan.id]
        let popup = TestPopup(); popup.sensors = [.init()]; popup.list = ["fan": view]
        popup.checkFanModesAndResetFtst()
        try expect(SMCHelper.shared.commands.isEmpty, "popup cleared global override under temporary Cooler")
    }
    test("lid reset persists Automatic beneath temporary Cooler without changing presentation") {
        let view = makeView()
        EarlyCoolingController.audioCoolingIDs = [view.fan.id]
        view.resetFixedFanPolicy()
        try expect(view.fan.customMode == .automatic && view.modeButtons?.modes.earlyCoolingSelected == true, "lid policy was lost or temporary presentation changed")
    }
    test("user can explicitly select permanent Cooler from temporary presentation") {
        let view = makeView()
        EarlyCoolingController.audioCoolingIDs = [view.fan.id]
        view.startEarlyCooling()
        try expect(Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "temporary state suppressed explicit Cooler choice")
        try expect(view.fan.customMode == .automatic, "permanent Cooler retained a fixed saved policy")
    }
'''
summary = '    print("\\(total - failures)/'
if fixtures.count(summary) != 1:
    raise RuntimeError("Cannot insert the audio fan tests into the queue fixture")
fixtures = fixtures.replace(summary, tests + '\n' + summary)
with tempfile.TemporaryDirectory(prefix="stats-audio-fan-ui-") as directory:
    build = Path(directory)
    (build / "FanViewUnderTest.swift").write_text(production)
    (build / "Fixtures.swift").write_text(fixtures)
    (build / "main.swift").write_text("import Foundation\nexit(runFanSpeedQueueTests() ? 0 : 1)\n")
    env = dict(os.environ)
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-module-cache-path", os.environ.get("SWIFT_MODULECACHE_PATH", str(build / "cache")),
                    str(build / "Fixtures.swift"), str(build / "FanViewUnderTest.swift"), str(build / "main.swift"),
                    "-o", str(build / "tests")], check=True, env=env, timeout=120)
    subprocess.run([str(build / "tests")], check=True, env=env, timeout=30)
