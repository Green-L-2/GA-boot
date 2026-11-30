import AppKit
import CFNetwork
import Foundation
import SwiftUI

private let brandGreen = Color(red: 0.16, green: 0.86, blue: 0.56)
private let brandMint = Color(red: 0.42, green: 0.96, blue: 0.72)
private let exitEndpoints = [
    "https://ipinfo.io/json",
    "https://ifconfig.co/json",
    "https://api.ipify.org?format=json",
]
private let googleHosts = [
    "oauth2.googleapis.com",
    "generativelanguage.googleapis.com",
    "daily-cloudcode-pa.googleapis.com",
    "cloudcode-pa.googleapis.com",
]

private struct ProbeResult {
    var reachable: Bool
    var latency: Double
    var code: Int
    var ip: String?
    var country: String
    var city: String
    var org: String
    var error: String
}

private struct GoogleStatus: Identifiable {
    let host: String
    let result: ProbeResult
    var id: String { host }
    var displayName: String { host.replacingOccurrences(of: ".googleapis.com", with: "") }
}

private func formatBytes(_ bytes: UInt64) -> String {
    let value = Double(bytes)
    if value >= 1_073_741_824 { return String(format: "%.2f GB", value / 1_073_741_824) }
    if value >= 1_048_576 { return String(format: "%.2f MB", value / 1_048_576) }
    if value >= 1024 { return String(format: "%.1f KB", value / 1024) }
    return "\(bytes) B"
}

private func formatRate(_ bytesPerSecond: Double) -> String {
    if bytesPerSecond >= 1_048_576 { return String(format: "%.2f MB/s", bytesPerSecond / 1_048_576) }
    if bytesPerSecond >= 1024 { return String(format: "%.1f KB/s", bytesPerSecond / 1024) }
    return String(format: "%.0f B/s", bytesPerSecond)
}

@MainActor
private final class TrafficModel: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var downloadBytes: UInt64 = 0
    @Published private(set) var uploadBytes: UInt64 = 0
    @Published private(set) var downloadRate = 0.0
    @Published private(set) var uploadRate = 0.0

    private var loopTask: Task<Void, Never>?
    private var lastTrafficSample = Date.distantPast

    var totalBytes: UInt64 { downloadBytes + uploadBytes }
    var hasTraffic: Bool { totalBytes > 0 }
    var totalText: String { isRunning || hasTraffic ? formatBytes(totalBytes) : "—" }
    var downloadText: String { isRunning || hasTraffic ? formatBytes(downloadBytes) : "—" }
    var uploadText: String { isRunning || hasTraffic ? formatBytes(uploadBytes) : "—" }
    var downloadRateText: String {
        if isRunning { return formatRate(downloadRate) }
        return hasTraffic ? "已停止" : "等待 Antigravity"
    }
    var uploadRateText: String {
        if isRunning { return formatRate(uploadRate) }
        return hasTraffic ? "已停止" : "等待 Antigravity"
    }

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    private func runLoop() async {
        while !Task.isCancelled {
            let cycleStart = Date.timeIntervalSinceReferenceDate
            let pids = await Task.detached { TrafficModel.findPIDs() }.value
            if Task.isCancelled { return }
            isRunning = !pids.isEmpty

            if pids.isEmpty {
                downloadRate = 0
                uploadRate = 0
            } else {
                let sample = await Task.detached { TrafficModel.sampleNettop(pids) }.value
                if Task.isCancelled { return }
                applySample(sample)
            }

            if Date().timeIntervalSince(lastTrafficSample) > 2.5 {
                downloadRate = 0
                uploadRate = 0
            }
            let elapsed = Date.timeIntervalSinceReferenceDate - cycleStart
            try? await Task.sleep(nanoseconds: UInt64(max(0, 2 - elapsed) * 1_000_000_000))
        }
    }

    private func applySample(_ sample: [(pid: Int32, bytesIn: UInt64, bytesOut: UInt64)]) {
        guard !sample.isEmpty else { return }
        var incoming: UInt64 = 0
        var outgoing: UInt64 = 0
        for item in sample {
            incoming += item.bytesIn
            outgoing += item.bytesOut
        }
        lastTrafficSample = Date()
        downloadBytes += incoming
        uploadBytes += outgoing
        downloadRate = downloadRate * 0.35 + Double(incoming) * 0.65
        uploadRate = uploadRate * 0.35 + Double(outgoing) * 0.65
    }

    nonisolated private static func sampleNettop(_ pids: Set<Int32>) -> [(pid: Int32, bytesIn: UInt64, bytesOut: UInt64)] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        var arguments = ["-n", "-x", "-d", "-P", "-s", "1", "-L", "2", "-J", "time,bytes_in,bytes_out"]
        for pid in pids.sorted() {
            arguments.append(contentsOf: ["-p", String(pid)])
        }
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        var baselineSeen = Set<Int32>()
        var deltas: [(pid: Int32, bytesIn: UInt64, bytesOut: UInt64)] = []
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard columns.count >= 4,
                  let pid = columns[1].split(separator: ".").last.flatMap({ Int32($0) }),
                  pids.contains(pid),
                  let bytesIn = UInt64(columns[2]),
                  let bytesOut = UInt64(columns[3]) else {
                continue
            }
            if !baselineSeen.contains(pid) {
                baselineSeen.insert(pid)
                continue
            }
            deltas.append((pid, bytesIn, bytesOut))
        }
        return deltas
    }

    nonisolated private static func findPIDs() -> Set<Int32> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        var processes: [(pid: Int32, ppid: Int32, command: String)] = []
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3,
                  let pid = Int32(fields[0]),
                  let ppid = Int32(fields[1]) else {
                continue
            }
            let command = fields.dropFirst(2).joined(separator: " ")
            processes.append((pid, ppid, command))
        }

        let appPrefix = ProcessInfo.processInfo.environment["GPROXY_ANTIGRAVITY_APP"] ?? "/Applications/Antigravity.app"
        var included = processes.reduce(into: Set<Int32>()) { result, item in
            let executable = item.command.split(separator: " ").first ?? ""
            if executable.hasPrefix(appPrefix + "/") {
                result.insert(item.pid)
            }
        }
        var changed = true
        while changed {
            changed = false
            for item in processes where !included.contains(item.pid) && included.contains(item.ppid) {
                included.insert(item.pid)
                changed = true
            }
        }
        return included
    }
}

