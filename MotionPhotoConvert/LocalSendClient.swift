import Foundation
import SwiftUI
import UIKit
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
            return "无效的设备 IP 或端口（示例：192.168.1.100）"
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

/// 同时实现 Session 级与 Task 级证书代理，确保 async/await 下 100% 放行局域网 LocalSend 自签名证书
private final class LocalSendTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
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
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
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

private struct LocalSendFileMetadata: Codable {
    let id: String
    let fileName: String
    let size: Int
    let fileType: String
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
        static let fingerprint = "molive.localsend.fingerprint"
        static let pinCode = "molive.localsend.pinCode"
    }

    private let trustDelegate: LocalSendTrustDelegate
    nonisolated private let scanSession: URLSession
    nonisolated private let manualSession: URLSession
    nonisolated private let uploadSession: URLSession
    private let clientFingerprint: String

    private init() {
        let delegate = LocalSendTrustDelegate()
        self.trustDelegate = delegate

        // 显式清空 connectionProxyDictionary，避免 iPhone 系统代理/VPN 劫持局域网 192.168.x.x 请求
        let scanConfig = URLSessionConfiguration.ephemeral
        scanConfig.timeoutIntervalForRequest = 2.0
        scanConfig.timeoutIntervalForResource = 2.5
        scanConfig.waitsForConnectivity = false
        scanConfig.connectionProxyDictionary = [:]
        scanConfig.httpMaximumConnectionsPerHost = 2
        self.scanSession = URLSession(configuration: scanConfig, delegate: delegate, delegateQueue: nil)

        let manualConfig = URLSessionConfiguration.ephemeral
        manualConfig.timeoutIntervalForRequest = 5.0
        manualConfig.timeoutIntervalForResource = 7.0
        manualConfig.waitsForConnectivity = false
        manualConfig.connectionProxyDictionary = [:]
        self.manualSession = URLSession(configuration: manualConfig, delegate: delegate, delegateQueue: nil)

        let uploadConfig = URLSessionConfiguration.ephemeral
        uploadConfig.timeoutIntervalForRequest = 60
        uploadConfig.timeoutIntervalForResource = 180
        uploadConfig.waitsForConnectivity = false
        uploadConfig.connectionProxyDictionary = [:]
        self.uploadSession = URLSession(configuration: uploadConfig, delegate: delegate, delegateQueue: nil)

        if let existing = UserDefaults.standard.string(forKey: Keys.fingerprint) {
            clientFingerprint = existing
        } else {
            let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            UserDefaults.standard.set(generated, forKey: Keys.fingerprint)
            clientFingerprint = generated
        }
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
                    let outcome = await self.probeHost(
                        ip: dev.ip,
                        port: dev.port,
                        preferredProtocol: dev.protocolName,
                        useManualTimeout: true
                    )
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

    /// 并发探测当前 Wi-Fi 子网的 53317 端口
    func scanLAN(port: Int = 53317) async {
        guard !isScanning else { return }
        isScanning = true
        scanProgress = 0
        localIPv4 = Self.currentWiFiIPv4() ?? ""
        lastScanHint = localIPv4.isEmpty
            ? "正在扫描局域网..."
            : "本机 Wi-Fi: \(localIPv4)，正在扫描局域网 LocalSend..."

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
        var foundCount = devices.filter(\.isOnline).count
        let maxConcurrency = 40

        await withTaskGroup(of: LocalSendDevice?.self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrency, candidates.count) {
                let ip = candidates[nextIndex]
                nextIndex += 1
                group.addTask { [weak self] in
                    await self?.probeHost(ip: ip, port: port, preferredProtocol: "https", useManualTimeout: false).device
                }
            }

            for await result in group {
                completed += 1
                if completed % 8 == 0 || completed == total {
                    scanProgress = Double(completed) / Double(total)
                }
                if let found = result {
                    upsertDevice(found, preserveSaved: true)
                    foundCount = devices.filter(\.isOnline).count
                }
                if nextIndex < candidates.count {
                    let ip = candidates[nextIndex]
                    nextIndex += 1
                    group.addTask { [weak self] in
                        await self?.probeHost(ip: ip, port: port, preferredProtocol: "https", useManualTimeout: false).device
                    }
                }
            }
        }

        persistState()
        if foundCount > 0 {
            lastScanHint = "本机 \(localIPv4) · 发现 \(foundCount) 台在线设备"
        } else {
            lastScanHint = "本机 \(localIPv4) · 未扫到设备（请检查系统设置→MoLive→本地网络是否已开，或下方手动输入小米 IP 查看详细诊断）"
        }
    }

    /// 手动输入 IP（支持 192.168.1.100 或 192.168.1.100:53317）探测并收藏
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

        let outcome = await probeHost(ip: ip, port: port, preferredProtocol: "https", useManualTimeout: true)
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

    /// 直接跳过探测强制保存 IP（适合特殊环境下手动指定 HTTPS/HTTP 地址）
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

    /// 将单张已转换好的小米实况 Data 直接推送给指定 LocalSend 设备（0 落盘）
    func sendFile(data: Data, fileName: String, to device: LocalSendDevice) async throws {
        let fileId = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).description
        let sender = makeSenderInfo(protocolName: device.protocolName)
        let metadata = LocalSendFileMetadata(
            id: fileId,
            fileName: fileName,
            size: data.count,
            fileType: "image/jpeg"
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
        uploadReq.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")

        let (_, uploadResp) = try await uploadSession.upload(for: uploadReq, from: data)
        guard let http = uploadResp as? HTTPURLResponse else {
            throw LocalSendError.unreachable("\(device.ip):\(device.port)", "上传无有效响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw LocalSendError.badResponse(device.alias, http.statusCode)
        }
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

    /// 先 GET /api/localsend/v2/info（最纯粹零参数兼容全版本），再兜底 POST /api/localsend/v2/register
    nonisolated private func probeHost(
        ip: String,
        port: Int,
        preferredProtocol: String,
        useManualTimeout: Bool
    ) async -> ProbeOutcome {
        let session = useManualTimeout ? manualSession : scanSession
        let schemes = preferredProtocol == "http" ? ["http", "https"] : ["https", "http"]
        var errors: [String] = []

        for scheme in schemes {
            // 1) GET /api/localsend/v2/info
            if let infoURL = URL(string: "\(scheme)://\(ip):\(port)/api/localsend/v2/info") {
                var getReq = URLRequest(url: infoURL)
                getReq.httpMethod = "GET"
                do {
                    let (data, resp) = try await session.data(for: getReq)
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

            // 2) POST /api/localsend/v2/register
            if let regURL = URL(string: "\(scheme)://\(ip):\(port)/api/localsend/v2/register") {
                let sender = await MainActor.run { self.makeSenderInfo(protocolName: scheme) }
                var postReq = URLRequest(url: regURL)
                postReq.httpMethod = "POST"
                postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                postReq.httpBody = try? JSONEncoder().encode(sender)
                do {
                    let (data, resp) = try await session.data(for: postReq)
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
            // 严格优先 en0（Wi-Fi），排除 lo0 / utun(VPN) / pdp_ip(蜂窝)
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
