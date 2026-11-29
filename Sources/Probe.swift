import Foundation

/// One unit of collection. The whole collector is this table plus a scheduler that
/// honours each probe's cadence; there are no per-probe timers.
struct Probe {
    let name: String
    let interval: TimeInterval
    let run: (inout Snapshot) throws -> Void
}

final class Collector {
    private let queue = DispatchQueue(label: "com.winson.serverhealth.probes")
    private let lock = NSLock()

    /// Working copy, touched only on `queue`.
    private var working = Snapshot()
    /// Last published snapshot, read by the UI under `lock`.
    private var published = Snapshot()

    private var lastRun: [String: Date] = [:]

    // Scheduler state, touched only on `queue`.
    private var previousCPU: CPUTicks?
    private var previousNet: (rx: UInt64, tx: UInt64, at: Date)?
    private var driveList: [(bsd: String, model: String)] = []
    private var hidClient: UnsafeMutableRawPointer?
    private var hidSamples: [HIDSample] = Array(repeating: HIDSample(), count: 512)
    private var timer: DispatchSourceTimer?

    private lazy var probes: [Probe] = [
        Probe(name: "cpu", interval: 1, run: cpuProbe),
        Probe(name: "mem", interval: 1, run: memProbe),
        Probe(name: "net", interval: 1, run: netProbe),
        Probe(name: "link", interval: 15, run: linkProbe),
        Probe(name: "volumes", interval: 5, run: volumesProbe),
        Probe(name: "raid", interval: 15, run: raidProbe),
        Probe(name: "soc", interval: 2, run: socProbe),
        Probe(name: "diskset", interval: 60, run: disksetProbe),
        Probe(name: "drives", interval: 60, run: drivesProbe),
    ]

    // MARK: Publishing

    func current() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    private func publish() {
        working.updated = Date()
        lock.lock()
        published = working
        lock.unlock()
    }

    // MARK: Scheduling

    func start() {
        queue.async {
            self.timer?.cancel()
            self.lastRun.removeAll()
            self.runDue(force: true)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            timer.setEventHandler { self.runDue(force: false) }
            timer.resume()
            self.timer = timer
        }
    }

    /// One pass over every probe, blocking. Used by the CLI modes.
    func runOnce() {
        queue.sync {
            self.lastRun.removeAll()
            self.runDue(force: true)
        }
    }

    private func runDue(force: Bool) {
        let now = Date()
        for probe in probes where force || now.timeIntervalSince(lastRun[probe.name] ?? .distantPast) >= probe.interval {
            lastRun[probe.name] = now
            var next = working
            do {
                try probe.run(&next)
                working = next
                working.probeErrors.removeAll { $0.hasPrefix(probe.name + ": ") }
            } catch {
                let message = error.localizedDescription
                working.probeErrors.removeAll { $0.hasPrefix(probe.name + ": ") }
                working.probeErrors.append("\(probe.name): \(message)")
            }
        }
        publish()
    }

    // MARK: Probes

    private func cpuProbe(_ snapshot: inout Snapshot) throws {
        var current = try Self.hostCPUTicks()
        if previousCPU == nil {
            // No delta yet: take a one-second baseline, the same window `top` averages.
            Thread.sleep(forTimeInterval: 1.0)
            previousCPU = current
            current = try Self.hostCPUTicks()
        }
        guard let previous = previousCPU else { return }
        previousCPU = current

        let busy = Double((current.user &- previous.user) &+ (current.system &- previous.system) &+ (current.nice &- previous.nice))
        let idle = Double(current.idle &- previous.idle)
        let total = busy + idle
        if total > 0 {
            snapshot.cpuPercent = (busy / total) * 100
        }

        var history = snapshot.cpuHistory
        history.append(snapshot.cpuPercent)
        snapshot.cpuHistory = history.count > 60 ? Array(history.suffix(60)) : history

        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 {
            snapshot.load = load
        }
    }

    private func memProbe(_ snapshot: inout Snapshot) throws {
        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else {
            throw ShellError(message: "host_page_size failed")
        }

        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            throw ShellError(message: "host_statistics64: \(result)")
        }

