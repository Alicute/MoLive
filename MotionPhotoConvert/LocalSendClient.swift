import Foundation
import SwiftUI
import UIKit
import Security
import Network
import Darwin

struct LocalSendDevice: Identifiable, Codable, Hashable {
    var id: String { "\(ip):\(port)" }
    var ip: String
    var port: Int
    var alias: String
    var deviceModel: String
    var deviceType: String
    var protocolName: String // "https" or "http"
    var fingerprint: String
    var isOnline: Bool
    var isSaved: Bool

    var systemIconName: String {
        switch deviceType.lowercased() {
        case "mobile":
            return "iphone"
        case "desktop":
            return "desktopcomputer"
        case "web":
            return "globe"
        case "server", "headless":
            return "server.rack"
        default:
            return "laptopcomputer"
        }
    }
}

enum LocalSendError: LocalizedError {
    case invalidAddress
    case unreachable(String, String)
    case pinRequired(String)
    case rejected(String)
    case busy(String)
    case badResponse(String, Int)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "无效的设备 IP 或端口（示例：192.168.3.6）"
        case .unreachable(let host, let detail):
            return "无法连接 \(host)\n诊断：\(detail)"
        case .pinRequired(let name):
            return "\(name) 需要 PIN 码，请在设备面板中填写正确 PIN"
        case .rejected(let name):
            return "\(name) 拒绝了接收请求（建议在对方 LocalSend 开启“快速保存”）"
        case .busy(let name):
            return "\(name) 正在处理其他传输，请稍后重试"
        case .badResponse(let name, let code):
            return "\(name) 返回异常状态码 (\(code))"
        }
    }
}

/// 同时处理 LocalSend 服务端自签名证书信任 + 新版 Rust/rustls 服务端强制要求的 mTLS 客户端证书挑战
private final class LocalSendTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let clientCertFingerprint = "D6F83C4C7B0D973715FDB2930B9E08F5693F18AC76E938C173E5DB9F90F30BA4"

    private static let clientP12Base64 =
        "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"

    private let clientCredential: URLCredential?

    override init() {
        self.clientCredential = Self.loadClientCredential()
        super.init()
    }

    private static func loadClientCredential() -> URLCredential? {
        guard let p12Data = Data(base64Encoded: clientP12Base64) else { return nil }
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: "molive"]
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            return nil
        }
        let identity = identityRef as! SecIdentity
        let certs = first[kSecImportItemCertChain as String] as? [SecCertificate]
        return URLCredential(identity: identity, certificates: certs, persistence: .forSession)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            if let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        case NSURLAuthenticationMethodClientCertificate:
            if let cred = clientCredential {
                completionHandler(.useCredential, cred)
                return
            }
        default:
            break
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

private struct LocalSendSenderInfo: Codable {
    let alias: String
    let version: String
    let deviceModel: String
    let deviceType: String
    let fingerprint: String
    let port: Int
    let `protocol`: String
    let download: Bool
}

private struct LocalSendRegisterResponse: Codable {
    let alias: String?
    let version: String?
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String?
    let port: Int?
    let `protocol`: String?
}

private struct LocalSendFileTimestamps: Codable {
    let modified: String?
    let accessed: String?
}

private struct LocalSendFileMetadata: Codable {
    let id: String
    let fileName: String
    let size: Int
    let fileType: String
    let metadata: LocalSendFileTimestamps?
}

private struct LocalSendPrepareRequest: Codable {
    let info: LocalSendSenderInfo
    let files: [String: LocalSendFileMetadata]
}

private struct LocalSendPrepareResponse: Codable {
    let sessionId: String
    let files: [String: String]
}

private struct ProbeOutcome {
    let device: LocalSendDevice?
    let detail: String
}

@MainActor
final class LocalSendManager: ObservableObject {
    static let shared = LocalSendManager()

    @Published var devices: [LocalSendDevice] = []
    @Published var selectedDeviceIDs: Set<String> = []
    @Published var isScanning: Bool = false
    @Published var scanProgress: Double = 0
    @Published var lastScanHint: String = ""
    @Published var localIPv4: String = ""
    @Published var pinCode: String = "" {
        didSet {
            UserDefaults.standard.set(pinCode, forKey: Keys.pinCode)
        }
    }

