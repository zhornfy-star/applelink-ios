import Darwin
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
        protocolName: String = "http",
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
        self.protocolName = (try? c.decode(String.self, forKey: .protocolName)) ?? "http"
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
    let id: String
    let localURL: URL
    let fileName: String
    let sizeBytes: Int64
    let mimeType: String
}

enum TransferTaskStatus: String, Codable {
    case preparing
    case transferring
    case completed
    case failed
}

struct TransferTaskItem: Identifiable, Hashable {
    let id: String
    let fileName: String
    let peerAlias: String
    let isIncoming: Bool
    let totalBytes: Int64
    var transferredBytes: Int64
    var status: TransferTaskStatus
    var error: String?
    var savedURL: URL?
    let timestamp: Date

    var progress: Double {
        if status == .completed { return 1.0 }
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(transferredBytes) / Double(totalBytes)))
    }
}

struct ReceivedFileItem: Identifiable, Codable, Hashable {
    let id: String
    let fileName: String
    let senderAlias: String
    let sizeBytes: Int64
    let relativeFileName: String
    let mimeType: String
    let timestamp: Date

    var fileURL: URL {
        LocalSendClientV2.receivedDirectoryURL().appendingPathComponent(relativeFileName)
    }
}

struct ClipboardLogItem: Identifiable, Hashable {
    let id: String
    let sender: String
    let text: String
    let isIncoming: Bool
    let timestamp: Date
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

    init(id: String, fileName: String, size: Int64, fileType: String) {
        self.id = id
        self.fileName = fileName
        self.size = size
        self.fileType = fileType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.fileName = try c.decodeIfPresent(String.self, forKey: .fileName) ?? "file"
        self.size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        self.fileType = try c.decodeIfPresent(String.self, forKey: .fileType) ?? "application/octet-stream"
    }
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

private struct IncomingUploadSession {
    let sessionId: String
    let senderAlias: String
    let files: [String: LocalSendFileDTO]
    let tokens: [String: String]
}

final class LocalSendClientV2: NSObject, ObservableObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let shared = LocalSendClientV2()

    static let multicastIP = "224.0.0.167"
    static let defaultPort: UInt16 = 53317

    private static let aliasPrefKey = "applelink_localsend_alias"
    private static let fpPrefKey = "applelink_localsend_fp"
    private static let manualIpsPrefKey = "applelink_localsend_manual_ips"
    private static let receivedHistoryPrefKey = "applelink_localsend_received_history"

    @Published var peers: [LocalSendPeerItem] = []
    @Published var stagedFiles: [StagedTransferFile] = []
    @Published var transfers: [TransferTaskItem] = []
    @Published var receivedFiles: [ReceivedFileItem] = []
    @Published var clipboardLogs: [ClipboardLogItem] = []
    @Published var statusText: String = "LocalSend v2.1 就绪"
    @Published var isSending: Bool = false
    @Published var isScanningSubnet: Bool = false
    @Published var isServerListening: Bool = false
    @Published var localIpAddress: String = ""
    @Published var deviceAlias: String = ""

    private let queue = DispatchQueue(label: "com.applelink.ios.localsend", qos: .userInitiated)
    private var multicastGroup: NWConnectionGroup?
    private var serverSocketFd: Int32 = -1
    private let serverLock = NSLock()
    private var incomingSessions: [String: IncomingUploadSession] = [:]
    private let sessionsLock = NSLock()
    private var activeUploadTaskMap: [Int: String] = [:]
    private let taskMapLock = NSLock()

    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 300
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    var selfDevice: LocalSendDeviceDTO {
        let fp = UserDefaults.standard.string(forKey: Self.fpPrefKey) ?? {
            let v = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            UserDefaults.standard.set(v, forKey: Self.fpPrefKey)
            return v
        }()
        let alias = deviceAlias.isEmpty ? Self.defaultAlias() : deviceAlias
        return LocalSendDeviceDTO(
            alias: alias,
            version: "2.1",
            deviceModel: UIDevice.current.model,
            deviceType: UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "mobile",
            fingerprint: fp,
            port: Int(Self.defaultPort),
            protocolName: "http",
            download: false,
            announce: true
        )
    }