        let totalBytes = Double(Self.sysctlUInt64("hw.memsize") ?? 0)
        let page = Double(pageSize)
        // Matches what `top` reports as used: everything that is neither free nor purgeable.
        // free_count already includes the speculative pages that `vm_stat` prints separately.
        let freePages = Double(stats.free_count &+ stats.purgeable_count)
        let usedPages = max(Double(totalBytes) / page - freePages, 0)

        snapshot.mem.totalGB = totalBytes / 1_073_741_824
        snapshot.mem.usedGB = usedPages * page / 1_073_741_824
        snapshot.mem.compressedGB = Double(stats.compressor_page_count) * page / 1_073_741_824
        snapshot.mem.swapUsedGB = Double(Self.swapUsedBytes()) / 1_073_741_824
        snapshot.mem.pressure = Self.memoryPressure()
    }

    private func netProbe(_ snapshot: inout Snapshot) throws {
        var counters = try Self.interfaceCounters(snapshot.net.iface)
        if previousNet == nil {
            // No delta yet: baseline, wait briefly, and report a real rate.
            previousNet = (counters.rx, counters.tx, Date())
            Thread.sleep(forTimeInterval: 0.4)
            counters = try Self.interfaceCounters(snapshot.net.iface)
        }
        if let previous = previousNet {
            let elapsed = max(Date().timeIntervalSince(previous.at), 0.05)
            snapshot.net.rxBps = Double(counters.rx &- previous.rx) / elapsed
            snapshot.net.txBps = Double(counters.tx &- previous.tx) / elapsed
        }
        previousNet = (counters.rx, counters.tx, Date())
    }

    /// Link state is cheap to read but only changes on cable events, hence 15 s.
    private func linkProbe(_ snapshot: inout Snapshot) throws {
        let text = try Shell.run("/sbin/ifconfig", [snapshot.net.iface], deadline: 5)
        var up = false
        var ipv4: String?
        var linkMbps: Int?
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("status:") {
                up = trimmed.contains("active")
            } else if trimmed.hasPrefix("inet ") {
                ipv4 = trimmed.split(separator: " ").dropFirst().first.map(String.init)
            } else if trimmed.hasPrefix("media:") {
                linkMbps = Self.mediaMbps(trimmed)
            }
        }
        snapshot.net.up = up
        snapshot.net.ipv4 = ipv4
        snapshot.net.linkMbps = up ? linkMbps : nil
    }

    private static let volumeTable: [(name: String, mount: String)] = [
        ("Internal", "/"),
        ("Data", "/Volumes/Data"),
    ]

    private func volumesProbe(_ snapshot: inout Snapshot) throws {
        var volumes: [Volume] = []
        var lastError: String?
        for entry in Self.volumeTable {
            guard FileManager.default.fileExists(atPath: entry.mount) else {
                if entry.mount != "/" { lastError = "\(entry.mount) is not mounted" }
                continue
            }
            let url = URL(fileURLWithPath: entry.mount)
            do {
                let values = try url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                             .volumeAvailableCapacityForImportantUsageKey])
                let total = Int64(values.volumeTotalCapacity ?? 0)
                let available = values.volumeAvailableCapacityForImportantUsage ?? 0
                volumes.append(Volume(name: entry.name, mount: entry.mount,
                                      usedBytes: max(total - available, 0), totalBytes: total))
            } catch {
                lastError = "\(entry.mount): \(error.localizedDescription)"
            }
        }
        snapshot.volumes = volumes
        if volumes.isEmpty, let lastError { throw ShellError(message: lastError) }
    }

    private func raidProbe(_ snapshot: inout Snapshot) throws {
        let text = try Shell.run("/usr/sbin/diskutil", ["appleRAID", "list"], deadline: 5)
        snapshot.raid = Self.parseRaid(text)
    }

    private func socProbe(_ snapshot: inout Snapshot) throws {
        if hidClient == nil {
            hidClient = hid_open()
        }
        guard hidClient != nil else {
            throw ShellError(message: "IOHID event system unavailable")
        }

        let count = hidSamples.withUnsafeMutableBufferPointer { buffer in
            hid_temps(buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { throw ShellError(message: "no temperature services") }

        var dies: [(String, Double)] = []
        var nand: Double?
        var battery: Double?
        var seen = Set<String>()
        for index in 0..<Int(count) {
            let name = Self.name(of: hidSamples[index])
            guard seen.insert(name).inserted else { continue }
            let value = hidSamples[index].value
            if name.hasPrefix("PMU tdie") {
                dies.append((String(name.dropFirst("PMU ".count)), value))
            } else if name == "NAND CH0 temp" {
                nand = value
            } else if name.hasPrefix("gas gauge") {
                battery = value
            }
        }
        dies.sort { Self.numericSuffix($0.0) < Self.numericSuffix($1.0) }

        var soc = SoC()
        soc.dies = dies
        soc.nand = nand
        soc.battery = battery
        snapshot.soc = soc
    }

    /// The physical drive list changes only on attach, so it is refreshed once a minute;
    /// `drives` reads temperatures from it in between.
    private func disksetProbe(_ snapshot: inout Snapshot) throws {
        let text = try Shell.run("/usr/sbin/system_profiler", ["SPNVMeDataType", "-json"], deadline: 5)
        guard let data = text.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let controllers = root["SPNVMeDataType"] as? [[String: Any]] else {
            throw ShellError(message: "unexpected system_profiler output")
        }
        var list: [(bsd: String, model: String)] = []
        for controller in controllers {
            for item in controller["_items"] as? [[String: Any]] ?? [] {
                guard let bsd = item["bsd_name"] as? String else { continue }
                let model = (item["_name"] as? String ?? "unknown").trimmingCharacters(in: .whitespaces)
                list.append((bsd, model))
            }
        }
        guard !list.isEmpty else { throw ShellError(message: "no NVMe drives reported") }
        driveList = list.sorted { Self.diskIndex($0.bsd) < Self.diskIndex($1.bsd) }
    }

    private static let smartctl = "/opt/homebrew/bin/smartctl"

    private func drivesProbe(_ snapshot: inout Snapshot) throws {
        guard FileManager.default.isExecutableFile(atPath: Self.smartctl) else {
            throw ShellError(message: "\(Self.smartctl) is not installed")
        }
        let started = Date()
        var drives: [Drive] = []
        for entry in driveList {
            if Date().timeIntervalSince(started) > 20 {
                throw DeadlineError(command: "smartctl: 20 s budget spent before \(entry.bsd)")
            }
            let text = try Shell.run("/usr/bin/sudo", ["-n", Self.smartctl, "-A", "/dev/\(entry.bsd)"], deadline: 10)
            let parsed = Self.parseSmart(text)
            drives.append(Drive(bsd: entry.bsd, model: entry.model,
                                composite: parsed.composite, sensors: parsed.sensors,
                                smartOK: parsed.ok))
        }
        snapshot.drives = drives
    }

    static func parseSmart(_ text: String) -> (composite: Double?, sensors: [Double], ok: Bool) {
        var composite: Double?
        var sensors: [Double] = []
        var ok = true
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Temperature:") {
                composite = Self.number(afterColonIn: trimmed)
            } else if trimmed.hasPrefix("Temperature Sensor") {
                if let value = Self.number(afterColonIn: trimmed) {
                    sensors.append(value)
                }
            } else if trimmed.hasPrefix("Critical Warning:") {
                let value = trimmed.split(separator: " ").last ?? "0x0"
                ok = (Int(value.dropFirst(2), radix: 16) ?? 0) == 0
            }
        }
        return (composite, sensors, ok)
    }

    private static func number(afterColonIn line: String) -> Double? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let digits = line[line.index(after: colon)...].drop { !$0.isNumber }
        let number = digits.prefix { $0.isNumber || $0 == "." }
        return Double(number)
    }

    private static func diskIndex(_ bsd: String) -> Int {
        Int(bsd.dropFirst("disk".count)) ?? 0
    }

    // MARK: Parsers and raw reads
    static func parseRaid(_ text: String) -> [RaidSet] {
        var sets: [RaidSet] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let fields = trimmed.split(separator: " ", omittingEmptySubsequences: true)
            if trimmed.hasPrefix("Name:") {
                sets.append(RaidSet(name: Self.value(after: "Name:", in: trimmed),
                                    kind: "", status: "", online: 0, total: 0))
            } else if trimmed.hasPrefix("Type:"), !sets.isEmpty {
                sets[sets.count - 1].kind = Self.value(after: "Type:", in: trimmed)
            } else if trimmed.hasPrefix("Status:"), !sets.isEmpty {
                sets[sets.count - 1].status = Self.value(after: "Status:", in: trimmed)
            } else if !sets.isEmpty, Int(fields.first ?? "") != nil, fields.count >= 4 {
                sets[sets.count - 1].total += 1
                if fields[3] == "Online" {
                    sets[sets.count - 1].online += 1
                }
            }
        }
        return sets.sorted {
            if ($0.kind == "Stripe") != ($1.kind == "Stripe") { return $1.kind == "Stripe" }
            return $0.name < $1.name
        }
    }

    private static func value(after key: String, in line: String) -> String {
        line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
    }

    static func mediaMbps(_ media: String) -> Int? {
        let table = [("10Gbase", 10_000), ("5Gbase", 5_000), ("2.5Gbase", 2_500),
                     ("1000base", 1_000), ("100base", 100), ("10base", 10)]
        for (needle, mbps) in table where media.localizedCaseInsensitiveContains(needle) {
            return mbps
        }
        return nil
    }

    static func interfaceCounters(_ name: String) throws -> (rx: UInt64, tx: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else {
            throw ShellError(message: "sysctl NET_RT_IFLIST2 sizing failed")
        }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0 else {
            throw ShellError(message: "sysctl NET_RT_IFLIST2 failed")
        }

        var result: (rx: UInt64, tx: UInt64)?
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset < length {
                let header = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: if_msghdr2.self)
                let size = Int(header.pointee.ifm_msglen)
                if size == 0 { break }
                if Int32(header.pointee.ifm_type) == RTM_IFINFO2 {
                    var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
                    if if_indextoname(UInt32(header.pointee.ifm_index), &nameBuffer) != nil,
                       String(cString: nameBuffer) == name {
                        result = (header.pointee.ifm_data.ifi_ibytes, header.pointee.ifm_data.ifi_obytes)
                    }
                }
                offset += size
            }
        }
        guard let result else {
            throw ShellError(message: "interface \(name) not found")
        }
        return result
    }

    private static func name(of sample: HIDSample) -> String {
        var copy = sample.name
        let size = MemoryLayout.size(ofValue: copy)
        return withUnsafePointer(to: &copy) {
            $0.withMemoryRebound(to: CChar.self, capacity: size) {
                String(cString: $0)
            }
        }
    }

    private static func numericSuffix(_ text: String) -> Int {
        Int(text.drop { !$0.isNumber }) ?? 0
    }

    // MARK: System reads
    struct CPUTicks {
        var user: UInt32
        var system: UInt32
        var idle: UInt32
        var nice: UInt32
    }

    static func hostCPUTicks() throws -> CPUTicks {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            throw ShellError(message: "host_statistics(HOST_CPU_LOAD_INFO): \(result)")
        }
        return CPUTicks(user: info.cpu_ticks.0, system: info.cpu_ticks.1, idle: info.cpu_ticks.2, nice: info.cpu_ticks.3)
    }

    static func sysctlUInt64(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    static func swapUsedBytes() -> UInt64 {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return 0 }
        return usage.xsu_used
    }

    static func memoryPressure() -> String? {
        switch sysctlUInt64("kern.memorystatus_vm_pressure_level") {
        case 1: return "Normal"
        case 2: return "Warning"
        case 4: return "Critical"
        default: return nil
        }
    }
}
