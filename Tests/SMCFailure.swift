// Compiled only by run-fan-failure-tests.py, after replacing every IOKit call.
// These fixtures never open the real SMC driver or install a helper.
func configuredFakeSMC() -> FakeSMC {
    let fake = FakeSMC()
    fake.put("FNum", [1])
    fake.put("F0md", [1])
    fake.put("F0Md", [1])
    fake.put("FS! ", "ui16", [0, 1])
    fake.put("F0Tg", "flt ", Float(2000).bytes)
    fake.put("F0Mx", "flt ", Float(6000).bytes)
    fake.put("Ftst", [1])
    switch ProcessInfo.processInfo.environment["STATS_FAKE_SMC_CASE"] {
    case "mode-read-failure":
        fake.transportErrors = ["5:F0md", "5:F0Md", "5:FS! "]
    case "mode-probe-failure":
        fake.entries.removeValue(forKey: "F0Md")
        fake.transientFailures = ["5:F0md": 1]
    case "uppercase-success":
        fake.entries.removeValue(forKey: "F0md")
    case "mode-write-failure":
        fake.firmwareErrors = ["6:F0md": 1, "6:F0Md": 1, "6:FS! ": 1]
    case "target-write-failure":
        fake.firmwareErrors = ["6:F0Tg": 1]
    case "unsupported-target":
        fake.put("F0Tg", "ui8 ", [1])
    case "reset-failure":
        fake.firmwareErrors = ["6:Ftst": 1]
    case "fanless":
        fake.put("FNum", [0])
    case "invalid-count":
        fake.put("FNum", "flt ", Float.nan.bytes)
    case "unknown-mode":
        fake.put("F0md", [2])
        fake.put("F0Md", [2])
    case "legacy-mode":
        fake.entries.removeValue(forKey: "F0Md")
    case "three-automatic":
        fake.put("FNum", [3])
        for i in 0..<3 {
            fake.put("F\(i)md", [0])
            fake.put("F\(i)Md", [0])
        }
    default:
        break
    }
    return fake
}
