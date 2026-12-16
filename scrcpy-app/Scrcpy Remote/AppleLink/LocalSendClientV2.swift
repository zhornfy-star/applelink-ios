import Foundation
import Network
import UIKit
import UniformTypeIdentifiers

struct LocalSendDeviceDTO: Codable, Hashable {
    let alias: String
    let version: String
    let deviceModel: String
    let deviceType: String
    let fingerprint: String
    let port: Int
    let protocolName: String
    let download: Bool
    let announce: Bool?

    enum CodingKeys: String, CodingKey {
        case alias, version, deviceModel, deviceType, fingerprint, port, download, announce
        case protocolName = "protocol"
    }

    init(
        alias: String,
        version: String = "2.1",
        deviceModel: String,
        deviceType: String = "mobile",
        fingerprint: String,
        port: Int = 53317,
        protocolName: String = "https",
        download: Bool = false,
        announce: Bool? = true
    ) {
        self.alias = alias
        self.version = version
        self.deviceModel = deviceModel
        self.deviceType = deviceType
        self.fingerprint = fingerprint
        self.port = port
        self.protocolName = protocolName
        self.download = download
        self.announce = announce
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.alias = try c.decode(String.self, forKey: .alias)
        self.version = (try? c.decode(String.self, forKey: .version)) ?? "2.1"
        self.deviceModel = (try? c.decode(String.self, forKey: .deviceModel)) ?? "Unknown"
        self.deviceType = (try? c.decode(String.self, forKey: .deviceType)) ?? "mobile"
        self.fingerprint = try c.decode(String.self, forKey: .fingerprint)
        self.port = (try? c.decode(Int.self, forKey: .port)) ?? 53317
        self.protocolName = (try? c.decode(String.self, forKey: .protocolName)) ?? "https"
        self.download = (try? c.decode(Bool.self, forKey: .download)) ?? false
        self.announce = try? c.decode(Bool.self, forKey: .announce)
    }
}

struct LocalSendPeerItem: Identifiable, Hashable {
    var id: String { device.fingerprint }
    let device: LocalSendDeviceDTO
    let ip: String
    let lastSeen: Date
}

struct StagedTransferFile: Identifiable, Hashable {
    var id: String { url.absoluteString }
    let url: URL
    let fileName: String
    let sizeBytes: Int64
    let mimeType: String
}

private struct PrepareUploadRequest: Codable {
    let info: LocalSendDeviceDTO
    let files: [String: LocalSendFileDTO]
}

private struct LocalSendFileDTO: Codable {
    let id: String
    let fileName: String
    let size: Int64
    let fileType: String
}

private struct PrepareUploadResponse: Codable {
    let sessionId: String
    let files: [String: String]
}

private struct ClipboardPushPayload: Codable {
    let sender: String
    let text: String
    let timestamp: Int64
}

final class LocalSendClientV2: NSObject, ObservableObject, URLSessionDelegate {
    static let shared = LocalSendClientV2()

    static let multicastIP = "224.0.0.167"
    static let defaultPort: UInt16 = 53317

    @Published var peers: [LocalSendPeerItem] = []
    @Published var stagedFiles: [StagedTransferFile] = []
    @Published var statusText: String = "LocalSend v2.1 就绪"
    @Published var isSending: Bool = false

    private let queue = DispatchQueue(label: "com.applelink.ios.localsend")
    private var multicastGroup: NWConnectionGroup?
    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    let selfDevice: LocalSendDeviceDTO = {
        let fpKey = "applelink_localsend_fp"
        let fp = UserDefaults.standard.string(forKey: fpKey) ?? {
            let v = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            UserDefaults.standard.set(v, forKey: fpKey)
            return v
        }()
        return LocalSendDeviceDTO(
            alias: "AppleLink (\(UIDevice.current.name))",
            version: "2.1",
            deviceModel: UIDevice.current.model,
            deviceType: UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "mobile",
            fingerprint: fp,
            port: Int(defaultPort),
            protocolName: "http",
            download: false,
            announce: true
        )
    }()