    private enum Keys {
        static let savedDevices = "molive.localsend.savedDevices"
        static let selectedIDs = "molive.localsend.selectedIDs"
        static let pinCode = "molive.localsend.pinCode"
    }

    private let trustDelegate: LocalSendTrustDelegate
    nonisolated private let probeSession: URLSession
    nonisolated private let uploadSession: URLSession
    private let clientFingerprint: String = LocalSendTrustDelegate.clientCertFingerprint

    private init() {
        let delegate = LocalSendTrustDelegate()
        self.trustDelegate = delegate

        let probeConfig = URLSessionConfiguration.ephemeral
        probeConfig.timeoutIntervalForRequest = 4.0
        probeConfig.timeoutIntervalForResource = 6.0
        probeConfig.waitsForConnectivity = false
        probeConfig.connectionProxyDictionary = [:]
        self.probeSession = URLSession(configuration: probeConfig, delegate: delegate, delegateQueue: nil)

        let uploadConfig = URLSessionConfiguration.ephemeral
        uploadConfig.timeoutIntervalForRequest = 60
        uploadConfig.timeoutIntervalForResource = 180
        uploadConfig.waitsForConnectivity = false
        uploadConfig.connectionProxyDictionary = [:]
        self.uploadSession = URLSession(configuration: uploadConfig, delegate: delegate, delegateQueue: nil)

        pinCode = UserDefaults.standard.string(forKey: Keys.pinCode) ?? ""
        localIPv4 = Self.currentWiFiIPv4() ?? ""
        loadPersistedState()
    }

    var selectedDevices: [LocalSendDevice] {
        devices.filter { selectedDeviceIDs.contains($0.id) }
    }

    var hasSelectedDevices: Bool {
        !selectedDevices.isEmpty
    }

    func toggleSelection(for device: LocalSendDevice) {
        if selectedDeviceIDs.contains(device.id) {
            selectedDeviceIDs.remove(device.id)
        } else {
            selectedDeviceIDs.insert(device.id)
            markSaved(deviceID: device.id)
        }
        persistState()
    }

    func removeDevice(_ device: LocalSendDevice) {
        devices.removeAll { $0.id == device.id }
        selectedDeviceIDs.remove(device.id)
        persistState()
    }

    /// 优先快速探活已保存的常用设备
    func refreshSavedDevices() async {
        localIPv4 = Self.currentWiFiIPv4() ?? ""
        let saved = devices.filter { $0.isSaved }
        guard !saved.isEmpty else { return }

        await withTaskGroup(of: (String, LocalSendDevice?).self) { group in
            for dev in saved {
                group.addTask { [weak self] in
                    guard let self else { return (dev.id, nil) }
                    let outcome = await self.probeHost(ip: dev.ip, port: dev.port, preferredProtocol: dev.protocolName)
                    return (dev.id, outcome.device)
                }
            }
            for await (id, probed) in group {
                if let probed {
                    upsertDevice(probed, preserveSaved: true)
                } else if let idx = devices.firstIndex(where: { $0.id == id }) {
                    devices[idx].isOnline = false
                }
            }
        }
        persistState()
    }

