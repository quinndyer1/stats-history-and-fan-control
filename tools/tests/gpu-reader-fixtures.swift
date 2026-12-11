// The parser runs without IOKit, database, widgets or timers.
public protocol RemoteType { func remote() -> String? }
typealias IOReportSubscriptionRef = Int
struct gpu_s { let vendor: String; let name: String? }
struct SystemKit {
    static let shared = SystemKit()
    var device: SystemKit { self }
    var info: SystemKit { self }
    var platform: String? { nil }
    let gpu: [gpu_s]? = [gpu_s(vendor: "sppci_vendor_Apple", name: "Test GPU")]
}

class Reader<T> {
    var log = ""
    var snapshots: [T] = []
    func callback(_ value: T) { snapshots.append(value) }
    func setup() {}
    func read() {}
}

extension InfoReader {
    func setupANE() {}
    func setupFrames() {}
    func readANEPower() -> Double? { 2 }
    func readFrames() -> Double? { 60 }
}
extension String {
    func removedRegexMatches(pattern: String, replaceWith replacement: String) -> String {
        replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }
}
func maxANEPower(for platform: String?) -> Double { 8 }
func error(_ message: String, log: String) {}
func sysctlByName(_ name: String) -> Int64 { 2048 }
let kIOAcceleratorClassName = "test"
var reports: [NSDictionary]?
func fetchIOService(_ name: String) -> [NSDictionary]? {
    if name == "IOPCIDevice" {
        return [
            ["IOName": "display", "device-id": Data(), "vendor-id": Data([1])],
            ["IOName": "display", "device-id": Data([0x34, 0x12]), "vendor-id": Data([2, 16, 0, 0]),
             "model": Data("AMD Test Card".utf8)]
        ]
    }
    return reports
}

var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
    checks += 1
}

let reader = InfoReader()
reader.setup()
func sample(_ accelerators: [NSDictionary]) -> GPUs {
    reports = accelerators
    reader.read()
    return reader.snapshots.last!
}
func apple(_ stats: [String: Int]) -> NSDictionary {
    ["IOClass": "AGXAccelerator", "PerformanceStatistics": stats]
}

let integrated = apple(["Device Utilization %": 45, "In use system memory": 8000,
                        "Renderer Utilization %": 12, "Tiler Utilization %": 33])
let external: NSDictionary = ["IOClass": "AMDAccelerator", "Removable": true, "IOPCIMatch": "0x12341002",
                              "PerformanceStatistics": ["GPU Activity(%)": 92]]
let original = sample([integrated, external])
check(original.active().count == 2 && original.active().first?.type == "e", "Active eGPU can lead by load")
check(original.list[1].model == "Test Card" && original.list[1].id == "AMD Test Card #1", "Preserve PCI identity")
let gpu = original.list[0]
check(gpu.id.isEmpty && gpu.model == "Test GPU" && gpu.utilization == 0.45, "Preserve integrated identity")
check(gpu.memory == 8000 && gpu.memoryLimit == 2048, "Memory was reported")
#if arch(arm64)
check(gpu.aneUtilization == 0.25 && gpu.fps == 60, "Apple counters are retained")
check(original.list[1].fps == nil && original.list[1].aneUtilization == nil, "Apple counters stay on Apple GPUs")
#endif

let next = sample([apple(["Device Utilization %": 0])])
check(next.list.count == 1 && next.active().first?.utilization == 0, "Removed GPU disappears and real zero survives")
check(next.list[0].memory == nil && next.list[0].memoryLimit == nil, "Missing memory cannot become a new sample")
check(next.list[0].renderUtilization == nil && next.list[0].tilerUtilization == nil, "Missing counters stay absent")
check(original.list.count == 2 && original.list[0].memory == 8000, "A later read cannot mutate an old snapshot")
check(sample([apple([:])]).active().isEmpty, "Missing utilization excludes stale readings")
check(sample([["IOClass": "AGXAccelerator"]]).list.isEmpty, "An incomplete report does not reuse old data")

let invalid = sample([apple(["Device Utilization %": -1, "In use system memory": Int.max])]).list[0]
check(invalid.utilization == nil && invalid.memory == nil, "Reject invalid percentages and unrepresentable byte counts")
let high = sample([apple(["GPU Activity(%)": 130, "In use system memory": -1])]).list[0]
check(high.utilization == 1 && high.memory == nil, "Bound percentages and ignore negative memory")
let offline: NSDictionary = ["IOClass": "AMDAccelerator", "AGCInfo": ["poweredOffByAGC": 1],
                             "PerformanceStatistics": ["GPU Activity(%)": 82]]
let hotPlug = sample([offline, integrated, offline])
check(Set(hotPlug.list.map(\.id)).count == 3, "Unknown PCI entries have distinct histories")
check(hotPlug.active().count == 1 && hotPlug.active().first?.id == gpu.id, "Powered-off GPUs stay inactive")
let beforeFailure = reader.snapshots.count
reports = nil
reader.read()
check(reader.snapshots.count == beforeFailure, "An IOKit failure does not emit a stale observation")
print("PASS: \(checks) GPU snapshot and history freshness checks")
