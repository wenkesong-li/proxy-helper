import Cocoa
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 运行模式与基础路径

let testMode = CommandLine.arguments.contains("--self-test")
let appVersion = "5.1.0"
let appHome: URL = testMode
    ? FileManager.default.temporaryDirectory.appendingPathComponent("ProxyHelperTest-" + UUID().uuidString)
    : FileManager.default.homeDirectoryForCurrentUser

var mockEnvironment = [String: String]()
var mockLoaded = false
var mockBootoutCount = 0
var mockBootstrapCount = 0

let proxyKeys = [
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
    "http_proxy", "https_proxy", "all_proxy",
    "NO_PROXY", "no_proxy", "NODE_USE_ENV_PROXY"
]
let proxyKeySet = Set(proxyKeys.map { $0.lowercased() })

let historyDir = appHome.appendingPathComponent("Library/Application Support/ChatGPTProxy")
let startupPlist = appHome.appendingPathComponent("Library/LaunchAgents/local.chatgpt.proxy-env.plist")
let startupScript = historyDir.appendingPathComponent("set-proxy-env.sh")
let envFile = appHome.appendingPathComponent(".codex/.env")
let appListFile = historyDir.appendingPathComponent("applications.json")
let launchersDir = historyDir.appendingPathComponent("应用启动入口")

// MARK: - 进程执行（带超时防死锁）

func run(_ path: String, _ args: [String], timeout: TimeInterval = 10.0) -> (Int32, String) {
    if testMode && path == "/bin/launchctl" {
        switch args.first ?? "" {
        case "print":
            return (mockLoaded ? 0 : 1, mockLoaded ? "loaded" : "")
        case "bootstrap":
            mockLoaded = true
            mockBootstrapCount += 1
            return (0, "")
        case "bootout":
            mockLoaded = false
            mockBootoutCount += 1
            return (0, "")
        case "unsetenv":
            if args.count > 1 { mockEnvironment.removeValue(forKey: args[1]) }
            return (0, "")
        case "setenv":
            if args.count > 2 { mockEnvironment[args[1]] = args[2] }
            return (0, "")
        case "getenv":
            let val = args.count > 1 ? (mockEnvironment[args[1]] ?? "") : ""
            return (0, val)
        default:
            return (1, "Unexpected mock launchctl command")
        }
    }
    if testMode && path == "/usr/sbin/scutil" {
        return (0, "HTTPEnable : 1\nHTTPProxy : 127.0.0.1\nHTTPPort : 18080\n")
    }

    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out

    do {
        try p.run()
    } catch {
        return (1, error.localizedDescription)
    }

    var outputData = Data()
    let readGroup = DispatchGroup()
    readGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        outputData = out.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
    }

    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    if p.isRunning {
        p.terminate()
        _ = readGroup.wait(timeout: .now() + 0.5)
        return (124, "命令执行超时（\(Int(timeout))s）")
    }
    _ = readGroup.wait(timeout: .now() + 1.0)
    return (p.terminationStatus, String(data: outputData, encoding: .utf8) ?? "")
}

// MARK: - 代理地址规范化与校验

func normalizeProxy(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasSuffix("/") { s.removeLast() }
    if s.isEmpty { return "" }
    if !s.contains("://") {
        s = "http://" + s
    }
    return s
}

func validate(_ raw: String) -> Bool {
    guard let u = URLComponents(string: raw),
          u.scheme?.lowercased() == "http",
          let host = u.host, !host.isEmpty,
          let port = u.port, port > 0, port < 65536,
          u.user == nil, u.password == nil,
          u.query == nil, u.fragment == nil,
          (u.path.isEmpty || u.path == "/")
    else { return false }
    return true
}

func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
}

// MARK: - 分阶段连接探测（TCP -> HTTP CONNECT -> 外网 HTTPS）

struct DiagnosticStage: Identifiable {
    let id = UUID()
    let name: String
    let passed: Bool
    let detail: String
    let latencyMs: Int?
}

struct DiagnosticReport {
    let ok: Bool
    let summary: String
    let totalMs: Int
    let stages: [DiagnosticStage]
}

