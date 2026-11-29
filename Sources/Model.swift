import Foundation

struct Volume {
    var name: String
    var mount: String
    var usedBytes: Int64
    var totalBytes: Int64
}

struct RaidSet {
    var name: String
    var kind: String
    var status: String
    var online: Int
    var total: Int
}

struct SoC {
    var dies: [(String, Double)] = []
    var nand: Double?
    var battery: Double?

    var maxDie: Double? { dies.map(\.1).max() }
}

struct Drive {
    var bsd: String
    var model: String
    var composite: Double?
    var sensors: [Double] = []
    var smartOK: Bool = true
}

struct Mem {
    var usedGB: Double = 0
    var totalGB: Double = 0
    var compressedGB: Double = 0
    var swapUsedGB: Double = 0
    var pressure: String?
}

struct Net {
    var iface: String = "en7"
    var up: Bool = false
    var linkMbps: Int?
    var ipv4: String?
    var rxBps: Double = 0
    var txBps: Double = 0
}

struct Snapshot {
    var cpuPercent: Double = 0
    var cpuHistory: [Double] = []
    var load: [Double] = [0, 0, 0]
    var mem = Mem()
    var volumes: [Volume] = []
    var raid: [RaidSet] = []
    var soc = SoC()
    var drives: [Drive] = []
    var net = Net()
    var updated = Date.distantPast
    var probeErrors: [String] = []
}

// MARK: - JSON (for --dump)

struct DieSample: Encodable {
    var name: String
    var celsius: Double
}

struct SoCReport: Encodable {
    var dies: [DieSample]
    var maxDie: Double?
    var nand: Double?
    var battery: Double?
}

extension Volume: Encodable {}
extension RaidSet: Encodable {}
extension Drive: Encodable {}
extension Mem: Encodable {}
extension Net: Encodable {}

extension SoC {
    var report: SoCReport {
        SoCReport(dies: dies.map { DieSample(name: $0.0, celsius: $0.1) },
                  maxDie: maxDie, nand: nand, battery: battery)
    }
}

extension Snapshot: Encodable {
    private enum CodingKeys: String, CodingKey {
        case cpuPercent, cpuHistory, load, mem, volumes, raid, soc, drives, net, updated, probeErrors
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cpuPercent, forKey: .cpuPercent)
        try container.encode(cpuHistory, forKey: .cpuHistory)
        try container.encode(load, forKey: .load)
        try container.encode(mem, forKey: .mem)
        try container.encode(volumes, forKey: .volumes)
        try container.encode(raid, forKey: .raid)
        try container.encode(soc.report, forKey: .soc)
        try container.encode(drives, forKey: .drives)
        try container.encode(net, forKey: .net)
        try container.encode(ISO8601DateFormatter().string(from: updated), forKey: .updated)
        try container.encode(probeErrors, forKey: .probeErrors)
    }

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
