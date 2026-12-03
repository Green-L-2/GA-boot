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
    /// nettop 现在只报「进程启动至今的累计值」，速率得自己算差分。
    /// 键是 pid，值是上一次读到的累计字节；进程退出后对应键自然失效。
    private var cumulativeBaseline: [Int32: (bytesIn: UInt64, bytesOut: UInt64)] = [:]
    /// 上一次差分的时间锚点：两轮间隔会被 nettop/ps 的耗时拉长，
    /// 用固定 1 秒当除数算出来的速率会偏高，必须用真实间隔归一。
    private var lastSampleAt: Date?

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
                // 进程全没了就把基线清干净：留着的话，下次 Antigravity 重启、
                // 又刚好复用同一个 pid 时，第一笔差分会把中间那段时间的空白算成流量。
                cumulativeBaseline.removeAll()
                lastSampleAt = nil
            } else {
                let sample = await Task.detached { TrafficModel.sampleNettop(pids) }.value
                if Task.isCancelled { return }
                applySample(sample)
            }

            // 归零逻辑在 applySample 里做（那边才知道这一轮到底有没有新增字节），
            // 这里只补一条：采样一直失败（nettop 被杀、没有权限）时也要让读数停下来。
            if Date().timeIntervalSince(lastTrafficSample) > 2.5 {
                downloadRate = 0
                uploadRate = 0
            }
            let elapsed = Date.timeIntervalSinceReferenceDate - cycleStart
            try? await Task.sleep(nanoseconds: UInt64(max(0, 2 - elapsed) * 1_000_000_000))
        }
    }

    /// nettop 给的是累计值，这里和上一轮比出增量。速率按真实经过的秒数归一，
    /// 而不是按固定 1 秒——两轮之间还夹着 ps 和 nettop 各自的启动开销。
    private func applySample(_ sample: [(pid: Int32, bytesIn: UInt64, bytesOut: UInt64)]) {
        let now = Date()
        defer {
            lastSampleAt = now
            cumulativeBaseline = Dictionary(uniqueKeysWithValues: sample.map {
                ($0.pid, (bytesIn: $0.bytesIn, bytesOut: $0.bytesOut))
            })
        }
        guard !sample.isEmpty, let previous = lastSampleAt else { return }
        // 间隔太短会让除法的噪声放大成夸张的瞬时速率，太长的间隔（比如窗口被挂起）
        // 平均下来又没有意义，两头都夹住。
        let seconds = min(max(now.timeIntervalSince(previous), 0.2), 10)

        var incoming: UInt64 = 0
        var outgoing: UInt64 = 0
        for item in sample {
            guard let base = cumulativeBaseline[item.pid] else { continue }
            // 进程重启后 pid 可能被复用，累计值反而变小；这种负数按 0 处理，
            // 不能当成 UInt64 减法，否则直接下溢成天文数字。
            if item.bytesIn > base.bytesIn { incoming += item.bytesIn - base.bytesIn }
            if item.bytesOut > base.bytesOut { outgoing += item.bytesOut - base.bytesOut }
        }
        guard incoming > 0 || outgoing > 0 else {
            // 确实没流量：速率必须立刻归零，否则上一次的读数会一直挂在界面上。
            if now.timeIntervalSince(lastTrafficSample) > 2.5 {
                downloadRate = 0
                uploadRate = 0
            }
            return
        }
        lastTrafficSample = now
        downloadBytes += incoming
        uploadBytes += outgoing
        let inRate = Double(incoming) / seconds
        let outRate = Double(outgoing) / seconds
        downloadRate = downloadRate * 0.35 + inRate * 0.65
        uploadRate = uploadRate * 0.35 + outRate * 0.65
    }

    /// nettop 的两种取法代价差 30 倍，语义必须搞清：
    /// `-s 1 -L 2` 采一秒、出两行（第一行是窗口起点累计值，第二行是窗口内增量），
    /// 单次实测 1.03s 墙钟、1.40s CPU；`-L 1` 只出当前累计值，0.03s 墙钟、0.01s CPU。
    /// 差的那一秒全是在等采样窗口，不是解析开销。增量自己算，与第二行等价。
    nonisolated private static func sampleNettop(_ pids: Set<Int32>) -> [(pid: Int32, bytesIn: UInt64, bytesOut: UInt64)] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        var arguments = ["-n", "-x", "-d", "-P", "-L", "1", "-J", "time,bytes_in,bytes_out"]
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
        // 必须先把读扔到后台：readDataToEndOfFile 会一直阻塞到写端关闭（= 进程退出），
        // 放在这里就等于「先无限等，再判超时」，那个 8 秒上限永远轮不到。
        // sampleNettop 跑在 detached task 里，一旦 nettop 卡住，流量卡就永久停在
        // 最后一次读数上，而且每一轮还会再起一个进程。
        let box = OutputBox()
        let group = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: group) {
            box.setOut(pipe.fileHandleForReading.readDataToEndOfFile())
        }
        // 正常情况下 -s 1 -L 2 两秒就退出，给 8 秒是给卡死留余量。
        let deadline = Date().addingTimeInterval(8)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            terminateProcessTree(process.processIdentifier)
        }
        // 进程被杀后写端才关闭，读线程随即返回；再等 2 秒兜底，拿不到就当空样本。
        _ = group.wait(timeout: .now() + 2)
        process.waitUntilExit()
        let data = box.snapshot().out

        var samples: [(pid: Int32, bytesIn: UInt64, bytesOut: UInt64)] = []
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
            samples.append((pid, bytesIn, bytesOut))
        }
        return samples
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
        // 同 sampleNettop：读必须在后台跑，否则 ps 卡住时这个循环也一起卡死。
        let box = OutputBox()
        let group = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: group) {
            box.setOut(pipe.fileHandleForReading.readDataToEndOfFile())
        }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            terminateProcessTree(process.processIdentifier)
        }
        _ = group.wait(timeout: .now() + 2)
        process.waitUntilExit()
        let data = box.snapshot().out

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

    // 端口不再是启动参数的死快照：代理客户端换端口后这里要能跟着改，
    // 否则监控窗会一直拿旧端口探测、全红，而 Antigravity 其实好好的。
    @Published private(set) var proxy: String
    @Published private(set) var portSource = "启动参数"
    @Published private(set) var launchState = ""
    @Published private(set) var needsRestart = false
    @Published private(set) var directMode = false
    @Published private(set) var isLaunching = false
    /// 代理客户端没开时，界面上那个端口只是个空壳，不能让它冒充「当前代理」。
    @Published private(set) var proxyAvailable = false
    let interval: Double

    func noteLaunch(_ text: String) { launchState = text }
    func setNeedsRestart(_ value: Bool) { needsRestart = value }
    func setLaunching(_ value: Bool) { isLaunching = value }
    func setProxyAvailable(_ value: Bool) { proxyAvailable = value }

    var proxySummary: String {
        if !proxyAvailable { return "未检测到代理端口" }
        if directMode { return "系统路由 · \(portSource)" }
        let trimmed = proxy.replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "socks5h://", with: "")
            .replacingOccurrences(of: "socks5://", with: "")
        return "\(trimmed) · \(portSource)"
    }

    var isAppRunning: (() -> Bool)?

    private var session: URLSession
    private var latencySum = 0.0
    private var latencyCount = 0
    private var loopTask: Task<Void, Never>?
    private var lastFullScanAt = Date.distantPast
    private var lastSystemProxyFingerprint = ""
    private var hasInitializedMode = false

    init(proxy: String, interval: Double) {
        self.proxy = proxy
        self.interval = interval
        session = Self.makeSession(proxy: proxy)
    }

    private static func makeSession(proxy: String) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 4
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let proxyDict = Self.proxyDictionary(proxy)
        if !proxyDict.isEmpty {
            configuration.connectionProxyDictionary = proxyDict
        }
        return URLSession(configuration: configuration)
    }

    private static func systemProxyFingerprint() -> String {
        guard let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return ""
        }
        let keys = [
            kCFNetworkProxiesHTTPEnable as String,
            kCFNetworkProxiesHTTPProxy as String,
            kCFNetworkProxiesHTTPPort as String,
            kCFNetworkProxiesHTTPSEnable as String,
            kCFNetworkProxiesHTTPSProxy as String,
            kCFNetworkProxiesHTTPSPort as String,
            kCFNetworkProxiesSOCKSEnable as String,
            kCFNetworkProxiesSOCKSProxy as String,
            kCFNetworkProxiesSOCKSPort as String,
        ]
        return keys.map { key -> String in
            let val = dict[key].map { String(describing: $0) } ?? ""
            return "\(key)=\(val)"
        }.joined(separator: ";")
    }

    private func noteModeTransitionIfNeeded() {
        if !hasInitializedMode {
            hasInitializedMode = true
            return
        }
        if isAppRunning?() == true {
            needsRestart = true
            launchState = directMode
                ? "检测到已切到 VPN / TUN，点击上方按钮重启 Antigravity 生效"
                : "检测到代理已变更，点击上方按钮带代理重启 Antigravity"
        } else {
            needsRestart = false
            launchState = ""
        }
    }

    /// 换端口 = 重建 session 并清空统计。不清统计会让旧端口的延迟样本混进新端口。
    func updateProxy(_ newProxy: String, source: String) {
        let wasDirect = directMode
        directMode = false
        proxyAvailable = true
        guard newProxy != proxy || wasDirect else {
            portSource = source
            return
        }
        session.invalidateAndCancel()
        proxy = newProxy
        portSource = source
        session = Self.makeSession(proxy: newProxy)
        total = 0
        successes = 0
        latencyHistory = []
        latencySum = 0
        latencyCount = 0
        averageLatency = nil
        exitIP = nil
        exitLocation = "等待出口信息"
        exitOrg = ""
        noteModeTransitionIfNeeded()
    }

    func enableDirectMode(source: String) {
        let changed = !directMode || !proxy.isEmpty
        directMode = true
        proxyAvailable = true
        portSource = source
        guard changed else { return }
        session.invalidateAndCancel()
        proxy = ""
        session = Self.makeSession(proxy: "")
        total = 0
        successes = 0
        latencyHistory = []
        latencySum = 0
        latencyCount = 0
        averageLatency = nil
        exitIP = nil
        exitLocation = "等待出口信息"
        exitOrg = ""
        noteModeTransitionIfNeeded()
    }

    /// 问 gproxy_port.sh 当前该用哪个端口；变了就换。失败保持原端口不动。
    private func refreshPort(forceFullScan: Bool = false) async {
        let resolution = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runPortDetection(quick: true))
            }
        }
        if let resolution, resolution.port != nil, resolution.source != "cache", let url = resolution.proxyURL {
            updateProxy(url, source: resolution.sourceText)
            return
        }
        if !forceFullScan, Date().timeIntervalSince(lastFullScanAt) < 10 {
            return
        }
        lastFullScanAt = Date()
        let full = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runPortDetection(quick: false, timeout: 3))
            }
        }
        if let full, full.isDirect, full.verified == true {
            enableDirectMode(source: full.sourceText)
        } else if let full, full.port != nil, let url = full.proxyURL {
            updateProxy(url, source: full.sourceText)
        } else {
            proxyAvailable = false
            directMode = false
        }
    }

    /// 启动失败后让主循环稍后再问一次端口（比如用户刚把代理打开）。
    func refreshPortSoon(interval: Double) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            await self?.refreshPort()
        }
    }

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            self?.lastSystemProxyFingerprint = Self.systemProxyFingerprint()
            // 启动器塞进来的端口只是首屏占位，先问一次真实端口再开始跑。
            await self?.refreshPort(forceFullScan: true)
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
        if !proxyAvailable && total == 0 { return "未检测到代理" }
        if total == 0 { return "正在连接代理" }
        if googleHealthy && exitHealthy { return directMode ? "VPN / 路由连接正常" : "代理连接正常" }
        if googleHealthy { return "代理可用 · 出口信息异常" }
        if exitHealthy { return "出口正常 · API 异常" }
        return "代理连接异常"
    }

    var statusDetail: String {
        if !proxyAvailable && total == 0 { return "请先开启系统代理或本地代理客户端" }
        if total == 0 { return "首次探测通常需要几秒" }
        if googleHealthy && !exitHealthy { return "Google API 可达，正在重试出口查询" }
        if googleHealthy { return directMode ? "Antigravity 可通过系统路由直连访问" : "Antigravity 代理链路工作正常" }
        if exitHealthy { return "出口可达，请检查 Google API 访问" }
        return "请确认系统代理已开启"
    }

    var statusColor: Color {
        if !proxyAvailable && total == 0 { return .orange }
        if total == 0 { return .yellow }
        if googleHealthy && exitHealthy { return brandGreen }
        if googleHealthy || exitHealthy { return .orange }
        return .red
    }

    var statusIcon: String {
        if !proxyAvailable && total == 0 { return "exclamationmark.triangle.fill" }
        if total == 0 { return "hourglass" }
        if googleHealthy && exitHealthy { return "checkmark.circle.fill" }
        if googleHealthy || exitHealthy { return "exclamationmark.triangle.fill" }
        return "xmark.circle.fill"
    }

    private func runLoop() async {
        while !Task.isCancelled {
            let cycleStart = Date.timeIntervalSinceReferenceDate
            let currentFingerprint = Self.systemProxyFingerprint()
            let systemProxyChanged = !lastSystemProxyFingerprint.isEmpty && currentFingerprint != lastSystemProxyFingerprint
            lastSystemProxyFingerprint = currentFingerprint
            // 系统代理一变即刻刷新；其余每 5 轮（默认 10 秒）复核一次。
            if systemProxyChanged || total % 5 == 0 || !proxyAvailable || (!directMode && proxy.isEmpty) {
                await refreshPort(forceFullScan: systemProxyChanged)
            }
            if proxyAvailable && (directMode || !proxy.isEmpty) {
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
            } else {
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
        // 启动脚本在只开 SOCKS 的系统代理下会传 socks5h://，这里要认；
        // 否则连接会退化成直连，监控卡会静默显示全红。
        if url.scheme?.hasPrefix("socks") == true {
            let port = url.port ?? 1080
            return [
                kCFNetworkProxiesSOCKSEnable: 1,
                kCFNetworkProxiesSOCKSProxy: host,
                kCFNetworkProxiesSOCKSPort: port,
            ] as [AnyHashable: Any]
        }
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
                launchRow
                Spacer(minLength: 0)
                footer
            }
            // 顶部 44 = 标题栏 32 + 视觉留白 12。窗口用 .fullSizeContentView 时标题栏
            // 压在内容之上，不留出这段高度，header 的三个圆钮会落进标题栏区域点不动，
            // footer 也会被挤到窗口底边之外被裁掉。
            .padding(EdgeInsets(top: 44, leading: 20, bottom: 20, trailing: 20))
            .foregroundStyle(.white)
        }
        .frame(width: 460, height: 842)
        .ignoresSafeArea()
        .background(Color.clear)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            BrandMark(size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("GA BOOT")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .tracking(1.4)
                Text("Antigravity 网关")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
            Spacer()
            Button(action: { NotificationCenter.default.post(name: .gproxyOpenDiagnostics, object: nil) }) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("诊断")
            .accessibilityLabel("环境诊断")
            Button(action: { NSApp.keyWindow?.miniaturize(nil) }) {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("最小化")
            .accessibilityLabel("最小化窗口")
            Button(action: { NSApp.terminate(nil) }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("关闭监控")
            .accessibilityLabel("结束监控并退出")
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

    /// 代理没开时也得能点：先去开代理，再点这里，不必退掉重开启动器。
    private var launchRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: {
                NotificationCenter.default.post(name: .gproxyLaunchAntigravity, object: nil)
            }) {
                HStack(spacing: 6) {
                    if model.isLaunching {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在启动…")
                            .font(.system(size: 11, weight: .semibold))
                    } else {
                        Image(systemName: model.needsRestart ? "arrow.clockwise" : "play.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text(model.needsRestart ? (model.directMode ? "重启 Antigravity" : "带代理重启 Antigravity") : "启动 Antigravity")
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                .foregroundStyle(.white.opacity(0.88))
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(brandGreen.opacity(0.20), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(brandGreen.opacity(0.42), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isLaunching)
            .opacity(model.isLaunching ? 0.6 : 1)
            .help("按当前检测到的代理端口注入环境变量并启动 Antigravity")

            if !model.launchState.isEmpty {
                Text(model.launchState)
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "link")
                .font(.system(size: 9))
            Text(model.proxySummary)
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
                        Text("GA BOOT")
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
// MARK: - 诊断（doctor）

extension Notification.Name {
    static let gproxyOpenDiagnostics = Notification.Name("GProxyOpenDiagnostics")
    static let gproxyLaunchAntigravity = Notification.Name("GProxyLaunchAntigravity")
}

private struct DoctorProbe: Decodable {
    let reachable: Bool
    let code: String?
    let timeS: Double?
    let curlRc: Int?
    enum CodingKeys: String, CodingKey {
        case reachable, code
        case timeS = "time_s"
        case curlRc = "curl_rc"
    }
}

private struct DoctorTarget: Decodable {
    let host: String
    let direct: DoctorProbe?
    let viaProxy: DoctorProbe?
    enum CodingKeys: String, CodingKey {
        case host, direct
        case viaProxy = "via_proxy"
    }
}

private struct DoctorGroup: Decodable {
    let targets: [DoctorTarget]
    let anyReachable: Bool
    enum CodingKeys: String, CodingKey {
        case targets
        case anyReachable = "any_reachable"
    }
}

private struct DoctorGroups: Decodable {
    let login: DoctorGroup
    let region: DoctorGroup
    let business: DoctorGroup
    let app: DoctorGroup
}

private struct DoctorStage1: Decodable {
    let elapsedS: Double?
    let timeoutS: Int?
    let groups: DoctorGroups
    enum CodingKeys: String, CodingKey {
        case groups
        case elapsedS = "elapsed_s"
        case timeoutS = "timeout_s"
    }
}

private struct DoctorProcesses: Decodable {
    let mainPid: Int?
    let languageServerPid: Int?
    enum CodingKeys: String, CodingKey {
        case mainPid = "main_pid"
        case languageServerPid = "language_server_pid"
    }
}

private struct DoctorSystemProxy: Decodable {
    let httpEnable: Int?
    let httpPort: Int?
    let httpsEnable: Int?
    let httpsPort: Int?
    let socksEnable: Int?
    let socksPort: Int?
    let anyEnabled: Bool
    let probeProxy: String?
    enum CodingKeys: String, CodingKey {
        case httpEnable = "http_enable"
        case httpPort = "http_port"
        case httpsEnable = "https_enable"
        case httpsPort = "https_port"
        case socksEnable = "socks_enable"
        case socksPort = "socks_port"
        case anyEnabled = "any_enabled"
        case probeProxy = "probe_proxy"
    }
}

private struct DoctorStage0: Decodable {
    let appPath: String
    let installed: Bool
    let version: String?
    let mainBinary: Bool
    let languageServerBinary: Bool
    let processes: DoctorProcesses
    let systemProxy: DoctorSystemProxy
    enum CodingKeys: String, CodingKey {
        case appPath = "app_path"
        case installed, version
        case mainBinary = "main_binary"
        case languageServerBinary = "language_server_binary"
        case processes
        case systemProxy = "system_proxy"
    }
}

private struct DoctorRegion: Decodable {
    let status: String
    let evidence: String
    let recordedAt: String?
    let regionGroupReachable: Bool
    let note: String?
    enum CodingKeys: String, CodingKey {
        case status, evidence, note
        case recordedAt = "recorded_at"
        case regionGroupReachable = "region_group_reachable"
    }
}

private struct DoctorInjection: Decodable {
    let verdict: String
    let basis: String
    let detail: String
    let evidence: String
    let requiresPort: Bool
    let connectionsViaProxy: Int
    let connectionsDirect: Int
    let lsofElapsedS: Double?
    enum CodingKeys: String, CodingKey {
        case verdict, basis, detail, evidence
        case requiresPort = "requires_port"
        case connectionsViaProxy = "connections_via_proxy"
        case connectionsDirect = "connections_direct"
        case lsofElapsedS = "lsof_elapsed_s"
    }
}

private struct DoctorSummary: Decodable {
    let installed: Bool
    let systemProxyOn: Bool
    let connectivity: String
    let region: String
    let injection: String
    enum CodingKeys: String, CodingKey {
        case installed
        case systemProxyOn = "system_proxy_on"
        case connectivity, region, injection
    }
}

private struct DoctorReport: Decodable {
    let schema: Int
    let doctorVersion: String
    let generatedAt: String
    let stage0: DoctorStage0
    let stage1: DoctorStage1?
    let region: DoctorRegion
    let injection: DoctorInjection
    let summary: DoctorSummary
    enum CodingKeys: String, CodingKey {
        case schema
        case doctorVersion = "doctor_version"
        case generatedAt = "generated_at"
        case stage0 = "stage0_environment"
        case stage1 = "stage1_connectivity"
        case region = "region_check"
        case injection = "proxy_injection"
        case summary
    }
}

private struct DoctorOutput {
    let stdout: String
    let stderr: String
}

private func scriptURL(named name: String) -> URL? {
    var candidates: [URL] = []
    let overrideKey: String
    switch name {
    case "gproxy_doctor.sh": overrideKey = "GPROXY_DOCTOR"
    case "gproxy_port.sh": overrideKey = "GPROXY_PORT"
    case "antigravity_proxy_on.sh": overrideKey = "GPROXY_ON"
    default: overrideKey = ""
    }
    if !overrideKey.isEmpty,
       let override = ProcessInfo.processInfo.environment[overrideKey], !override.isEmpty {
        candidates.append(URL(fileURLWithPath: override))
    }
    if let resources = Bundle.main.resourceURL {
        candidates.append(resources.appendingPathComponent("scripts").appendingPathComponent(name))
    }
    // 沿可执行文件所在目录逐级上溯：源码目录、GProxyMonitor.app 内部、以及
    // 被内嵌进 GA Boot.app/Contents/Resources/ 的嵌套布局都能命中。
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<7 {
        candidates.append(directory.appendingPathComponent(name))
        candidates.append(directory.appendingPathComponent("scripts").appendingPathComponent(name))
        let parent = directory.deletingLastPathComponent()
        if parent.path == directory.path { break }
        directory = parent
    }
    // 用户目录是同用户其他进程可写的位置，只有「属于当前用户且不被 group/other 写入」才采信，
    // 否则别的进程投放一个同名脚本就能借 GA Boot 执行。
    let userScriptPath = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/GA Boot/scripts")
        .appendingPathComponent(name)
        .standardizedFileURL.path
    candidates.append(URL(fileURLWithPath: userScriptPath))
    for candidate in candidates {
        let path = candidate.standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: path) else { continue }
        if path == userScriptPath, !isSafeUserScript(path) { continue }
        return URL(fileURLWithPath: path)
    }
    return nil
}

private func isSafeUserScript(_ path: String) -> Bool {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value,
          let mode = (attrs[.posixPermissions] as? NSNumber)?.uint16Value else {
        return false
    }
    return owner == getuid() && (mode & 0o022) == 0
}

private func doctorScriptURL() -> URL? { scriptURL(named: "gproxy_doctor.sh") }
private func portScriptURL() -> URL? { scriptURL(named: "gproxy_port.sh") }
private func launchOnScriptURL() -> URL? { scriptURL(named: "antigravity_proxy_on.sh") }

// MARK: - 端口解析（gproxy_port.sh）

private struct PortDetection: Decodable {
    struct SystemProxy: Decodable {
        let httpEnable: Int?
        let httpPort: Int?
        let httpsEnable: Int?
        let httpsPort: Int?
        let socksEnable: Int?
        let socksPort: Int?
        let anyEnabled: Bool?

        enum CodingKeys: String, CodingKey {
            case httpEnable = "http_enable"
            case httpPort = "http_port"
            case httpsEnable = "https_enable"
            case httpsPort = "https_port"
            case socksEnable = "socks_enable"
            case socksPort = "socks_port"
            case anyEnabled = "any_enabled"
        }

        var summary: String {
            if anyEnabled == true {
                if httpEnable == 1, let port = httpPort {
                    return "HTTP " + String(port)
                }
                if httpsEnable == 1, let port = httpsPort {
                    return "HTTPS " + String(port)
                }
                if socksEnable == 1, let port = socksPort {
                    return "SOCKS " + String(port)
                }
                return "已开启"
            }
            return "未开启"
        }
    }

    let mode: String?
    let port: Int?
    let scheme: String?
    let host: String?
    let proxy: String?
    let source: String?
    let verified: Bool?
    let code: String?
    let elapsedS: Double?
    let systemProxy: SystemProxy?

    enum CodingKeys: String, CodingKey {
        case mode, port, scheme, host, proxy, source, verified, code
        case elapsedS = "elapsed_s"
        case systemProxy = "system_proxy"
    }

    var isDirect: Bool {
        mode == "direct" || source == "direct"
    }

    var proxyURL: String? {
        if let proxy, !proxy.isEmpty { return proxy }
        guard let port else { return nil }
        let schemeText = (scheme?.isEmpty == false) ? scheme! : "http"
        let hostText = (host?.isEmpty == false) ? host! : "127.0.0.1"
        return schemeText + "://" + hostText + ":" + String(port)
    }

    /// 端口从哪来的——用户看到「10910」时会问「你凭什么认定是 10910」。
    var sourceText: String {
        switch source {
        case "direct": return "VPN / TUN 直连"
        case "manual": return "手动指定"
        case "system_proxy", "system_proxy_http": return "系统代理"
        case "system_proxy_https": return "系统代理 HTTPS"
        case "system_proxy_socks": return "系统代理 SOCKS"
        case "cache": return "上次可用"
        case "scan": return "端口扫描"
        default: return source ?? "未知"
        }
    }
}

/// 同步跑脚本。调用方必须自己在后台队列里调，别在主线程上等。
private func runScriptSync(
    script: URL,
    arguments: [String],
    timeout: TimeInterval? = nil
) -> (stdout: String, stderr: String, code: Int32) {
    // 只保留一层实现：超时、双路并发读、子孙进程清理都在 runProcessSync 里。
    // 之前这里有第二份几乎相同的代码，且它的超时分支只 terminate 根进程，
    // 脚本里的子进程会变成孤儿继续跑。
    let run = runProcessSync(script: script, arguments: arguments, timeout: timeout)
    return (run.stdout, run.stderr, run.code)
}

/// 统一的「跑脚本 + 双路并发读 + 超时兜底」实现。
/// CLI 入口（--diagnose）和界面入口都必须走它：以前 CLI 那份是自己写的循环，
/// 没有超时，脚本卡住就只能靠外面 kill，没法作为超时分支的验证手段。
private struct ScriptRun {
    let stdout: String
    let stderr: String
    let code: Int32
    let timedOut: Bool
}

/// 收集某进程的全部子孙 PID 及其启动时间。
/// 记录启动时间是为了在 3 秒宽限期后确认「还是同一个进程」再动手——
/// 子进程被 TERM 后会被 launchd 收养，此时 pid 可能已经被复用，
/// 仅凭 pid 直接 SIGKILL 有杀错无关进程的风险。
private func processTreeSnapshot(of root: pid_t) -> [pid_t: String] {
    var snapshot: [pid_t: String] = [:]
    var queue: [pid_t] = [root]
    while let current = queue.popLast() {
        let children = childPIDs(of: current)
        for child in children where snapshot[child] == nil {
            snapshot[child] = processStartTime(of: child)
            queue.append(child)
        }
    }
    return snapshot
}

/// 跑一个短命令并带读取上限。childPIDs / processStartTime 会在
/// terminateProcessTree 里被调用，如果这里自己再无限等，超时收尾本身就会卡住。
/// 所以只用最朴素的 kill 收尾，不递归调用 terminateProcessTree。
private func runAndCapture(
    path: String,
    arguments: [String],
    timeout: TimeInterval = 3
) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    guard (try? process.run()) != nil else { return "" }
    let box = OutputBox()
    let group = DispatchGroup()
    DispatchQueue.global(qos: .utility).async(group: group) {
        box.setOut(pipe.fileHandleForReading.readDataToEndOfFile())
    }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
        usleep(20_000)
    }
    if process.isRunning {
        kill(process.processIdentifier, SIGTERM)
        usleep(200_000)
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
    _ = group.wait(timeout: .now() + 1)
    process.waitUntilExit()
    return String(decoding: box.snapshot().out, as: UTF8.self)
}

private func childPIDs(of parent: pid_t) -> [pid_t] {
    runAndCapture(path: "/usr/bin/pgrep", arguments: ["-P", String(parent)])
        .split(whereSeparator: { $0.isNewline })
        .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
}

private func processStartTime(of pid: pid_t) -> String {
    runAndCapture(path: "/bin/ps", arguments: ["-o", "lstart=", "-p", String(pid)])
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 收尾一棵进程树：先快照子孙，TERM 根进程，宽限期后按「pid + 启动时间」双条件清理残留。
/// 不这么做的话，脚本被 TERM 时它起的后台子进程会变成孤儿，一直挂着。
private func terminateProcessTree(_ root: pid_t) {
    let snapshot = processTreeSnapshot(of: root)
    kill(root, SIGTERM)
    let deadline = Date().addingTimeInterval(3)
    while kill(root, 0) == 0 && Date() < deadline {
        usleep(50_000)
    }
    if kill(root, 0) == 0 { kill(root, SIGKILL) }
    for (pid, started) in snapshot {
        guard kill(pid, 0) == 0 else { continue }
        guard !started.isEmpty, processStartTime(of: pid) == started else { continue }
        kill(pid, SIGKILL)
    }
}

/// 两个读 pipe 的线程与主线程之间的最小同步点。
private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func setOut(_ data: Data) { lock.lock(); out = data; lock.unlock() }
    func setErr(_ data: Data) { lock.lock(); err = data; lock.unlock() }
    func snapshot() -> (out: Data, err: Data) {
        lock.lock()
        defer { lock.unlock() }
        return (out, err)
    }
}

private func runProcessSync(script: URL, arguments: [String], timeout: TimeInterval?) -> ScriptRun {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = [script.path] + arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    do {
        try process.run()
    } catch {
        return ScriptRun(stdout: "", stderr: "执行失败：\(error.localizedDescription)", code: -1, timedOut: false)
    }
    // 两个 pipe 必须并发读，否则 64KB 缓冲写满会互相卡死。
    // 结果装在带锁的盒子里：group.wait 有可能超时先返回，那时闭包还在写，
    // 直接读写这两个 var 就是跨线程竞争。
    let group = DispatchGroup()
    let box = OutputBox()
    DispatchQueue.global(qos: .userInitiated).async(group: group) {
        box.setOut(outPipe.fileHandleForReading.readDataToEndOfFile())
    }
    DispatchQueue.global(qos: .userInitiated).async(group: group) {
        box.setErr(errPipe.fileHandleForReading.readDataToEndOfFile())
    }
    var timedOut = false
    if let timeout {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            timedOut = true
            // 连子孙一起收：只 terminate 根进程会留下孤儿 curl/pgrep 继续跑。
            terminateProcessTree(process.processIdentifier)
        }
    }
    // 读端也不能无限等：孙进程可能还握着写端。
    _ = group.wait(timeout: .now() + 3)
    if process.isRunning { _ = group.wait(timeout: .now() + 2) }
    process.waitUntilExit()
    let captured = box.snapshot()
    return ScriptRun(
        stdout: String(decoding: captured.out, as: UTF8.self),
        stderr: String(decoding: captured.err, as: UTF8.self),
        code: process.terminationStatus,
        timedOut: timedOut
    )
}

private func runPortDetection(quick: Bool, timeout: Int = 3) -> PortDetection? {
    guard let script = portScriptURL() else { return nil }
    var arguments = ["--timeout", String(timeout)]
    if quick { arguments.insert("--quick", at: 0) }
    let result = runScriptSync(script: script, arguments: arguments, timeout: quick ? 8 : 40)
    guard let data = result.stdout.data(using: .utf8),
          let decoded = try? JSONDecoder().decode(PortDetection.self, from: data) else {
        return nil
    }
    return decoded
}

private struct LaunchOutcome: Decodable {
    let status: String
    let stage: String
    let message: String
    let port: Int?
    let proxy: String?
    let messages: [String]?
    let selfcheck: SelfCheck?

    struct SelfCheck: Decodable {
        let ran: Bool
        let languageServerPid: Int?
        let connectionsViaProxy: Int?
        let connectionsDirect: Int?
        let pass: Bool?

        enum CodingKeys: String, CodingKey {
            case ran
            case languageServerPid = "language_server_pid"
            case connectionsViaProxy = "connections_via_proxy"
            case connectionsDirect = "connections_direct"
            case pass
        }
    }
}

private func runLaunch(proxy: String, direct: Bool = false, restart: Bool) -> LaunchOutcome? {
    guard let script = launchOnScriptURL() else { return nil }
    var arguments = ["--json", "--selfcheck-wait=6"]
    if restart { arguments.append("--restart") }
    if direct {
        arguments.append("--direct")
    } else if !proxy.isEmpty {
        arguments.append(proxy)
    }
    let result = runScriptSync(script: script, arguments: arguments, timeout: 90)
    guard let data = result.stdout.data(using: .utf8),
          let decoded = try? JSONDecoder().decode(LaunchOutcome.self, from: data) else {
        return nil
    }
    return decoded
}

/// 诊断脚本的超时。脚本内部各阶段都有 curl --max-time，正常 20 秒内结束；
/// 给到 45 秒是给「网络全不通 + 候选端口扫描」留余量。超时后必须收尾，
/// 否则界面上会永远停在「检查中」，连重新检查的按钮都被禁掉。
private let doctorTimeout: TimeInterval = 45

private enum DoctorRunError: LocalizedError {
    case timedOut(seconds: Int)
    case scriptMissing
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "诊断超过 \(seconds) 秒没有结果，已中止。请检查网络或代理客户端后重试。"
        case .scriptMissing:
            return "没有传入诊断脚本路径。"
        case .launchFailed(let detail):
            return "诊断脚本没能执行：\(detail)"
        }
    }
}

private func runDoctorProcess(arguments: [String], completion: @escaping (Result<DoctorOutput, Error>) -> Void) {
    guard let script = arguments.first else {
        DispatchQueue.main.async {
            completion(.failure(DoctorRunError.scriptMissing))
        }
        return
    }
    let rest = Array(arguments.dropFirst())
    DispatchQueue.global(qos: .userInitiated).async {
        let run = runProcessSync(
            script: URL(fileURLWithPath: script),
            arguments: rest,
            timeout: doctorTimeout
        )
        if run.timedOut {
            DispatchQueue.main.async {
                completion(.failure(DoctorRunError.timedOut(seconds: Int(doctorTimeout))))
            }
            return
        }
        if run.code == -1 {
            DispatchQueue.main.async {
                completion(.failure(DoctorRunError.launchFailed(run.stderr)))
            }
            return
        }
        let output = DoctorOutput(stdout: run.stdout, stderr: run.stderr)
        DispatchQueue.main.async { completion(.success(output)) }
    }
}

@MainActor
private final class DiagnosticsModel: ObservableObject {
    @Published private(set) var report: DoctorReport?
    @Published private(set) var running = false
    @Published private(set) var errorText: String?
    @Published private(set) var savedPath: String?
    @Published private(set) var finishedAt: Date?
    @Published private(set) var regionStatus: String

    init() {
        regionStatus = UserDefaults.standard.string(forKey: "GProxyRegionAttestation") ?? "not_checked"
    }

    var regionArgument: String {
        switch regionStatus {
        case "user_attested_supported": return "supported"
        case "user_attested_unsupported": return "unsupported"
        case "user_attested_skipped": return "skipped"
        default: return ""
        }
    }

    /// 仅供 --render-view 测试缝注入假报告。
    func inject(_ report: DoctorReport) {
        self.report = report
        finishedAt = Date()
    }

    func setRegion(_ status: String) {
        regionStatus = status
        UserDefaults.standard.set(status, forKey: "GProxyRegionAttestation")
        UserDefaults.standard.set(Date(), forKey: "GProxyRegionAttestedAt")
    }

    func run(save: Bool = false) {
        guard !running else { return }
        guard let script = doctorScriptURL() else {
            errorText = "找不到 gproxy_doctor.sh，请重新安装启动器"
            return
        }
        running = true
        errorText = nil
        if save { savedPath = nil }
        var arguments = [script.path, "--timeout", "4"]
        if !regionArgument.isEmpty {
            arguments.append(contentsOf: ["--region", regionArgument])
        }
        if save { arguments.append("--save") }
        runDoctorProcess(arguments: arguments) { [weak self] result in
            guard let self else { return }
            self.running = false
            switch result {
            case .failure(let error):
                self.errorText = "执行失败：\(error.localizedDescription)"
            case .success(let output):
                if let data = output.stdout.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(DoctorReport.self, from: data) {
                    self.report = decoded
                    self.finishedAt = Date()
                } else {
                    self.errorText = output.stderr.isEmpty ? "诊断输出不是合法 JSON" : output.stderr
                }
                if save {
                    for line in output.stderr.split(separator: "\n").reversed() {
                        guard line.contains("快照已保存") else { continue }
                        if let separator = line.range(of: "：") {
                            self.savedPath = String(line[separator.upperBound...]).trimmingCharacters(in: .whitespaces)
                        } else {
                            self.savedPath = String(line)
                        }
                        break
                    }
                }
            }
        }
    }
}

// MARK: - 地区确认引导（应用内弹窗，回调式）

private enum GuideBannerKind {
    case ok, warn, bad

    var color: Color {
        switch self {
        case .ok: return brandGreen
        case .warn: return Color(red: 1.0, green: 0.78, blue: 0.30)
        case .bad: return Color(red: 1.0, green: 0.42, blue: 0.40)
        }
    }

    var icon: String {
        switch self {
        case .ok: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .bad: return "xmark.octagon.fill"
        }
    }
}

private struct RegionGuideView: View {
    let bannerKind: GuideBannerKind
    let bannerText: String
    let onSupported: () -> Void
    let onUnsupported: () -> Void
    let onOpenTerms: () -> Void
    let onOpenForm: () -> Void
    let onOpenFaq: () -> Void

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    BrandMark(size: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("GA BOOT")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .tracking(1.2)
                        Text("地区确认")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    Spacer()
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: bannerKind.icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(bannerKind.color)
                    Text(bannerText)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(bannerKind.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(bannerKind.color.opacity(0.30), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 8) {
                    stepRow(index: "1", text: "用登录 Antigravity 的那个 Google 账号打开浏览器。多账号时先看右上角头像，确认没串号。")
                    stepRow(index: "2", text: "打开 https://policies.google.com/terms")
                    stepRow(index: "3", text: "看标题下方那行「国家/地区版本」，这就是该账号的关联地区。")
                }

                Text("中国大陆、中国香港、中国澳门都不在支持列表内（台湾在列）。地区不对可提交更正，官方未公示审核时长，通过后需退出 Antigravity 重新登录。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.48))
                    .fixedSize(horizontal: false, vertical: true)

                Text("已登录状态下，条款页显示的是账号关联地区，与代理出口无关，挂着代理查结果一样准。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.48))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    linkButton(title: "打开条款页", action: onOpenTerms)
                    linkButton(title: "改地区", action: onOpenForm)
                    linkButton(title: "支持列表", action: onOpenFaq)
                    Spacer()
                }

                Spacer(minLength: 0)

                HStack(spacing: 10) {
                    Button(action: onUnsupported) {
                        Text("地区不对")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.72))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    Button(action: onSupported) {
                        Text("在支持地区")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(LinearGradient(colors: [brandMint, brandGreen], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .shadow(color: brandGreen.opacity(0.25), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .foregroundStyle(.white)
        }
        .frame(width: 460, height: 420)
        .background(Color.clear)
        .preferredColorScheme(.dark)
        .onExitCommand(perform: onUnsupported)
    }

    private func stepRow(index: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(index)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(brandMint)
                .frame(width: 16, height: 16)
                .background(brandGreen.opacity(0.16), in: Circle())
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.70))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func linkButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(brandMint.opacity(0.9))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(brandGreen.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

@MainActor
private final class RegionGuideController {
    private var window: NSWindow?
    private var onFinish: ((String?) -> Void)?

    func present(bannerKind: GuideBannerKind, bannerText: String, completion: @escaping (String?) -> Void) {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        onFinish = completion
        let view = RegionGuideView(
            bannerKind: bannerKind,
            bannerText: bannerText,
            onSupported: { [weak self] in self?.finish("supported") },
            onUnsupported: { [weak self] in self?.finish("unsupported") },
            onOpenTerms: { openExternal("https://policies.google.com/terms") },
            onOpenForm: { openExternal("https://policies.google.com/country-association-form") },
            onOpenFaq: { openExternal("https://antigravity.google/docs/faq#what-is-google-antigravitys-geographical-availability") }
        )
        let created = FloatingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.isReleasedWhenClosed = false
        created.appearance = NSAppearance(named: .darkAqua)
        created.contentView = NSHostingController(rootView: view).view
        created.center()
        created.level = .floating
        window = created
        NSApp.activate(ignoringOtherApps: true)
        created.makeKeyAndOrderFront(nil)
    }

    private func finish(_ result: String?) {
        window?.orderOut(nil)
        window = nil
        let callback = onFinish
        onFinish = nil
        callback?(result)
    }

    fileprivate func dismissIfPresented() {
        guard window != nil else { return }
        finish(nil)
    }
}

private func openExternal(_ urlString: String) {
    guard let url = URL(string: urlString) else { return }
    NSWorkspace.shared.open(url)
}

// MARK: - 诊断面板

private struct DoctorRow: View {
    let label: String
    let value: String
    let tone: Color

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.48))
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(tone)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct DoctorSection<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(brandMint.opacity(0.75))
                Text(title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
            }
            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct DiagnosticsView: View {
    @EnvironmentObject private var model: DiagnosticsModel
    let onClose: () -> Void
    let onOpenGuide: () -> Void

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                header
                if let report = model.report {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            environmentSection(report)
                            connectivitySection(report)
                            regionSection(report)
                            injectionSection(report)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if let error = model.errorText {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("诊断没有跑起来", systemImage: "xmark.octagon.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.40))
                        Text(error)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.62))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(red: 1.0, green: 0.42, blue: 0.40).opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Spacer(minLength: 0)
                } else {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在检查环境、连通性与代理注入…")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                footer
            }
            .padding(18)
            .foregroundStyle(.white)
        }
        .frame(width: 460, height: 640)
        .background(Color.clear)
        .preferredColorScheme(.dark)
        .onExitCommand(perform: onClose)
    }

    private var header: some View {
        HStack(spacing: 10) {
            BrandMark(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("GA BOOT")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .tracking(1.2)
                Text("环境诊断")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
            }
            Spacer()
            if model.running {
                ProgressView()
                    .controlSize(.mini)
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 24, height: 24)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("关闭")
            .accessibilityLabel("关闭环境诊断窗口")
        }
    }

    private func environmentSection(_ report: DoctorReport) -> some View {
        DoctorSection(title: "环境", icon: "desktopcomputer") {
            VStack(spacing: 4) {
                DoctorRow(label: "Antigravity", value: report.stage0.installed ? "已安装 \(report.stage0.version ?? "版本未知")" : "未安装", tone: report.stage0.installed ? .white.opacity(0.85) : warnColor)
                DoctorRow(label: "二进制", value: binaryText(report.stage0), tone: report.stage0.mainBinary && report.stage0.languageServerBinary ? .white.opacity(0.85) : warnColor)
                DoctorRow(label: "主进程", value: pidText(report.stage0.processes.mainPid), tone: report.stage0.processes.mainPid != nil ? brandMint : .white.opacity(0.55))
                DoctorRow(label: "language_server", value: pidText(report.stage0.processes.languageServerPid), tone: report.stage0.processes.languageServerPid != nil ? brandMint : .white.opacity(0.55))
                DoctorRow(label: "系统代理", value: systemProxyText(report.stage0.systemProxy), tone: report.stage0.systemProxy.anyEnabled ? brandMint : warnColor)
            }
        }
    }

    private func connectivitySection(_ report: DoctorReport) -> some View {
        DoctorSection(title: "分流连通", icon: "antenna.radiowaves.left.and.right") {
            VStack(spacing: 4) {
                if let stage1 = report.stage1 {
                    groupRow("登录", stage1.groups.login)
                    groupRow("区域", stage1.groups.region)
                    groupRow("业务", stage1.groups.business)
                    groupRow("应用站", stage1.groups.app)
                    if let elapsed = stage1.elapsedS {
                        HStack {
                            Spacer()
                            Text(String(format: "耗时 %.2fs（超时 %ds）", elapsed, stage1.timeoutS ?? 4))
                                .font(.system(size: 9))
                                .foregroundStyle(.white.opacity(0.30))
                        }
                    }
                } else {
                    DoctorRow(label: "本轮", value: "跳过探测（--no-probe）", tone: .white.opacity(0.55))
                }
            }
        }
    }

    private func groupRow(_ label: String, _ group: DoctorGroup) -> some View {
        let total = group.targets.count
        let hasProxy = group.targets.contains { $0.viaProxy != nil }
        let proxyOk = group.targets.compactMap(\.viaProxy).filter(\.reachable)
        let directOk = group.targets.compactMap(\.direct).filter(\.reachable)

        let detail: String
        if hasProxy {
            let latency = proxyOk.first?.timeS.map { String(format: " %.2fs", $0) } ?? ""
            let proxyPart = proxyOk.isEmpty ? "代理 不通 0/\(total)" : "代理 通 \(proxyOk.count)/\(total)\(latency)"
            let directPart = "直连 \(directOk.count)/\(total)"
            detail = "\(proxyPart) · \(directPart)"
        } else {
            let latency = directOk.first?.timeS.map { String(format: " %.2fs", $0) } ?? ""
            detail = directOk.isEmpty ? "直连 不通 0/\(total)" : "直连 通 \(directOk.count)/\(total)\(latency)"
        }

        let hostsText = group.targets.map { target -> String in
            let ok = (target.viaProxy?.reachable == true) || (target.direct?.reachable == true)
            let short = target.host.replacingOccurrences(of: ".googleapis.com", with: "")
            return "\(short) \(ok ? "✓" : "✗")"
        }.joined(separator: "  ")

        return VStack(alignment: .leading, spacing: 2) {
            DoctorRow(label: label, value: detail, tone: group.anyReachable ? brandMint : warnColor)
            if !hostsText.isEmpty {
                Text(hostsText)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.36))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private func regionSection(_ report: DoctorReport) -> some View {
        DoctorSection(title: "地区", icon: "globe.asia.australia") {
            VStack(spacing: 4) {
                DoctorRow(label: "结论", value: regionStatusText(report.region.status), tone: regionTone(report.region.status))
                DoctorRow(label: "证据", value: report.region.evidence == "user_attested" ? "你自述（非程序验证）" : "无", tone: .white.opacity(0.55))
                DoctorRow(label: "条款页可达", value: report.region.regionGroupReachable ? "是" : "否", tone: report.region.regionGroupReachable ? brandMint : warnColor)
                if let note = report.region.note, !note.isEmpty {
                    Text(note)
                        .font(.system(size: 9.5))
                        .foregroundStyle(warnColor.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button(action: onOpenGuide) {
                        Text("去确认地区")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(brandMint.opacity(0.9))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(brandGreen.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func injectionSection(_ report: DoctorReport) -> some View {
        DoctorSection(title: "代理注入", icon: "arrow.triangle.branch") {
            VStack(alignment: .leading, spacing: 4) {
                DoctorRow(label: "判定", value: injectionText(report.injection.verdict), tone: injectionTone(report.injection.verdict))
                DoctorRow(label: "依据", value: report.injection.basis, tone: .white.opacity(0.55))
                Text(report.injection.detail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.48))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if report.injection.connectionsViaProxy > 0 || report.injection.connectionsDirect > 0 {
                    DoctorRow(
                        label: "连接",
                        value: "代理 \(report.injection.connectionsViaProxy) · 直连 \(report.injection.connectionsDirect)",
                        tone: .white.opacity(0.55)
                    )
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let saved = model.savedPath {
                Button(action: {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: saved)])
                }) {
                    Label("在 Finder 中查看快照", systemImage: "folder.fill")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(brandMint.opacity(0.9))
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help(saved)
            } else if let finished = model.finishedAt {
                Text("更新 \(finished.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.28))
            }
            Spacer()
            Button(action: { model.run(save: true) }) {
                Text("导出快照")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(model.running ? 0.35 : 0.75))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(model.running)
            Button(action: { model.run(save: false) }) {
                Text(model.running ? "检查中…" : "重新检查")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(LinearGradient(colors: [brandMint, brandGreen], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .opacity(model.running ? 0.45 : 1)
            }
            .buttonStyle(.plain)
            .disabled(model.running)
        }
    }

    private var warnColor: Color { Color(red: 1.0, green: 0.72, blue: 0.35) }

    private func pidText(_ pid: Int?) -> String {
        if let pid { return "运行中 · \(pid)" }
        return "未运行"
    }

    private func binaryText(_ stage0: DoctorStage0) -> String {
        let main = stage0.mainBinary ? "主程序 ✓" : "主程序 ✗"
        let ls = stage0.languageServerBinary ? "sidecar ✓" : "sidecar ✗"
        return "\(main) · \(ls)"
    }

    private func systemProxyText(_ proxy: DoctorSystemProxy) -> String {
        if proxy.anyEnabled {
            var parts: [String] = []
            if proxy.httpEnable == 1, let port = proxy.httpPort { parts.append("HTTP \(port)") }
            if proxy.httpsEnable == 1, let port = proxy.httpsPort { parts.append("HTTPS \(port)") }
            if proxy.socksEnable == 1, let port = proxy.socksPort { parts.append("SOCKS \(port)") }
            return parts.isEmpty ? "已开启" : parts.joined(separator: " · ")
        }
        return "未开启"
    }

    private func regionStatusText(_ status: String) -> String {
        switch status {
        case "user_attested_supported": return "你确认在支持地区"
        case "user_attested_unsupported": return "你确认地区不支持"
        case "user_attested_skipped": return "你跳过了确认"
        default: return "未确认"
        }
    }

    private func regionTone(_ status: String) -> Color {
        switch status {
        case "user_attested_supported": return brandMint
        case "user_attested_unsupported": return Color(red: 1.0, green: 0.42, blue: 0.40)
        case "user_attested_skipped": return .white.opacity(0.55)
        default: return warnColor
        }
    }

    private func injectionText(_ verdict: String) -> String {
        switch verdict {
        case "not_installed": return "无法判定（未安装）"
        case "not_needed": return "不需要单独注入"
        case "needed": return "需要注入代理环境变量"
        case "mixed": return "部分走代理，建议注入"
        default: return "无法判定"
        }
    }

    private func injectionTone(_ verdict: String) -> Color {
        switch verdict {
        case "not_needed": return brandMint
        case "needed", "mixed": return warnColor
        default: return .white.opacity(0.55)
        }
    }
}

/// 无边框窗口的两个补丁：
/// 1. canBecomeKey 默认 false，ESC(onExitCommand) 收不到键盘事件；
/// 2. isMovableByWindowBackground 要求 hitTest 命中的视图同意「拖我等于拖窗口」，
///    而 NSHostingView 默认返回 false，且 SwiftUI 背景会把整块内容区吃成可命中，
///    结果就是背景拖动永远不触发 —— 用户看到的正是「窗口拖不动」。见 DraggableHostingView。
@MainActor
private final class FloatingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}



@MainActor
private final class DiagnosticsWindowController {
    private var window: NSWindow?

    func present(model: DiagnosticsModel, onOpenGuide: @escaping () -> Void) {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            model.run(save: false)
            return
        }
        let view = DiagnosticsView(
            onClose: { [weak self] in self?.close() },
            onOpenGuide: onOpenGuide
        )
        .environmentObject(model)
        let created = FloatingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.isReleasedWhenClosed = false
        created.appearance = NSAppearance(named: .darkAqua)
        created.contentView = NSHostingController(rootView: view).view
        created.center()
        created.level = .floating
        window = created
        NSApp.activate(ignoringOtherApps: true)
        created.makeKeyAndOrderFront(nil)
        model.run(save: false)
    }

    func close() {
        window?.orderOut(nil)
        window = nil
    }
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
    /// 浮层窗口拖动用独立的字段，避免与主窗口那套（mouseLocation + 固定原点）互相污染
    private var floatingDragLast: NSPoint?
    private let diagnostics = DiagnosticsModel()
    private let diagnosticsWindow = DiagnosticsWindowController()
    private let regionGuide = RegionGuideController()
    private var diagnosticsObserver: NSObjectProtocol?
    private var launchObserver: NSObjectProtocol?
    private var launching = false
    private var launchFinishedAt: Date?

    init(proxy: String, interval: Double) {
        model = MonitorModel(proxy: proxy, interval: interval)
        traffic = TrafficModel()
        super.init()
        model.isAppRunning = { [weak traffic = self.traffic] in
            traffic?.isRunning == true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 842),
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
            .frame(width: 460, height: 842)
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
            y: window.frame.maxY - 90,
            width: window.frame.width - 124,
            height: 90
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
        diagnosticsObserver = NotificationCenter.default.addObserver(
            forName: .gproxyOpenDiagnostics,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.openDiagnostics() }
        }
        launchObserver = NotificationCenter.default.addObserver(
            forName: .gproxyLaunchAntigravity,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.launchAntigravity() }
        }
        if diagnostics.regionStatus == "not_checked" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.diagnostics.run(save: false)
            }
        }
        // 调试钩子：无辅助功能权限时，靠这两个环境变量把窗口顶出来，
        // 再用 CGWindowList 读窗口几何验证真的建成了。
        let env = ProcessInfo.processInfo.environment
        if env["GPROXY_OPEN_DIAGNOSTICS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.openDiagnostics()
            }
        }
        // 启动器拉起的首次自动启动：代理没开也没关系，失败原因写在窗内，
        // 用户开好代理后点按钮重试即可，不必退掉重开。
        if CommandLine.arguments.contains("--auto-launch") || env["GPROXY_AUTO_LAUNCH"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.launchAntigravity()
            }
        }
        if env["GPROXY_OPEN_REGION_GUIDE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                self?.presentRegionGuide()
            }
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.title = "G"
            button.font = NSFont.systemFont(ofSize: 13, weight: .bold)
            button.toolTip = "GA Boot"
        }
        let menu = NSMenu()
        let showItem = NSMenuItem(title: "显示 GA Boot", action: #selector(showMonitor), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        let diagnoseItem = NSMenuItem(title: "环境诊断", action: #selector(openDiagnostics), keyEquivalent: "d")
        diagnoseItem.target = self
        menu.addItem(diagnoseItem)
        let launchItem = NSMenuItem(title: "启动 Antigravity", action: #selector(launchFromMenu), keyEquivalent: "r")
        launchItem.target = self
        menu.addItem(launchItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 GA Boot", action: #selector(quitMonitor), keyEquivalent: "q")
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

    @objc private func launchFromMenu() {
        launchAntigravity()
    }

    @objc private func openDiagnostics() {
        diagnosticsWindow.present(model: diagnostics, onOpenGuide: { [weak self] in self?.presentRegionGuide() })
    }

    private func presentRegionGuide() {
        guard let report = diagnostics.report else {
            regionGuide.present(
                bannerKind: .warn,
                bannerText: "还没跑过诊断，先确认条款页能否打开再照着核对。"
            ) { [weak self] result in self?.recordRegion(result) }
            return
        }
        let regionReachable = report.region.regionGroupReachable
        let proxyOn = report.stage0.systemProxy.anyEnabled
        let kind: GuideBannerKind
        let text: String
        if regionReachable {
            kind = .ok
            text = "条款页当前可达，可以照着下面三步核对账号地区。"
        } else if proxyOn {
            kind = .warn
            text = "系统代理已开启，但条款页仍然打不开。先确认代理本身是否能连通，再回来核对地区。"
        } else {
            kind = .bad
            text = "当前直连打不开条款页（policies.google.com），需要先开启代理才能核对。"
        }
        regionGuide.present(bannerKind: kind, bannerText: text) { [weak self] result in
            self?.recordRegion(result)
        }
    }

    private func recordRegion(_ result: String?) {
        switch result {
        case "supported":
            diagnostics.setRegion("user_attested_supported")
            diagnostics.run(save: false)
        case "unsupported":
            diagnostics.setRegion("user_attested_unsupported")
        default:
            diagnostics.setRegion("user_attested_skipped")
        }
    }

    // MARK: - 启动 Antigravity

    /// 手动点按钮或启动器首次拉起时走同一条路：
    /// 先让 gproxy_port.sh 现场定端口（不信任启动那一刻的快照），
    /// 再让 antigravity_proxy_on.sh 注入并启动；失败只把原因写在窗内，不弹死框。
    private func launchAntigravity() {
        guard !launching else { return }
        launching = true
        model.setLaunching(true)
        model.noteLaunch("正在检测代理端口…")
        let restart = model.needsRestart || (launchFinishedAt != nil)
        let interval = model.interval
        DispatchQueue.global(qos: .userInitiated).async {
            var detected: PortDetection?
            for attempt in 0..<2 {
                detected = runPortDetection(quick: false)
                if detected?.verified == true { break }
                // 系统代理没开时 gproxy_port.sh 会走候选扫描，扫不到就没必要再问一遍。
                if detected?.systemProxy?.anyEnabled == false { break }
                if attempt == 0 { usleep(600_000) }
            }
            let verified = detected?.verified == true
            let isDirect = detected?.isDirect == true
            let port = detected?.port.map(String.init) ?? ""
            let proxyArg = detected?.proxyURL ?? port
            var outcome: LaunchOutcome?
            if verified {
                outcome = runLaunch(proxy: proxyArg, direct: isDirect, restart: restart)
            }
            DispatchQueue.main.async {
                self.handleLaunchResult(
                    detected: detected,
                    verified: verified,
                    outcome: outcome,
                    interval: interval
                )
            }
        }
    }

    private func handleLaunchResult(
        detected: PortDetection?,
        verified: Bool,
        outcome: LaunchOutcome?,
        interval: Double
    ) {
        launching = false
        model.setLaunching(false)
        let isDirect = detected?.isDirect == true
        if isDirect && verified, let detected {
            model.enableDirectMode(source: detected.sourceText)
        } else if let detected, let proxy = detected.proxyURL, detected.port != nil {
            model.setProxyAvailable(true)
            if model.proxy != proxy || model.directMode {
                model.updateProxy(proxy, source: detected.sourceText)
            }
        } else {
            model.setProxyAvailable(false)
        }
        if !verified {
            model.setNeedsRestart(false)
            let systemOff = detected?.systemProxy?.anyEnabled == false
            if systemOff {
                model.noteLaunch("没有检测到可用代理：系统代理未开启，且直连不可达。开好代理或 VPN 后点这里重试。")
            } else if let detected, detected.port != nil {
                model.noteLaunch("代理端口 \(detected.port!) 连不通，确认客户端在运行后再试。")
            } else {
                model.noteLaunch("没找到可用代理端口，且直连不可达。先开代理或 VPN，再点这里重试。")
            }
            model.refreshPortSoon(interval: interval)
            return
        }
        guard let outcome else {
            model.setNeedsRestart(false)
            model.noteLaunch("启动脚本没有返回可解析结果，检查是否被系统拦截。")
            return
        }
        if outcome.status == "ok" {
            launchFinishedAt = Date()
            model.setNeedsRestart(false)
            if isDirect {
                model.noteLaunch("已按系统路由（VPN / TUN）启动")
                return
            }
            if let proxy = outcome.proxy, !proxy.isEmpty {
                model.updateProxy(proxy, source: "已启动")
            }
            let check = outcome.selfcheck
            if let check, check.pass == true {
                model.noteLaunch("已启动 · 代理链路自检通过（\(check.connectionsViaProxy ?? 0) 条连接走代理）")
            } else if let check, check.ran {
                model.noteLaunch("已启动，但自检显示语言服务仍直连（代理 \(check.connectionsViaProxy ?? 0) / 直连 \(check.connectionsDirect ?? 0)）")
            } else {
                model.noteLaunch("已启动")
            }
        } else if outcome.stage == "already_running" {
            model.setNeedsRestart(true)
            model.noteLaunch(isDirect ? "Antigravity 已在运行，点击上方按钮重新启动" : "Antigravity 已在运行（未注入代理），点击上方按钮带代理重启")
        } else {
            model.setNeedsRestart(false)
            model.noteLaunch("启动失败：\(outcome.message)")
        }
    }

    /// 浮层窗口（环境诊断 / 地区确认）的拖动。
    /// isMovableByWindowBackground 在这里不生效——SwiftUI 宿主视图挡住了
    /// hitTest 的背景判定，所以走和主窗口同一套事件监听方案。
    private func handleFloatingDrag(_ event: NSEvent, window: NSWindow) -> NSEvent? {
        let location = event.locationInWindow
        let size = window.frame.size
        // 逐帧增量必须用「屏幕坐标」算：窗口跟着光标走的时候 locationInWindow
        // 几乎不变（光标相对窗口没动），拿它做增量会一直是 0，表现为拖一帧就停。
        let screenPoint = window.convertPoint(toScreen: location)

        // 已经在拖 -> 无论光标飞到哪都继续，否则快速拖动时会被下面的热区判定丢掉
        if event.type != .leftMouseDown {
            guard let last = floatingDragLast else { return event }
            if event.type == .leftMouseDragged {
                let origin = window.frame.origin
                window.setFrameOrigin(NSPoint(
                    x: origin.x + (screenPoint.x - last.x),
                    y: origin.y + (screenPoint.y - last.y)
                ))
                floatingDragLast = screenPoint
            } else {
                floatingDragLast = nil
            }
            return nil
        }

        // 只有「按下」需要判定热区：顶部 header 一条（BrandMark 30 + 上内边距 18），
        // 右侧 76pt 让给关闭按钮，否则按下就被当成拖动、按钮点不动。
        let handleHeight: CGFloat = 66
        guard location.y >= size.height - handleHeight,
              location.x < size.width - 76 else {
            // 在热区外按下 = 不是拖动。必须清掉残留起点，否则鼠标在窗口外松开
            // 丢掉 mouseUp 之后，下一次普通的拖动事件会带着旧起点乱跳。
            floatingDragLast = nil
            return event
        }
        floatingDragLast = screenPoint
        return nil
    }

    private func handleWindowEvent(_ event: NSEvent) -> NSEvent? {
        if let candidate = event.window, candidate is FloatingWindow {
            return handleFloatingDrag(event, window: candidate)
        }
        guard let window = monitorWindow, event.window === window else { return event }
        let location = event.locationInWindow
        let contentSize = window.contentView?.bounds.size ?? .zero
        // 热区必须与 header 的实际位置一致：顶部让出 44（标题栏 32 + 留白 12），
        // header 高 34，所以只有 顶-78 .. 顶-44 这一段是标题区；
        // 右侧 124 以右是三个圆钮，落进热区会被吞掉点击事件。
        let inHeaderY = location.y >= contentSize.height - 78 && location.y <= contentSize.height - 44
        let inHeader = inHeaderY && location.x < contentSize.width - 124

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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMonitor()
        return true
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
        if let diagnosticsObserver {
            NotificationCenter.default.removeObserver(diagnosticsObserver)
            self.diagnosticsObserver = nil
        }
        if let launchObserver {
            NotificationCenter.default.removeObserver(launchObserver)
            self.launchObserver = nil
        }
        diagnosticsWindow.close()
        regionGuide.dismissIfPresented()
        model.stop()
        traffic.stop()
    }
}

@main
@MainActor
private struct GProxyUI {
    /// 离屏渲染任意 SwiftUI 视图为 PNG 数据。
    /// 必须走 NSHostingView + cacheDisplay：ImageRenderer 不渲染 ScrollView
    /// 内部与 ultraThinMaterial 材质，出图会是空白。
    @MainActor
    static func render<V: View>(_ view: V, size: NSSize) -> Data {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return Data() }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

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

        if let monitorIndex = arguments.firstIndex(of: "--render-monitor") {
            guard monitorIndex + 1 < arguments.count else {
                FileHandle.standardError.write(Data("--render-monitor 需要 <输出png>\n".utf8))
                exit(2)
            }
            let outPath = arguments[monitorIndex + 1]
            let m = MonitorModel(proxy: "", interval: 2)
            // 让离屏渲染能验「代理可用 / 未检测到」两种页脚，否则只能看到默认态。
            if let flag = arguments.firstIndex(of: "--proxy-available"),
               flag + 1 < arguments.count {
                m.setProxyAvailable(arguments[flag + 1] == "1")
            }
            if let flag = arguments.firstIndex(of: "--launch-state"),
               flag + 1 < arguments.count {
                m.noteLaunch(arguments[flag + 1])
            }
            let t = TrafficModel()
            let view = MonitorView()
                .environmentObject(m)
                .environmentObject(t)
                .frame(width: 460, height: 842)
            try? GProxyUI.render(view, size: NSSize(width: 460, height: 842))
                .write(to: URL(fileURLWithPath: outPath))
            print("rendered=\(outPath)")
            exit(0)
        }

        if let regionIndex = arguments.firstIndex(of: "--render-region") {
            guard regionIndex + 2 < arguments.count else {
                FileHandle.standardError.write(Data("--render-region 需要 <ok|warn|bad> <输出png>\n".utf8))
                exit(2)
            }
            let kindName = arguments[regionIndex + 1]
            let outPath = arguments[regionIndex + 2]
            let kind: GuideBannerKind = kindName == "ok" ? .ok : (kindName == "bad" ? .bad : .warn)
            let text: String
            switch kind {
            case .ok: text = "条款页当前可达，可以直接核对。"
            case .bad: text = "当前直连打不开条款页（policies.google.com），需要先开启代理才能核对。"
            case .warn: text = "系统代理已开启但条款页仍打不开，请先检查代理是否正常。"
            }
            let view = RegionGuideView(
                bannerKind: kind,
                bannerText: text,
                onSupported: {},
                onUnsupported: {},
                onOpenTerms: {},
                onOpenForm: {},
                onOpenFaq: {}
            )
            .frame(width: 460, height: 420)
            try? GProxyUI.render(view, size: NSSize(width: 460, height: 420))
                .write(to: URL(fileURLWithPath: outPath))
            print("rendered=\(outPath)")
            exit(0)
        }

        if let renderIndex = arguments.firstIndex(of: "--render-view") {
            // 离屏渲染诊断视图为 PNG：屏幕录制权限不可用时，这是唯一能
            // 真正看到界面长什么样、且验证视图不会崩的办法。
            guard renderIndex + 2 < arguments.count else {
                FileHandle.standardError.write(Data("--render-view 需要 <json路径> <输出png>\n".utf8))
                exit(2)
            }
            let reportPath = arguments[renderIndex + 1]
            let outPath = arguments[renderIndex + 2]
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: reportPath)),
                  let report = try? JSONDecoder().decode(DoctorReport.self, from: data) else {
                FileHandle.standardError.write(Data("报告解码失败\n".utf8))
                exit(1)
            }
            let model = DiagnosticsModel()
            model.inject(report)
            let view = DiagnosticsView(onClose: {}, onOpenGuide: {})
                .environmentObject(model)
                .frame(width: 460, height: 640)
            // 必须走 NSHostingView + cacheDisplay：ImageRenderer 不渲染
            // ScrollView 内部与 ultraThinMaterial 材质，出图会是空白。
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(x: 0, y: 0, width: 460, height: 640)
            let hostWindow = NSWindow(
                contentRect: hosting.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hostWindow.appearance = NSAppearance(named: .darkAqua)
            hostWindow.contentView = hosting
            hostWindow.orderFrontRegardless()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            hosting.layoutSubtreeIfNeeded()
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                FileHandle.standardError.write(Data("渲染失败：无法分配位图\n".utf8))
                exit(1)
            }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                FileHandle.standardError.write(Data("渲染失败：PNG 编码失败\n".utf8))
                exit(1)
            }
            do {
                try png.write(to: URL(fileURLWithPath: outPath))
                print("rendered=\(outPath) bytes=\(png.count)")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("写入失败：\(error)\n".utf8))
                exit(1)
            }
        }

        if arguments.contains("--doctor-script") {
            if let script = doctorScriptURL() {
                print(script.path)
                exit(0)
            }
            FileHandle.standardError.write(Data("找不到 gproxy_doctor.sh\n".utf8))
            exit(1)
        }

        if arguments.contains("--diagnose") {
            // 无界面跑一遍完整诊断链路：找脚本 → 起进程 → 收 stdout → 解码。
            // GUI 之外唯一能把这条链路验通的方式。
            guard let script = doctorScriptURL() else {
                FileHandle.standardError.write(Data("找不到 gproxy_doctor.sh\n".utf8))
                exit(1)
            }
            // 这里必须同步执行：runDoctorProcess 会把 completion 派回主队列，
            // 而 CLI 模式主线程没有 runloop，等信号量会死锁。
            let passThrough = Array(arguments.drop(while: { $0 != "--diagnose" }).dropFirst())
            var doctorArguments = ["--timeout", "4"]
            doctorArguments.append(contentsOf: passThrough)
            // 走与界面完全相同的实现（含超时），否则这里验不通超时分支。
            let run = runProcessSync(script: script, arguments: doctorArguments, timeout: doctorTimeout)
            if run.timedOut {
                FileHandle.standardError.write(Data("诊断超时（\(Int(doctorTimeout)) 秒）\n".utf8))
                exit(1)
            }
            let stdout = run.stdout
            let stdoutErr = run.stderr
            guard let data = stdout.data(using: .utf8),
                  let report = try? JSONDecoder().decode(DoctorReport.self, from: data) else {
                FileHandle.standardError.write(Data(("解码失败：" + stdoutErr).utf8))
                exit(1)
            }
            print("region=\(report.region.status)")
            print("connectivity=\(report.summary.connectivity)")
            print("injection=\(report.injection.verdict)/\(report.injection.basis)")
            print("system_proxy_on=\(report.summary.systemProxyOn)")
            print("saved_stderr=\(stdoutErr.contains("快照已保存"))")
            exit(0)
        }

        if let decodeIndex = arguments.firstIndex(of: "--decode-doctor") {
            guard decodeIndex + 1 < arguments.count else {
                FileHandle.standardError.write(Data("--decode-doctor 需要 JSON 文件路径\n".utf8))
                exit(2)
            }
            let path = arguments[decodeIndex + 1]
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let report = try JSONDecoder().decode(DoctorReport.self, from: data)
                let stage1 = report.stage1.map { "\($0.groups.login.targets.count)" } ?? "null"
                let lines = [
                    "schema=\(report.schema)",
                    "doctor=\(report.doctorVersion)",
                    "installed=\(report.stage0.installed)",
                    "version=\(report.stage0.version ?? "null")",
                    "pids=\(report.stage0.processes.mainPid.map(String.init) ?? "null")/\(report.stage0.processes.languageServerPid.map(String.init) ?? "null")",
                    "proxy=\(report.stage0.systemProxy.anyEnabled)",
                    "stage1=\(stage1)",
                    "connectivity=\(report.summary.connectivity)",
                    "region=\(report.region.status)",
                    "injection=\(report.injection.verdict)/\(report.injection.basis)",
                    "requires_port=\(report.injection.requiresPort)",
                ]
                print(lines.joined(separator: "\n"))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("解码失败：\(error)\n".utf8))
                exit(1)
            }
        }

        if arguments.contains("--detect-port") {
            // 无界面验端口解析链路：脚本 → JSON → 解码。
            guard let script = portScriptURL() else {
                FileHandle.standardError.write(Data("找不到 gproxy_port.sh\n".utf8))
                exit(1)
            }
            print("script=" + script.path)
            let passThrough = Array(arguments.drop(while: { $0 != "--detect-port" }).dropFirst())
            let result = runScriptSync(
                script: script,
                arguments: passThrough.isEmpty ? ["--pretty"] : passThrough,
                timeout: 40
            )
            print("rc=" + String(result.code))
            print(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            if !result.stderr.isEmpty {
                print("stderr=" + result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            exit(result.code == 0 ? 0 : 3)
        }

        if arguments.contains("--launch") {
            // 无界面验启动链路：runLaunch → LaunchOutcome 解码。
            let restart = arguments.contains("--restart")
            let dropIndex = arguments.firstIndex(of: "--launch").map { $0 + 1 } ?? arguments.count
            let proxyArg = dropIndex < arguments.count && !arguments[dropIndex].hasPrefix("--")
                ? arguments[dropIndex] : ""
            guard let outcome = runLaunch(proxy: proxyArg, restart: restart) else {
                FileHandle.standardError.write(Data("启动脚本没有返回可解析 JSON\n".utf8))
                exit(1)
            }
            print("status=" + outcome.status)
            print("stage=" + outcome.stage)
            print("message=" + outcome.message)
            print("port=" + (outcome.port.map(String.init) ?? "null"))
            print("proxy=" + (outcome.proxy ?? "null"))
            if let check = outcome.selfcheck {
                print("selfcheck=ran:\(check.ran) via:\(check.connectionsViaProxy ?? -1) direct:\(check.connectionsDirect ?? -1) pass:\(check.pass.map(String.init) ?? "null")")
            }
            exit(outcome.status == "ok" ? 0 : 1)
        }

        if arguments.contains("--error") {
            // 缺值时必须退回默认文案：越界取下标在 Swift 里是 trap，不是抛错。
            let messageIndex = arguments.firstIndex(of: "--message")
            let message = messageIndex.flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
                ?? "启动失败，请查看日志。"
            _ = runBrandDialog(title: "启动没有完成", message: message, primaryTitle: "知道了")
            exit(0)
        }

        // 三个都要防越界与非法值：Swift 的 Array 越界和 Double→UInt64 的负数/NaN
        // 都是 trap（实测 rc=133），一次手滑参数就能把窗口直接崩掉。
        let proxyIndex = arguments.firstIndex(of: "--proxy")
        let intervalIndex = arguments.firstIndex(of: "--interval")
        let proxy = proxyIndex.flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
            ?? ""
        let rawInterval = intervalIndex.flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil } ?? 2
        // 非法/越界一律退回默认；下限 0.2 防止 0 或负数变成忙循环或 trap。
        let interval = rawInterval.isFinite ? min(max(rawInterval, 0.2), 60) : 2
        let delegate = AppDelegate(proxy: proxy, interval: interval)
        application.delegate = delegate
        application.run()
    }
}