func probeTCPAndConnect(_ proxyURL: String, connectTimeoutMs: Int = 900) -> (tcpOk: Bool, tcpMs: Int, connectOk: Bool, connectDetail: String) {
    guard let u = URLComponents(string: proxyURL),
          let rawHost = u.host,
          let port = u.port, port > 0 && port < 65536 else {
        return (false, 0, false, "无效代理地址")
    }
    let host = (rawHost.lowercased() == "localhost") ? "127.0.0.1" : rawHost
    let t0 = Date()

    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    hints.ai_protocol = IPPROTO_TCP
    hints.ai_family = AF_UNSPEC

    var res: UnsafeMutablePointer<addrinfo>?
    let status = getaddrinfo(host, String(port), &hints, &res)
    guard status == 0, let firstAddr = res else {
        return (false, 0, false, "无法解析主机 \(rawHost)")
    }
    defer { freeaddrinfo(res) }

    var connectedSock: Int32 = -1
    var ptr: UnsafeMutablePointer<addrinfo>? = firstAddr
    while let info = ptr {
        let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        if fd >= 0 {
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            let rc = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if rc == 0 {
                _ = fcntl(fd, F_SETFL, flags)
                connectedSock = fd
                break
            } else if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pr = poll(&pfd, 1, Int32(connectTimeoutMs))
                if pr > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                    var soErr: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                        _ = fcntl(fd, F_SETFL, flags)
                        connectedSock = fd
                        break
                    }
                }
            }
            close(fd)
        }
        ptr = info.pointee.ai_next
    }

    let tcpMs = Int(Date().timeIntervalSince(t0) * 1000)
    guard connectedSock >= 0 else {
        return (false, tcpMs, false, "本地端口未监听或拒绝连接（\(host):\(port)）")
    }
    defer { close(connectedSock) }

    var tv = timeval(tv_sec: 1, tv_usec: 500_000)
    _ = setsockopt(connectedSock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(connectedSock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let req = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nProxy-Connection: close\r\n\r\n"
    let sent = req.withCString { cstr in
        send(connectedSock, cstr, strlen(cstr), 0)
    }
    if sent <= 0 {
        return (true, tcpMs, false, "发送 HTTP CONNECT 握手失败")
    }

    var buf = [UInt8](repeating: 0, count: 512)
    let count = recv(connectedSock, &buf, buf.count - 1, 0)
    guard count > 0 else {
        return (true, tcpMs, false, "端口无 HTTP 响应（可能为纯 SOCKS 端口或空闲连接断开）")
    }
    let reply = String(decoding: buf.prefix(count), as: UTF8.self)
    let firstLine = reply.components(separatedBy: "\r\n").first ?? reply.components(separatedBy: "\n").first ?? ""
    if firstLine.hasPrefix("HTTP/1.1 200") || firstLine.hasPrefix("HTTP/1.0 200") || firstLine.contains(" 200 ") {
        return (true, tcpMs, true, firstLine.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return (true, tcpMs, false, "非可用 HTTP CONNECT 代理（响应：\(firstLine.prefix(60))）")
}

func runStagedDiagnostics(_ proxyURL: String, checkOpenAI: Bool = true) -> DiagnosticReport {
    let start = Date()
    var stages = [DiagnosticStage]()

    let probe = probeTCPAndConnect(proxyURL, connectTimeoutMs: 1200)
    stages.append(DiagnosticStage(
        name: "1. 本地代理端口 TCP 连通",
        passed: probe.tcpOk,
        detail: probe.tcpOk ? "端口已监听并建立连接" : probe.connectDetail,
        latencyMs: probe.tcpMs
    ))
    if !probe.tcpOk {
        return DiagnosticReport(ok: false, summary: "本地端口连接失败：\(probe.connectDetail)", totalMs: probe.tcpMs, stages: stages)
    }

    stages.append(DiagnosticStage(
        name: "2. HTTP CONNECT 隧道握手",
        passed: probe.connectOk,
        detail: probe.connectOk ? "代理握手通过（\(probe.connectDetail)）" : probe.connectDetail,
        latencyMs: nil
    ))
    if !probe.connectOk {
        let total = Int(Date().timeIntervalSince(start) * 1000)
        return DiagnosticReport(ok: false, summary: "协议握手未通过：\(probe.connectDetail)", totalMs: total, stages: stages)
    }

    // 阶段 3：外网 HTTPS 连通
    let httpsStart = Date()
    var httpsPassed = false
    var httpsTarget = ""
    var httpsErr = ""
    for target in ["https://example.com", "https://www.cloudflare.com"] {
        let r = run("/usr/bin/curl", [
            "--noproxy", "", "--proxy", proxyURL,
            "--connect-timeout", "4", "--max-time", "7",
            "--silent", "--show-error", "--fail",
            "--output", "/dev/null", target
        ], timeout: 9.0)
        if r.0 == 0 {
            httpsPassed = true
            httpsTarget = target
            break
        } else {
            httpsErr = r.1.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    let httpsMs = Int(Date().timeIntervalSince(httpsStart) * 1000)
    stages.append(DiagnosticStage(
        name: "3. 外网 HTTPS 链路验证",
        passed: httpsPassed,
        detail: httpsPassed ? "HTTPS 访问正常（\(httpsTarget)）" : "外网请求失败：\(String(httpsErr.prefix(120)))",
        latencyMs: httpsMs
    ))

    if httpsPassed && checkOpenAI && !testMode {
        let oaStart = Date()
        let oa = run("/usr/bin/curl", [
            "--noproxy", "", "--proxy", proxyURL,
            "--connect-timeout", "4", "--max-time", "6",
            "--silent", "--output", "/dev/null",
            "--write-out", "%{http_code}",
            "https://api.openai.com/v1/models"
        ], timeout: 8.0)
        let oaMs = Int(Date().timeIntervalSince(oaStart) * 1000)
        let code = Int(oa.1.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let reachable = code >= 200 && code < 500
        stages.append(DiagnosticStage(
            name: "4. OpenAI API 节点可达性",
            passed: reachable,
            detail: reachable ? "TLS 握手与路由可达（HTTP \(code)）" : "未能连通 api.openai.com（请检查代理分流规则或节点地区）",
            latencyMs: oaMs
        ))
    }

    let total = Int(Date().timeIntervalSince(start) * 1000)
    let summary = httpsPassed
        ? "代理连接测试通过（总耗时 \(total) ms）。"
        : "HTTP 隧道已建立，但外网 HTTPS 访问失败，请检查代理节点或规则。"
    return DiagnosticReport(ok: httpsPassed, summary: summary, totalMs: total, stages: stages)
}

// MARK: - 智能代理发现（系统代理 + 活跃代理进程端口 + 环境变量 + .env）

struct DetectedCandidate: Identifiable, Equatable {
    var id: String { url }
    let url: String
    let source: String
    let reachable: Bool
}

func parseSystemProxyText(_ text: String) -> String? {
    var values = [String: String]()
    for line in text.components(separatedBy: .newlines) {
        let pair = line.components(separatedBy: " : ")
        if pair.count == 2 {
            values[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1].trimmingCharacters(in: .whitespaces)
        }
    }
    for prefix in ["HTTP", "HTTPS"] {
        if values[prefix + "Enable"] == "1",
           let host = values[prefix + "Proxy"], !host.isEmpty,
           let port = values[prefix + "Port"], Int(port) != nil {
            let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            let candidate = "http://\(formattedHost):\(port)"
            if validate(candidate) { return candidate }
        }
    }
    return nil
}

func parseEnvFileText(_ text: String) -> [String: String] {
    var result = [String: String]()
    for raw in text.components(separatedBy: .newlines) {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        if line.hasPrefix("export ") {
            line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        guard let equal = line.firstIndex(of: "=") else { continue }
        let key = String(line[..<equal]).trimmingCharacters(in: .whitespaces)
        if proxyKeys.contains(key) || proxyKeySet.contains(key.lowercased()) {
            var val = String(line[line.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")), val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            // 对标准键保持精确名称
            if let exact = proxyKeys.first(where: { $0 == key }) {
                result[exact] = val
            } else if let matched = proxyKeys.first(where: { $0.lowercased() == key.lowercased() }) {
                if result[matched] == nil { result[matched] = val }
            }
        }
    }
    return result
}

func discoverCandidates(probeLocalPorts: Bool = true) -> [DetectedCandidate] {
    var rawList = [(url: String, source: String)]()
    var seen = Set<String>()
    func add(_ raw: String, _ source: String) {
        let norm = normalizeProxy(raw)
        if validate(norm) && !seen.contains(norm) {
            seen.insert(norm)
            rawList.append((norm, source))
        }
    }

    // 1. 系统代理 (scutil --proxy)
    let (_, sysText) = run("/usr/sbin/scutil", ["--proxy"], timeout: 3.0)
    if let sys = parseSystemProxyText(sysText) {
        add(sys, "系统代理")
    }

    // 2. 当前用户 launchctl / 进程环境
    for key in ["HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"] {
        let (_, val) = run("/bin/launchctl", ["getenv", key], timeout: 2.0)
        add(val, "用户环境")
        if let procVal = ProcessInfo.processInfo.environment[key] {
            add(procVal, "当前会话")
        }
    }

    // 3. Codex .env
    if let content = try? String(contentsOf: envFile, encoding: .utf8) {
        let parsed = parseEnvFileText(content)
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] {
            if let v = parsed[key] { add(v, "Codex .env") }
        }
    }

    // 4. 活跃本地代理客户端监听端口 + 常见端口快速探测
    if probeLocalPorts && !testMode {
        let (_, lsofOut) = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN"], timeout: 2.5)
        let proxyProcRegex = try? NSRegularExpression(pattern: "(?i)(clash|mihomo|surge|sing-box|singbox|v2ray|xray|hysteria|quantumult|shadowrocket|nekobox|verge)")
        for line in lsofOut.components(separatedBy: .newlines).dropFirst() {
            guard let regex = proxyProcRegex,
                  regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil else { continue }
            if let portMatch = line.range(of: #":(\d+)\s+\(LISTEN\)"#, options: .regularExpression) {
                let snippet = String(line[portMatch])
                let digits = snippet.filter { $0.isNumber }
                if let p = Int(digits), p > 0 && p < 65536 && p != 9090 && p != 9097 {
                    add("http://127.0.0.1:\(p)", "本地代理进程")
                }
            }
        }
        for commonPort in [7890, 7891, 7897, 10808, 10809, 6152, 1087, 20171] {
            let url = "http://127.0.0.1:\(commonPort)"
            if !seen.contains(url) {
                let p = probeTCPAndConnect(url, connectTimeoutMs: 140)
                if p.tcpOk && p.connectOk {
                    add(url, "本地活跃端口")
                }
            }
        }
    }

    if testMode {
        return rawList.map { DetectedCandidate(url: $0.url, source: $0.source, reachable: true) }
    }

    return rawList.prefix(12).map { item in
        let p = probeTCPAndConnect(item.url, connectTimeoutMs: 220)
        return DetectedCandidate(url: item.url, source: item.source, reachable: p.tcpOk && p.connectOk)
    }
}

func detected() -> String? {
    let list = discoverCandidates(probeLocalPorts: !testMode)
    if let firstReachable = list.first(where: { $0.reachable }) {
        return firstReachable.url
    }
    return list.first?.url
}

// MARK: - 配置读写、登录启动项、备份与恢复

func updateEnv(_ proxy: String) throws {
    let fm = FileManager.default
    let dir = envFile.deletingLastPathComponent()
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let exists = fm.fileExists(atPath: envFile.path)
    let old = exists ? try String(contentsOf: envFile, encoding: .utf8) : ""
    if exists {
        try fm.copyItem(at: envFile, to: dir.appendingPathComponent(".env.backup-\(UUID().uuidString)"))
    }

    var lines = old.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\r", with: "") }.filter { line in
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("export ") { s = String(s.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        let key = s.components(separatedBy: "=").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return !proxyKeySet.contains(key.lowercased())
    }
    while lines.last == "" { lines.removeLast() }
    for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
        lines.append("\(key)=\(proxy)")
    }
    lines += [
        "NO_PROXY=localhost,127.0.0.1,::1",
        "no_proxy=localhost,127.0.0.1,::1",
        "NODE_USE_ENV_PROXY=1"
    ]
    try (lines.joined(separator: "\n") + "\n").write(to: envFile, atomically: true, encoding: .utf8)
}

func clearEnvProxy() throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: envFile.path) else { return }
    let old = try String(contentsOf: envFile, encoding: .utf8)
    try fm.copyItem(at: envFile, to: envFile.deletingLastPathComponent().appendingPathComponent(".env.backup-\(UUID().uuidString)"))
    var lines = old.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\r", with: "") }.filter { line in
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("export ") { s = String(s.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        let key = s.components(separatedBy: "=").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return !proxyKeySet.contains(key.lowercased())
    }
    while lines.last == "" { lines.removeLast() }
    let finalContent = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
    try finalContent.write(to: envFile, atomically: true, encoding: .utf8)
}

func startupLoaded() -> Bool {
    run("/bin/launchctl", ["print", "gui/\(getuid())/local.chatgpt.proxy-env"], timeout: 3.0).0 == 0
}

func installStartup(_ proxy: String) throws {
    let fm = FileManager.default
    let agents = startupPlist.deletingLastPathComponent()
    try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: agents, withIntermediateDirectories: true)

    for file in [startupScript, startupPlist] where fm.fileExists(atPath: file.path) {
        try fm.copyItem(at: file, to: URL(fileURLWithPath: file.path + ".backup-" + UUID().uuidString))
    }

    let quoted = shellQuote(proxy)
    let body = """
    #!/bin/sh
    set -eu
    for key in HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy; do
     /bin/launchctl setenv "$key" \(quoted)
    done
    for key in NO_PROXY no_proxy; do
     /bin/launchctl setenv "$key" 'localhost,127.0.0.1,::1'
    done
    /bin/launchctl setenv NODE_USE_ENV_PROXY 1
    
    """
    try body.write(to: startupScript, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: startupScript.path)

    let config: [String: Any] = [
        "Label": "local.chatgpt.proxy-env",
        "LimitLoadToSessionType": "Aqua",
        "ProgramArguments": ["/bin/sh", startupScript.path],
        "RunAtLoad": true,
        "StandardErrorPath": historyDir.appendingPathComponent("launch-agent-error.log").path,
        "StandardOutPath": historyDir.appendingPathComponent("launch-agent.log").path
    ]
    try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0)
        .write(to: startupPlist, options: .atomic)

    let domain = "gui/\(getuid())"
    let serviceTarget = domain + "/local.chatgpt.proxy-env"
    // 修复：已加载时先卸载再重新 bootstrap，确保新端口脚本与 plist 立即刷新生效
    if startupLoaded() {
        _ = run("/bin/launchctl", ["bootout", serviceTarget], timeout: 4.0)
    }
    let result = run("/bin/launchctl", ["bootstrap", domain, startupPlist.path], timeout: 5.0)
    if result.0 != 0 && !startupLoaded() {
        throw NSError(domain: "ProxyHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: "登录启动项加载失败：" + result.1])
    }
}

func removeStartup() throws {
    let serviceTarget = "gui/\(getuid())/local.chatgpt.proxy-env"
    if startupLoaded() {
        let result = run("/bin/launchctl", ["bootout", serviceTarget], timeout: 4.0)
        if result.0 != 0 && startupLoaded() {
            throw NSError(domain: "ProxyHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: result.1])
        }
    }
    let fm = FileManager.default
    for file in [startupPlist, startupScript] where fm.fileExists(atPath: file.path) {
        try fm.copyItem(at: file, to: URL(fileURLWithPath: file.path + ".backup-" + UUID().uuidString))
        try fm.removeItem(at: file)
    }
}

func backupCurrentLaunchctlEnv() throws {
    var previous = [String: String]()
    for key in proxyKeys {
        let value = run("/bin/launchctl", ["getenv", key], timeout: 2.0).1.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { previous[key] = value }
    }
    if !previous.isEmpty {
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        let dst = historyDir.appendingPathComponent("environment.backup-\(UUID().uuidString).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(previous).write(to: dst, options: .atomic)
    }
}

func applyUnifiedProxy(_ proxy: String, enableStartup: Bool) throws {
    try backupCurrentLaunchctlEnv()
    try updateEnv(proxy)
    for key in proxyKeys {
        let value = key == "NODE_USE_ENV_PROXY"
            ? "1"
            : (key.lowercased() == "no_proxy" ? "localhost,127.0.0.1,::1" : proxy)
        let r = run("/bin/launchctl", ["setenv", key, value], timeout: 3.0)
        if r.0 != 0 {
            throw NSError(domain: "ProxyHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: "写入 launchctl 环境失败：" + key])
        }
    }
    if enableStartup {
        try installStartup(proxy)
    } else {
        try removeStartup()
    }
}

func clearUnifiedProxy() throws {
    // 修复：独立清理全局代理环境、.env 代理键与 LaunchAgent，不误生成应用启动入口
    try backupCurrentLaunchctlEnv()
    try removeStartup()
    for key in proxyKeys {
        _ = run("/bin/launchctl", ["unsetenv", key], timeout: 2.0)
    }
    try clearEnvProxy()
}

// MARK: - 历史记录与备份管理（支持排序、预览、一键恢复）

func recordHistory(_ text: String) {
    do {
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        let file = historyDir.appendingPathComponent("history.log")
        let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let clean = text.replacingOccurrences(of: "\n", with: " | ")
        let entry = "\(formatter.string(from: Date()))  \(clean)\n"
        try (old + entry).write(to: file, atomically: true, encoding: .utf8)
    } catch {
        NSLog("History write failed: %@", error.localizedDescription)
    }
}

func readHistoryEntries() -> [String] {
    let file = historyDir.appendingPathComponent("history.log")
    guard let content = try? String(contentsOf: file, encoding: .utf8) else { return [] }
    return content
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .reversed()
}

func clearHistoryLog() throws {
    let file = historyDir.appendingPathComponent("history.log")
    if FileManager.default.fileExists(atPath: file.path) {
        try FileManager.default.removeItem(at: file)
    }
}

struct BackupItem: Identifiable, Equatable {
    var id: String { url.path }
    let url: URL
    let date: Date
    let size: Int64
    let kind: String
    let originalName: String
}

func backupItems() -> [BackupItem] {
    let roots: [(URL, [(prefix: String, kind: String)])] = [
        (appHome.appendingPathComponent(".codex"), [(".env.backup-", "Codex .env")]),
        (historyDir, [
            ("set-proxy-env.sh.backup-", "登录恢复脚本"),
            ("environment.backup-", "用户环境变量快照")
        ]),
        (appHome.appendingPathComponent("Library/LaunchAgents"), [
            ("local.chatgpt.proxy-env.plist.backup-", "LaunchAgent 配置")
        ])
    ]
    var items = [BackupItem]()
    for (dir, rules) in roots {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .creationDateKey, .contentModificationDateKey, .fileSizeKey]
        )) ?? []
        for file in urls {
            guard let vals = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .creationDateKey, .contentModificationDateKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true,
                  let matched = rules.first(where: { file.lastPathComponent.hasPrefix($0.prefix) })
            else { continue }
            let date = vals.creationDate ?? vals.contentModificationDate ?? Date.distantPast
            let size = Int64(vals.fileSize ?? 0)
            let baseName = file.lastPathComponent.components(separatedBy: ".backup-").first ?? file.lastPathComponent
            items.append(BackupItem(url: file, date: date, size: size, kind: matched.kind, originalName: baseName))
        }
    }
    // 修复：按创建时间倒序排列（最新备份在最前），而非随机 UUID 字典序
    return items.sorted {
        if $0.date != $1.date { return $0.date > $1.date }
        return $0.url.path > $1.url.path
    }
}

func backupFiles() -> [URL] {
    backupItems().map { $0.url }
}

func restoreBackupItem(_ item: BackupItem) throws -> String {
    let fm = FileManager.default
    let allowed = Set(backupFiles().map { $0.path })
    guard allowed.contains(item.url.path) else {
        throw NSError(domain: "ProxyHelper", code: 3, userInfo: [NSLocalizedDescriptionKey: "无效的备份文件路径"])
    }
    let name = item.url.lastPathComponent
    if name.hasPrefix(".env.backup-") {
        try fm.createDirectory(at: envFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: envFile.path) {
            try fm.copyItem(at: envFile, to: envFile.deletingLastPathComponent().appendingPathComponent(".env.backup-\(UUID().uuidString)"))
            try fm.removeItem(at: envFile)
        }
        try fm.copyItem(at: item.url, to: envFile)
        return "已恢复 Codex .env 配置文件。"
    } else if name.hasPrefix("environment.backup-") {
        let data = try Data(contentsOf: item.url)
        let dict = try JSONDecoder().decode([String: String].self, from: data)
        try backupCurrentLaunchctlEnv()
        for key in proxyKeys {
            if let v = dict[key], !v.isEmpty {
                _ = run("/bin/launchctl", ["setenv", key, v], timeout: 2.0)
            } else {
                _ = run("/bin/launchctl", ["unsetenv", key], timeout: 2.0)
            }
        }
        return "已恢复用户启动环境变量快照（共 \(dict.count) 项）。"
    } else if name.hasPrefix("set-proxy-env.sh.backup-") {
        try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: startupScript.path) {
            try fm.copyItem(at: startupScript, to: URL(fileURLWithPath: startupScript.path + ".backup-" + UUID().uuidString))
            try fm.removeItem(at: startupScript)
        }
        try fm.copyItem(at: item.url, to: startupScript)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: startupScript.path)
        return "已恢复登录代理脚本 set-proxy-env.sh。"
    } else if name.hasPrefix("local.chatgpt.proxy-env.plist.backup-") {
        try fm.createDirectory(at: startupPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: startupPlist.path) {
            try fm.copyItem(at: startupPlist, to: URL(fileURLWithPath: startupPlist.path + ".backup-" + UUID().uuidString))
            try fm.removeItem(at: startupPlist)
        }
        try fm.copyItem(at: item.url, to: startupPlist)
        if fm.fileExists(atPath: startupScript.path) {
            let domain = "gui/\(getuid())"
            if startupLoaded() { _ = run("/bin/launchctl", ["bootout", domain + "/local.chatgpt.proxy-env"], timeout: 4.0) }
            _ = run("/bin/launchctl", ["bootstrap", domain, startupPlist.path], timeout: 4.0)
        }
        return "已恢复 LaunchAgent 启动项配置。"
    }
    throw NSError(domain: "ProxyHelper", code: 4, userInfo: [NSLocalizedDescriptionKey: "暂不支持恢复该类型的备份"])
}

// MARK: - 状态快照与诊断报告

func envValues(_ text: String) -> [String: String] {
    parseEnvFileText(text)
}

struct Snapshot {
    let system: String
    let environment: [String: String]
    let env: [String: String]
    let startup: String
    let startupExists: Bool
    let loaded: Bool

    init() {
        system = run("/usr/sbin/scutil", ["--proxy"], timeout: 3.0).1
        var values = [String: String]()
        for key in proxyKeys {
            let value = run("/bin/launchctl", ["getenv", key], timeout: 2.0).1.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { values[key] = value }
        }
        environment = values
        env = envValues((try? String(contentsOf: envFile, encoding: .utf8)) ?? "")
        startup = (try? String(contentsOf: startupScript, encoding: .utf8)) ?? ""
        startupExists = FileManager.default.fileExists(atPath: startupPlist.path)
        loaded = startupLoaded()
    }

    var systemProxy: String? {
        parseSystemProxyText(system)
    }

    var activeEnvProxy: String? {
        environment["HTTP_PROXY"] ?? environment["HTTPS_PROXY"] ?? environment["http_proxy"] ?? environment["https_proxy"]
    }

    var startupProxy: String? {
        guard let regex = try? NSRegularExpression(pattern: "http://[^'\"\\s]+"),
              let match = regex.firstMatch(in: startup, range: NSRange(startup.startIndex..., in: startup)),
              let range = Range(match.range, in: startup)
        else { return nil }
        return String(startup[range])
    }

    var referenceProxy: String? {
        systemProxy ?? activeEnvProxy ?? env["HTTP_PROXY"]
    }

    var consistent: Bool {
        guard let proxy = referenceProxy else { return false }
        let keys = Array(proxyKeys.prefix(6))
        let envMatch = keys.allSatisfy { environment[$0] == proxy && env[$0] == proxy }
        let startupMatch = !startupExists || (loaded && startupProxy == proxy)
        let bypassMatch = ["NO_PROXY", "no_proxy"].allSatisfy {
            environment[$0] == "localhost,127.0.0.1,::1" && env[$0] == "localhost,127.0.0.1,::1"
        }
        let nodeMatch = environment["NODE_USE_ENV_PROXY"] == "1" && env["NODE_USE_ENV_PROXY"] == "1"
        return envMatch && startupMatch && bypassMatch && nodeMatch
    }

    var allCleared: Bool {
        environment.isEmpty && env.isEmpty && !startupExists && !loaded
    }

    var report: String {
        let now = DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium)
        var lines = [
            "代理配置助手 v\(appVersion) · 诊断报告（脱敏）",
            "采集时间：\(now)",
            "系统 HTTP 代理：\(systemProxy ?? "未启用")",
            "当前生效环境变量：\(activeEnvProxy ?? "未注入")",
            "登录恢复启动项：\(startupExists ? "已安装" : "未安装") / \(loaded ? "已加载" : "未加载")",
            "启动脚本恢复地址：\(startupProxy ?? "未设置")",
            "配置一致性结论：\(consistent ? "已同步一致" : (allCleared ? "已全部清除" : "存在差异或未完整同步"))",
            "",
            "变量名称                 当前用户环境 (launchctl)       Codex .env"
        ]
        for key in proxyKeys {
            let a = environment[key] ?? "未设置"
            let b = env[key] ?? "未设置"
            let paddedKey = key.padding(toLength: 23, withPad: " ", startingAt: 0)
            let paddedA = a.padding(toLength: 30, withPad: " ", startingAt: 0)
            lines.append("\(paddedKey)  \(paddedA)  \(b)")
        }
        lines += [
            "",
            "托管路径：",
            "  Codex 配置：\(envFile.path)",
            "  LaunchAgent：\(startupPlist.path)",
            "  启动脚本：\(startupScript.path)",
            "",
            "提示：已运行的桌面应用或终端不会自动刷新环境变量，修改后请完全退出并重开目标应用。"
        ]
        return lines.joined(separator: "\n")
    }
}

// MARK: - 按应用代理启动器管理

struct ManagedApp: Codable, Identifiable, Equatable {
    var id: String { path }
    var path: String
    var selected: Bool

    var displayName: String {
        URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }
}

func loadApps() -> [ManagedApp] {
    if let data = try? Data(contentsOf: appListFile),
       let items = try? JSONDecoder().decode([ManagedApp].self, from: data) {
        return items
    }
    return ["/Applications/ChatGPT.app", "/Applications/Codex.app", "/Applications/ToDesk.app"]
        .filter { FileManager.default.fileExists(atPath: $0) }
        .map { ManagedApp(path: $0, selected: !$0.contains("ToDesk")) }
}

func buildAppLaunchers(_ apps: [ManagedApp], _ proxy: String) throws {
    let fm = FileManager.default
    for app in apps {
        guard let bundle = Bundle(path: app.path), bundle.executableURL != nil else {
            throw NSError(domain: "ProxyHelper", code: 2, userInfo: [NSLocalizedDescriptionKey: "应用不可用或已移动：" + app.path])
        }
    }
    try fm.createDirectory(at: launchersDir, withIntermediateDirectories: true)
    for old in (try? fm.contentsOfDirectory(at: launchersDir, includingPropertiesForKeys: nil)) ?? [] {
        if Bundle(url: old)?.bundleIdentifier?.hasPrefix("local.proxyhelper.launcher.") == true {
            try fm.removeItem(at: old)
        }
    }
    for (i, app) in apps.enumerated() {
        let target = Bundle(path: app.path)!
        let name = app.displayName
        let dir = launchersDir.appendingPathComponent("\(name)-\(i).app")
        let mac = dir.appendingPathComponent("Contents/MacOS")
        let resources = dir.appendingPathComponent("Contents/Resources")
        try fm.createDirectory(at: mac, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        var script = "#!/bin/sh\n# Managed by ProxyHelper\n"
        for key in proxyKeys { script += "unset \(key)\n" }
        if app.selected && !proxy.isEmpty {
            for key in proxyKeys {
                let value = key == "NODE_USE_ENV_PROXY"
                    ? "1"
                    : (key.lowercased() == "no_proxy" ? "localhost,127.0.0.1,::1" : proxy)
                script += "export \(key)=\(shellQuote(value))\n"
            }
        }
        script += "exec \(shellQuote(target.executableURL!.path)) \"$@\"\n"
        let executable = mac.appendingPathComponent("launch")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        var info: [String: Any] = [
            "CFBundleExecutable": "launch",
            "CFBundleIdentifier": "local.proxyhelper.launcher.\(i)",
            "CFBundleName": name + (app.selected && !proxy.isEmpty ? " · 代理" : " · 直连"),
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": appVersion
        ]
        if let icon = target.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
           let source = target.url(forResource: (icon as NSString).deletingPathExtension, withExtension: "icns") {
            let dst = resources.appendingPathComponent("App.icns")
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: source, to: dst)
            info["CFBundleIconFile"] = "App.icns"
        }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("Contents/Info.plist"), options: .atomic)
    }
    try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)
    try JSONEncoder().encode(apps).write(to: appListFile, options: .atomic)
}

func applyApplications(_ apps: [ManagedApp], _ proxy: String) throws {
    try buildAppLaunchers(apps, proxy)
    try backupCurrentLaunchctlEnv()
    try removeStartup()
    for key in proxyKeys {
        let r = run("/bin/launchctl", ["unsetenv", key], timeout: 2.0)
        if r.0 != 0 && testMode {
            throw NSError(domain: "ProxyHelper", code: 2, userInfo: [NSLocalizedDescriptionKey: "清理全局变量失败：" + key])
        }
    }
    let codexSelected = !proxy.isEmpty && apps.contains {
        $0.selected && URL(fileURLWithPath: $0.path).lastPathComponent.lowercased().contains("codex")
    }
    if codexSelected {
        try updateEnv(proxy)
    } else {
        try clearEnvProxy()
    }
}

// MARK: -Finder 辅助（修复文件不存在时静默无反应的问题）

func revealOrOpenDirectory(_ targetFile: URL) {
    let fm = FileManager.default
    if fm.fileExists(atPath: targetFile.path) {
        NSWorkspace.shared.selectFile(targetFile.path, inFileViewerRootedAtPath: targetFile.deletingLastPathComponent().path)
    } else {
        let parent = targetFile.deletingLastPathComponent()
        try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
        NSWorkspace.shared.open(parent)
    }
}

// MARK: - 响应式状态模型

enum NavTab: Int, CaseIterable, Identifiable {
    case overview = 0
    case config = 1
    case launchers = 2
    case history = 3
    case startup = 4

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .overview: return "概览与连接"
        case .config: return "配置对照"
        case .launchers: return "应用入口"
        case .history: return "历史与备份"
        case .startup: return "启动项管理"
        }
    }
    var subtitle: String {
        switch self {
        case .overview: return "检测本地代理端口、执行三阶段连通诊断并一键同步到系统会话与 Codex"
        case .config: return "逐项核对 launchctl 会话变量与 ~/.codex/.env，支持复制终端与 Git 命令"
        case .launchers: return "为指定应用生成带代理或强制直连的独立启动器（避免影响 ToDesk 等应用）"
        case .history: return "查看历史操作审计日志，支持备份预览、按时间排序、一键回滚恢复与批量清理"
        case .startup: return "管理 macOS LaunchAgent 登录自恢复服务，确保重启电脑后代理环境持久生效"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "bolt.shield.fill"
        case .config: return "slider.horizontal.3"
        case .launchers: return "square.grid.2x2.fill"
        case .history: return "clock.arrow.circlepath"
        case .startup: return "power.circle.fill"
        }
    }
}

