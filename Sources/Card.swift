import SwiftUI

final class Store: ObservableObject {
    @Published var snapshot = Snapshot()
}

private let textDim = Color.white.opacity(0.55)
private let textFaint = Color.white.opacity(0.38)
private let cooled = Color(red: 0.36, green: 0.85, blue: 0.47)
private let warm = Color(red: 0.98, green: 0.72, blue: 0.25)
private let hot = Color(red: 0.96, green: 0.32, blue: 0.32)
private let track = Color.white.opacity(0.13)
private let spark = Color(red: 0.35, green: 0.75, blue: 1.0)

private func temperatureColor(_ celsius: Double) -> Color {
    celsius > 80 ? hot : (celsius >= 70 ? warm : cooled)
}

/// macOS numbers: 1024-based, labelled TB/GB.
private func size(_ value: Double) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var scaled = value
    var unit = 0
    while scaled >= 1024, unit < units.count - 1 {
        scaled /= 1024
        unit += 1
    }
    return String(format: scaled >= 100 ? "%.0f %@" : "%.1f %@", scaled, units[unit])
}

private func bar(fraction: Double, color: Color) -> some View {
    GeometryReader { geometry in
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(track)
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: max(2, geometry.size.width * min(max(fraction, 0), 1)))
        }
    }
    .frame(height: 3)
}

struct CardView: View {
    @ObservedObject var store: Store