    override init() {
        let savedAlias = UserDefaults.standard.string(forKey: Self.aliasPrefKey) ?? Self.defaultAlias()
        self.deviceAlias = savedAlias
        super.init()
        self.receivedFiles = loadPersistedReceivedFiles()
        self.localIpAddress = Self.resolveLocalIPv4()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.queue.async {
                if !self.isServerListening {
                    self.startHttpServerIfNeeded()
                }
                self.announce()
            }
        }
    }

    static func defaultAlias() -> String {
        "AppleLink (\(UIDevice.current.name))"
    }

    static func receivedDirectoryURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("AppleLinkReceived", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func stagingDirectoryURL() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AppleLinkStaging", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func updateAlias(_ newAlias: String) {
        let clean = newAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalAlias = clean.isEmpty ? Self.defaultAlias() : clean
        UserDefaults.standard.set(finalAlias, forKey: Self.aliasPrefKey)
        DispatchQueue.main.async {
            self.deviceAlias = finalAlias
        }
        announce()
    }

    // MARK: - Discovery & Local HTTP/1.1 Server (Port 53317)

    func startDiscovery() {
        let currentIp = Self.resolveLocalIPv4()
        DispatchQueue.main.async {
            self.localIpAddress = currentIp
        }
        startHttpServerIfNeeded()
        startBestEffortMulticast()
        reprobeSavedManualIps()
        scanSubnet()
    }

    func stopDiscovery() {
        multicastGroup?.cancel()
        multicastGroup = nil
        serverLock.lock()
        let fd = serverSocketFd
        serverSocketFd = -1
        serverLock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
        DispatchQueue.main.async {
            self.isServerListening = false
        }
    }

    func announce() {
        let currentIp = Self.resolveLocalIPv4()
        DispatchQueue.main.async {
            self.localIpAddress = currentIp
        }
        startHttpServerIfNeeded()
        if let group = multicastGroup, let data = try? JSONEncoder().encode(selfDevice) {
            group.send(content: data) { _ in }
        }
        reprobeSavedManualIps()
    }

    private func startBestEffortMulticast() {
        multicastGroup?.cancel()
        multicastGroup = nil
        guard let port = NWEndpoint.Port(rawValue: Self.defaultPort),
              let groupDesc = try? NWMulticastGroup(for: [
                  .hostPort(host: NWEndpoint.Host(Self.multicastIP), port: port)
              ]) else { return }

        let group = NWConnectionGroup(with: groupDesc, using: .udp)
        group.setReceiveHandler(maximumMessageSize: 8192, rejectOversizedMessages: true) { [weak self] message, content, _ in
            guard let self = self, let data = content,
                  let dev = try? JSONDecoder().decode(LocalSendDeviceDTO.self, from: data),
                  dev.fingerprint != self.selfDevice.fingerprint else { return }
            var ip = ""
            if case let .hostPort(host, _) = message.remoteEndpoint {
                ip = Self.cleanIPv4("\(host)")
            }
            guard !ip.isEmpty, ip != self.localIpAddress else { return }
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

    private func startHttpServerIfNeeded() {
        serverLock.lock()
        if serverSocketFd >= 0 {
            serverLock.unlock()
            return
        }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            serverLock.unlock()
            DispatchQueue.main.async { self.isServerListening = false }
            return
        }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.defaultPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bindOk = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOk == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            serverLock.unlock()
            DispatchQueue.main.async { self.isServerListening = false }
            return
        }

        serverSocketFd = fd
        serverLock.unlock()

        DispatchQueue.main.async {
            self.isServerListening = true
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
    }

    private func acceptLoop(listenFd: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &len)
                }
            }
            if clientFd < 0 {
                if errno == EINTR { continue }
                break
            }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = clientAddr.sin_addr
            inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let remoteIp = Self.cleanIPv4(String(cString: ipBuf))

            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handlePosixClient(fd: clientFd, remoteIp: remoteIp)
            }
        }

        serverLock.lock()
        if serverSocketFd == listenFd {
            serverSocketFd = -1
            DispatchQueue.main.async { self.isServerListening = false }
        }
        serverLock.unlock()
    }

    private func reprobeSavedManualIps() {
        let ips = UserDefaults.standard.stringArray(forKey: Self.manualIpsPrefKey) ?? []
        for ip in ips where !ip.isEmpty {
            probeAndRegisterIp(ip, port: Int(Self.defaultPort), saveIfSuccess: false)
        }
    }

    private func saveManualIp(_ ip: String) {
        var ips = UserDefaults.standard.stringArray(forKey: Self.manualIpsPrefKey) ?? []
        if !ips.contains(ip) {
            ips.append(ip)
            UserDefaults.standard.set(ips, forKey: Self.manualIpsPrefKey)
        }
    }

    func scanSubnet() {
        let selfIp = Self.resolveLocalIPv4()
        DispatchQueue.main.async {
            self.localIpAddress = selfIp
        }
        let parts = selfIp.split(separator: ".")
        guard parts.count == 4, let selfLast = Int(parts[3]) else { return }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"

        queue.async { [weak self] in
            guard let self = self else { return }
            let alreadyScanning = DispatchQueue.main.sync { () -> Bool in
                if self.isScanningSubnet { return true }
                self.isScanningSubnet = true
                return false
            }
            if alreadyScanning { return }

            let scanQueue = DispatchQueue(label: "com.applelink.ios.scan", attributes: .concurrent)
            let sem = DispatchSemaphore(value: 24)
            let group = DispatchGroup()

            for host in 1...254 {
                if host == selfLast { continue }
                let targetIp = "\(prefix).\(host)"
                group.enter()
                sem.wait()
                scanQueue.async {
                    self.quickTcpProbe(ip: targetIp, port: Self.defaultPort, timeout: 0.4) { open in
                        if open {
                            self.probeAndRegisterIp(targetIp, port: Int(Self.defaultPort), saveIfSuccess: false)
                        }
                        sem.signal()
                        group.leave()
                    }
                }
            }

            group.notify(queue: .main) {
                self.isScanningSubnet = false
            }
        }
    }

    private func quickTcpProbe(ip: String, port: UInt16, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(false)
            return
        }
        let params = NWParameters.tcp
        if let ipOpts = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)
        let lock = NSLock()
        var finished = false
        let finish: (Bool) -> Void = { ok in
            lock.lock()
            let shouldCall = !finished
            finished = true
            lock.unlock()
            if shouldCall {
                conn.cancel()
                completion(ok)
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                finish(true)
            case .failed, .cancelled:
                finish(false)
            default:
                break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) {
            finish(false)
        }
    }

    func probeAndRegisterIp(
        _ rawIp: String,
        port: Int = 53317,
        saveIfSuccess: Bool = true,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        let ip = rawIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else {
            completion?(false, "IP 不能为空")
            return
        }
        DispatchQueue.main.async {
            if saveIfSuccess {
                self.statusText = "正在探测 \(ip):\(port)..."
            }
        }

        func tryProto(_ protos: [String]) {
            guard let proto = protos.first else {
                DispatchQueue.main.async {
                    if saveIfSuccess {
                        self.statusText = "未能连接 \(ip):\(port)"
                    }
                    completion?(false, "未能连接 \(ip):\(port)")
                }
                return
            }
            guard let url = URL(string: "\(proto)://\(ip):\(port)/api/localsend/v2/register") else {
                tryProto(Array(protos.dropFirst()))
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 3.5
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.setValue("close", forHTTPHeaderField: "Connection")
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
                    if saveIfSuccess {
                        self.saveManualIp(ip)
                    }
                    DispatchQueue.main.async {
                        self.upsertPeer(device: fixed, ip: ip)
                        self.statusText = "已发现 \(fixed.alias) (\(ip))"
                        completion?(true, "已添加 \(fixed.alias)")
                    }
                    AppleLinkDiscoveryManager.shared.probeSynergyEndpoint(host: ip, port: port)
                } else {
                    tryProto(Array(protos.dropFirst()))
                }
            }.resume()
        }

        tryProto(["https", "http"])
    }

    // MARK: - Staging Files (Copy to App-Owned Staging Immediately)

    @discardableResult
    func stageCopiedFile(sourceURL: URL, preferredName: String? = nil, preferredMime: String? = nil) -> StagedTransferFile? {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let rawName = (preferredName?.isEmpty == false ? preferredName! : sourceURL.lastPathComponent)
        let safeName = Self.sanitizeFileName(rawName)
        let itemDir = Self.stagingDirectoryURL().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
        let destURL = itemDir.appendingPathComponent(safeName)

        do {
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destURL)
        } catch {
            return nil
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: destURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mime = preferredMime
            ?? UTType(filenameExtension: destURL.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"

        let item = StagedTransferFile(
            id: UUID().uuidString,
            localURL: destURL,
            fileName: safeName,
            sizeBytes: max(0, size),
            mimeType: mime
        )
        DispatchQueue.main.async {
            self.stagedFiles.append(item)
            self.statusText = "已加入待发送队列（\(self.stagedFiles.count) 个文件）"
        }
        return item
    }

    @discardableResult
    func stageTextAsFile(text: String, title: String = "文本片段") -> StagedTransferFile? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let itemDir = Self.stagingDirectoryURL().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
        let safeTitle = Self.sanitizeFileName(title.hasSuffix(".txt") ? title : "\(title).txt")
        let destURL = itemDir.appendingPathComponent(safeTitle)
        do {
            try clean.write(to: destURL, atomically: true, encoding: .utf8)
            let attrs = try? FileManager.default.attributesOfItem(atPath: destURL.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? Int64(clean.utf8.count)
            let item = StagedTransferFile(
                id: UUID().uuidString,
                localURL: destURL,
                fileName: safeTitle,
                sizeBytes: size,
                mimeType: "text/plain"
            )
            DispatchQueue.main.async {
                self.stagedFiles.append(item)
                self.statusText = "已暂存文本文件：\(safeTitle)"
            }
            return item
        } catch {
            return nil
        }
    }

    func removeStagedFile(_ item: StagedTransferFile) {
        stagedFiles.removeAll { $0.id == item.id }
        try? FileManager.default.removeItem(at: item.localURL.deletingLastPathComponent())
    }

    func clearStagedFiles() {
        let items = stagedFiles
        stagedFiles.removeAll()
        for item in items {
            try? FileManager.default.removeItem(at: item.localURL.deletingLastPathComponent())
        }
    }

    func clearCompletedTransfers() {
        transfers.removeAll { $0.status == .completed || $0.status == .failed }
    }

    func clearReceivedHistory() {
        for rec in receivedFiles {
            try? FileManager.default.removeItem(at: rec.fileURL)
        }
        receivedFiles.removeAll()
        persistReceivedFiles()
    }

    // MARK: - Streaming File Send (LocalSend v2.1)

    func sendStagedFiles(to peer: LocalSendPeerItem) {
        let snapshot = stagedFiles
        guard !snapshot.isEmpty else { return }
        stagedFiles.removeAll()
        sendFiles(items: snapshot, to: peer)
    }

    func sendFiles(items: [StagedTransferFile], to peer: LocalSendPeerItem) {
        guard !items.isEmpty else { return }
        let validItems = items.filter { FileManager.default.fileExists(atPath: $0.localURL.path) }
        guard !validItems.isEmpty else {
            DispatchQueue.main.async {
                self.statusText = "发送失败：待发文件不存在或已被清理"
            }
            return
        }

        var filesDict: [String: LocalSendFileDTO] = [:]
        var taskIdByFileId: [String: String] = [:]
        var newTasks: [TransferTaskItem] = []

        for item in validItems {
            let fileId = item.id
            let dto = LocalSendFileDTO(
                id: fileId,
                fileName: item.fileName,
                size: item.sizeBytes,
                fileType: item.mimeType
            )
            filesDict[fileId] = dto
            let tid = UUID().uuidString
            taskIdByFileId[fileId] = tid
            newTasks.append(
                TransferTaskItem(
                    id: tid,
                    fileName: item.fileName,
                    peerAlias: peer.device.alias,
                    isIncoming: false,
                    totalBytes: item.sizeBytes,
                    transferredBytes: 0,
                    status: .preparing,
                    error: nil,
                    savedURL: nil,
                    timestamp: Date()
                )
            )
        }

        DispatchQueue.main.async {
            self.isSending = true
            self.transfers.insert(contentsOf: newTasks, at: 0)
            if self.transfers.count > 24 {
                self.transfers = Array(self.transfers.prefix(24))
            }
            self.statusText = "正在请求向 \(peer.device.alias) 发送 \(validItems.count) 个文件..."
        }

        let primaryProto = peer.device.protocolName == "http" ? "http" : "https"
        let fallbackProto = primaryProto == "https" ? "http" : "https"

        performPrepareAndUpload(
            protos: [primaryProto, fallbackProto],
            peer: peer,
            filesDict: filesDict,
            items: validItems,
            taskIdByFileId: taskIdByFileId
        )
    }

    private func performPrepareAndUpload(
        protos: [String],
        peer: LocalSendPeerItem,
        filesDict: [String: LocalSendFileDTO],
        items: [StagedTransferFile],
        taskIdByFileId: [String: String],
        lastFailureMsg: String? = nil
    ) {
        guard let proto = protos.first else {
            let finalMsg = lastFailureMsg ?? "无法连接 \(peer.device.alias) (\(peer.ip):\(peer.device.port))"
            DispatchQueue.main.async {
                self.isSending = false
                self.statusText = "发送失败：\(finalMsg)"
                for tid in taskIdByFileId.values {
                    self.markTransferFailed(id: tid, error: finalMsg)
                }
            }
            return
        }

        let base = "\(proto)://\(peer.ip):\(peer.device.port)"
        guard let prepURL = URL(string: "\(base)/api/localsend/v2/prepare-upload") else {
            performPrepareAndUpload(
                protos: Array(protos.dropFirst()),
                peer: peer,
                filesDict: filesDict,
                items: items,
                taskIdByFileId: taskIdByFileId,
                lastFailureMsg: "无效目标地址"
            )
            return
        }

        var prepReq = URLRequest(url: prepURL)
        prepReq.httpMethod = "POST"
        prepReq.timeoutInterval = 90
        prepReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        prepReq.setValue("close", forHTTPHeaderField: "Connection")
        prepReq.httpBody = try? JSONEncoder().encode(PrepareUploadRequest(info: selfDevice, files: filesDict))

        urlSession.dataTask(with: prepReq) { [weak self] data, resp, err in
            guard let self = self else { return }
            if let err = err {
                self.performPrepareAndUpload(
                    protos: Array(protos.dropFirst()),
                    peer: peer,
                    filesDict: filesDict,
                    items: items,
                    taskIdByFileId: taskIdByFileId,
                    lastFailureMsg: err.localizedDescription
                )
                return
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 204 {
                let msg = "对方已跳过接收（HTTP 204）"
                DispatchQueue.main.async {
                    self.isSending = false
                    self.statusText = msg
                    for tid in taskIdByFileId.values {
                        self.markTransferFailed(id: tid, error: msg)
                    }
                }
                return
            }
            if code == 403 || code == 409 {
                let msg = code == 403 ? "对方拒绝接收（HTTP 403）" : "对方正在接收其他传输（HTTP 409）"
                DispatchQueue.main.async {
                    self.isSending = false
                    self.statusText = msg
                    for tid in taskIdByFileId.values {
                        self.markTransferFailed(id: tid, error: msg)
                    }
                }
                return
            }
            guard (200..<300).contains(code),
                  let data = data,
                  let prep = try? JSONDecoder().decode(PrepareUploadResponse.self, from: data) else {
                let detail = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let msg = detail.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(detail)"
                self.performPrepareAndUpload(
                    protos: Array(protos.dropFirst()),
                    peer: peer,
                    filesDict: filesDict,
                    items: items,
                    taskIdByFileId: taskIdByFileId,
                    lastFailureMsg: msg
                )
                return
            }

            self.uploadSequential(
                index: 0,
                sentCount: 0,
                base: base,
                sessionId: prep.sessionId,
                tokens: prep.files,
                items: items,
                taskIdByFileId: taskIdByFileId,
                peer: peer
            )
        }.resume()
    }

    private func uploadSequential(
        index: Int,
        sentCount: Int,
        base: String,
        sessionId: String,
        tokens: [String: String],
        items: [StagedTransferFile],
        taskIdByFileId: [String: String],
        peer: LocalSendPeerItem
    ) {
        if index >= items.count {
            if sentCount < items.count,
               var comps = URLComponents(string: "\(base)/api/localsend/v2/cancel") {
                comps.queryItems = [URLQueryItem(name: "sessionId", value: sessionId)]
                if let cancelURL = comps.url {
                    var cancelReq = URLRequest(url: cancelURL)
                    cancelReq.httpMethod = "POST"
                    cancelReq.setValue("close", forHTTPHeaderField: "Connection")
                    urlSession.dataTask(with: cancelReq).resume()
                }
            }
            DispatchQueue.main.async {
                self.isSending = false
                if sentCount == items.count {
                    self.statusText = "已发送 \(sentCount) 个文件 → \(peer.device.alias)"
                } else {
                    self.statusText = "已完成 \(sentCount)/\(items.count) 个文件"
                }
            }
            return
        }

        let item = items[index]
        let tid = taskIdByFileId[item.id] ?? ""

        guard let token = tokens[item.id] else {
            DispatchQueue.main.async {
                self.markTransferFailed(id: tid, error: "对方未批准该文件")
            }
            uploadSequential(
                index: index + 1,
                sentCount: sentCount,
                base: base,
                sessionId: sessionId,
                tokens: tokens,
                items: items,
                taskIdByFileId: taskIdByFileId,
                peer: peer
            )
            return
        }

        var comps = URLComponents(string: "\(base)/api/localsend/v2/upload")
        comps?.queryItems = [
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "fileId", value: item.id),
            URLQueryItem(name: "token", value: token),
        ]
        guard let uploadURL = comps?.url else {
            DispatchQueue.main.async {
                self.markTransferFailed(id: tid, error: "上传链接无效")
            }
            uploadSequential(
                index: index + 1,
                sentCount: sentCount,
                base: base,
                sessionId: sessionId,
                tokens: tokens,
                items: items,
                taskIdByFileId: taskIdByFileId,
                peer: peer
            )
            return
        }

        DispatchQueue.main.async {
            self.updateTransferProgress(id: tid, transferred: 0, status: .transferring)
            self.statusText = "正在发送 \(item.fileName) (\(index + 1)/\(items.count))..."
        }

        var upReq = URLRequest(url: uploadURL)
        upReq.httpMethod = "POST"
        upReq.timeoutInterval = 180
        upReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upReq.setValue("close", forHTTPHeaderField: "Connection")

        let task = urlSession.uploadTask(with: upReq, fromFile: item.localURL) { [weak self] data, upResp, upErr in
            guard let self = self else { return }
            let code = (upResp as? HTTPURLResponse)?.statusCode ?? 0
            let ok = upErr == nil && (200..<300).contains(code)
            DispatchQueue.main.async {
                if ok {
                    self.updateTransferProgress(id: tid, transferred: item.sizeBytes, status: .completed)
                } else {
                    let msg = upErr?.localizedDescription
                        ?? data.flatMap { String(data: $0, encoding: .utf8) }
                        ?? "HTTP \(code)"
                    self.markTransferFailed(id: tid, error: msg)
                }
            }
            self.uploadSequential(
                index: index + 1,
                sentCount: sentCount + (ok ? 1 : 0),
                base: base,
                sessionId: sessionId,
                tokens: tokens,
                items: items,
                taskIdByFileId: taskIdByFileId,
                peer: peer
            )
        }
        taskMapLock.lock()
        activeUploadTaskMap[task.taskIdentifier] = tid
        taskMapLock.unlock()
        task.resume()
    }

    // MARK: - Clipboard Push

    func pushSystemClipboard(to peer: LocalSendPeerItem, completion: ((Bool, String) -> Void)? = nil) {
        let text = UIPasteboard.general.string ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let msg = "iPhone 剪贴板为空（若使用百度等第三方输入法内置剪贴板，请先点下方输入框粘贴或用「粘贴推送」）"
            DispatchQueue.main.async {
                self.statusText = msg
                completion?(false, msg)
            }
            return
        }
        pushClipboardText(text, to: peer, completion: completion)
    }

    func pushClipboardText(_ text: String, to peer: LocalSendPeerItem, completion: ((Bool, String) -> Void)? = nil) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            completion?(false, "发送文本不能为空")
            return
        }
        let payload = ClipboardPushPayload(
            sender: selfDevice.alias,
            text: clean,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let primaryProto = peer.device.protocolName == "http" ? "http" : "https"
        let fallbackProto = primaryProto == "https" ? "http" : "https"

        func tryPush(_ protos: [String], lastError: String?) {
            guard let proto = protos.first,
                  let url = URL(string: "\(proto)://\(peer.ip):\(peer.device.port)/api/applelink/v1/clipboard") else {
                let msg = lastError ?? "剪贴板推送失败"
                DispatchQueue.main.async {
                    self.statusText = msg
                    completion?(false, msg)
                }
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 6
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.setValue("close", forHTTPHeaderField: "Connection")
            req.httpBody = try? JSONEncoder().encode(payload)

            urlSession.dataTask(with: req) { [weak self] _, resp, err in
                guard let self = self else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if err == nil && (200..<300).contains(code) {
                    let msg = "已推送剪贴板 → \(peer.device.alias)"
                    DispatchQueue.main.async {
                        self.clipboardLogs.insert(
                            ClipboardLogItem(
                                id: UUID().uuidString,
                                sender: peer.device.alias,
                                text: clean,
                                isIncoming: false,
                                timestamp: Date()
                            ),
                            at: 0
                        )
                        if self.clipboardLogs.count > 20 {
                            self.clipboardLogs = Array(self.clipboardLogs.prefix(20))
                        }
                        self.statusText = msg
                        completion?(true, msg)
                    }
                } else if code == 404 {
                    let msg = "对方暂不支持剪贴板同步（仅安卓 AppleLink 支持）"
                    DispatchQueue.main.async {
                        self.statusText = msg
                        completion?(false, msg)
                    }
                } else {
                    let errMsg = err?.localizedDescription ?? "HTTP \(code)"
                    tryPush(Array(protos.dropFirst()), lastError: errMsg)
                }
            }.resume()
        }

        tryPush([primaryProto, fallbackProto], lastError: nil)
    }

    // MARK: - Local HTTP/1.1 POSIX Server Handler

    private func handlePosixClient(fd: Int32, remoteIp: String) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        defer {
            Darwin.shutdown(fd, SHUT_WR)
            Darwin.close(fd)
        }

        var headerBuffer = Data()
        let delimiter = Data([13, 10, 13, 10]) // \r\n\r\n
        var chunk = [UInt8](repeating: 0, count: 8192)
        var initialBody = Data()
        var headerData: Data?

        while headerBuffer.count <= 65536 {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return }

            // Reject TLS ClientHello (0x16) or non-ASCII HTTP method in <1ms so Android HTTPS probes fall back to HTTP immediately
            if headerBuffer.isEmpty && (chunk[0] == 0x16 || chunk[0] < 0x41 || chunk[0] > 0x5A) {
                return
            }

            headerBuffer.append(chunk, count: n)
            if let range = headerBuffer.range(of: delimiter) {
                headerData = headerBuffer.subdata(in: 0..<range.lowerBound)
                initialBody = headerBuffer.subdata(in: range.upperBound..<headerBuffer.count)
                break
            }
        }

        guard let hdrBytes = headerData,
              let headerStr = String(data: hdrBytes, encoding: .utf8) ?? String(data: hdrBytes, encoding: .ascii) else {
            return
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let reqParts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard reqParts.count >= 2 else { return }

        let method = reqParts[0].uppercased()
        let rawTarget = reqParts[1]
        let comps = URLComponents(string: rawTarget)
        let path = comps?.path ?? rawTarget.components(separatedBy: "?").first ?? "/"
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            if let v = item.value { query[item.name] = v }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        if let expect = headers["expect"], expect.lowercased().contains("100-continue") {
            _ = writeAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }

        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true
        let contentLength = Int64(headers["content-length"] ?? "") ?? 0

        if method == "POST" && path == "/api/localsend/v2/upload" {
            let sessionId = query["sessionId"] ?? ""
            let fileId = query["fileId"] ?? ""
            let token = query["token"] ?? ""

            sessionsLock.lock()
            let session = incomingSessions[sessionId]
            sessionsLock.unlock()

            guard let sess = session,
                  let meta = sess.files[fileId],
                  sess.tokens[fileId] == token else {
                sendJsonResponse(fd: fd, status: 403, json: #"{"message":"Invalid session or token"}"#)
                return
            }

            streamPosixUpload(
                fd: fd,
                meta: meta,
                senderAlias: sess.senderAlias,
                isChunked: isChunked,
                contentLength: contentLength,
                initialBody: initialBody
            )
            return
        }

        let bodyData = readPosixBody(fd: fd, isChunked: isChunked, contentLength: contentLength, initialBody: initialBody)
        routeJsonEndpoint(fd: fd, method: method, path: path, query: query, remoteIp: remoteIp, bodyData: bodyData)
    }

    private func routeJsonEndpoint(
        fd: Int32,
        method: String,
        path: String,
        query: [String: String],
        remoteIp: String,
        bodyData: Data
    ) {
        switch (method, path) {
        case ("GET", "/api/localsend/v2/info"):
            let dto = LocalSendDeviceDTO(
                alias: selfDevice.alias,
                version: selfDevice.version,
                deviceModel: selfDevice.deviceModel,
                deviceType: selfDevice.deviceType,
                fingerprint: selfDevice.fingerprint,
                port: selfDevice.port,
                protocolName: "http",
                download: false,
                announce: nil
            )
            let json = (try? JSONEncoder().encode(dto)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            sendJsonResponse(fd: fd, status: 200, json: json)

        case ("POST", "/api/localsend/v2/register"):
            if let dev = try? JSONDecoder().decode(LocalSendDeviceDTO.self, from: bodyData),
               dev.fingerprint != selfDevice.fingerprint,
               !remoteIp.isEmpty, remoteIp != "0.0.0.0" {
                DispatchQueue.main.async {
                    self.upsertPeer(device: dev, ip: remoteIp)
                }
            }
            let json = (try? JSONEncoder().encode(selfDevice)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            sendJsonResponse(fd: fd, status: 200, json: json)

        case ("POST", "/api/localsend/v2/prepare-upload"):
            guard let req = try? JSONDecoder().decode(PrepareUploadRequest.self, from: bodyData) else {
                sendJsonResponse(fd: fd, status: 400, json: #"{"message":"Invalid prepare payload"}"#)
                return
            }
            if req.info.fingerprint != selfDevice.fingerprint, !remoteIp.isEmpty, remoteIp != "0.0.0.0" {
                DispatchQueue.main.async {
                    self.upsertPeer(device: req.info, ip: remoteIp)
                }
            }
            let sessionId = UUID().uuidString
            var tokenMap: [String: String] = [:]
            for fid in req.files.keys {
                tokenMap[fid] = UUID().uuidString
            }
            let sess = IncomingUploadSession(
                sessionId: sessionId,
                senderAlias: req.info.alias,
                files: req.files,
                tokens: tokenMap
            )
            sessionsLock.lock()
            incomingSessions[sessionId] = sess
            sessionsLock.unlock()

            DispatchQueue.main.async {
                self.statusText = "收到来自 \(req.info.alias) 的传输请求..."
            }

            let respObj = PrepareUploadResponse(sessionId: sessionId, files: tokenMap)
            let json = (try? JSONEncoder().encode(respObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            sendJsonResponse(fd: fd, status: 200, json: json)

        case ("POST", "/api/localsend/v2/cancel"):
            let sessionId = query["sessionId"] ?? ""
            sessionsLock.lock()
            incomingSessions.removeValue(forKey: sessionId)
            sessionsLock.unlock()
            sendJsonResponse(fd: fd, status: 200, json: #"{"ok":true}"#)

        case ("POST", "/api/applelink/v1/clipboard"):
            if let payload = try? JSONDecoder().decode(ClipboardPushPayload.self, from: bodyData),
               !payload.text.isEmpty {
                let sender = payload.sender.isEmpty ? remoteIp : payload.sender
                DispatchQueue.main.async {
                    UIPasteboard.general.string = payload.text
                    self.clipboardLogs.insert(
                        ClipboardLogItem(
                            id: UUID().uuidString,
                            sender: sender,
                            text: payload.text,
                            isIncoming: true,
                            timestamp: Date()
                        ),
                        at: 0
                    )
                    if self.clipboardLogs.count > 20 {
                        self.clipboardLogs = Array(self.clipboardLogs.prefix(20))
                    }
                    self.statusText = "已收到来自 \(sender) 的剪贴板内容"
                }
                sendJsonResponse(fd: fd, status: 200, json: #"{"ok":true}"#)
            } else {
                sendJsonResponse(fd: fd, status: 400, json: #"{"message":"Empty clipboard text"}"#)
            }

        default:
            sendJsonResponse(fd: fd, status: 404, json: #"{"message":"Not found"}"#)
        }
    }

    private func readPosixBody(fd: Int32, isChunked: Bool, contentLength: Int64, initialBody: Data) -> Data {
        var buf = [UInt8](repeating: 0, count: 16384)
        if !isChunked {
            guard contentLength > 0 else { return Data() }
            var acc = initialBody
            while Int64(acc.count) < contentLength {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                acc.append(buf, count: n)
            }
            return acc.count > Int(contentLength) ? acc.prefix(Int(contentLength)) : acc
        }

        var raw = initialBody
        let crlf = Data([13, 10])
        while true {
            var cursor = 0
            var out = Data()
            var complete = false
            while true {
                guard let lineEnd = raw.range(of: crlf, in: cursor..<raw.count) else { break }
                let sizeStr = String(data: raw.subdata(in: cursor..<lineEnd.lowerBound), encoding: .ascii)?
                    .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
                guard let chunkLen = Int(sizeStr, radix: 16) else { return Data() }
                cursor = lineEnd.upperBound
                if chunkLen == 0 {
                    complete = true
                    break
                }
                guard raw.count >= cursor + chunkLen + 2 else { break }
                out.append(raw.subdata(in: cursor..<(cursor + chunkLen)))
                cursor += chunkLen + 2
            }
            if complete { return out }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { return Data() }
            raw.append(buf, count: n)
        }
    }

    private func streamPosixUpload(
        fd: Int32,
        meta: LocalSendFileDTO,
        senderAlias: String,
        isChunked: Bool,
        contentLength: Int64,
        initialBody: Data
    ) {
        let taskId = UUID().uuidString
        let uniqueName = Self.uniqueDestinationFileName(for: meta.fileName)
        let destURL = Self.receivedDirectoryURL().appendingPathComponent(uniqueName)
        FileManager.default.createFile(atPath: destURL.path, contents: nil)

        guard let handle = try? FileHandle(forWritingTo: destURL) else {
            sendJsonResponse(fd: fd, status: 500, json: #"{"message":"Cannot create file"}"#)
            return
        }

        let expectedTotal = contentLength > 0 ? contentLength : meta.size
        DispatchQueue.main.async {
            self.transfers.insert(
                TransferTaskItem(
                    id: taskId,
                    fileName: meta.fileName,
                    peerAlias: senderAlias,
                    isIncoming: true,
                    totalBytes: expectedTotal,
                    transferredBytes: 0,
                    status: .transferring,
                    error: nil,
                    savedURL: destURL,
                    timestamp: Date()
                ),
                at: 0
            )
            if self.transfers.count > 24 {
                self.transfers = Array(self.transfers.prefix(24))
            }
            self.statusText = "正在接收 \(meta.fileName)（来自 \(senderAlias)）..."
        }

        var receivedBytes: Int64 = 0
        var lastUiUpdate = Date.distantPast

        func finishSuccess() {
            try? handle.close()
            let finalSize = max(expectedTotal, receivedBytes)
            let record = ReceivedFileItem(
                id: UUID().uuidString,
                fileName: meta.fileName,
                senderAlias: senderAlias,
                sizeBytes: finalSize,
                relativeFileName: uniqueName,
                mimeType: meta.fileType,
                timestamp: Date()
            )
            DispatchQueue.main.async {
                self.updateTransferProgress(id: taskId, transferred: finalSize, status: .completed)
                self.receivedFiles.insert(record, at: 0)
                if self.receivedFiles.count > 50 {
                    self.receivedFiles = Array(self.receivedFiles.prefix(50))
                }
                self.persistReceivedFiles()
                self.statusText = "已接收 \(meta.fileName)（已存至「文件」App）"
            }
            sendJsonResponse(fd: fd, status: 200, json: #"{"ok":true}"#)
        }

        func finishFailure(_ msg: String) {
            try? handle.close()
            try? FileManager.default.removeItem(at: destURL)
            DispatchQueue.main.async {
                self.markTransferFailed(id: taskId, error: msg)
                self.statusText = "接收失败：\(msg)"
            }
            sendJsonResponse(fd: fd, status: 500, json: #"{"message":"Save failed"}"#)
        }

        var buf = [UInt8](repeating: 0, count: 65536)

        if !isChunked {
            func writeSlice(_ data: Data) {
                guard !data.isEmpty else { return }
                let remaining = contentLength > 0 ? max(0, contentLength - receivedBytes) : Int64(data.count)
                let toWrite = remaining < Int64(data.count) ? data.prefix(Int(remaining)) : data
                if !toWrite.isEmpty {
                    handle.write(toWrite)
                    receivedBytes += Int64(toWrite.count)
                    let now = Date()
                    if now.timeIntervalSince(lastUiUpdate) >= 0.12 {
                        lastUiUpdate = now
                        let cur = receivedBytes
                        DispatchQueue.main.async {
                            self.updateTransferProgress(id: taskId, transferred: cur, status: .transferring)
                        }
                    }
                }
            }

            writeSlice(initialBody)
            if contentLength > 0 && receivedBytes >= contentLength {
                finishSuccess()
                return
            }

            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n > 0 {
                    writeSlice(Data(bytes: buf, count: n))
                    if contentLength > 0 && receivedBytes >= contentLength {
                        finishSuccess()
                        return
                    }
                } else if n == 0 {
                    if contentLength <= 0 || receivedBytes >= contentLength {
                        finishSuccess()
                    } else {
                        finishFailure("连接提前断开")
                    }
                    return
                } else {
                    finishFailure("读取超时或网络异常")
                    return
                }
            }
        } else {
            var raw = initialBody
            let crlf = Data([13, 10])
            var chunkRemaining = 0
            var needTrailingCrlf = false

            func processChunkBuffer() -> Bool? {
                while true {
                    if needTrailingCrlf {
                        if raw.count < 2 { return nil }
                        raw.removeFirst(2)
                        needTrailingCrlf = false
                    }
                    if chunkRemaining == 0 {
                        guard let lineEnd = raw.range(of: crlf) else { return nil }
                        let lineData = raw.subdata(in: 0..<lineEnd.lowerBound)
                        raw.removeSubrange(0..<lineEnd.upperBound)
                        let sizeStr = String(data: lineData, encoding: .ascii)?
                            .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
                        guard let sz = Int(sizeStr, radix: 16) else { return false }
                        if sz == 0 { return true }
                        chunkRemaining = sz
                    }
                    let take = min(chunkRemaining, raw.count)
                    if take == 0 { return nil }
                    handle.write(raw.prefix(take))
                    raw.removeFirst(take)
                    chunkRemaining -= take
                    receivedBytes += Int64(take)
                    if chunkRemaining == 0 {
                        needTrailingCrlf = true
                    }
                    let now = Date()
                    if now.timeIntervalSince(lastUiUpdate) >= 0.12 {
                        lastUiUpdate = now
                        let cur = receivedBytes
                        DispatchQueue.main.async {
                            self.updateTransferProgress(id: taskId, transferred: cur, status: .transferring)
                        }
                    }
                }
            }

            if let done = processChunkBuffer() {
                if done { finishSuccess() } else { finishFailure("Chunked 解析错误") }
                return
            }

            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n > 0 {
                    raw.append(buf, count: n)
                    if let done = processChunkBuffer() {
                        if done { finishSuccess() } else { finishFailure("Chunked 解析错误") }
                        return
                    }
                } else {
                    finishFailure("Chunked 数据未完整结束")
                    return
                }
            }
        }
    }

    private func sendJsonResponse(fd: Int32, status: Int, json: String) {
        let body = Data(json.utf8)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        default: reason = "Error"
        }
        let header = "HTTP/1.1 \(status) \(reason)\r\n" +
            "Content-Type: application/json; charset=utf-8\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        _ = writeAll(fd: fd, data: payload)
        Darwin.shutdown(fd, SHUT_WR)
    }

    @discardableResult
    private func writeAll(fd: Int32, data: Data) -> Bool {
        var sent = 0
        let total = data.count
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while sent < total {
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    // MARK: - Helpers & Delegates

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        return String(format: "%.1f MB", mb)
    }

    static func sanitizeFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "\\/:*?\"<>|")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "file_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    static func uniqueDestinationFileName(for rawName: String) -> String {
        let clean = sanitizeFileName(rawName)
        let dir = receivedDirectoryURL()
        if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(clean).path) {
            return clean
        }
        let ns = clean as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        var idx = 1
        while idx < 500 {
            let candidate = ext.isEmpty ? "\(base) (\(idx))" : "\(base) (\(idx)).\(ext)"
            if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(candidate).path) {
                return candidate
            }
            idx += 1
        }
        return "\(Int(Date().timeIntervalSince1970))_\(clean)"
    }

    static func cleanIPv4(_ raw: String) -> String {
        var noZone = raw.components(separatedBy: "%").first ?? raw
        if noZone.hasPrefix("::ffff:") {
            noZone = String(noZone.dropFirst("::ffff:".count))
        }
        if noZone.contains(":") || noZone == "127.0.0.1" { return "" }
        return noZone
    }

    static func resolveLocalIPv4() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return "" }
        defer { freeifaddrs(ifaddr) }

        var fallback = ""
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = String(cString: hostBuffer)
                    let name = String(cString: current.pointee.ifa_name)
                    if name == "en0" { return ip }
                    if fallback.isEmpty { fallback = ip }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }

    private func upsertPeer(device: LocalSendDeviceDTO, ip: String) {
        let cleanIp = Self.cleanIPv4(ip)
        guard !cleanIp.isEmpty, cleanIp != localIpAddress else { return }
        let item = LocalSendPeerItem(device: device, ip: cleanIp, lastSeen: Date())
        if let idx = peers.firstIndex(where: { $0.id == item.id || $0.ip == cleanIp }) {
            peers[idx] = item
        } else {
            peers.append(item)
        }
    }

    private func updateTransferProgress(id: String, transferred: Int64, status: TransferTaskStatus) {
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            transfers[idx].transferredBytes = transferred
            transfers[idx].status = status
        }
    }

    private func markTransferFailed(id: String, error: String) {
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            transfers[idx].status = .failed
            transfers[idx].error = error
        }
    }

    private func persistReceivedFiles() {
        if let data = try? JSONEncoder().encode(Array(receivedFiles.prefix(50))) {
            UserDefaults.standard.set(data, forKey: Self.receivedHistoryPrefKey)
        }
    }

    private func loadPersistedReceivedFiles() -> [ReceivedFileItem] {
        guard let data = UserDefaults.standard.data(forKey: Self.receivedHistoryPrefKey),
              let items = try? JSONDecoder().decode([ReceivedFileItem].self, from: data) else {
            return []
        }
        return items
    }

    // MARK: - URLSessionDelegate & URLSessionTaskDelegate

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        taskMapLock.lock()
        let tid = activeUploadTaskMap[task.taskIdentifier]
        taskMapLock.unlock()
        guard let tid = tid else { return }
        DispatchQueue.main.async {
            self.updateTransferProgress(id: tid, transferred: totalBytesSent, status: .transferring)
        }
    }
}
