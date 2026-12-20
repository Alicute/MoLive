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
    case unreachable(String)
    case pinRequired(String)
    case rejected(String)
    case busy(String)
    case badResponse(String, Int)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "无效的设备 IP 或端口"
        case .unreachable(let host):
            return "无法连接到 \(host)（请确认对方已打开 LocalSend 且在同一 Wi-Fi）"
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

private final class LocalSendTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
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

@MainActor
final class LocalSendManager: ObservableObject {
    static let shared = LocalSendManager()

    @Published var devices: [LocalSendDevice] = []
    @Published var selectedDeviceIDs: Set<String> = []
    @Published var isScanning: Bool = false
    @Published var scanProgress: Double = 0
    @Published var lastScanHint: String = ""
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
    nonisolated private let probeSession: URLSession
    nonisolated private let uploadSession: URLSession
    private let clientFingerprint: String

    private init() {
        let delegate = LocalSendTrustDelegate()
        self.trustDelegate = delegate

        let probeConfig = URLSessionConfiguration.ephemeral
        probeConfig.timeoutIntervalForRequest = 1.2
        probeConfig.timeoutIntervalForResource = 1.8
        probeConfig.waitsForConnectivity = false
        probeConfig.httpMaximumConnectionsPerHost = 2
        self.probeSession = URLSession(configuration: probeConfig, delegate: delegate, delegateQueue: nil)

        let uploadConfig = URLSessionConfiguration.ephemeral
        uploadConfig.timeoutIntervalForRequest = 60
        uploadConfig.timeoutIntervalForResource = 180
        uploadConfig.waitsForConnectivity = false
        self.uploadSession = URLSession(configuration: uploadConfig, delegate: delegate, delegateQueue: nil)

        if let existing = UserDefaults.standard.string(forKey: Keys.fingerprint) {
            clientFingerprint = existing
        } else {
            let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            UserDefaults.standard.set(generated, forKey: Keys.fingerprint)
            clientFingerprint = generated
        }
        pinCode = UserDefaults.standard.string(forKey: Keys.pinCode) ?? ""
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

    /// 优先快速探活已保存的常用设备（如你的小米手机、Windows 电脑）
    func refreshSavedDevices() async {
        let saved = devices.filter { $0.isSaved }
        guard !saved.isEmpty else { return }

        await withTaskGroup(of: (String, LocalSendDevice?).self) { group in
            for dev in saved {
                group.addTask { [weak self] in
                    guard let self else { return (dev.id, nil) }
                    let probed = await self.probeHost(ip: dev.ip, port: dev.port, preferredProtocol: dev.protocolName)
                    return (dev.id, probed)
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

    /// 无需 Apple Multicast 特殊权限：直接并发探测当前 Wi-Fi 子网的 53317 端口（约 2~3 秒完成）
    func scanLAN(port: Int = 53317) async {
        guard !isScanning else { return }
        isScanning = true
        scanProgress = 0
        lastScanHint = "正在扫描局域网 LocalSend 设备..."

        defer {
            isScanning = false
            scanProgress = 1
        }

        // 先将旧在线状态置灰，等扫描结果刷新
        for idx in devices.indices {
            devices[idx].isOnline = false
        }

        // 先探活已保存设备
        await refreshSavedDevices()

        guard let localIP = Self.currentWiFiIPv4() else {
            lastScanHint = "未检测到 Wi-Fi IP，请确认已连接局域网或手动添加 IP"
            return
        }

        let parts = localIP.split(separator: ".")
        guard parts.count == 4 else {
            lastScanHint = "本机 IP 异常 (\(localIP))，请手动添加设备 IP"
            return
        }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
        let myLastOctet = Int(parts[3]) ?? -1
        let candidates = (1...254).filter { $0 != myLastOctet }.map { "\(prefix).\($0)" }

        let total = candidates.count
        var completed = 0
        var foundCount = devices.filter(\.isOnline).count
        let maxConcurrency = 48

        await withTaskGroup(of: LocalSendDevice?.self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrency, candidates.count) {
                let ip = candidates[nextIndex]
                nextIndex += 1
                group.addTask { [weak self] in
                    await self?.probeHost(ip: ip, port: port, preferredProtocol: "https")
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
                        await self?.probeHost(ip: ip, port: port, preferredProtocol: "https")
                    }
                }
            }
        }

        persistState()
        if foundCount > 0 {
            lastScanHint = "发现 \(foundCount) 台在线设备（网段 \(prefix).x）"
        } else {
            lastScanHint = "未扫到在线设备（\(prefix).x），请确认对方已打开 LocalSend 或手动添加 IP"
        }
    }

    /// 手动输入 IP（如 192.168.1.100 或 192.168.1.100:53317）探测并收藏
    func addManualDevice(address: String, defaultPort: Int = 53317) async throws -> LocalSendDevice {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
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

        guard var probed = await probeHost(ip: ip, port: port, preferredProtocol: "https") else {
            throw LocalSendError.unreachable("\(ip):\(port)")
        }

        probed.isSaved = true
        upsertDevice(probed, preserveSaved: true)
        selectedDeviceIDs.insert(probed.id)
        persistState()
        return probed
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

        // 若对方刚好处于上一张收尾的 409 busy 状态，短暂退避重试最多 2 次
        var prepareResponseData: Data?
        var prepareHTTPStatus = 0
        for attempt in 0..<3 {
            let (respData, resp) = try await uploadSession.data(for: prepareReq)
            guard let http = resp as? HTTPURLResponse else {
                throw LocalSendError.unreachable("\(device.ip):\(device.port)")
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
            // LocalSend v2 协议约定：204 表示对方无需传输（已跳过）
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
            throw LocalSendError.unreachable("\(device.ip):\(device.port)")
        }
        guard (200...299).contains(http.statusCode) else {
            throw LocalSendError.badResponse(device.alias, http.statusCode)
        }
    }

    // MARK: - Private helpers

    private func makeSenderInfo(protocolName: String) -> LocalSendSenderInfo {
        LocalSendSenderInfo(
            alias: "MoLive (\(UIDevice.current.name))",
            version: "2.1",
            deviceModel: UIDevice.current.model,
            deviceType: "mobile",
            fingerprint: clientFingerprint,
            port: 53317,
            protocol: protocolName,
            download: false
        )
    }

    nonisolated private func probeHost(ip: String, port: Int, preferredProtocol: String) async -> LocalSendDevice? {
        let schemes = preferredProtocol == "http" ? ["http", "https"] : ["https", "http"]
        let sender = await MainActor.run { self.makeSenderInfo(protocolName: preferredProtocol) }
        let body = try? JSONEncoder().encode(sender)

        for scheme in schemes {
            guard let url = URL(string: "\(scheme)://\(ip):\(port)/api/localsend/v2/register") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body

            do {
                let (data, resp) = try await probeSession.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    continue
                }
                if let info = try? JSONDecoder().decode(LocalSendRegisterResponse.self, from: data) {
                    return LocalSendDevice(
                        ip: ip,
                        port: info.port ?? port,
                        alias: info.alias ?? ip,
                        deviceModel: info.deviceModel ?? "LocalSend",
                        deviceType: info.deviceType ?? "desktop",
                        protocolName: info.protocol ?? scheme,
                        fingerprint: info.fingerprint ?? "\(ip):\(port)",
                        isOnline: true,
                        isSaved: false
                    )
                }
            } catch {
                // HTTPS 连不上时自动尝试 HTTP
                continue
            }
        }
        return nil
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
            // iPhone Wi-Fi 通常为 en0；若为热点/有线适配器兜底其他非 lo0 接口
            guard name == "en0" || (address == nil && name != "lo0" && !name.hasPrefix("pdp_ip")) else { continue }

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