    private var snapshot: Snapshot { store.snapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            cpu
            memory
            storage
            raid
            temperatures
            network
            footer
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundColor(.white)
        .padding(12)
        .frame(width: 380, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.black.opacity(0.72))
        )
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Host.name).font(.system(size: 12, weight: .semibold, design: .monospaced))
            Spacer()
            Text("up \(Host.uptime)").foregroundColor(textDim)
        }
    }

    private var cpu: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("CPU").foregroundColor(textDim)
                Text(String(format: "%.0f%%", snapshot.cpuPercent)).fontWeight(.semibold)
                Spacer()
                Text(String(format: "load %.2f %.2f %.2f",
                            snapshot.load[0], snapshot.load[1], snapshot.load[2]))
                    .foregroundColor(textDim)
                    .font(.system(size: 10, design: .monospaced))
            }
            Sparkline(values: snapshot.cpuHistory)
        }
    }

    private var memory: some View {
        let mem = snapshot.mem
        let fraction = mem.totalGB > 0 ? mem.usedGB / mem.totalGB : 0
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("MEM").foregroundColor(textDim)
                Text(String(format: "%.1f / %.0f GB", mem.usedGB, mem.totalGB)).fontWeight(.semibold)
                if let pressure = mem.pressure {
                    Text(pressure).foregroundColor(pressure == "Normal" ? cooled : warm)
                }
                Spacer()
                Text(String(format: "swap %.2f GB", mem.swapUsedGB)).foregroundColor(textDim)
            }
            bar(fraction: fraction, color: fraction > 0.95 ? hot : (fraction > 0.85 ? warm : spark))
        }
    }

    private var storage: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(snapshot.volumes, id: \.mount) { volume in
                let total = Double(volume.totalBytes)
                let free = Double(volume.totalBytes - volume.usedBytes)
                let fraction = total > 0 ? Double(volume.usedBytes) / total : 0
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(volume.name).foregroundColor(textDim)
                        Spacer()
                        Text("\(size(free)) free").fontWeight(.semibold)
                    }
                    bar(fraction: fraction, color: fraction > 0.95 ? hot : (fraction > 0.85 ? warm : spark))
                }
            }
        }
    }

    private var raid: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(snapshot.raid, id: \.name) { set in
                let healthy = set.status == "Online" && set.online == set.total
                HStack(spacing: 5) {
                    Circle()
                        .fill(healthy ? cooled : hot)
                        .frame(width: 5, height: 5)
                    Text(set.name)
                    Text(set.kind).foregroundColor(textDim)
                    Text(set.status).foregroundColor(healthy ? cooled : hot)
                    Spacer()
                    Text("\(set.online)/\(set.total)")
                }
            }
        }
    }

    private var temperatures: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                if let die = snapshot.soc.maxDie {
                    chip("SoC", die, strong: true)
                }
                if let nand = snapshot.soc.nand {
                    chip("NAND", nand, strong: false)
                }
                if let battery = snapshot.soc.battery {
                    chip("BATT", battery, strong: false)
                }
                Spacer()
            }
            ForEach(snapshot.drives, id: \.bsd) { drive in
                HStack(spacing: 6) {
                    Text(drive.bsd).foregroundColor(textDim)
                    if let composite = drive.composite {
                        Text("\(Int(composite.rounded()))°")
                            .fontWeight(.semibold)
                            .foregroundColor(temperatureColor(composite))
                    } else {
                        Text(drive.smartOK ? "smart?" : "smart!").foregroundColor(warm)
                    }
                    ForEach(Array(drive.sensors.enumerated()), id: \.offset) { _, sensor in
                        Text("\(Int(sensor.rounded()))°")
                            .foregroundColor(temperatureColor(sensor))
                            .font(.system(size: 9, design: .monospaced))
                    }
                    Spacer()
                }
            }
        }
    }

    private func chip(_ label: String, _ celsius: Double, strong: Bool) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundColor(textDim).font(.system(size: 9, design: .monospaced))
            Text("\(Int(celsius.rounded()))°")
                .fontWeight(strong ? .semibold : .regular)
                .foregroundColor(temperatureColor(celsius))
        }
    }

    private var network: some View {
        let net = snapshot.net
        return HStack(spacing: 6) {
            Text(net.iface).foregroundColor(textDim)
            if net.up {
                Text(linkLabel(net.linkMbps)).fontWeight(.semibold)
            } else {
                Text("down").fontWeight(.semibold).foregroundColor(hot)
            }
            if let ipv4 = net.ipv4 {
                Text(ipv4).foregroundColor(textDim)
            }
            Spacer()
            Text("↓ \(size(net.rxBps))/s").foregroundColor(textFaint)
            Text("↑ \(size(net.txBps))/s").foregroundColor(textFaint)
        }
    }

    private func linkLabel(_ mbps: Int?) -> String {
        guard let mbps else { return "?" }
        return mbps >= 1000 ? "\(mbps / 1000) GbE" : "\(mbps) MbE"
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("updated \(age)s ago").foregroundColor(textFaint)
                    .font(.system(size: 9, design: .monospaced))
                Spacer()
            }
            ForEach(snapshot.probeErrors, id: \.self) { error in
                Text("⚠ \(error)")
                    .foregroundColor(warm)
                    .font(.system(size: 9, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var age: Int {
        max(0, Int(Date().timeIntervalSince(snapshot.updated)))
    }
}

struct Sparkline: View {
    let values: [Double]

    var body: some View {
        GeometryReader { geometry in
            let samples = Array(values.suffix(60))
            let level = { (value: Double) in
                geometry.size.height * (1 - CGFloat(min(max(value, 0), 100) / 100))
            }
            let step = samples.count > 1 ? geometry.size.width / CGFloat(samples.count - 1) : 0
            Path { path in
                if samples.count == 1, let only = samples.first {
                    path.move(to: CGPoint(x: 0, y: level(only)))
                    path.addLine(to: CGPoint(x: geometry.size.width, y: level(only)))
                }
                for (index, value) in samples.enumerated() {
                    let point = CGPoint(x: CGFloat(index) * step, y: level(value))
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
            .stroke(spark, lineWidth: 1)
        }
        .frame(height: 14)
        .background(track.opacity(0.5))
    }
}

enum Host {
    static var name: String {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN))
        guard gethostname(&buffer, buffer.count) == 0 else { return "unknown" }
        return String(cString: buffer)
    }

    static var uptime: String {
        var boottime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boottime, &size, nil, 0) == 0 else { return "?" }
        let seconds = max(0, Int(Date().timeIntervalSince1970) - boottime.tv_sec)
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        return days > 0 ? "\(days)d \(hours)h" : "\(hours)h \(minutes)m"
    }
}
