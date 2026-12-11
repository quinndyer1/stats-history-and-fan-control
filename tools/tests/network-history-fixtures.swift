// Deterministic inputs for the production read loop. Never open a network interface.
final class UsageReader {
    var bandwidthSample: ((Int64?, Int64?, Date) -> Void)?
    let readLock = NSLock(), variablesQueue = DispatchQueue()
    var interfaceID = "en0", lastInterfaceID = ""
    var reader = "interface", lastReader: String?
    var lastDetailsReadTS = Date.distantPast
    var interval: Double? = 1
    var vpnConnection = false, VPNMode = true
    var reachability = Reachability()
    struct Reachability { var isReachable = true }
    var _usage = Network_Usage()
    var previousCounters: Bandwidth?
    var counters: Bandwidth?
    func checkUsageReset() {}
    func resetWiFiDetails() {}
    func requestDetails() {}
    func readInterfaceBandwidth() -> Bandwidth? { counters }
    func readInterfaceStatus() {}
    func readProcessBandwidth() -> Bandwidth? { counters }
    func callback(_ usage: Network_Usage) { popup.usageCallback(usage) }
}

final class Network {
    let usageReader: UsageReader?
    let popupView = popup
    var enabled = true
    init(_ reader: UsageReader) {
        self.usageReader = reader
        connectHistory()
    }
}

let reader = UsageReader()
let network = Network(reader)
func sample(_ upload: Int64?, _ download: Int64?, out: Int64? = nil, incoming: Int64? = nil) {
    store.points.removeAll()
    if let upload, let download {
        reader.counters = Bandwidth(upload: upload, download: download)
    } else {
        reader.counters = nil
    }
    reader.read()
    precondition(store.points["net.bandwidth.out"] == out.map(Double.init))
    precondition(store.points["net.bandwidth.in"] == incoming.map(Double.init))
    precondition(reader._usage.bandwidth.upload == out ?? 0)
    precondition(reader._usage.bandwidth.download == incoming ?? 0)
}

sample(20, 30)
sample(33, 47, out: 13, incoming: 17)
sample(33, 47, out: 0, incoming: 0) // A valid idle interval is observable.
sample(1, 52, incoming: 5)
sample(3, 1, out: 2)
sample(nil, nil)
sample(20, 30)
reader.interfaceID = "en1"
sample(22, 33)
reader.reader = "process"
sample(24, 37)
reader.reachability.isReachable = false
sample(25, 38)
reader.reachability.isReachable = true
sample(26, 40)
reader.vpnConnection = true
sample(36, 44, out: 5, incoming: 2)
precondition(reader._usage.total.upload == 25 && reader._usage.total.download == 26)
reader.vpnConnection = false
sample(12_500_000_036, 12_500_000_045, out: 12_500_000_000)
sample(.min, .min)
sample(.max, .max)
print("PASS network history gaps, measured idle, per-direction resets, VPN totals and 100 Gbps limit")