final class AppViewModel: ObservableObject {
    @Published var tab: NavTab = .overview
    @Published var proxyInput: String = ""
    @Published var enableStartupOnApply: Bool = false
    @Published var verifyBeforeApply: Bool = true
    @Published var isolateGlobalWhenBuildingLaunchers: Bool = false

    @Published var snapshot: Snapshot = Snapshot()
    @Published var candidates: [DetectedCandidate] = []
    @Published var diagnostic: DiagnosticReport? = nil
    @Published var applications: [ManagedApp] = []
    @Published var backups: [BackupItem] = []
    @Published var selectedBackupPaths: Set<String> = []
    @Published var historyLines: [String] = []
    @Published var previewTitle: String = ""
    @Published var previewBody: String = ""

    @Published var busy: Bool = false
    @Published var statusMessage: String = "准备就绪：支持自动发现本地代理端口、三阶段连接验证与一键同步。"
    @Published var statusTone: StatusTone = .info

    enum StatusTone { case info, success, warning, error }

    init() {
        let snap = Snapshot()
        self.snapshot = snap
        self.enableStartupOnApply = snap.startupExists
        self.applications = loadApps()
        self.backups = backupItems()
        self.historyLines = readHistoryEntries()
        self.proxyInput = snap.systemProxy ?? snap.activeEnvProxy ?? snap.env["HTTP_PROXY"] ?? ""
        if !testMode {
            refreshCandidatesAsync(autoFillIfEmpty: true)
        } else if let d = detected() {
            self.proxyInput = d
        }
    }

