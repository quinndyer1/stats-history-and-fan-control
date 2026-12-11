// Run by test-early-cooling-controller.py against the production coordinator.
func audioManual(_ id: Int, speed: Int) {
    var fan = Fan(id: id)
    fan.customMode = .forced
    fan.customSpeed = speed
}
func audioUser(_ scenario: Scenario, id: Int, mode: String) {
    scenario.controller.userFanPolicyChanged(Notification(name: Notification.Name("StatsFanUserPolicyChanged"),
        userInfo: ["id": id, "mode": mode]))
}

test("audio overlay preserves saved Automatic and independent Manual target") {
    let scenario = Scenario()
    audioManual(1, speed: 3700)
    scenario.controller.setAudioRendering(true)
    try expect(EarlyCoolingController.audioCoolingIDs == Set([0, 1]), "both physical fans were not overlaid")
    try expect(Fan(id: 1).customMode == .forced && Fan(id: 1).customSpeed == 3700, "render start rewrote Manual")
    try expect(!Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "temporary Cooler became a saved choice")
    scenario.controller.setAudioRendering(false)
    try expect(SMCHelper.shared.fixedRestores.count == 1 && SMCHelper.shared.fixedRestores[0].id == 1 && SMCHelper.shared.fixedRestores[0].speed == 3700, "wrong per-fan restoration")
    SMCHelper.shared.completeFixed()
    try expect(!Store.shared.bool(key: "fan_1_audioCoolingInterrupted", defaultValue: true), "completed restoration kept crash marker")
    try expect(EarlyCoolingController.audioCoolingIDs.isEmpty, "finished render kept its UI badge")
}
test("audio restores two fixed fans independently including Off and Maximum") {
    let scenario = Scenario()
    audioManual(0, speed: 0)
    audioManual(1, speed: 6000)
    scenario.controller.setAudioRendering(true)
    scenario.controller.setAudioRendering(false)
    let targets = Dictionary(uniqueKeysWithValues: SMCHelper.shared.fixedRestores.map { ($0.id, $0.speed) })
    try expect(targets == [0: 0, 1: 6000], "Off or Maximum target was lost")
}
test("render completion does not turn a measured RPM into an unsaved fixed target") {
    for rpm in [0.0, 2400.0] {
        let scenario = Scenario()
        var fan = Fan(id: 0)
        fan.value = rpm
        fan.customMode = .forced
        fan.customSpeed = nil
        scenario.sensors[0] = fan
        scenario.controller.setAudioRendering(true)
        scenario.controller.setAudioRendering(false)
        try expect(SMCHelper.shared.fixedRestores.isEmpty && fan.customMode == .automatic, "measured RPM became a saved Manual or Off target")
    }
}
test("render restoration rejects a changed fan minimum before and during the handoff") {
    for inFlight in [false, true] {
        let scenario = Scenario()
        audioManual(0, speed: 2200)
        scenario.controller.setAudioRendering(true)
        var changed = Fan(id: 0)
        changed.minSpeed = 2600
        if !inFlight { scenario.sensors[0] = changed }
        scenario.controller.setAudioRendering(false)
        if inFlight {
            scenario.sensors[0] = changed
            SMCHelper.shared.completeFixed()
        }
        try expect(changed.customMode == .automatic && SMCHelper.shared.fixedRestores.isEmpty, "below-minimum target survived a range change")
        try expect(!SMCHelper.shared.commands.contains { $0.speed == 2200 }, "below-minimum speed reached hardware")
    }
}
test("repeated busy signals preserve ownership generation and original fixed target") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    let generation = scenario.controller.selections[0]?.generation
    let count = SMCHelper.shared.commands.count
    scenario.controller.setAudioRendering(true)
    try expect(scenario.controller.selections[0]?.generation == generation && SMCHelper.shared.commands.count == count, "duplicate active signal restarted curve")
    scenario.controller.setAudioRendering(false)
    try expect(SMCHelper.shared.fixedRestores.first?.speed == 2800, "overlapping busy signal recaptured hardware target")
}
test("already-selected Cooler retains its curve state across render") {
    let scenario = Scenario()
    scenario.choose(0)
    scenario.sample()
    let generation = scenario.controller.selections[0]?.generation
    let selection = scenario.controller.selections[0]?.curve
    scenario.controller.setAudioRendering(true)
    try expect(EarlyCoolingController.audioCoolingIDs == Set([1]), "saved Cooler was marked temporary")
    scenario.controller.setAudioRendering(false)
    try expect(scenario.controller.selections[0]?.generation == generation && scenario.controller.selections[0]?.curve.fraction == selection?.fraction, "render reset existing Cooler")
    try expect(Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "render end cleared existing Cooler")
}
test("user Automatic during rendering wins without disturbing other fan") {
    let scenario = Scenario()
    audioManual(0, speed: 2900)
    scenario.controller.setAudioRendering(true)
    audioUser(scenario, id: 0, mode: "automatic")
    var fan = Fan(id: 0); fan.customMode = .automatic
    scenario.controller.setAudioRendering(true)
    try expect(EarlyCoolingController.audioCoolingIDs == Set([1]), "busy signal retook user fan")
    scenario.controller.setAudioRendering(false)
    try expect(SMCHelper.shared.fixedRestores.isEmpty && fan.customMode == .automatic, "render completion undid user Automatic")
}
test("user Manual slider during rendering keeps latest target after final job") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    audioUser(scenario, id: 0, mode: "forced")
    audioManual(0, speed: 4200)
    scenario.controller.setAudioRendering(false)
    try expect(Fan(id: 0).customSpeed == 4200 && Fan(id: 0).customMode == .forced, "old snapshot overwrote latest user target")
    try expect(!SMCHelper.shared.fixedRestores.contains(where: { $0.id == 0 }), "user-owned fan received a restoration")
}
test("user can make temporary Cooler permanent without resetting curve") {
    let scenario = Scenario()
    scenario.controller.setAudioRendering(true)
    let generation = scenario.controller.selections[0]?.generation
    audioUser(scenario, id: 0, mode: "earlyCooling")
    scenario.choose(0)
    scenario.controller.setAudioRendering(false)
    try expect(scenario.controller.selections[0]?.generation == generation, "making Cooler permanent restarted its curve")
    try expect(Store.shared.bool(key: "fan_0_earlyCooling", defaultValue: false), "permanent Cooler choice disappeared")
}
test("a new render epoch can take a fan previously suppressed by user") {
    let scenario = Scenario()
    scenario.controller.setAudioRendering(true)
    audioUser(scenario, id: 0, mode: "automatic")
    scenario.controller.setAudioRendering(false)
    scenario.controller.setAudioRendering(true)
    try expect(EarlyCoolingController.audioCoolingIDs == Set([0, 1]), "previous busy epoch suppressed future render")
}
test("lid close invalidates underlying Manual while temporary Cooler continues awake") {
    let scenario = Scenario()
    audioManual(0, speed: 2900)
    scenario.controller.setAudioRendering(true)
    scenario.lidClosed = true
    scenario.controller.checkLidState()
    try expect(Fan(id: 0).customMode == .automatic, "overlay concealed Manual from lid reset")
    try expect(scenario.controller.selections[0] != nil && EarlyCoolingController.audioCoolingIDs.contains(0), "lid close stopped awake temporary Cooler")
    scenario.lidClosed = false
    scenario.controller.setAudioRendering(false)
    try expect(SMCHelper.shared.fixedRestores.isEmpty, "render end restored pre-lid Manual")
}
test("actual sleep invalidates Manual and suspends then resumes fresh temporary sampling") {
    let scenario = Scenario()
    audioManual(0, speed: 3000)
    scenario.controller.setAudioRendering(true)
    scenario.controller.willSleep()
    try expect(scenario.controller.suspended && Fan(id: 0).customMode == .automatic, "sleep failed to revoke fixed restoration")
    scenario.controller.didWake()
    scenario.sample()
    try expect(!scenario.controller.suspended && scenario.controller.selections[0] != nil, "awake renderer did not retain temporary policy")
    scenario.controller.setAudioRendering(false)
    try expect(SMCHelper.shared.fixedRestores.isEmpty, "wake restored pre-sleep Manual")
}
test("render ending while asleep never restores fixed target") {
    let scenario = Scenario()
    audioManual(0, speed: 3000)
    scenario.controller.setAudioRendering(true)
    scenario.controller.willSleep()
    scenario.controller.setAudioRendering(false)
    try expect(SMCHelper.shared.fixedRestores.isEmpty && EarlyCoolingController.audioCoolingIDs.isEmpty, "sleep completion restored fixed target")
}
test("unknown renderer failure restores Apple Automatic instead of Manual") {
    let scenario = Scenario()
    audioManual(0, speed: 3000)
    scenario.controller.setAudioRendering(true)
    scenario.controller.setAudioRendering(false, restoreFixed: false)
    try expect(Fan(id: 0).customMode == .automatic && SMCHelper.shared.fixedRestores.isEmpty, "unknown failure replayed Manual")
}
test("serious and critical thermal pressure block lower fixed restoration") {
    for level in [TestProcessInfo.ThermalState.serious, .critical] {
        let scenario = Scenario()
        audioManual(0, speed: 2500)
        scenario.controller.setAudioRendering(true)
        TestProcessInfo.processInfo.thermalState = level
        scenario.controller.setAudioRendering(false)
        try expect(Fan(id: 0).customMode == .automatic && SMCHelper.shared.fixedRestores.isEmpty, "thermal state restored Manual")
    }
}
test("closed or unknown lid state blocks fixed restoration even without transition") {
    for closed: Bool? in [true, nil] {
        let scenario = Scenario()
        audioManual(0, speed: 2800)
        scenario.controller.setAudioRendering(true)
        scenario.lidClosed = closed
        scenario.controller.setAudioRendering(false)
        try expect(Fan(id: 0).customMode == .automatic && SMCHelper.shared.fixedRestores.isEmpty, "uncertain lid restored fixed target")
    }
}
test("failed fixed restoration falls back to Automatic and clears marker") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    scenario.controller.setAudioRendering(false)
    SMCHelper.shared.completeFixed(success: false)
    try expect(Fan(id: 0).customMode == .automatic && !Store.shared.bool(key: "fan_0_audioCoolingInterrupted", defaultValue: true), "failed restore left fixed policy armed")
}
test("user change cancels delayed fixed restore without resetting new user policy") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    scenario.controller.setAudioRendering(false)
    audioUser(scenario, id: 0, mode: "forced")
    audioManual(0, speed: 4100)
    let count = SMCHelper.shared.commands.count
    SMCHelper.shared.completeFixed()
    try expect(SMCHelper.shared.commands.count == count && Fan(id: 0).customSpeed == 4100 && Fan(id: 0).customMode == .forced, "late restoration overtook new user choice")
}
test("lid close cancels delayed fixed restore before next hardware stage") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    scenario.controller.setAudioRendering(false)
    scenario.lidClosed = true
    scenario.controller.checkLidState()
    SMCHelper.shared.completeFixed()
    try expect(Fan(id: 0).customMode == .automatic, "delayed restore resurrected Manual after lid close")
    try expect(!SMCHelper.shared.commands.contains(where: { $0.speed == 2800 }), "late fixed hardware stage was sent")
}
test("new render cancels old fixed restoration without reverting new curve") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    scenario.controller.setAudioRendering(false)
    scenario.controller.setAudioRendering(true)
    let count = SMCHelper.shared.commands.count
    SMCHelper.shared.completeFixed()
    try expect(SMCHelper.shared.commands.count == count && EarlyCoolingController.audioCoolingIDs.contains(0), "old completion reset new render")
}
test("temporary helper failure preserves render Cooler but revokes unsafe Manual restoration") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    scenario.controller.pause(0, reason: "test helper outage")
    scenario.controller.setAudioRendering(true)
    try expect(Fan(id: 0).customMode == .automatic && EarlyCoolingController.audioCoolingIDs.contains(0) && scenario.controller.selections[0] != nil, "failure replayed Manual or lost render ownership")
    scenario.controller.setAudioRendering(false)
    try expect(!SMCHelper.shared.fixedRestores.contains(where: { $0.id == 0 }), "failure retained fixed restoration")
}
test("shutdown returns temporarily overridden fixed targets to Automatic") {
    let scenario = Scenario()
    audioManual(0, speed: 2800)
    scenario.controller.setAudioRendering(true)
    scenario.controller.shutdown()
    try expect(Fan(id: 0).customMode == .automatic && EarlyCoolingController.audioCoolingIDs.isEmpty, "shutdown retained temporary policy")
    try expect(SMCHelper.shared.fixedRestores.isEmpty, "shutdown restored Manual")
}
test("interrupted render recovery revokes fixed restoration before views initialize") {
    audioManual(0, speed: 2800)
    Store.shared.set(key: "fan_0_audioCoolingInterrupted", value: true)
    EarlyCoolingController.recoverAudioRenderingBeforeSetup(sensors: [Fan(id: 0), Fan(id: 1)])
    try expect(Fan(id: 0).customMode == .automatic && Fan(id: 0).customSpeed == 2800, "recovery replayed fixed policy or lost remembered slider")
    try expect(!Store.shared.bool(key: "fan_0_audioCoolingInterrupted", defaultValue: true), "recovery did not consume marker")
    try expect(SMCHelper.shared.commands == [.init(id: 0, speed: nil, automatic: true)], "recovery did not request helper Auto")
}
test("disabled module, disabled control, or missing helper cannot activate temporary Cooler") {
    for unavailable in 0..<3 {
        let scenario = Scenario()
        if unavailable == 0 { scenario.enabled = false }
        if unavailable == 1 { Store.shared.set(key: "Sensors_fanControl", value: false) }
        if unavailable == 2 { SMCHelper.shared.isInstalled = false }
        scenario.controller.setAudioRendering(true)
        try expect(EarlyCoolingController.audioCoolingIDs.isEmpty, "disabled fan control was activated")
        scenario.controller.setAudioRendering(false, restoreFixed: false)
        Store.shared.set(key: "Sensors_fanControl", value: true)
        SMCHelper.shared.isInstalled = true
    }
}
test("existing timer polls audio activity even with no Cooler selections") {
    let scenario = Scenario()
    var count = 0
    scenario.controller.audioActivityPoll = { count += 1 }
    scenario.controller.tick()
    try expect(count == 1 && scenario.controller.selections.isEmpty, "audio polling depended on selected fan curve")
}
test("live view receives cancellation before each first temporary hardware command") {
    let scenario = Scenario()
    var cancellations: Set<Int> = []
    var ordered = true
    TestNotificationCenter.default.onPost = { notification in
        guard notification.name.rawValue == "StatsAudioCoolingChanged", notification.userInfo?["active"] as? Bool == true,
              let id = notification.userInfo?["id"] as? Int else { return }
        ordered = ordered && !SMCHelper.shared.commands.contains(where: { $0.id == id })
        cancellations.insert(id)
    }
    scenario.controller.setAudioRendering(true)
    try expect(ordered && cancellations == Set([0, 1]), "hardware request preceded UI queue cancellation")
}
test("invalid live fan range or value during completion cannot trap or restore Manual") {
    for invalid in [Double.nan, .infinity, -.infinity] {
        let scenario = Scenario()
        audioManual(0, speed: 2800)
        scenario.controller.setAudioRendering(true)
        var changed = Fan(id: 0); changed.maxSpeed = invalid
        scenario.sensors[0] = changed
        scenario.controller.setAudioRendering(false)
        try expect(Fan(id: 0).customMode == .automatic && SMCHelper.shared.fixedRestores.isEmpty, "invalid range reached an integer conversion or restoration")
    }
}
test("temperature pressure or invalid sensor value cancels an in-flight fixed restoration") {
    for invalidRange in [false, true] {
        let scenario = Scenario()
        audioManual(0, speed: 2800)
        scenario.controller.setAudioRendering(true)
        scenario.controller.setAudioRendering(false)
        if invalidRange {
            var changed = Fan(id: 0); changed.value = .nan
            scenario.sensors[0] = changed
        } else { TestProcessInfo.processInfo.thermalState = .critical }
        SMCHelper.shared.completeFixed()
        try expect(Fan(id: 0).customMode == .automatic, "changed safety context permitted delayed fixed restoration")
        try expect(!SMCHelper.shared.commands.contains(where: { $0.speed == 2800 }), "canceled restore submitted a hardware target")
        TestProcessInfo.processInfo.thermalState = .nominal
    }
}