@MainActor
private final class MonitorModel: ObservableObject {
    @Published private(set) var total = 0
    @Published private(set) var successes = 0
    @Published private(set) var latencyHistory: [Double] = []
    @Published private(set) var averageLatency: Double?
    @Published private(set) var exitIP: String?
    @Published private(set) var exitLocation = "等待出口信息"
    @Published private(set) var exitOrg = ""
    @Published private(set) var googleStatuses: [GoogleStatus] = []
    @Published private(set) var lastUpdated = Date()

    let proxy: String
    let interval: Double

    private let session: URLSession
    private var latencySum = 0.0
    private var latencyCount = 0
    private var loopTask: Task<Void, Never>?

    init(proxy: String, interval: Double) {
        self.proxy = proxy
        self.interval = interval
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 4
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = Self.proxyDictionary(proxy)
        session = URLSession(configuration: configuration)
    }

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        session.invalidateAndCancel()
    }

    var successRate: Double {
        total == 0 ? 0 : Double(successes) / Double(total)
    }

    var rateText: String {
        exitIP == nil && total > 0 ? "异常" : "\(Int(successRate * 100))%"
    }

    var latencyText: String {
        guard let averageLatency else { return "—" }
        return String(format: "%.2fs", averageLatency)
    }

    var googleHealthy: Bool {
        !googleStatuses.isEmpty && googleStatuses.allSatisfy { $0.result.reachable }
    }

    private var exitHealthy: Bool { exitIP != nil }

    var statusTitle: String {
        if total == 0 { return "正在连接代理" }
        if googleHealthy && exitHealthy { return "代理连接正常" }
        if googleHealthy { return "代理可用 · 出口信息异常" }
        if exitHealthy { return "出口正常 · API 异常" }
        return "代理连接异常"
    }

    var statusDetail: String {
        if total == 0 { return "首次探测通常需要几秒" }
        if googleHealthy && !exitHealthy { return "Google API 可达，正在重试出口查询" }
        if googleHealthy { return "Antigravity 代理链路工作正常" }
        if exitHealthy { return "出口可达，请检查 Google API 访问" }
        return "请确认系统代理已开启"
    }

    var statusColor: Color {
        if total == 0 { return .yellow }
        if googleHealthy && exitHealthy { return brandGreen }
        if googleHealthy || exitHealthy { return .orange }
        return .red
    }

    var statusIcon: String {
        if total == 0 { return "hourglass" }
        if googleHealthy && exitHealthy { return "checkmark.circle.fill" }
        if googleHealthy || exitHealthy { return "exclamationmark.triangle.fill" }
        return "xmark.circle.fill"
    }

    private func runLoop() async {
        while !Task.isCancelled {
            let cycleStart = Date.timeIntervalSinceReferenceDate
            let exitResult = await probeExit()
            total += 1
            lastUpdated = Date()

            if exitResult.reachable, let ip = exitResult.ip {
                successes += 1
                exitIP = ip
                let location = [exitResult.country, exitResult.city]
                    .filter { !$0.isEmpty }
                    .joined(separator: " / ")
                exitLocation = "\(Self.maskedIP(ip))\(location.isEmpty ? "" : "  ·  \(location)")"
                exitOrg = exitResult.org
                latencySum += exitResult.latency
                latencyCount += 1
                averageLatency = latencySum / Double(latencyCount)
                latencyHistory.append(exitResult.latency)
                if latencyHistory.count > 24 {
                    latencyHistory.removeFirst(latencyHistory.count - 24)
                }
            } else {
                exitIP = nil
                exitLocation = "暂未获取到出口信息"
                exitOrg = "请检查系统代理或端口"
            }

            if total == 1 || total % 5 == 0 {
                googleStatuses = await probeGoogle()
                lastUpdated = Date()
            }

            let elapsed = Date.timeIntervalSinceReferenceDate - cycleStart
            let delay = max(0, interval - elapsed)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func probeExit() async -> ProbeResult {
        var last = ProbeResult(reachable: false, latency: 0, code: 0, ip: nil, country: "", city: "", org: "", error: "尚未探测")
        for endpoint in exitEndpoints {
            last = await probe(endpoint)
            if last.reachable, last.ip != nil {
                return last
            }
        }
        return last
    }

    private func probeGoogle() async -> [GoogleStatus] {
        async let first = probe("https://\(googleHosts[0])/")
        async let second = probe("https://\(googleHosts[1])/")
        async let third = probe("https://\(googleHosts[2])/")
        async let fourth = probe("https://\(googleHosts[3])/")
        let results = await (first, second, third, fourth)
        return [
            GoogleStatus(host: googleHosts[0], result: results.0),
            GoogleStatus(host: googleHosts[1], result: results.1),
            GoogleStatus(host: googleHosts[2], result: results.2),
            GoogleStatus(host: googleHosts[3], result: results.3),
        ]
    }

    private func probe(_ endpoint: String) async -> ProbeResult {
        guard let url = URL(string: endpoint) else {
            return ProbeResult(reachable: false, latency: 0, code: 0, ip: nil, country: "", city: "", org: "", error: "地址无效")
        }
        let start = Date.timeIntervalSinceReferenceDate
        do {
            let request = URLRequest(url: url)
            let (data, response) = try await session.data(for: request)
            let latency = Date.timeIntervalSinceReferenceDate - start
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let jsonObject = try? JSONSerialization.jsonObject(with: data)
            let json = jsonObject as? [String: Any]
            let ip = (json?["ip"] as? String) ?? (json?["query"] as? String)
            return ProbeResult(
                reachable: true,
                latency: latency,
                code: code,
                ip: ip,
                country: json?["country"] as? String ?? "",
                city: json?["city"] as? String ?? "",
                org: json?["org"] as? String ?? "",
                error: ""
            )
        } catch {
            return ProbeResult(
                reachable: false,
                latency: Date.timeIntervalSinceReferenceDate - start,
                code: 0,
                ip: nil,
                country: "",
                city: "",
                org: "",
                error: error.localizedDescription
            )
        }
    }

    private static func proxyDictionary(_ proxy: String) -> [AnyHashable: Any] {
        guard let url = URL(string: proxy), let host = url.host else { return [:] }
        let port = url.port ?? (url.scheme == "https" ? 443 : 80)
        return [
            kCFNetworkProxiesHTTPEnable: 1,
            kCFNetworkProxiesHTTPProxy: host,
            kCFNetworkProxiesHTTPPort: port,
            kCFNetworkProxiesHTTPSEnable: 1,
            kCFNetworkProxiesHTTPSProxy: host,
            kCFNetworkProxiesHTTPSPort: port,
        ] as [AnyHashable: Any]
    }

    private static func maskedIP(_ ip: String) -> String {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return ip }
        return "\(parts[0]).\(parts[1]).•.•"
    }
}