    func reloadLocalState() {
        let snap = Snapshot()
        self.snapshot = snap
        self.backups = backupItems()
        let validPaths = Set(self.backups.map { $0.id })
        self.selectedBackupPaths = self.selectedBackupPaths.intersection(validPaths)
        self.historyLines = readHistoryEntries()
    }

    func refreshCandidatesAsync(autoFillIfEmpty: Bool = false) {
        DispatchQueue.global(qos: .userInitiated).async {
            let found = discoverCandidates(probeLocalPorts: true)
            let snap = Snapshot()
            DispatchQueue.main.async {
                self.candidates = found
                self.snapshot = snap
                if autoFillIfEmpty && self.proxyInput.trimmingCharacters(in: .whitespaces).isEmpty {
                    if let best = found.first(where: { $0.reachable })?.url ?? found.first?.url {
                        self.proxyInput = best
                    }
                }
            }
        }
    }

    func setStatus(_ msg: String, tone: StatusTone = .info) {
        self.statusMessage = msg
        self.statusTone = tone
    }

    func detectAction() {
        guard !busy else { return }
        busy = true
        setStatus("正在扫描系统代理与本地活跃代理端口…", tone: .info)
        DispatchQueue.global(qos: .userInitiated).async {
            let list = discoverCandidates(probeLocalPorts: true)
            let snap = Snapshot()
            let best = list.first(where: { $0.reachable }) ?? list.first
            DispatchQueue.main.async {
                self.candidates = list
                self.snapshot = snap
                self.busy = false
                if let best = best {
                    self.proxyInput = best.url
                    let suffix = best.reachable ? "端口连通握手正常" : "端口当前未响应 HTTP CONNECT"
                    self.setStatus("已从【\(best.source)】检测到 \(best.url)（\(suffix)），尚未写入配置。", tone: best.reachable ? .success : .warning)
                } else {
                    self.setStatus("未检测到可用的本地 HTTP 代理。请先启动 Clash / Surge / Sing-box 等客户端，或手动输入端口。", tone: .warning)
                }
            }
        }
    }

    func testAction() {
        guard !busy else { return }
        let norm = normalizeProxy(proxyInput)
        guard validate(norm) else {
            setStatus("代理地址格式无效，请输入如 http://127.0.0.1:7890（端口 1–65535，不含账号密码）。", tone: .error)
            return
        }
        proxyInput = norm
        busy = true
        setStatus("正在执行三阶段代理诊断（TCP 端口 → HTTP CONNECT → 外网 HTTPS）…", tone: .info)
        DispatchQueue.global(qos: .userInitiated).async {
            let rep = runStagedDiagnostics(norm, checkOpenAI: true)
            recordHistory("test · \(norm) · \(rep.summary)")
            DispatchQueue.main.async {
                self.diagnostic = rep
                self.historyLines = readHistoryEntries()
                self.busy = false
                self.setStatus(rep.summary + "（仅测试，未修改配置）", tone: rep.ok ? .success : .error)
            }
        }
    }

    func applyAction(autoDetectFirst: Bool = false) {
        guard !busy else { return }
        busy = true
        let wantVerify = verifyBeforeApply
        let wantStartup = enableStartupOnApply
        let currentInput = proxyInput

        setStatus(autoDetectFirst ? "正在自动检测可用代理端口并同步配置…" : "正在处理代理配置应用请求…", tone: .info)

        DispatchQueue.global(qos: .userInitiated).async {
            var targetProxy = normalizeProxy(currentInput)
            var discoveredList = self.candidates

            if autoDetectFirst {
                discoveredList = discoverCandidates(probeLocalPorts: true)
                if let best = discoveredList.first(where: { $0.reachable })?.url ?? discoveredList.first?.url {
                    targetProxy = best
                } else {
                    DispatchQueue.main.async {
                        self.candidates = discoveredList
                        self.busy = false
                        self.setStatus("未检测到可用本地代理端口，请启动代理软件或手动填写地址。", tone: .error)
                    }
                    return
                }
            }

            guard validate(targetProxy) else {
                DispatchQueue.main.async {
                    self.busy = false
                    self.setStatus("代理地址格式无效，请输入如 http://127.0.0.1:7890（端口 1–65535）。", tone: .error)
                }
                return
            }

            var diag: DiagnosticReport? = nil
            if wantVerify {
                let rep = runStagedDiagnostics(targetProxy, checkOpenAI: false)
                diag = rep
                if !rep.ok {
                    recordHistory("apply-blocked · \(targetProxy) · 验证未通过：\(rep.summary)")
                    DispatchQueue.main.async {
                        self.proxyInput = targetProxy
                        self.diagnostic = rep
                        self.historyLines = readHistoryEntries()
                        self.busy = false
                        self.setStatus("连接验证未通过，未修改现有配置：\(rep.summary)（如需强制写入可取消勾选“应用前先验证连接”）", tone: .error)
                    }
                    return
                }
            }

            do {
                try applyUnifiedProxy(targetProxy, enableStartup: wantStartup)
                let msg = "已同步用户环境、Codex .env\(wantStartup ? " 与登录自恢复启动项" : "（未启用登录恢复）") → \(targetProxy)。请重启已打开的 ChatGPT / Codex。"
                recordHistory("apply · \(targetProxy) · \(msg)")
                let snap = Snapshot()
                let bks = backupItems()
                let hist = readHistoryEntries()
                DispatchQueue.main.async {
                    self.proxyInput = targetProxy
                    if autoDetectFirst { self.candidates = discoveredList }
                    if let d = diag { self.diagnostic = d }
                    self.snapshot = snap
                    self.backups = bks
                    self.historyLines = hist
                    self.busy = false
                    self.setStatus(msg, tone: .success)
                }
            } catch {
                let errMsg = "配置写入异常：\(error.localizedDescription)"
                recordHistory("apply-error · \(targetProxy) · \(errMsg)")
                DispatchQueue.main.async {
                    self.reloadLocalState()
                    self.busy = false
                    self.setStatus(errMsg, tone: .error)
                }
            }
        }
    }