    func startDiscovery() {
        stopDiscovery()
        guard let groupDesc = try? NWMulticastGroup(for: [
            .hostPort(host: NWEndpoint.Host(Self.multicastIP), port: NWEndpoint.Port(rawValue: Self.defaultPort)!)
        ]) else { return }

        let group = NWConnectionGroup(with: groupDesc, using: .udp)
        group.setReceiveHandler(maximumMessageSize: 8192, rejectOversizedMessages: true) { [weak self] message, content, _ in
            guard let self = self, let data = content,
                  let dev = try? JSONDecoder().decode(LocalSendDeviceDTO.self, from: data),
                  dev.fingerprint != self.selfDevice.fingerprint else { return }
            var ip = ""
            if case let .hostPort(host, _) = message.remoteEndpoint {
                let raw = "\(host)"
                ip = raw.components(separatedBy: "%").first ?? raw
            }
            guard !ip.isEmpty, ip != "127.0.0.1", ip != "::1" else { return }
            DispatchQueue.main.async {
                self.upsertPeer(device: dev, ip: ip)
            }
        }
        group.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.announce()
            }
        }
        group.start(queue: queue)
        multicastGroup = group
    }

    func stopDiscovery() {
        multicastGroup?.cancel()
        multicastGroup = nil
    }

    func announce() {
        guard let group = multicastGroup,
              let data = try? JSONEncoder().encode(selfDevice) else { return }
        group.send(content: data) { _ in }
    }

    func stageFiles(urls: [URL]) {
        for url in urls {
            if stagedFiles.contains(where: { $0.url == url }) { continue }
            let accessed = url.startAccessingSecurityScopedResource()
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
            let size = Int64(vals?.fileSize ?? 0)
            let mime = vals?.contentType?.preferredMIMEType ?? "application/octet-stream"
            if accessed { url.stopAccessingSecurityScopedResource() }
            stagedFiles.append(
                StagedTransferFile(
                    url: url,
                    fileName: url.lastPathComponent,
                    sizeBytes: max(0, size),
                    mimeType: mime
                )
            )
        }
    }

    func removeStagedFile(_ item: StagedTransferFile) {
        stagedFiles.removeAll { $0.id == item.id }
    }

    func clearStagedFiles() {
        stagedFiles.removeAll()
    }

    func probeAndRegisterIp(_ rawIp: String, port: Int = 53317) {
        let ip = rawIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return }
        DispatchQueue.main.async { self.statusText = "正在探测 \(ip):\(port)..." }

        func tryProto(_ protos: [String]) {
            guard let proto = protos.first else {
                DispatchQueue.main.async { self.statusText = "未能连接 \(ip):\(port)" }
                return
            }
            guard let url = URL(string: "\(proto)://\(ip):\(port)/api/localsend/v2/register") else {
                tryProto(Array(protos.dropFirst()))
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 4
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONEncoder().encode(selfDevice)

            urlSession.dataTask(with: req) { [weak self] data, resp, err in
                guard let self = self else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if err == nil, (200..<300).contains(code), let data = data,
                   let parsed = try? JSONDecoder().decode(LocalSendDeviceDTO.self, from: data),
                   parsed.fingerprint != self.selfDevice.fingerprint {
                    let fixed = LocalSendDeviceDTO(
                        alias: parsed.alias,
                        version: parsed.version,
                        deviceModel: parsed.deviceModel,
                        deviceType: parsed.deviceType,
                        fingerprint: parsed.fingerprint,
                        port: port,
                        protocolName: proto,
                        download: parsed.download,
                        announce: false
                    )
                    DispatchQueue.main.async {
                        self.upsertPeer(device: fixed, ip: ip)
                        self.statusText = "已发现 \(fixed.alias) (\(ip))"
                    }
                } else {
                    tryProto(Array(protos.dropFirst()))
                }
            }.resume()
        }

        tryProto(["https", "http"])
    }

    func sendStagedFiles(to peer: LocalSendPeerItem) {
        let items = stagedFiles
        guard !items.isEmpty else { return }
        stagedFiles.removeAll()
        sendFiles(urls: items.map(\.url), to: peer)
    }

    func sendFile(url fileURL: URL, to peer: LocalSendPeerItem) {
        sendFiles(urls: [fileURL], to: peer)
    }

    func sendFiles(urls: [URL], to peer: LocalSendPeerItem) {
        guard !urls.isEmpty else { return }
        DispatchQueue.main.async {
            self.isSending = true
            self.statusText = "正在向 \(peer.device.alias) 发起传输请求..."
        }

        queue.async { [weak self] in
            guard let self = self else { return }
            var loaded: [(dto: LocalSendFileDTO, data: Data)] = []
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else { continue }
                let vals = try? url.resourceValues(forKeys: [.contentTypeKey])
                let mime = vals?.contentType?.preferredMIMEType ?? "application/octet-stream"
                let dto = LocalSendFileDTO(
                    id: UUID().uuidString,
                    fileName: url.lastPathComponent,
                    size: Int64(data.count),
                    fileType: mime
                )
                loaded.append((dto, data))
            }

            guard !loaded.isEmpty else {
                DispatchQueue.main.async {
                    self.isSending = false
                    self.statusText = "无法读取所选文件"
                }
                return
            }

            var filesDict: [String: LocalSendFileDTO] = [:]
            for item in loaded { filesDict[item.dto.id] = item.dto }
            let primaryProto = peer.device.protocolName == "http" ? "http" : "https"
            let fallbackProto = primaryProto == "https" ? "http" : "https"

            self.performPrepareAndUpload(
                protos: [primaryProto, fallbackProto],
                peer: peer,
                filesDict: filesDict,
                loaded: loaded
            )
        }
    }

    private func performPrepareAndUpload(
        protos: [String],
        peer: LocalSendPeerItem,
        filesDict: [String: LocalSendFileDTO],
        loaded: [(dto: LocalSendFileDTO, data: Data)]
    ) {
        guard let proto = protos.first else {
            DispatchQueue.main.async {
                self.isSending = false
                self.statusText = "发送失败：无法连接 \(peer.device.alias)"
            }
            return
        }
        let base = "\(proto)://\(peer.ip):\(peer.device.port)"
        guard let prepURL = URL(string: "\(base)/api/localsend/v2/prepare-upload") else {
            performPrepareAndUpload(protos: Array(protos.dropFirst()), peer: peer, filesDict: filesDict, loaded: loaded)
            return
        }

        var prepReq = URLRequest(url: prepURL)
        prepReq.httpMethod = "POST"
        prepReq.timeoutInterval = 90
        prepReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        prepReq.httpBody = try? JSONEncoder().encode(PrepareUploadRequest(info: selfDevice, files: filesDict))

        urlSession.dataTask(with: prepReq) { [weak self] data, resp, err in
            guard let self = self else { return }
            if err != nil {
                self.performPrepareAndUpload(protos: Array(protos.dropFirst()), peer: peer, filesDict: filesDict, loaded: loaded)
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code),
                  let data = data,
                  let prep = try? JSONDecoder().decode(PrepareUploadResponse.self, from: data) else {
                DispatchQueue.main.async {
                    self.isSending = false
                    self.statusText = "对方拒绝或繁忙（HTTP \(code)）"
                }
                return
            }

            self.uploadSequential(index: 0, sentCount: 0, base: base, sessionId: prep.sessionId, tokens: prep.files, loaded: loaded, peer: peer)
        }.resume()
    }

    private func uploadSequential(
        index: Int,
        sentCount: Int,
        base: String,
        sessionId: String,
        tokens: [String: String],
        loaded: [(dto: LocalSendFileDTO, data: Data)],
        peer: LocalSendPeerItem
    ) {
        if index >= loaded.count {
            if sentCount < loaded.count, let cancelURL = URL(string: "\(base)/api/localsend/v2/cancel?sessionId=\(sessionId)") {
                var cancelReq = URLRequest(url: cancelURL)
                cancelReq.httpMethod = "POST"
                urlSession.dataTask(with: cancelReq).resume()
            }
            DispatchQueue.main.async {
                self.isSending = false
                if sentCount == loaded.count {
                    self.statusText = "已发送 \(sentCount) 个文件 → \(peer.device.alias)"
                } else {
                    self.statusText = "已完成 \(sentCount)/\(loaded.count) 个文件"
                }
            }
            return
        }

        let item = loaded[index]
        guard let token = tokens[item.dto.id] else {
            uploadSequential(index: index + 1, sentCount: sentCount, base: base, sessionId: sessionId, tokens: tokens, loaded: loaded, peer: peer)
            return
        }

        var comps = URLComponents(string: "\(base)/api/localsend/v2/upload")
        comps?.queryItems = [
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "fileId", value: item.dto.id),
            URLQueryItem(name: "token", value: token),
        ]
        guard let uploadURL = comps?.url else {
            uploadSequential(index: index + 1, sentCount: sentCount, base: base, sessionId: sessionId, tokens: tokens, loaded: loaded, peer: peer)
            return
        }

        DispatchQueue.main.async {
            self.statusText = "正在发送 \(item.dto.fileName) (\(index + 1)/\(loaded.count))..."
        }
        var upReq = URLRequest(url: uploadURL)
        upReq.httpMethod = "POST"
        upReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upReq.httpBody = item.data
        urlSession.dataTask(with: upReq) { [weak self] _, upResp, upErr in
            let ok = upErr == nil && ((upResp as? HTTPURLResponse)?.statusCode ?? 500) < 300
            self?.uploadSequential(
                index: index + 1,
                sentCount: sentCount + (ok ? 1 : 0),
                base: base,
                sessionId: sessionId,
                tokens: tokens,
                loaded: loaded,
                peer: peer
            )
        }.resume()
    }

    func pushClipboard(to peer: LocalSendPeerItem) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            DispatchQueue.main.async { self.statusText = "iPhone 剪贴板为空" }
            return
        }
        let payload = ClipboardPushPayload(
            sender: selfDevice.alias,
            text: text,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let primaryProto = peer.device.protocolName == "http" ? "http" : "https"
        let fallbackProto = primaryProto == "https" ? "http" : "https"

        func tryPush(_ protos: [String]) {
            guard let proto = protos.first,
                  let url = URL(string: "\(proto)://\(peer.ip):\(peer.device.port)/api/applelink/v1/clipboard") else {
                DispatchQueue.main.async { self.statusText = "剪贴板推送失败" }
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 6
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONEncoder().encode(payload)
            urlSession.dataTask(with: req) { _, resp, err in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if err == nil && (200..<300).contains(code) {
                    DispatchQueue.main.async {
                        self.statusText = "已推送剪贴板 → \(peer.device.alias)"
                    }
                } else {
                    tryPush(Array(protos.dropFirst()))
                }
            }.resume()
        }

        tryPush([primaryProto, fallbackProto])
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        return String(format: "%.1f MB", mb)
    }

    private func upsertPeer(device: LocalSendDeviceDTO, ip: String) {
        let item = LocalSendPeerItem(device: device, ip: ip, lastSeen: Date())
        if let idx = peers.firstIndex(where: { $0.id == item.id }) {
            peers[idx] = item
        } else {
            peers.append(item)
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