private struct GlassCard<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }
    var body: some View {
        content
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.white.opacity(0.10), lineWidth: 1)
            )
    }
}

private struct BrandMark: View {
    var size: CGFloat = 36
    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [brandMint, brandGreen], startPoint: .topLeading, endPoint: .bottomTrailing))
            Text("G")
                .font(.system(size: size * 0.58, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: brandGreen.opacity(0.28), radius: 10, y: 3)
    }
}

private final class PulseState: ObservableObject {
    @Published var pulsing = false
}

private struct PulseDot: View {
    let color: Color
    @ObservedObject private var state = PulseState()
    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.18)).scaleEffect(state.pulsing ? 1.7 : 1).opacity(state.pulsing ? 0 : 0.8)
            Circle().fill(color).frame(width: 9, height: 9)
        }
        .frame(width: 24, height: 24)
        .onAppear {
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
                state.pulsing = true
            }
        }
    }
}

private struct Sparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { geometry in
            let maximum = max(values.max() ?? 1, 0.001)
            let count = max(values.count, 12)
            let spacing: CGFloat = 3
            let width = max(2, (geometry.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .bottom, spacing: spacing) {
                if values.isEmpty {
                    ForEach(0..<12, id: \.self) { index in
                        Capsule()
                            .fill(.white.opacity(0.08))
                            .frame(width: width, height: 5 + Double(index % 4) * 2)
                    }
                } else {
                    ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                        Capsule()
                            .fill(LinearGradient(colors: [brandMint, brandGreen], startPoint: .top, endPoint: .bottom))
                            .frame(width: width, height: max(4, min(34, geometry.size.height * value / maximum)))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }
}

private struct MonitorView: View {
    @EnvironmentObject private var model: MonitorModel
    @EnvironmentObject private var traffic: TrafficModel

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                header
                statusCard
                trafficCard
                HStack(spacing: 12) {
                    metricCard(title: "平均延迟", value: model.latencyText, detail: "出口探测", icon: "timer")
                    metricCard(title: "出口成功率", value: model.rateText, detail: "\(model.successes)/\(model.total) 次", icon: "network")
                }
                trendCard
                exitCard
                googleCard
                Spacer(minLength: 0)
                footer
            }
            .padding(20)
            .foregroundStyle(.white)
        }
        .frame(width: 460, height: 736)
        .background(Color.clear)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            BrandMark(size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("G PROXY")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .tracking(1.4)
                Text("Antigravity 网关")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
            Spacer()
            Button(action: { NSApp.keyWindow?.miniaturize(nil) }) {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("最小化")
            Button(action: { NSApp.terminate(nil) }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("关闭监控")
        }
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            PulseDot(color: model.statusColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.statusTitle)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Text(model.statusDetail)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.52))
                    .lineLimit(1)
            }
            Spacer()
            Image(systemName: model.statusIcon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(model.statusColor)
        }
        .padding(15)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(model.statusColor.opacity(0.22), lineWidth: 1)
        )
    }

    private var trafficCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Antigravity 流量", systemImage: "arrow.up.arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.68))
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(traffic.isRunning ? brandGreen : .white.opacity(0.22))
                        .frame(width: 6, height: 6)
                    Text(traffic.isRunning ? "监控中" : (traffic.hasTraffic ? "已停止" : "等待启动"))
                        .font(.system(size: 9))
                        .foregroundStyle(traffic.isRunning ? brandMint : .white.opacity(0.32))
                }
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("实时速率")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.4))
                    rateRow(title: "下载", icon: "arrow.down", value: traffic.downloadRateText, color: brandMint)
                    rateRow(title: "上传", icon: "arrow.up", value: traffic.uploadRateText, color: .cyan)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                    .frame(height: 50)
                    .overlay(.white.opacity(0.08))
                VStack(alignment: .leading, spacing: 6) {
                    Text("累计消耗")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.4))
                    Text(traffic.totalText)
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("↓ \(traffic.downloadText)  ·  ↑ \(traffic.uploadText)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.34))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("本次监控累计 · TCP/UDP")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.28))
        }
        .padding(14)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func rateRow(title: String, icon: String, value: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(color.opacity(0.85))
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.45))
            Spacer()
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(color.opacity(0.9))
                .lineLimit(1)
        }
    }

    private func metricCard(title: String, value: String, detail: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(brandMint.opacity(0.85))
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Spacer()
                Text(detail)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var trendCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("延迟趋势", systemImage: "waveform.path")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                Spacer()
                Text("最近 \(model.latencyHistory.count) 次")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.32))
            }
            Sparkline(values: model.latencyHistory)
                .frame(height: 34)
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var exitCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "globe")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(model.exitIP == nil ? .orange : brandMint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text("出口节点")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                Text(model.exitLocation)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                if !model.exitOrg.isEmpty {
                    Text(model.exitOrg)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                }
            }
            Spacer()
            Image(systemName: model.exitIP == nil ? "exclamationmark.circle" : "checkmark.circle.fill")
                .foregroundStyle(model.exitIP == nil ? .orange : brandGreen)
        }
        .padding(14)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var googleCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Google API", systemImage: "checkmark.seal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                Spacer()
                Text("每 5 轮刷新")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.28))
            }
            ForEach(model.googleStatuses) { status in
                HStack(spacing: 7) {
                    Image(systemName: status.result.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(status.result.reachable ? brandGreen : .red)
                    Text(status.displayName)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                    Spacer()
                    Text(status.result.reachable ? "\(status.result.code)" : "失败")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.34))
                    Text(String(format: "%.2fs", status.result.latency))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.34))
                        .frame(width: 42, alignment: .trailing)
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "link")
                .font(.system(size: 9))
            Text(model.proxy)
                .font(.system(size: 9, design: .monospaced))
                .lineLimit(1)
            Spacer()
            Text("更新 \(model.lastUpdated.formatted(date: .omitted, time: .standard))")
                .font(.system(size: 9))
        }
        .foregroundStyle(.white.opacity(0.28))
    }
}