    func clearAction() {
        guard !busy else { return }
        if !testMode {
            let alert = NSAlert()
            alert.messageText = "备份并清除所有托管代理配置？"
            alert.informativeText = "将自动备份并清除当前用户的 launchctl 代理环境变量、~/.codex/.env 中的代理项（保留其他配置）及登录启动项。\n系统网络设置中的系统代理与 VPN 不会受影响。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "备份并清除")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        busy = true
        setStatus("正在备份并清除代理配置…", tone: .info)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try clearUnifiedProxy()
                let msg = "已备份并清除代理环境变量、Codex .env 代理项与登录启动项。已运行应用需重启刷新。"
                recordHistory("clear · \(msg)")
                DispatchQueue.main.async {
                    self.enableStartupOnApply = false
                    self.reloadLocalState()
                    self.busy = false
                    self.setStatus(msg, tone: .success)
                }
            } catch {
                let errMsg = "清除未完成：\(error.localizedDescription)"
                recordHistory("clear-error · \(errMsg)")
                DispatchQueue.main.async {
                    self.reloadLocalState()
                    self.busy = false
                    self.setStatus(errMsg, tone: .error)
                }
            }
        }
    }

    func updateStartupOnly() {
        guard !busy else { return }
        let norm = normalizeProxy(proxyInput)
        guard validate(norm) else {
            setStatus("请先在概览页填写有效的 http://主机:端口 地址。", tone: .error)
            return
        }
        proxyInput = norm
        busy = true
        setStatus("正在更新并重新加载 macOS LaunchAgent 登录启动项…", tone: .info)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try installStartup(norm)
                let msg = "登录自恢复启动项已安装并重载（目标地址：\(norm)）。"
                recordHistory("startup-install · \(norm) · \(msg)")
                DispatchQueue.main.async {
                    self.enableStartupOnApply = true
                    self.reloadLocalState()
                    self.busy = false
                    self.setStatus(msg, tone: .success)
                }
            } catch {
                let errMsg = "启动项更新失败：\(error.localizedDescription)"
                recordHistory("startup-error · \(errMsg)")
                DispatchQueue.main.async {
                    self.reloadLocalState()
                    self.busy = false
                    self.setStatus(errMsg, tone: .error)
                }
            }
        }
    }

    func removeStartupOnly() {
        guard !busy else { return }
        if !testMode {
            let alert = NSAlert()
            alert.messageText = "移除登录自恢复启动项？"
            alert.informativeText = "移除前会自动备份 plist 与脚本。当前会话已生效的环境变量和 ~/.codex/.env 配置将保持不变。"
            alert.addButton(withTitle: "移除启动项")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            try removeStartup()
            enableStartupOnApply = false
            recordHistory("startup-remove · 已移除登录启动项，保留当前环境变量与 .env")
            reloadLocalState()
            setStatus("已移除登录自恢复启动项，当前代理环境保持不变。", tone: .success)
        } catch {
            let errMsg = "移除启动项失败：\(error.localizedDescription)"
            recordHistory(errMsg)
            setStatus(errMsg, tone: .error)
        }
    }

    // 应用启动器操作
    func generateLaunchersAction() {
        guard !busy else { return }
        let norm = normalizeProxy(proxyInput)
        guard validate(norm) else {
            setStatus("请先填写有效的代理地址（如 http://127.0.0.1:7890），再生成应用启动器。", tone: .error)
            return
        }
        guard !applications.isEmpty else {
            setStatus("请先添加至少一个 macOS 应用程序（.app）。", tone: .warning)
            return
        }
        proxyInput = norm
        let appsCopy = applications
        let isolate = isolateGlobalWhenBuildingLaunchers
        busy = true
        setStatus("正在生成应用专属启动入口…", tone: .info)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                if isolate {
                    try applyApplications(appsCopy, norm)
                } else {
                    try buildAppLaunchers(appsCopy, norm)
                }
                let msg = isolate
                    ? "已生成应用专属启动入口（共 \(appsCopy.count) 个），并已清理全局环境变量实现按应用隔离。"
                    : "已生成应用专属启动入口（共 \(appsCopy.count) 个），现有全局环境保持不变。"
                recordHistory("launchers · \(norm) · \(msg)")
                DispatchQueue.main.async {
                    self.reloadLocalState()
                    self.busy = false
                    self.setStatus(msg, tone: .success)
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.setStatus("生成启动器失败：\(error.localizedDescription)", tone: .error)
                }
            }
        }
    }

    func addApplicationFromPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK {
            for url in panel.urls where !applications.contains(where: { $0.path == url.path }) {
                applications.append(ManagedApp(path: url.path, selected: true))
            }
            try? FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(applications).write(to: appListFile, options: .atomic)
        }
    }

    // 备份预览、恢复与删除
    func previewBackup(_ item: BackupItem) {
        let content = (try? String(contentsOf: item.url, encoding: .utf8)) ?? "（无法以 UTF-8 文本读取该备份内容）"
        previewTitle = "\(item.kind) · \(item.originalName)"
        previewBody = content.isEmpty ? "（空文件，0 字节）" : String(content.prefix(6000))
    }

    func restoreBackup(_ item: BackupItem) {
        guard !busy else { return }
        if !testMode {
            let alert = NSAlert()
            alert.messageText = "恢复此备份文件？"
            alert.informativeText = "类型：\(item.kind)\n原文件：\(item.originalName)\n恢复前会自动备份当前文件，防止数据丢失。"
            alert.addButton(withTitle: "确认恢复")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            let msg = try restoreBackupItem(item)
            recordHistory("restore · \(item.url.lastPathComponent) · \(msg)")
            reloadLocalState()
            setStatus(msg, tone: .success)
        } catch {
            setStatus("恢复备份失败：\(error.localizedDescription)", tone: .error)
        }
    }

    func deleteSelectedBackups() {
        let paths = Array(selectedBackupPaths)
        guard !paths.isEmpty else {
            setStatus("请先勾选要删除的备份文件。", tone: .warning)
            return
        }
        if !testMode {
            let alert = NSAlert()
            alert.messageText = "永久删除选中的 \(paths.count) 个备份？"
            alert.informativeText = "当前生效配置与历史日志会保留，删除操作无法撤销。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "永久删除")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let allowed = Set(backupFiles().map { $0.path })
        var count = 0
        var failures = [String]()
        for path in paths {
            guard allowed.contains(path) else { failures.append(path); continue }
            do {
                try FileManager.default.removeItem(atPath: path)
                count += 1
            } catch {
                failures.append("\(path): \(error.localizedDescription)")
            }
        }
        selectedBackupPaths.removeAll()
        previewTitle = ""
        previewBody = ""
        recordHistory("删除备份 \(count) 个；失败 \(failures.count) 个")
        reloadLocalState()
        setStatus("已清理 \(count) 个备份文件\(failures.isEmpty ? "" : "，\(failures.count) 个失败")。", tone: failures.isEmpty ? .success : .warning)
    }

    func clearHistoryAction() {
        do {
            try clearHistoryLog()
            historyLines = []
            setStatus("操作历史日志已清空。", tone: .success)
        } catch {
            setStatus("清空日志失败：\(error.localizedDescription)", tone: .error)
        }
    }

    func copyText(_ text: String, notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        setStatus(notice, tone: .success)
    }
}

// MARK: - 现代桌面视觉组件 (SwiftUI macOS 12+)

struct Theme {
    static let accent = Color(red: 0.05, green: 0.54, blue: 0.58)
    static let accentDark = Color(red: 0.04, green: 0.43, blue: 0.47)
    static let emerald = Color(red: 0.06, green: 0.62, blue: 0.43)
    static let amber = Color(red: 0.85, green: 0.47, blue: 0.04)
    static let rose = Color(red: 0.86, green: 0.18, blue: 0.28)
    static let cardBg = Color(NSColor.controlBackgroundColor)
    static let sidebarBg = Color(NSColor.underPageBackgroundColor).opacity(0.65)
    static let border = Color(NSColor.separatorColor).opacity(0.45)
}

struct BrandLogoView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11)
                .fill(LinearGradient(
                    gradient: Gradient(colors: [Theme.accent, Color(red: 0.08, green: 0.36, blue: 0.56)]),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
                .frame(width: 40, height: 40)
                .shadow(color: Theme.accent.opacity(0.28), radius: 5, x: 0, y: 2)
            Image(systemName: "network.badge.shield.half.filled")
                .font(.system(size: 19, weight: .semibold))
                .foregroundColor(.white)
        }
    }
}

struct PillBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(color.opacity(0.13))
            .cornerRadius(99)
    }
}

struct ActionBtn: View {
    let title: String
    var icon: String? = nil
    var style: Style = .secondary
    var disabled: Bool = false
    let action: () -> Void

    enum Style { case primary, secondary, danger, subtle }

    var bgColor: Color {
        switch style {
        case .primary: return Theme.accent
        case .secondary: return Theme.cardBg
        case .danger: return Theme.rose.opacity(0.11)
        case .subtle: return Color.primary.opacity(0.05)
        }
    }

    var fgColor: Color {
        switch style {
        case .primary: return .white
        case .secondary: return Color(NSColor.labelColor)
        case .danger: return Theme.rose
        case .subtle: return Color(NSColor.secondaryLabelColor)
        }
    }

    var borderColor: Color {
        switch style {
        case .primary: return Theme.accentDark
        case .secondary: return Theme.border
        case .danger: return Theme.rose.opacity(0.35)
        case .subtle: return Color.clear
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 12.5, weight: style == .primary ? .semibold : .medium))
            }
            .foregroundColor(fgColor)
            .padding(.horizontal, 13)
            .padding(.vertical, 7.5)
            .background(bgColor)
            .cornerRadius(8)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(borderColor, lineWidth: 1))
            .opacity(disabled ? 0.45 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let detail: String
    let icon: String
    let accentColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                Spacer()
                Circle()
                    .fill(accentColor)
                    .frame(width: 8, height: 8)
            }
            Text(value)
                .font(.system(size: 16, weight: .bold, design: value.hasPrefix("http") ? .monospaced : .default))
                .foregroundColor(Color(NSColor.labelColor))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundColor(Color(NSColor.secondaryLabelColor))
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardBg)
        .cornerRadius(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
    }
}