    /// 两阶段极速扫描（约 1.5~2 秒）：
    /// 阶段 1：80 路并发轻量 TCP 探测 53317 开放主机（0.45s 超时）
    /// 阶段 2：仅对端口开放的 1~3 台主机做 mTLS HTTPS/HTTP 握手获取设备名
    func scanLAN(port: Int = 53317) async {
        guard !isScanning else { return }
        isScanning = true
        scanProgress = 0
        localIPv4 = Self.currentWiFiIPv4() ?? ""
        lastScanHint = localIPv4.isEmpty
            ? "正在扫描局域网..."
            : "本机 \(localIPv4) · 正在极速扫描 53317 端口..."

        defer {
            isScanning = false
            scanProgress = 1
        }

        for idx in devices.indices {
            devices[idx].isOnline = false
        }

        await refreshSavedDevices()

        guard !localIPv4.isEmpty else {
            lastScanHint = "未检测到 Wi-Fi IP，请确认已连 Wi-Fi 或手动添加 IP"
            return
        }

        let parts = localIPv4.split(separator: ".")
        guard parts.count == 4 else {
            lastScanHint = "本机 IP 异常 (\(localIPv4))，请手动添加设备 IP"
            return
        }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
        let myLastOctet = Int(parts[3]) ?? -1
        let candidates = (1...254).filter { $0 != myLastOctet }.map { "\(prefix).\($0)" }

        let total = candidates.count
        var completed = 0
        var openIPs: [String] = []
        var localNetworkDenied = false
        let maxConcurrency = 80
        let targetPort = UInt16(clamping: port)

        // 阶段 1：轻量 TCP 端口存活扫描
        await withTaskGroup(of: (String, Bool, Bool).self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrency, candidates.count) {
                let ip = candidates[nextIndex]
                nextIndex += 1
                group.addTask {
                    let res = await Self.checkPortOpen(ip: ip, port: targetPort, timeoutSeconds: 0.45)
                    return (ip, res.open, res.localNetworkDenied)
                }
            }

            for await (ip, isOpen, denied) in group {
                completed += 1
                if completed % 16 == 0 || completed == total {
                    scanProgress = 0.8 * Double(completed) / Double(total)
                }
                if denied { localNetworkDenied = true }
                if isOpen { openIPs.append(ip) }
                if nextIndex < candidates.count {
                    let nextIP = candidates[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let res = await Self.checkPortOpen(ip: nextIP, port: targetPort, timeoutSeconds: 0.45)
                        return (nextIP, res.open, res.localNetworkDenied)
                    }
                }
            }
        }

        if localNetworkDenied && openIPs.isEmpty {
            lastScanHint = "系统拒绝了本地网络访问，请前往「设置 → App → MoLive → 本地网络」打开开关"
            return
        }

        // 阶段 2：仅对 53317 开放的主机发 /info 或 /register 拿设备详情
        if !openIPs.isEmpty {
            lastScanHint = "发现 \(openIPs.count) 台开放端口主机，正在获取设备信息..."
            await withTaskGroup(of: LocalSendDevice?.self) { group in
                for ip in openIPs {
                    group.addTask { [weak self] in
                        await self?.probeHost(ip: ip, port: port, preferredProtocol: "https").device
                    }
                }
                for await found in group {
                    if let found {
                        upsertDevice(found, preserveSaved: true)
                    }
                }
            }
        }