private struct BrandDialogView: View {
    let title: String
    let message: String
    let primaryTitle: String
    let secondaryTitle: String?
    let onPrimary: () -> Void
    let onSecondary: (() -> Void)?

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    BrandMark(size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("G PROXY")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .tracking(1.2)
                        Text("Antigravity 网关")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    Spacer()
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                    ScrollView {
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.62))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 92)
                }
                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    if let secondaryTitle, let onSecondary {
                        Button(action: onSecondary) {
                            Text(secondaryTitle)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.72))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    Button(action: onPrimary) {
                        Text(primaryTitle)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(LinearGradient(colors: [brandMint, brandGreen], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .shadow(color: brandGreen.opacity(0.25), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(22)
            .foregroundStyle(.white)
        }
        .frame(width: 440, height: 290)
        .background(Color.clear)
        .preferredColorScheme(.dark)
        .onExitCommand {
            if let onSecondary {
                onSecondary()
            } else {
                onPrimary()
            }
        }
    }
}

@MainActor
private final class DialogDelegate: NSObject, NSApplicationDelegate {
    private(set) var accepted = false

    func choose(accepted: Bool) {
        self.accepted = accepted
        NSApp.stop(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@MainActor
private func runBrandDialog(
    title: String,
    message: String,
    primaryTitle: String,
    secondaryTitle: String? = nil
) -> Bool {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let delegate = DialogDelegate()
    application.delegate = delegate
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 440, height: 290),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.isMovableByWindowBackground = true
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    let rootView = BrandDialogView(
        title: title,
        message: message,
        primaryTitle: primaryTitle,
        secondaryTitle: secondaryTitle,
        onPrimary: { delegate.choose(accepted: true) },
        onSecondary: { delegate.choose(accepted: false) }
    )
    let hostingController = NSHostingController(rootView: rootView)
    window.contentView = hostingController.view
    window.center()
    application.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    application.run()
    return delegate.accepted
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model: MonitorModel
    private let traffic: TrafficModel
    private weak var monitorWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var eventMonitor: Any?
    private var dragMouseStart: NSPoint?
    private var dragWindowOrigin: NSPoint?

    init(proxy: String, interval: Double) {
        model = MonitorModel(proxy: proxy, interval: interval)
        traffic = TrafficModel()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 736),
            styleMask: [.titled, .fullSizeContentView, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.level = .normal
        window.appearance = NSAppearance(named: .darkAqua)
        let rootView = MonitorView()
            .environmentObject(model)
            .environmentObject(traffic)
            .frame(width: 460, height: 736)
        let hostingController = NSHostingController(rootView: rootView)
        window.contentView = hostingController.view
        var restoredPosition = false
        if let saved = UserDefaults.standard.string(forKey: "GProxyWindowOrigin") {
            let parts = saved.split(separator: ",")
            if parts.count == 2,
               let x = Double(parts[0]),
               let y = Double(parts[1]) {
                window.setFrameOrigin(NSPoint(x: x, y: y))
                restoredPosition = true
            }
        }
        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let headerRect = NSRect(
            x: window.frame.minX,
            y: window.frame.maxY - 54,
            width: window.frame.width - 96,
            height: 54
        )
        if !restoredPosition || !visibleFrame.contains(headerRect) {
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        monitorWindow = window
        setupStatusItem()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            self?.handleWindowEvent(event)
        }
        model.start()
        traffic.start()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.title = "G"
            button.font = NSFont.systemFont(ofSize: 13, weight: .bold)
            button.toolTip = "G Proxy"
        }
        let menu = NSMenu()
        let showItem = NSMenuItem(title: "显示 G Proxy", action: #selector(showMonitor), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 G Proxy", action: #selector(quitMonitor), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
    }

    @objc private func showMonitor() {
        guard let window = monitorWindow else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func quitMonitor() {
        NSApp.terminate(nil)
    }

    private func handleWindowEvent(_ event: NSEvent) -> NSEvent? {
        guard let window = monitorWindow, event.window === window else { return event }
        let location = event.locationInWindow
        let contentSize = window.contentView?.bounds.size ?? .zero
        let inHeader = location.y >= contentSize.height - 54 && location.x < contentSize.width - 96

        if event.type == .leftMouseDown {
            guard inHeader else { return event }
            dragMouseStart = NSEvent.mouseLocation
            dragWindowOrigin = window.frame.origin
            return nil
        }

        guard dragMouseStart != nil else { return event }
        if event.type == .leftMouseDragged, let start = dragMouseStart, let origin = dragWindowOrigin {
            let current = NSEvent.mouseLocation
            window.setFrameOrigin(NSPoint(
                x: origin.x + current.x - start.x,
                y: origin.y + current.y - start.y
            ))
        } else if event.type == .leftMouseUp {
            let origin = window.frame.origin
            UserDefaults.standard.set("\(origin.x),\(origin.y)", forKey: "GProxyWindowOrigin")
            dragMouseStart = nil
            dragWindowOrigin = nil
        }
        return nil
    }

    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let origin = window.frame.origin
        UserDefaults.standard.set("\(origin.x),\(origin.y)", forKey: "GProxyWindowOrigin")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        model.stop()
        traffic.stop()
    }
}

@main
@MainActor
private struct GProxyUI {
    static func main() {
        let arguments = CommandLine.arguments
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)

        if arguments.contains("--confirm-restart") {
            let restart = runBrandDialog(
                title: "重启 Antigravity？",
                message: "当前实例会先退出，再以代理模式重新打开。\n未保存的内容请先确认。",
                primaryTitle: "重启",
                secondaryTitle: "取消"
            )
            print(restart ? "restart" : "cancel")
            exit(restart ? 0 : 1)
        }

        if arguments.contains("--error") {
            let messageIndex = arguments.firstIndex(of: "--message")
            let message = messageIndex.map { arguments[$0 + 1] } ?? "启动失败，请查看日志。"
            _ = runBrandDialog(title: "启动没有完成", message: message, primaryTitle: "知道了")
            exit(0)
        }

        let proxyIndex = arguments.firstIndex(of: "--proxy")
        let intervalIndex = arguments.firstIndex(of: "--interval")
        let proxy = proxyIndex.map { arguments[$0 + 1] } ?? "http://127.0.0.1:10909"
        let interval = intervalIndex.flatMap { Double(arguments[$0 + 1]) } ?? 2
        let delegate = AppDelegate(proxy: proxy, interval: interval)
        application.delegate = delegate
        application.run()
    }
}
