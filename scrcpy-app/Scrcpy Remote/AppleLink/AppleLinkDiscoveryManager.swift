import Foundation
import Network
import SwiftUI

struct SynergyAppItem: Identifiable, Codable, Hashable {
    var id: String { packageName }
    let packageName: String
    let label: String
}

struct DiscoveredAndroidDevice: Identifiable, Hashable {
    let id: String
    var alias: String
    var model: String
    var host: String
    var adbTlsPort: Int
    var adbPairingPort: Int
    var localSendPort: Int
    var battery: Int
    var apps: [SynergyAppItem]
    var isAppleLinkCompanion: Bool
    var lastSeen: Date
}

private struct SynergySnapshotResponse: Codable {
    let alias: String
    let model: String
    let androidVersion: String
    let battery: Int
    let ip: String
    let wirelessDebuggingEnabled: Bool
    let adbTlsPort: Int
    let localSendPort: Int
    let preferredEncoder: String
    let apps: [SynergyAppItem]
}

private struct SynergyPrepareRequest: Codable {
    let sender: String
    let adbPublicKey: String?
}

private struct SynergyPrepareResponse: Codable {
    let ok: Bool
    let ip: String
    let adbTlsPort: Int
    let keyInstalled: Bool
    let message: String
}

final class AppleLinkDiscoveryManager: NSObject, ObservableObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let shared = AppleLinkDiscoveryManager()

    @Published var devices: [DiscoveredAndroidDevice] = []
    @Published var isScanning: Bool = false
    @Published var isPreparingSynergy: Bool = false
    @Published var synergyPrepMessage: String?

    private var appleLinkBrowser: NWBrowser?
    private var adbTlsBrowser: NWBrowser?
    private var adbPairingBrowser: NWBrowser?
    private let queue = DispatchQueue(label: "com.applelink.ios.discovery")
    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private enum DiscoveredServiceKind {
        case appleLink
        case adbTlsConnect
        case adbTlsPairing
    }

    func startDiscovery() {
        stopDiscovery()
        DispatchQueue.main.async { self.isScanning = true }

        let params = NWParameters.tcp
        params.includePeerToPeer = true
        if let ipOpts = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }

        let alBrowser = NWBrowser(for: .bonjour(type: "_applelink._tcp", domain: "local."), using: params)
        alBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                self?.resolveEndpoint(result.endpoint, kind: .appleLink)
            }
        }
        alBrowser.start(queue: queue)
        appleLinkBrowser = alBrowser

        let adbBrowser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: "local."), using: params)
        adbBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                self?.resolveEndpoint(result.endpoint, kind: .adbTlsConnect)
            }
        }
        adbBrowser.start(queue: queue)
        adbTlsBrowser = adbBrowser

        let pairBrowser = NWBrowser(for: .bonjour(type: "_adb-tls-pairing._tcp", domain: "local."), using: params)
        pairBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                self?.resolveEndpoint(result.endpoint, kind: .adbTlsPairing)
            }
        }
        pairBrowser.start(queue: queue)
        adbPairingBrowser = pairBrowser
    }

    func stopDiscovery() {
        appleLinkBrowser?.cancel()
        adbTlsBrowser?.cancel()
        adbPairingBrowser?.cancel()
        appleLinkBrowser = nil
        adbTlsBrowser = nil
        adbPairingBrowser = nil
        DispatchQueue.main.async { self.isScanning = false }
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint, kind: DiscoveredServiceKind) {
        let params = NWParameters.tcp
        if let ipOpts = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }
        let conn = NWConnection(to: endpoint, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state,
               let remote = conn.currentPath?.remoteEndpoint,
               case let .hostPort(host, port) = remote {
                let hostStr = Self.cleanHost("\(host)")
                let portInt = Int(port.rawValue)
                conn.cancel()
                guard !hostStr.isEmpty else { return }
                switch kind {
                case .appleLink:
                    self?.probeSynergyEndpoint(host: hostStr, port: portInt)
                    LocalSendClientV2.shared.probeAndRegisterIp(hostStr, port: portInt, saveIfSuccess: false)
                case .adbTlsConnect:
                    self?.upsertRawAdbTls(host: hostStr, tlsPort: portInt)
                case .adbTlsPairing:
                    self?.upsertRawAdbPairing(host: hostStr, pairingPort: portInt)
                }
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: queue)
    }

    func probeSynergyEndpoint(host: String, port: Int = 53317) {
        let clean = Self.cleanHost(host)
        guard !clean.isEmpty else { return }

        func tryFetch(_ protos: [String]) {
            guard let proto = protos.first,
                  let url = URL(string: "\(proto)://\(clean):\(port)/api/applelink/v1/synergy") else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4.5
            req.setValue("close", forHTTPHeaderField: "Connection")
            urlSession.dataTask(with: req) { [weak self] data, _, err in
                if err == nil,
                   let data = data,
                   let snap = try? JSONDecoder().decode(SynergySnapshotResponse.self, from: data) {
                    let resolvedHost = Self.cleanHost(snap.ip).isEmpty ? clean : Self.cleanHost(snap.ip)
                    guard !resolvedHost.isEmpty else { return }
                    let dev = DiscoveredAndroidDevice(
                        id: resolvedHost,
                        alias: snap.alias,
                        model: snap.model,
                        host: resolvedHost,
                        adbTlsPort: snap.adbTlsPort,
                        adbPairingPort: 0,
                        localSendPort: snap.localSendPort,
                        battery: snap.battery,
                        apps: snap.apps,
                        isAppleLinkCompanion: true,
                        lastSeen: Date()
                    )
                    DispatchQueue.main.async {
                        self?.mergeDevice(dev)
                    }
                } else {
                    tryFetch(Array(protos.dropFirst()))
                }
            }.resume()
        }
        tryFetch(["http", "https"])
    }

    // MARK: - Zero-Touch Root Synergy Preparation & Direct Session Construction

    enum SynergyLatencyMode: String, CaseIterable, Identifiable {
        case ultraLow = "ultra_low"
        case balanced = "balanced"
        case hevc = "hevc"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .ultraLow: return "极速低延迟 (H.264)"
            case .balanced: return "均衡画质 (H.264 1080P)"
            case .hevc: return "高压缩 (HEVC)"
            }
        }
    }

    func prepareAndBuildSynergySession(
        device: DiscoveredAndroidDevice,
        packageName: String? = nil,
        virtualDisplay: Bool = true,
        turnScreenOff: Bool = true,
        enableClipboardSync: Bool = true,
        maxFPS: Int = 120,
        latencyMode: SynergyLatencyMode = .ultraLow,
        enableAudio: Bool = true,
        portOverride: Int? = nil,
        completion: @escaping (Result<ScrcpySession, Error>) -> Void
    ) {
        if let explicitPort = portOverride, explicitPort > 0 {
            if let session = makeScrcpySession(
                host: device.host,
                port: explicitPort,
                alias: device.alias,
                packageName: packageName,
                virtualDisplay: virtualDisplay,
                turnScreenOff: turnScreenOff,
                enableClipboardSync: enableClipboardSync,
                maxFPS: maxFPS,
                latencyMode: latencyMode,
                enableAudio: enableAudio
            ) {
                completion(.success(session))
            } else {
                completion(.failure(NSError(domain: "AppleLink", code: -1, userInfo: [NSLocalizedDescriptionKey: "设备地址或端口无效"])))
            }
            return
        }

        DispatchQueue.main.async {
            self.isPreparingSynergy = true
            self.synergyPrepMessage = "正在通过 Root 免配对唤醒 \(device.alias) 妙享桌面..."
        }

        queue.async { [weak self] in
            guard let self = self else { return }
            let pubKey = self.ensureLocalAdbPublicKey()
            let reqBody = (try? JSONEncoder().encode(
                SynergyPrepareRequest(sender: LocalSendClientV2.shared.selfDevice.alias, adbPublicKey: pubKey)
            )) ?? Data()
            let apiPort = device.localSendPort > 0 ? device.localSendPort : 53317

            func tryPrepare(_ protos: [String], lastMsg: String?) {
                guard let proto = protos.first,
                      let url = URL(string: "\(proto)://\(device.host):\(apiPort)/api/applelink/v1/synergy/prepare") else {
                    // Fallback to already-discovered TLS port if Android hasn't updated APK yet
                    if device.adbTlsPort > 0,
                       let fallbackSession = self.makeScrcpySession(
                           host: device.host,
                           port: device.adbTlsPort,
                           alias: device.alias,
                           packageName: packageName,
                           virtualDisplay: virtualDisplay,
                           turnScreenOff: turnScreenOff,
                           enableClipboardSync: enableClipboardSync,
                           maxFPS: maxFPS,
                           latencyMode: latencyMode,
                           enableAudio: enableAudio
                       ) {
                        DispatchQueue.main.async {
                            self.isPreparingSynergy = false
                            self.synergyPrepMessage = nil
                            completion(.success(fallbackSession))
                        }
                        return
                    }
                    let finalMsg = lastMsg ?? "无法联系安卓端准备妙享桌面，请确认安卓 AppleLink 正在运行"
                    DispatchQueue.main.async {
                        self.isPreparingSynergy = false
                        self.synergyPrepMessage = finalMsg
                        completion(.failure(NSError(domain: "AppleLink", code: -2, userInfo: [NSLocalizedDescriptionKey: finalMsg])))
                    }
                    return
                }

                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 8
                req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                req.setValue("close", forHTTPHeaderField: "Connection")
                req.httpBody = reqBody

                self.urlSession.dataTask(with: req) { data, resp, err in
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if err == nil,
                       let data = data,
                       let prep = try? JSONDecoder().decode(SynergyPrepareResponse.self, from: data) {
                        if prep.ok && prep.adbTlsPort > 0 {
                            let targetIp = Self.cleanHost(prep.ip).isEmpty ? device.host : Self.cleanHost(prep.ip)
                            DispatchQueue.main.async {
                                self.upsertRawAdbTls(host: targetIp, tlsPort: prep.adbTlsPort)
                                self.isPreparingSynergy = false
                                self.synergyPrepMessage = nil
                                if let session = self.makeScrcpySession(
                                    host: targetIp,
                                    port: prep.adbTlsPort,
                                    alias: device.alias,
                                    packageName: packageName,
                                    virtualDisplay: virtualDisplay,
                                    turnScreenOff: turnScreenOff,
                                    enableClipboardSync: enableClipboardSync,
                                    maxFPS: maxFPS,
                                    latencyMode: latencyMode,
                                    enableAudio: enableAudio
                                ) {
                                    completion(.success(session))
                                } else {
                                    completion(.failure(NSError(domain: "AppleLink", code: -3, userInfo: [NSLocalizedDescriptionKey: "构造会话参数失败"])))
                                }
                            }
                        } else {
                            tryPrepare(Array(protos.dropFirst()), lastMsg: prep.message)
                        }
                    } else if code == 404 {
                        tryPrepare(Array(protos.dropFirst()), lastMsg: "安卓端版本较旧，未开启免配对接口")
                    } else {
                        tryPrepare(Array(protos.dropFirst()), lastMsg: err?.localizedDescription ?? "HTTP \(code)")
                    }
                }.resume()
            }

            tryPrepare(["http", "https"], lastMsg: nil)
        }
    }

    func makeScrcpySession(
        host: String,
        port: Int,
        alias: String,
        packageName: String? = nil,
        virtualDisplay: Bool = true,
        turnScreenOff: Bool = true,
        enableClipboardSync: Bool = true,
        maxFPS: Int = 120,
        latencyMode: SynergyLatencyMode = .ultraLow,
        enableAudio: Bool = true
    ) -> ScrcpySession? {
        let clean = Self.cleanHost(host)
        guard !clean.isEmpty, port > 0 else { return nil }

        let clampedFps = max(30, min(120, maxFPS))
        let model = ScrcpySessionModel(host: "adb://\(clean)", port: "\(port)")
        model.sessionName = (packageName?.isEmpty == false) ? "\(alias) · 应用" : alias

        switch latencyMode {
        case .ultraLow:
            model.adbOptions.videoCodec = .h264
            model.adbOptions.bitRate = clampedFps >= 120 ? "8M" : (clampedFps >= 90 ? "6M" : "5M")
            model.adbOptions.displayWidth = "864"
            model.adbOptions.displayHeight = "1920"
            model.adbOptions.displayDPI = "360"
            model.adbOptions.customFlags["video-codec-options"] = "low-latency=1,priority=0,i-frame-interval=1"
        case .balanced:
            model.adbOptions.videoCodec = .h264
            model.adbOptions.bitRate = clampedFps >= 120 ? "12M" : (clampedFps >= 90 ? "10M" : "8M")
            model.adbOptions.displayWidth = "1080"
            model.adbOptions.displayHeight = "2400"
            model.adbOptions.displayDPI = "420"
            model.adbOptions.customFlags["video-codec-options"] = "low-latency=1,priority=0,i-frame-interval=2"
        case .hevc:
            model.adbOptions.videoCodec = .h265
            model.adbOptions.bitRate = clampedFps >= 120 ? "14M" : (clampedFps >= 90 ? "10M" : "8M")
            model.adbOptions.displayWidth = "1080"
            model.adbOptions.displayHeight = "2400"
            model.adbOptions.displayDPI = "420"
        }

        model.adbOptions.maxFPS = "\(clampedFps)"
        model.adbOptions.enableAudio = enableAudio
        model.adbOptions.audioCodec = .opus
        if enableAudio {
            model.adbOptions.customFlags["audio-buffer"] = "40"
            model.adbOptions.customFlags["audio-output-buffer"] = "5"
        }
        model.adbOptions.enableClipboardSync = enableClipboardSync
        model.adbOptions.startNewDisplay = virtualDisplay
        model.adbOptions.turnScreenOff = turnScreenOff
        model.adbOptions.enableHardwareDecoding = true
        if let pkg = packageName, !pkg.isEmpty {
            model.adbOptions.customFlags["start-app"] = pkg
        }
        return ScrcpySession(sessionModel: model)
    }

    private func ensureLocalAdbPublicKey() -> String? {
        let client = ADBClient.shared()
        if !client.adbKeyPairExists() {
            _ = client.generateNewADBKeyPair()
        }
        guard client.adbKeyPairExists() else { return nil }
        let key = client.readADBPublicKey().trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    func pairWirelessDebugging(host: String, port: String, code: String, completion: @escaping (Bool, String) -> Void) {
        let cleanHost = Self.cleanHost(host)
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanPort.isEmpty, !cleanCode.isEmpty else {
            completion(false, "请填写完整的 IP、配对端口与 6 位配对码")
            return
        }
        ADBClient.shared().executeADBCommandAsync(["pair", "\(cleanHost):\(cleanPort)", cleanCode]) { output, returnCode in
            DispatchQueue.main.async {
                let text = (output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let ok = returnCode == 0 || text.lowercased().contains("successfully paired")
                completion(ok, text.isEmpty ? (ok ? "无线调试配对成功" : "配对失败 (code=\(returnCode))") : text)
            }
        }
    }

    // MARK: - URLSessionDelegate & Merge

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

    private func upsertRawAdbTls(host: String, tlsPort: Int) {
        DispatchQueue.main.async {
            if let idx = self.devices.firstIndex(where: { $0.host == host }) {
                self.devices[idx].adbTlsPort = tlsPort
                self.devices[idx].lastSeen = Date()
            } else {
                self.devices.append(
                    DiscoveredAndroidDevice(
                        id: host,
                        alias: "Android (\(host))",
                        model: "Android Wireless Debugging",
                        host: host,
                        adbTlsPort: tlsPort,
                        adbPairingPort: 0,
                        localSendPort: 53317,
                        battery: -1,
                        apps: [],
                        isAppleLinkCompanion: false,
                        lastSeen: Date()
                    )
                )
            }
        }
    }

    private func upsertRawAdbPairing(host: String, pairingPort: Int) {
        DispatchQueue.main.async {
            if let idx = self.devices.firstIndex(where: { $0.host == host }) {
                self.devices[idx].adbPairingPort = pairingPort
                self.devices[idx].lastSeen = Date()
            } else {
                self.devices.append(
                    DiscoveredAndroidDevice(
                        id: host,
                        alias: "Android (\(host))",
                        model: "Android Wireless Debugging",
                        host: host,
                        adbTlsPort: 0,
                        adbPairingPort: pairingPort,
                        localSendPort: 53317,
                        battery: -1,
                        apps: [],
                        isAppleLinkCompanion: false,
                        lastSeen: Date()
                    )
                )
            }
        }
    }

    private func mergeDevice(_ incoming: DiscoveredAndroidDevice) {
        if let idx = devices.firstIndex(where: { $0.host == incoming.host }) {
            var existing = devices[idx]
            existing.alias = incoming.alias
            existing.model = incoming.model
            if incoming.adbTlsPort > 0 { existing.adbTlsPort = incoming.adbTlsPort }
            existing.localSendPort = incoming.localSendPort
            existing.battery = incoming.battery
            existing.apps = incoming.apps
            existing.isAppleLinkCompanion = true
            existing.lastSeen = incoming.lastSeen
            devices[idx] = existing
        } else {
            devices.append(incoming)
        }
    }

    private static func cleanHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let noZone = trimmed.components(separatedBy: "%").first ?? trimmed
        if noZone.contains(":") || noZone == "127.0.0.1" { return "" }
        return noZone
    }
}
