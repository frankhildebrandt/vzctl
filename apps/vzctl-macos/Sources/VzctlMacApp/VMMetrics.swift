import SupervisorKit
import SwiftUI

/// Rolling CPU, RAM and IOPS samples of one VM, newest last.
struct VMMetricHistory {
    static let capacity = 60
    private(set) var cpu: [Double] = []
    private(set) var ram: [Double] = []
    private(set) var iops: [Double] = []
    private(set) var latest: VMStats?

    mutating func append(_ stats: VMStats) {
        latest = stats
        Self.push(stats.cpu.percent ?? 0, to: &cpu)
        Self.push(Self.ramPercent(stats) ?? 0, to: &ram)
        Self.push(Self.iops(stats) ?? 0, to: &iops)
    }

    static func ramPercent(_ stats: VMStats) -> Double? {
        guard let used = stats.memory.used_mib, let total = stats.memory.total_mib, total > 0 else { return nil }
        return used / total * 100
    }

    /// Read and write operations per second together; nil before the second sample.
    static func iops(_ stats: VMStats) -> Double? {
        guard let disk = stats.disk, disk.read_iops != nil || disk.write_iops != nil else { return nil }
        return (disk.read_iops ?? 0) + (disk.write_iops ?? 0)
    }

    private static func push(_ value: Double, to series: inout [Double]) {
        if series.count == capacity { series.removeFirst() }
        series.append(value)
    }
}

/// Compact live sparklines next to the VM title, like the former Tauri header.
struct VMMetricsStrip: View {
    @Environment(\.language) private var l
    let client: SupervisorClient
    let vm: String
    @State private var history = VMMetricHistory()

    var body: some View {
        let stats = history.latest
        HStack(spacing: 16) {
            Sparkline(label: "CPU", value: percent(stats?.cpu.percent), values: history.cpu, ceiling: 100,
                      spoken: stats?.cpu.percent.map { String(format: "CPU %.1f %%", locale: l.locale, $0) } ?? "CPU")
            Sparkline(label: "RAM", value: percent(stats.flatMap(VMMetricHistory.ramPercent)), values: history.ram,
                      ceiling: 100, spoken: ramDetail(stats))
                .help(ramDetail(stats))
            Sparkline(label: "IOPS", value: stats.flatMap(VMMetricHistory.iops).map { String(format: "%.1f/s", locale: l.locale, $0) } ?? "—",
                      values: history.iops, ceiling: nil, spoken: iopsDetail(stats))
                .help(l("Lese- und Schreibvorgänge pro Sekunde", "Read and write operations per second"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vm.metrics")
        .task(id: vm) { await poll() }
    }

    private func poll() async {
        history = VMMetricHistory()
        while !Task.isCancelled {
            // A missed sample keeps the last line; the next one catches up.
            if let stats = try? await client.stats(id: vm), !Task.isCancelled { history.append(stats) }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    /// Used and total memory, e.g. "RAM 137 / 768 MiB".
    private func ramDetail(_ stats: VMStats?) -> String {
        guard let used = stats?.memory.used_mib, let total = stats?.memory.total_mib else { return "RAM" }
        return "RAM \(Int(used)) / \(Int(total)) MiB"
    }

    /// Read and write rates apart, e.g. "IOPS ↓ 3.5 ↑ 4.5".
    private func iopsDetail(_ stats: VMStats?) -> String {
        guard let disk = stats?.disk, disk.read_iops != nil || disk.write_iops != nil else { return "IOPS" }
        return String(format: "IOPS ↓ %.1f ↑ %.1f", locale: l.locale, disk.read_iops ?? 0, disk.write_iops ?? 0)
    }

    private func percent(_ value: Double?) -> String {
        value.map { String(format: "%.0f %%", locale: l.locale, $0) } ?? "—"
    }
}

/// Label, current value and a line over the recent samples.
private struct Sparkline: View {
    @Environment(\.workspacePalette) private var palette
    let label: String
    let value: String
    let values: [Double]
    /// Fixed top of the scale, e.g. 100 for percentages; nil scales to the data.
    let ceiling: Double?
    /// Detailed reading for VoiceOver, richer than the compact value.
    let spoken: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: label).font(.caption2.weight(.semibold)).foregroundStyle(palette.muted)
                Spacer(minLength: 4)
                Text(verbatim: value).font(.caption.monospacedDigit().weight(.semibold))
            }
            SparklineShape(values: values, ceiling: ceiling ?? max(values.max() ?? 1, 1))
                .stroke(palette.accent, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                .frame(height: 16)
        }
        .frame(width: 88)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }
}

private struct SparklineShape: Shape {
    let values: [Double]
    let ceiling: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1 else {
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            return path
        }
        let step = rect.width / CGFloat(values.count - 1)
        for (index, value) in values.enumerated() {
            let ratio = min(max(value / ceiling, 0), 1)
            let point = CGPoint(x: rect.minX + CGFloat(index) * step, y: rect.maxY - 1 - CGFloat(ratio) * (rect.height - 2))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}