struct MainContentView: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                pageHeader
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch vm.tab {
                        case .overview: overviewPage
                        case .config: configPage
                        case .launchers: launchersPage
                        case .history: historyPage
                        case .startup: startupPage
                        }
                    }
                    .padding(22)
                }
                Divider()
                footerBar
            }
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(minWidth: 960, minHeight: 680)
    }

    // MARK: 左侧导航栏
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 11) {
                BrandLogoView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("代理配置助手")
                        .font(.system(size: 15, weight: .bold))
                    Text("macOS · v\(appVersion)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Text("功能导航")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(NSColor.tertiaryLabelColor))
                .padding(.horizontal, 16)
                .padding(.bottom, 2)

            ForEach(NavTab.allCases) { item in
                let active = vm.tab == item
                Button(action: {
                    if !vm.busy {
                        vm.reloadLocalState()
                        vm.tab = item
                    }
                }) {
                    HStack(spacing: 10) {
                        Image(systemName: item.icon)
                            .font(.system(size: 13.5, weight: active ? .semibold : .regular))
                            .foregroundColor(active ? .white : Theme.accent)
                            .frame(width: 20)
                        Text(item.title)
                            .font(.system(size: 13, weight: active ? .semibold : .medium))
                            .foregroundColor(active ? .white : Color(NSColor.labelColor))
                        Spacer()
                        if item == .history && !vm.backups.isEmpty {
                            Text("\(vm.backups.count)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(active ? .white : Color(NSColor.secondaryLabelColor))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(active ? Color.white.opacity(0.22) : Color.primary.opacity(0.08))
                                .cornerRadius(99)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(active ? Theme.accent : Color.clear)
                    .cornerRadius(9)
                }
                .buttonStyle(.plain)
                .disabled(vm.busy)
                .padding(.horizontal, 10)
            }

            Spacer()

            // 侧栏底部实时状态卡
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(vm.snapshot.consistent ? Theme.emerald : (vm.snapshot.allCleared ? Color.gray : Theme.amber))
                        .frame(width: 8, height: 8)
                    Text(vm.snapshot.consistent ? "代理环境已同步" : (vm.snapshot.allCleared ? "当前未注入代理" : "配置存在差异"))
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(vm.snapshot.activeEnvProxy ?? "直连模式（无全局变量）")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.cardBg)
            .cornerRadius(10)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border, lineWidth: 1))
            .padding(12)
        }
        .frame(width: 216)
        .background(Theme.sidebarBg)
    }

    // MARK: 顶部页头
    private var pageHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(vm.tab.title)
                    .font(.system(size: 19, weight: .bold))
                Text(vm.tab.subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
            }
            Spacer()
            ActionBtn(title: "刷新状态", icon: "arrow.clockwise", style: .secondary, disabled: vm.busy) {
                vm.reloadLocalState()
                vm.refreshCandidatesAsync()
                vm.setStatus("已刷新当前系统代理、环境变量与备份状态。", tone: .info)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(Theme.cardBg.opacity(0.6))
    }

    // MARK: 页面 1 - 概览与连接
    private var overviewPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                MetricCard(
                    title: "系统网络代理",
                    value: vm.snapshot.systemProxy ?? "未启用",
                    detail: vm.snapshot.systemProxy != nil ? "读取自 macOS scutil --proxy" : "可在代理客户端开启“系统代理”",
                    icon: "globe",
                    accentColor: vm.snapshot.systemProxy != nil ? Theme.emerald : Color.gray
                )
                MetricCard(
                    title: "多源配置一致性",
                    value: vm.snapshot.consistent ? "已同步一致" : (vm.snapshot.allCleared ? "未注入（干净）" : "待同步"),
                    detail: "对照 launchctl、Codex .env 与启动项",
                    icon: "checkmark.seal",
                    accentColor: vm.snapshot.consistent ? Theme.emerald : (vm.snapshot.allCleared ? Color.gray : Theme.amber)
                )
                MetricCard(
                    title: "当前会话环境 & 自恢复",
                    value: vm.snapshot.activeEnvProxy ?? "未注入代理",
                    detail: vm.snapshot.startupExists
                        ? (vm.snapshot.loaded ? "登录自动恢复：已启用" : "登录自动恢复：已安装未加载")
                        : "登录自动恢复：未启用",
                    icon: "terminal",
                    accentColor: vm.snapshot.activeEnvProxy != nil ? Theme.accent : Color.gray
                )
            }

            // 代理地址输入与操作主卡片
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("HTTP 代理服务地址")
                        .font(.system(size: 14, weight: .bold))
                    Spacer()
                    PillBadge(
                        text: "支持自动补全 http://",
                        color: Theme.accent
                    )
                }

                HStack(spacing: 10) {
                    TextField("例如 http://127.0.0.1:7890 或 127.0.0.1:7891", text: $vm.proxyInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                        .disabled(vm.busy)

                    ActionBtn(title: "重新检测", icon: "magnifyingglass", disabled: vm.busy) {
                        vm.detectAction()
                    }
                    ActionBtn(title: "三阶段测试", icon: "waveform.path.ecg", disabled: vm.busy) {
                        vm.testAction()
                    }
                }

                if !vm.candidates.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("检测到的候选代理端口（点击快速填入）：")
                            .font(.system(size: 11.5))
                            .foregroundColor(Color(NSColor.secondaryLabelColor))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(vm.candidates) { item in
                                    Button(action: { vm.proxyInput = item.url }) {
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(item.reachable ? Theme.emerald : Theme.amber)
                                                .frame(width: 6.5, height: 6.5)
                                            Text(item.url.replacingOccurrences(of: "http://", with: ""))
                                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            Text("· \(item.source)")
                                                .font(.system(size: 11))
                                                .foregroundColor(Color(NSColor.secondaryLabelColor))
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(vm.proxyInput == item.url ? Theme.accent.opacity(0.15) : Color.primary.opacity(0.04))
                                        .cornerRadius(99)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 99)
                                                .stroke(vm.proxyInput == item.url ? Theme.accent : Theme.border, lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(vm.busy)
                                }
                            }
                        }
                    }
                }

                Divider()

                HStack(spacing: 22) {
                    Toggle("登录后自动恢复代理环境（LaunchAgent）", isOn: $vm.enableStartupOnApply)
                        .font(.system(size: 12.5))
                        .disabled(vm.busy)
                    Toggle("应用前先验证连接（推荐）", isOn: $vm.verifyBeforeApply)
                        .font(.system(size: 12.5))
                        .disabled(vm.busy)
                }

                HStack(spacing: 10) {
                    ActionBtn(title: "应用当前配置", icon: "checkmark.circle.fill", style: .primary, disabled: vm.busy) {
                        vm.applyAction(autoDetectFirst: false)
                    }
                    ActionBtn(title: "一键检测并应用", icon: "bolt.fill", style: .secondary, disabled: vm.busy) {
                        vm.applyAction(autoDetectFirst: true)
                    }
                    Spacer()
                    ActionBtn(title: "备份并清除代理", icon: "trash", style: .danger, disabled: vm.busy) {
                        vm.clearAction()
                    }
                }
            }
            .padding(18)
            .background(Theme.cardBg)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))

            // 分阶段连接诊断结果卡片
            if let diag = vm.diagnostic {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("最近一次分阶段连接诊断", systemImage: diag.ok ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(diag.ok ? Theme.emerald : Theme.rose)
                        Spacer()
                        PillBadge(text: "总耗时 \(diag.totalMs) ms", color: diag.ok ? Theme.emerald : Theme.amber)
                    }
                    ForEach(diag.stages) { stage in
                        HStack(spacing: 10) {
                            Image(systemName: stage.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(stage.passed ? Theme.emerald : Theme.rose)
                            Text(stage.name)
                                .font(.system(size: 12.5, weight: .semibold))
                                .frame(width: 195, alignment: .leading)
                            Text(stage.detail)
                                .font(.system(size: 12))
                                .foregroundColor(Color(NSColor.secondaryLabelColor))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            if let ms = stage.latencyMs {
                                Text("\(ms) ms")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .padding(16)
                .background(Theme.cardBg)
                .cornerRadius(12)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(diag.ok ? Theme.emerald.opacity(0.4) : Theme.rose.opacity(0.4), lineWidth: 1))
            }

            // 操作生效须知
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundColor(Theme.accent)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("生效说明与注意事项")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("1. 应用配置后，请保存工作并完全退出（⌘Q）、重新打开 ChatGPT 或 Codex 桌面端以继承新环境变量。\n2. 统一写入 launchctl 会话环境后，其他新启动应用也会读取该代理；若不希望影响 ToDesk 等远控工具，可使用左侧【应用入口】按应用隔离。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .lineSpacing(3)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accent.opacity(0.07))
            .cornerRadius(10)
        }
    }

    // MARK: 页面 2 - 配置对照与终端辅助
    private var configPage: some View {
        let effectiveProxy = normalizeProxy(vm.proxyInput).isEmpty ? (vm.snapshot.referenceProxy ?? "http://127.0.0.1:7890") : normalizeProxy(vm.proxyInput)
        let shellCmd = "export HTTP_PROXY=\(shellQuote(effectiveProxy)) HTTPS_PROXY=\(shellQuote(effectiveProxy)) ALL_PROXY=\(shellQuote(effectiveProxy)) NO_PROXY='localhost,127.0.0.1,::1'"
        let gitCmd = "git config --global http.proxy \(shellQuote(effectiveProxy)) && git config --global https.proxy \(shellQuote(effectiveProxy))"

        return VStack(alignment: .leading, spacing: 16) {
            // 变量对照表
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("代理变量名称")
                        .frame(width: 175, alignment: .leading)
                    Text("当前用户环境 (launchctl)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Codex ~/.codex/.env")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("对照状态")
                        .frame(width: 86, alignment: .trailing)
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(Color(NSColor.secondaryLabelColor))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.04))

                Divider()

                ForEach(Array(proxyKeys.enumerated()), id: \.offset) { idx, key in
                    let envVal = vm.snapshot.environment[key]
                    let fileVal = vm.snapshot.env[key]
                    let bothNil = envVal == nil && fileVal == nil
                    let same = envVal != nil && envVal == fileVal
                    HStack {
                        Text(key)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .frame(width: 175, alignment: .leading)
                        Text(envVal ?? "未设置")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(envVal == nil ? Color(NSColor.tertiaryLabelColor) : Color(NSColor.labelColor))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(fileVal ?? "未设置")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(fileVal == nil ? Color(NSColor.tertiaryLabelColor) : Color(NSColor.labelColor))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack {
                            Spacer()
                            PillBadge(
                                text: same ? "一致" : (bothNil ? "未设置" : "不一致"),
                                color: same ? Theme.emerald : (bothNil ? Color.gray : Theme.amber)
                            )
                        }
                        .frame(width: 86)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8.5)
                    .background(idx % 2 == 1 ? Color.primary.opacity(0.025) : Color.clear)
                }
            }
            .background(Theme.cardBg)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))

            HStack(spacing: 10) {
                ActionBtn(title: "复制脱敏诊断报告", icon: "doc.on.clipboard") {
                    vm.copyText(vm.snapshot.report, notice: "已复制脱敏诊断报告（不含 .env 中其他无关密钥）。")
                }
                ActionBtn(title: "打开 .env 文件", icon: "doc.text") {
                    if FileManager.default.fileExists(atPath: envFile.path) {
                        NSWorkspace.shared.open(envFile)
                    } else {
                        vm.setStatus("尚未创建 ~/.codex/.env，请先应用一次代理配置。", tone: .warning)
                    }
                }
                ActionBtn(title: "在 Finder 打开配置目录", icon: "folder") {
                    revealOrOpenDirectory(envFile)
                }
                Spacer()
                ActionBtn(title: "清除代理配置", icon: "trash", style: .danger, disabled: vm.busy) {
                    vm.clearAction()
                }
            }

            // 终端与 Git 快捷命令面板
            VStack(alignment: .leading, spacing: 10) {
                Text("终端 Shell 与 Git 快捷代理命令")
                    .font(.system(size: 13.5, weight: .bold))
                Text("macOS launchctl 环境变量仅供 GUI 应用继承；已打开的 zsh/bash 终端或 Git 可直接复制以下命令使用：")
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))

                HStack(spacing: 10) {
                    Text(shellCmd)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04))
                        .cornerRadius(6)
                    ActionBtn(title: "复制终端 export", icon: "terminal") {
                        vm.copyText(shellCmd, notice: "已复制终端代理 export 命令，粘贴至终端回车即可生效。")
                    }
                }

                HStack(spacing: 10) {
                    Text(gitCmd)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04))
                        .cornerRadius(6)
                    ActionBtn(title: "复制 Git 代理配置", icon: "arrow.triangle.branch") {
                        vm.copyText(gitCmd, notice: "已复制 Git 全局 HTTP/HTTPS 代理配置命令。")
                    }
                }
            }
            .padding(16)
            .background(Theme.cardBg)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
        }
    }

    // MARK: 页面 3 - 应用隔离启动入口（原隐藏页面修复并补全）
    private var launchersPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("应用专属代理 / 直连启动器")
                            .font(.system(size: 14, weight: .bold))
                        Text("勾选的应用将生成【· 代理】启动入口，未勾选的应用将生成强制清除代理变量的【· 直连】入口（例如 ToDesk）。")
                            .font(.system(size: 12))
                            .foregroundColor(Color(NSColor.secondaryLabelColor))
                    }
                    Spacer()
                    ActionBtn(title: "添加应用…", icon: "plus.app") {
                        vm.addApplicationFromPanel()
                    }
                }

                if vm.applications.isEmpty {
                    Text("当前列表暂无应用，点击右上角“添加应用…”从 /Applications 选择 ChatGPT、Codex 或 ToDesk。")
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 6) {
                        ForEach(Array(vm.applications.enumerated()), id: \.element.id) { index, app in
                            HStack(spacing: 12) {
                                Toggle("", isOn: Binding(
                                    get: { vm.applications[index].selected },
                                    set: { val in
                                        vm.applications[index].selected = val
                                        try? JSONEncoder().encode(vm.applications).write(to: appListFile, options: .atomic)
                                    }
                                ))
                                .labelsHidden()

                                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                                    .resizable()
                                    .frame(width: 26, height: 26)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(app.displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                    Text(app.path)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                                }
                                Spacer()
                                PillBadge(
                                    text: app.selected ? "注入代理" : "强制直连",
                                    color: app.selected ? Theme.accent : Color.gray
                                )
                                Button(action: {
                                    vm.applications.remove(at: index)
                                    try? JSONEncoder().encode(vm.applications).write(to: appListFile, options: .atomic)
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(Color(NSColor.tertiaryLabelColor))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.03))
                            .cornerRadius(8)
                        }
                    }
                }

                Divider()

                Toggle("按应用隔离模式：生成启动入口的同时清理全局 launchctl 环境变量（仅从启动入口打开时走代理）", isOn: $vm.isolateGlobalWhenBuildingLaunchers)
                    .font(.system(size: 12.5))

                HStack(spacing: 10) {
                    ActionBtn(title: "全选", style: .subtle) {
                        for i in vm.applications.indices { vm.applications[i].selected = true }
                    }
                    ActionBtn(title: "反选 / 排除", style: .subtle) {
                        for i in vm.applications.indices { vm.applications[i].selected.toggle() }
                    }
                    Spacer()
                    ActionBtn(title: "打开启动入口目录", icon: "folder") {
                        if FileManager.default.fileExists(atPath: launchersDir.path) {
                            NSWorkspace.shared.open(launchersDir)
                        } else {
                            vm.setStatus("尚未生成应用启动入口，请先点击右侧“生成应用启动器”。", tone: .warning)
                        }
                    }
                    ActionBtn(title: "生成应用启动器", icon: "hammer.fill", style: .primary, disabled: vm.busy) {
                        vm.generateLaunchersAction()
                    }
                }
            }
            .padding(18)
            .background(Theme.cardBg)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
        }
    }

    // MARK: 页面 4 - 历史与备份恢复
    private var historyPage: some View {
        let df: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return f
        }()

        return VStack(alignment: .leading, spacing: 16) {
            // 备份管理卡片（支持时间倒序、预览、一键恢复、批量删除）
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("自动备份列表（\(vm.backups.count) 个，按时间最新排序）")
                        .font(.system(size: 14, weight: .bold))
                    Spacer()
                    ActionBtn(title: "全选", style: .subtle) {
                        vm.selectedBackupPaths = Set(vm.backups.map { $0.id })
                    }
                    ActionBtn(title: "取消全选", style: .subtle) {
                        vm.selectedBackupPaths.removeAll()
                    }
                    ActionBtn(
                        title: "删除选中（\(vm.selectedBackupPaths.count)）",
                        icon: "trash",
                        style: .danger,
                        disabled: vm.selectedBackupPaths.isEmpty || vm.busy
                    ) {
                        vm.deleteSelectedBackups()
                    }
                }

                if vm.backups.isEmpty {
                    Text("暂无备份文件。每次修改或清除代理配置前都会在此自动创建安全备份。")
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .padding(.vertical, 20)
                } else {
                    ScrollView {
                        VStack(spacing: 5) {
                            ForEach(vm.backups) { item in
                                let checked = vm.selectedBackupPaths.contains(item.id)
                                HStack(spacing: 10) {
                                    Toggle("", isOn: Binding(
                                        get: { checked },
                                        set: { on in
                                            if on { vm.selectedBackupPaths.insert(item.id) }
                                            else { vm.selectedBackupPaths.remove(item.id) }
                                        }
                                    ))
                                    .labelsHidden()

                                    Text(df.string(from: item.date))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .frame(width: 138, alignment: .leading)

                                    PillBadge(text: item.kind, color: Theme.accent)

                                    Text("\(item.size) B")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                                        .frame(width: 68, alignment: .trailing)

                                    Spacer()

                                    ActionBtn(title: "预览", style: .subtle) {
                                        vm.previewBackup(item)
                                    }
                                    ActionBtn(title: "恢复此备份", icon: "arrow.uturn.backward", style: .secondary, disabled: vm.busy) {
                                        vm.restoreBackup(item)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(checked ? Theme.accent.opacity(0.08) : Color.primary.opacity(0.025))
                                .cornerRadius(7)
                            }
                        }
                    }
                    .frame(maxHeight: 210)
                }

                if !vm.previewTitle.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("备份内容预览：\(vm.previewTitle)")
                                .font(.system(size: 12, weight: .semibold))
                            Spacer()
                            Button("关闭预览") {
                                vm.previewTitle = ""
                                vm.previewBody = ""
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.accent)
                        }
                        ScrollView {
                            Text(vm.previewBody)
                                .font(.system(size: 11.5, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(maxHeight: 110)
                        .background(Color.primary.opacity(0.04))
                        .cornerRadius(6)
                    }
                }
            }
            .padding(16)
            .background(Theme.cardBg)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))

            // 操作历史审计日志
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("操作历史日志（最新记录置顶，共 \(vm.historyLines.count) 条）")
                        .font(.system(size: 14, weight: .bold))
                    Spacer()
                    ActionBtn(title: "打开日志目录", icon: "folder") {
                        try? FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(historyDir)
                    }
                    if !vm.historyLines.isEmpty {
                        ActionBtn(title: "清空日志", style: .subtle) {
                            vm.clearHistoryAction()
                        }
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        if vm.historyLines.isEmpty {
                            Text("暂无历史操作记录。")
                                .font(.system(size: 12))
                                .foregroundColor(Color(NSColor.secondaryLabelColor))
                                .padding(8)
                        } else {
                            ForEach(Array(vm.historyLines.prefix(120).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(Color(NSColor.labelColor))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 3)
                                    .padding(.horizontal, 8)
                                    .background(Color.primary.opacity(0.025))
                                    .cornerRadius(5)
                            }
                        }
                    }
                }
                .frame(height: 165)
            }
            .padding(16)
            .background(Theme.cardBg)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
        }
    }

    // MARK: 页面 5 - 启动项管理
    private var startupPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                MetricCard(
                    title: "LaunchAgent 安装状态",
                    value: vm.snapshot.startupExists ? "已安装" : "未安装",
                    detail: vm.snapshot.loaded ? "当前 GUI 登录会话已加载运行" : "当前 GUI 登录会话未加载",
                    icon: "power.circle",
                    accentColor: (vm.snapshot.startupExists && vm.snapshot.loaded) ? Theme.emerald : Color.gray
                )
                MetricCard(
                    title: "登录自动恢复的代理地址",
                    value: vm.snapshot.startupProxy ?? "未设置",
                    detail: "使用概览页当前填写的代理地址写入",
                    icon: "link",
                    accentColor: vm.snapshot.startupProxy != nil ? Theme.accent : Color.gray
                )
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("管理 macOS 登录自恢复服务 (local.chatgpt.proxy-env)")
                    .font(.system(size: 14, weight: .bold))
                Text("由于 macOS 的 launchctl 环境变量在重启或注销后会重置，安装此 LaunchAgent 可在每次登录桌面时自动执行恢复脚本。\n更新端口时会自动执行 bootout + bootstrap 重新加载，确保新端口立即持久化。")
                    .font(.system(size: 12))
                    .foregroundColor(Color(NSColor.secondaryLabelColor))
                    .lineSpacing(3)

                HStack(spacing: 10) {
                    ActionBtn(title: "安装 / 更新并重载启动项", icon: "bolt.horizontal.circle.fill", style: .primary, disabled: vm.busy) {
                        vm.updateStartupOnly()
                    }
                    ActionBtn(
                        title: "移除启动项",
                        icon: "trash",
                        style: .danger,
                        disabled: vm.busy || (!vm.snapshot.startupExists && !vm.snapshot.loaded)
                    ) {
                        vm.removeStartupOnly()
                    }
                    Spacer()
                    ActionBtn(title: "在 Finder 中查看文件", icon: "folder") {
                        revealOrOpenDirectory(startupPlist)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("启动项托管文件路径")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Plist：\(startupPlist.path)\n脚本：\(startupScript.path)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(Color(NSColor.secondaryLabelColor))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04))
                        .cornerRadius(8)
                }
            }
            .padding(18)
            .background(Theme.cardBg)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
        }
    }

    // MARK: 底部状态栏
    private var footerBar: some View {
        let color: Color = {
            switch vm.statusTone {
            case .info: return Theme.accent
            case .success: return Theme.emerald
            case .warning: return Theme.amber
            case .error: return Theme.rose
            }
        }()
        let icon: String = {
            switch vm.statusTone {
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.octagon.fill"
            }
        }()

        return HStack(spacing: 10) {
            if vm.busy {
                ProgressView()
                    .scaleEffect(0.6)
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: icon)
                    .foregroundColor(color)
                    .font(.system(size: 13.5))
            }
            Text(vm.statusMessage)
                .font(.system(size: 12))
                .foregroundColor(Color(NSColor.labelColor))
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Theme.cardBg)
    }
}