        persistState()
        let foundCount = devices.filter(\.isOnline).count
        if foundCount > 0 {
            lastScanHint = "本机 \(localIPv4) · 发现 \(foundCount) 台在线设备"
        } else if !openIPs.isEmpty {
            lastScanHint = "发现端口开放主机 \(openIPs.joined(separator: ", "))，但握手失败，请手动点该 IP 查看诊断"
        } else {
            lastScanHint = "本机 \(localIPv4) · 未扫到 53317 在线设备（确认对方已打开 LocalSend）"
        }
    }

    /// 手动输入 IP（支持 192.168.3.6 或 192.168.3.6:53317）探测并收藏
    func addManualDevice(address: String, defaultPort: Int = 53317) async throws -> LocalSendDevice {
        localIPv4 = Self.currentWiFiIPv4() ?? ""
        let trimmed = address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "。", with: ".")
        guard !trimmed.isEmpty else { throw LocalSendError.invalidAddress }

        let ip: String
        let port: Int
        if let colon = trimmed.lastIndex(of: ":") {
            ip = String(trimmed[..<colon])
            port = Int(trimmed[trimmed.index(after: colon)...]) ?? defaultPort
        } else {
            ip = trimmed
            port = defaultPort
        }

        guard ip.split(separator: ".").count == 4 else {
            throw LocalSendError.invalidAddress
        }

        let outcome = await probeHost(ip: ip, port: port, preferredProtocol: "https")
        guard var probed = outcome.device else {
            let ipInfo = localIPv4.isEmpty ? "无Wi-Fi IP" : "本机 \(localIPv4)"
            throw LocalSendError.unreachable("\(ip):\(port)", "\(ipInfo) | \(outcome.detail)")
        }

        probed.isSaved = true
        upsertDevice(probed, preserveSaved: true)
        selectedDeviceIDs.insert(probed.id)
        persistState()
        return probed
    }

    /// 直接跳过探测强制保存 IP
    func forceAddDevice(address: String, protocolName: String = "https", defaultPort: Int = 53317) throws {
        let trimmed = address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "。", with: ".")
        guard !trimmed.isEmpty else { throw LocalSendError.invalidAddress }

        let ip: String
        let port: Int
        if let colon = trimmed.lastIndex(of: ":") {
            ip = String(trimmed[..<colon])
            port = Int(trimmed[trimmed.index(after: colon)...]) ?? defaultPort
        } else {
            ip = trimmed
            port = defaultPort
        }

        guard ip.split(separator: ".").count == 4 else {
            throw LocalSendError.invalidAddress
        }

        let device = LocalSendDevice(
            ip: ip,
            port: port,
            alias: ip,
            deviceModel: "手动添加",
            deviceType: "mobile",
            protocolName: protocolName,
            fingerprint: "\(ip):\(port)",
            isOnline: false,
            isSaved: true
        )
        upsertDevice(device, preserveSaved: true)
        selectedDeviceIDs.insert(device.id)
        persistState()
    }

    /// 统一发送入口：支持内存 Data（实况）与临时文件流式上传（静态原图 / 大视频），并同步拍摄时间戳
    func sendPayload(_ payload: ExportedMediaPayload, to device: LocalSendDevice) async throws {
        let fileSize: Int
        switch payload.content {
        case .memory(let data):
            fileSize = data.count
        case .temporaryFile(let url):
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        }

        let fileId = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).description
        let sender = makeSenderInfo(protocolName: device.protocolName)

        var timestamps: LocalSendFileTimestamps?
        if let date = payload.creationDate {
            let iso = Self.iso8601String(from: date)
            timestamps = LocalSendFileTimestamps(modified: iso, accessed: iso)
        }

        let metadata = LocalSendFileMetadata(
            id: fileId,
            fileName: payload.fileName,
            size: fileSize,
            fileType: payload.mimeType,
            metadata: timestamps
        )
        let preparePayload = LocalSendPrepareRequest(info: sender, files: [fileId: metadata])
        let prepareBody = try JSONEncoder().encode(preparePayload)

        var prepareURLString = "\(device.protocolName)://\(device.ip):\(device.port)/api/localsend/v2/prepare-upload"
        let trimmedPin = pinCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPin.isEmpty,
           let encodedPin = trimmedPin.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            prepareURLString += "?pin=\(encodedPin)"
        }

        guard let prepareURL = URL(string: prepareURLString) else {
            throw LocalSendError.invalidAddress
        }

        var prepareReq = URLRequest(url: prepareURL)
        prepareReq.httpMethod = "POST"
        prepareReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        prepareReq.setValue("close", forHTTPHeaderField: "Connection")
        prepareReq.httpBody = prepareBody

        var prepareResponseData: Data?
        var prepareHTTPStatus = 0
        for attempt in 0..<3 {
            let (respData, resp) = try await uploadSession.data(for: prepareReq)
            guard let http = resp as? HTTPURLResponse else {
                throw LocalSendError.unreachable("\(device.ip):\(device.port)", "无有效 HTTP 响应")
            }
            prepareHTTPStatus = http.statusCode
            prepareResponseData = respData
            if http.statusCode == 409 && attempt < 2 {
                try await Task.sleep(nanoseconds: 600_000_000)
                continue
            }
            break
        }

        switch prepareHTTPStatus {
        case 200:
            break
        case 204:
            return
        case 401:
            throw LocalSendError.pinRequired(device.alias)
        case 403:
            throw LocalSendError.rejected(device.alias)
        case 409:
            throw LocalSendError.busy(device.alias)
        default:
            throw LocalSendError.badResponse(device.alias, prepareHTTPStatus)
        }

        guard let respData = prepareResponseData,
              let prepared = try? JSONDecoder().decode(LocalSendPrepareResponse.self, from: respData),
              let token = prepared.files[fileId] else {
            throw LocalSendError.badResponse(device.alias, prepareHTTPStatus)
        }

        var components = URLComponents()
        components.scheme = device.protocolName
        components.host = device.ip
        components.port = device.port
        components.path = "/api/localsend/v2/upload"
        components.queryItems = [
            URLQueryItem(name: "sessionId", value: prepared.sessionId),
            URLQueryItem(name: "fileId", value: fileId),
            URLQueryItem(name: "token", value: token)
        ]

        guard let uploadURL = components.url else {
            throw LocalSendError.invalidAddress
        }

        var uploadReq = URLRequest(url: uploadURL)
        uploadReq.httpMethod = "POST"
        uploadReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        uploadReq.setValue("\(fileSize)", forHTTPHeaderField: "Content-Length")
        uploadReq.setValue("close", forHTTPHeaderField: "Connection")

        let uploadResp: URLResponse
        switch payload.content {
        case .memory(let data):
            (_, uploadResp) = try await uploadSession.upload(for: uploadReq, from: data)
        case .temporaryFile(let fileURL):
            (_, uploadResp) = try await uploadSession.upload(for: uploadReq, fromFile: fileURL)
        }

        guard let http = uploadResp as? HTTPURLResponse else {
            throw LocalSendError.unreachable("\(device.ip):\(device.port)", "上传无有效响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw LocalSendError.badResponse(device.alias, http.statusCode)
        }
    }

    private static func iso8601String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// 兼容保留单文件内存发送方法
    func sendFile(data: Data, fileName: String, to device: LocalSendDevice) async throws {
        let payload = ExportedMediaPayload(
            content: .memory(data),
            fileName: fileName,
            mimeType: "image/jpeg",
            creationDate: nil
        )
        try await sendPayload(payload, to: device)
    }

    // MARK: - Private helpers

    private func makeSenderInfo(protocolName: String) -> LocalSendSenderInfo {
        LocalSendSenderInfo(
            alias: "MoLive (\(UIDevice.current.name))",
            version: "2.0",
            deviceModel: UIDevice.current.model,
            deviceType: "mobile",
            fingerprint: clientFingerprint,
            port: 53317,
            protocol: protocolName,
            download: false
        )
    }

    nonisolated private static func checkPortOpen(
        ip: String,
        port: UInt16,
        timeoutSeconds: Double
    ) async -> (open: Bool, localNetworkDenied: Bool) {
        await withCheckedContinuation { continuation in
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                continuation.resume(returning: (false, false))
                return
            }
            let params = NWParameters.tcp
            params.prohibitedInterfaceTypes = [.cellular]
            let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)
            let queue = DispatchQueue(label: "molive.tcp.\(ip)")
            let lock = NSLock()
            var finished = false

            func finish(_ open: Bool, _ denied: Bool = false) {
                lock.lock()
                let shouldResume = !finished
                finished = true
                lock.unlock()
                guard shouldResume else { return }
                conn.stateUpdateHandler = nil
                conn.cancel()
                continuation.resume(returning: (open, denied))
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true, false)
                case .failed:
                    finish(false, false)
                case .waiting(let err):
                    if conn.currentPath?.unsatisfiedReason == .localNetworkDenied
                        || (err as NSError).code == 50 {
                        finish(false, true)
                    }
                default:
                    break
                }
            }

            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(false, false)
            }
        }
    }

    nonisolated private func probeHost(ip: String, port: Int, preferredProtocol: String) async -> ProbeOutcome {
        let schemes = preferredProtocol == "http" ? ["http", "https"] : ["https", "http"]
        var errors: [String] = []

        for scheme in schemes {
            if let infoURL = URL(string: "\(scheme)://\(ip):\(port)/api/localsend/v2/info") {
                var getReq = URLRequest(url: infoURL)
                getReq.httpMethod = "GET"
                getReq.setValue("close", forHTTPHeaderField: "Connection")
                do {
                    let (data, resp) = try await probeSession.data(for: getReq)
                    if let http = resp as? HTTPURLResponse {
                        if (200...299).contains(http.statusCode),
                           let info = try? JSONDecoder().decode(LocalSendRegisterResponse.self, from: data) {
                            let device = LocalSendDevice(
                                ip: ip,
                                port: info.port ?? port,
                                alias: info.alias ?? ip,
                                deviceModel: info.deviceModel ?? "LocalSend",
                                deviceType: info.deviceType ?? "mobile",
                                protocolName: scheme,
                                fingerprint: info.fingerprint ?? "\(ip):\(port)",
                                isOnline: true,
                                isSaved: false
                            )
                            return ProbeOutcome(device: device, detail: "OK")
                        }
                        errors.append("\(scheme.uppercased()) info HTTP \(http.statusCode)")
                    }
                } catch {
                    let nsErr = error as NSError
                    errors.append("\(scheme.uppercased()) info 错(\(nsErr.code)): \(nsErr.localizedDescription)")
                }
            }

            if let regURL = URL(string: "\(scheme)://\(ip):\(port)/api/localsend/v2/register") {
                let sender = await MainActor.run { self.makeSenderInfo(protocolName: scheme) }
                var postReq = URLRequest(url: regURL)
                postReq.httpMethod = "POST"
                postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                postReq.setValue("close", forHTTPHeaderField: "Connection")
                postReq.httpBody = try? JSONEncoder().encode(sender)
                do {
                    let (data, resp) = try await probeSession.data(for: postReq)
                    if let http = resp as? HTTPURLResponse {
                        if (200...299).contains(http.statusCode),
                           let info = try? JSONDecoder().decode(LocalSendRegisterResponse.self, from: data) {
                            let device = LocalSendDevice(
                                ip: ip,
                                port: info.port ?? port,
                                alias: info.alias ?? ip,
                                deviceModel: info.deviceModel ?? "LocalSend",
                                deviceType: info.deviceType ?? "mobile",
                                protocolName: scheme,
                                fingerprint: info.fingerprint ?? "\(ip):\(port)",
                                isOnline: true,
                                isSaved: false
                            )
                            return ProbeOutcome(device: device, detail: "OK")
                        }
                        errors.append("\(scheme.uppercased()) register HTTP \(http.statusCode)")
                    }
                } catch {
                    let nsErr = error as NSError
                    errors.append("\(scheme.uppercased()) register 错(\(nsErr.code)): \(nsErr.localizedDescription)")
                }
            }
        }

        return ProbeOutcome(device: nil, detail: errors.joined(separator: " ; "))
    }

    private func upsertDevice(_ incoming: LocalSendDevice, preserveSaved: Bool) {
        if let idx = devices.firstIndex(where: { $0.id == incoming.id }) {
            let wasSaved = devices[idx].isSaved
            var updated = incoming
            updated.isSaved = preserveSaved ? (wasSaved || incoming.isSaved) : incoming.isSaved
            devices[idx] = updated
        } else {
            devices.append(incoming)
        }
        devices.sort { lhs, rhs in
            if lhs.isOnline != rhs.isOnline { return lhs.isOnline && !rhs.isOnline }
            if lhs.isSaved != rhs.isSaved { return lhs.isSaved && !rhs.isSaved }
            return lhs.alias.localizedStandardCompare(rhs.alias) == .orderedAscending
        }
    }

    private func markSaved(deviceID: String) {
        if let idx = devices.firstIndex(where: { $0.id == deviceID }) {
            devices[idx].isSaved = true
        }
    }

    private func loadPersistedState() {
        if let data = UserDefaults.standard.data(forKey: Keys.savedDevices),
           let decoded = try? JSONDecoder().decode([LocalSendDevice].self, from: data) {
            devices = decoded.map { dev in
                var copy = dev
                copy.isOnline = false
                copy.isSaved = true
                return copy
            }
        }
        if let ids = UserDefaults.standard.array(forKey: Keys.selectedIDs) as? [String] {
            selectedDeviceIDs = Set(ids)
        }
    }

    private func persistState() {
        let toSave = devices.filter { $0.isSaved || selectedDeviceIDs.contains($0.id) }
        if let encoded = try? JSONEncoder().encode(toSave) {
            UserDefaults.standard.set(encoded, forKey: Keys.savedDevices)
        }
        UserDefaults.standard.set(Array(selectedDeviceIDs), forKey: Keys.selectedIDs)
    }

    private static func currentWiFiIPv4() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            guard addrFamily == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            guard name == "en0"
                    || (address == nil && name != "lo0" && !name.hasPrefix("pdp_ip") && !name.hasPrefix("utun")) else {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                interface.ifa_addr,
                socklen_t(interface.ifa_addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 {
                let ip = String(cString: hostname)
                if name == "en0" {
                    return ip
                }
                address = ip
            }
        }
        return address
    }
}