// MARK: - macOS 应用委托与菜单管理

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    let vm = AppViewModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let hostView = NSHostingView(rootView: MainContentView(vm: vm))
        hostView.frame = NSRect(x: 0, y: 0, width: 1060, height: 740)

        window = NSWindow(
            contentRect: hostView.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "代理配置助手"
        window.minSize = NSSize(width: 960, height: 680)
        window.contentView = hostView
        window.center()

        installMainMenu()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if let i = CommandLine.arguments.firstIndex(of: "--render"), CommandLine.arguments.count > i + 1 {
            let dir = CommandLine.arguments[i + 1]
            renderAllPagesAndExit(to: dir, hostView: hostView)
        }
    }

    private func renderAllPagesAndExit(to dir: String, hostView: NSHostingView<MainContentView>) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                for tab in NavTab.allCases {
                    self.vm.tab = tab
                    RunLoop.current.run(until: Date().addingTimeInterval(0.12))
                    hostView.layoutSubtreeIfNeeded()
                    hostView.display()
                    if let rep = hostView.bitmapImageRepForCachingDisplay(in: hostView.bounds) {
                        hostView.cacheDisplay(in: hostView.bounds, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try png.write(to: URL(fileURLWithPath: "\(dir)/page-\(tab.rawValue).png"))
                        }
                    }
                }
                print("Rendered \(NavTab.allCases.count) pages")
            } catch {
                print("Render error:", error)
            }
            NSApp.terminate(nil)
        }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于代理配置助手", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出代理配置助手", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editMenu = NSMenu(title: "编辑")
        for (name, action, key) in [("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            editMenu.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let navMenu = NSMenu(title: "页面")
        for tab in NavTab.allCases {
            let item = NSMenuItem(title: tab.title, action: #selector(switchPageMenu(_:)), keyEquivalent: String(tab.rawValue + 1))
            item.tag = tab.rawValue
            item.target = self
            navMenu.addItem(item)
        }
        navMenu.addItem(.separator())
        let refreshItem = NSMenuItem(title: "刷新状态", action: #selector(refreshMenu), keyEquivalent: "r")
        refreshItem.target = self
        navMenu.addItem(refreshItem)
        let navMenuItem = NSMenuItem(title: "页面", action: nil, keyEquivalent: "")
        navMenuItem.submenu = navMenu
        mainMenu.addItem(navMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func switchPageMenu(_ sender: NSMenuItem) {
        guard !vm.busy, let target = NavTab(rawValue: sender.tag) else { return }
        vm.reloadLocalState()
        vm.tab = target
    }

    @objc private func refreshMenu() {
        guard !vm.busy else { return }
        vm.reloadLocalState()
        vm.refreshCandidatesAsync()
        vm.setStatus("已刷新当前状态。", tone: .info)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - 内置自检测试套件 (--self-test)

if testMode {
    defer { try? FileManager.default.removeItem(at: appHome) }
    let fm = FileManager.default
    try fm.createDirectory(at: envFile.deletingLastPathComponent(), withIntermediateDirectories: true)

    // 1. 地址规范化与校验测试
    precondition(normalizeProxy("127.0.0.1:7890") == "http://127.0.0.1:7890")
    precondition(normalizeProxy("http://127.0.0.1:7890/") == "http://127.0.0.1:7890")
    precondition(validate("http://127.0.0.1:18080"))
    precondition(!validate("socks5://localhost:18080"))
    precondition(!validate("http://user:pass@localhost:80"))
    precondition(!validate("http://localhost:65536"))

    // 2. .env 更新与引号/export 兼容解析测试
    try "OTHER_SETTING=keep\nHTTP_PROXY=\"http://old:1234\"\nexport HTTPS_PROXY=http://old:1234\nhttp_proxy='http://old:1234'\n".write(to: envFile, atomically: true, encoding: .utf8)
    let initialRaw = try String(contentsOf: envFile, encoding: .utf8)
    precondition(envValues(initialRaw)["HTTP_PROXY"] == "http://old:1234")
    let proxy = "http://127.0.0.1:18080"
    try updateEnv(proxy)
    let content = try String(contentsOf: envFile, encoding: .utf8)
    precondition(content.contains("OTHER_SETTING=keep"))
    precondition(envValues(content)["HTTP_PROXY"] == proxy)
    precondition(content.components(separatedBy: "\n").filter { $0.hasPrefix("HTTP_PROXY=") }.count == 1)

    // 3. 启动项安装与二次更新重载测试（验证 bootout + bootstrap 修复）
    try installStartup(proxy)
    precondition(mockLoaded)
    precondition(mockBootstrapCount == 1)
    precondition(fm.fileExists(atPath: startupPlist.path))
    precondition(run("/bin/sh", ["-n", startupScript.path]).0 == 0)

    let updatedProxy = "http://127.0.0.1:18081"
    try installStartup(updatedProxy)
    precondition(mockBootoutCount == 1 && mockBootstrapCount == 2)
    let scriptText = try String(contentsOf: startupScript, encoding: .utf8)
    precondition(scriptText.contains(updatedProxy))

    // 4. 备份过滤软链接、时间倒序与一键恢复测试
    let link = envFile.deletingLastPathComponent().appendingPathComponent(".env.backup-link")
    try fm.createSymbolicLink(at: link, withDestinationURL: envFile)
    precondition(!backupFiles().contains(link))
    precondition(backupFiles().count == 3)

    if let envBackup = backupItems().first(where: { $0.originalName == ".env" }) {
        let msg = try restoreBackupItem(envBackup)
        precondition(msg.contains("已恢复"))
        let restored = try String(contentsOf: envFile, encoding: .utf8)
        precondition(restored.contains("OTHER_SETTING=keep"))
        precondition(envValues(restored)["HTTP_PROXY"] == "http://old:1234")
    }

    // 5. 统一应用、一致性快照与干净清除（不误生成应用启动器）测试
    try applyUnifiedProxy(proxy, enableStartup: true)
    precondition(Snapshot().consistent)
    mockEnvironment["HTTPS_PROXY"] = "http://127.0.0.1:19999"
    precondition(!Snapshot().consistent)

    try clearUnifiedProxy()
    precondition(!mockLoaded)
    precondition(mockEnvironment.isEmpty)
    precondition(!fm.fileExists(atPath: launchersDir.path))
    let clearedEnv = try String(contentsOf: envFile, encoding: .utf8)
    precondition(clearedEnv.contains("OTHER_SETTING=keep"))
    precondition(envValues(clearedEnv).isEmpty)

    // 6. 本地临时 TCP Mock 服务验证分阶段 HTTP CONNECT 探测
    let srvSock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    precondition(srvSock >= 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bindRes = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(srvSock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    precondition(bindRes == 0)
    _ = listen(srvSock, 2)
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(srvSock, $0, &boundLen) }
    }
    let mockPort = Int(UInt16(bigEndian: addr.sin_port))
    DispatchQueue.global().async {
        let client = accept(srvSock, nil, nil)
        if client >= 0 {
            var rbuf = [UInt8](repeating: 0, count: 256)
            _ = recv(client, &rbuf, rbuf.count, 0)
            let resp = "HTTP/1.1 200 Connection Established\r\n\r\n"
            _ = resp.withCString { send(client, $0, strlen($0), 0) }
            close(client)
        }
        close(srvSock)
    }
    let stageCheck = probeTCPAndConnect("http://localhost:\(mockPort)", connectTimeoutMs: 1000)
    precondition(stageCheck.tcpOk && stageCheck.connectOk)

    // 7. 应用隔离启动器实际子进程环境验证
    let fixture = appHome.appendingPathComponent("Fixture.app")
    let mac = fixture.appendingPathComponent("Contents/MacOS")
    try fm.createDirectory(at: mac, withIntermediateDirectories: true)
    let output = appHome.appendingPathComponent("captured-env")
    let executable = mac.appendingPathComponent("Fixture")
    try ("#!/bin/sh\n/usr/bin/env > " + shellQuote(output.path) + "\n").write(to: executable, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleExecutable": "Fixture", "CFBundleIdentifier": "test.fixture", "CFBundlePackageType": "APPL"],
        format: .xml,
        options: 0
    ).write(to: fixture.appendingPathComponent("Contents/Info.plist"))

    try applyApplications([ManagedApp(path: fixture.path, selected: true)], proxy)
    precondition(mockEnvironment.isEmpty)
    let launcher = launchersDir.appendingPathComponent("Fixture-0.app/Contents/MacOS/launch")
    precondition(run("/bin/sh", [launcher.path]).0 == 0)
    let captured = try String(contentsOf: output, encoding: .utf8)
    precondition(envValues(captured)["HTTP_PROXY"] == proxy)

    try applyApplications([ManagedApp(path: fixture.path, selected: false)], "")
    precondition(run("/bin/sh", [launcher.path]).0 == 0)
    let cleared = try String(contentsOf: output, encoding: .utf8)
    precondition(envValues(cleared).isEmpty)
    precondition(loadApps().first?.selected == false)

    // 8. SwiftUI 视图模型与五页切换自检
    recordHistory("self-test-ok")
    let vm = AppViewModel()
    precondition(!vm.historyLines.isEmpty)
    for tab in NavTab.allCases {
        vm.tab = tab
        precondition(vm.tab == tab)
    }

    print("PASS: macOS v\(appVersion) self-test (normalize, env preserve, startup reload, backup sort & restore, unified clear, TCP/CONNECT staged probe, isolated launchers, 5-tab UI model)")
    try? fm.removeItem(at: appHome)
    exit(0)
}

// MARK: - 正常 GUI 启动

let app = NSApplication.shared
if let path = Bundle.main.path(forResource: "ProxyHelper", ofType: "icns"),
   let icon = NSImage(contentsOfFile: path) {
    app.applicationIconImage = icon
}
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
