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
    var localSendPort: Int
    var battery: Int
    var apps: [SynergyAppItem]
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

final class AppleLinkDiscoveryManager: NSObject, ObservableObject, URLSessionDelegate {
    static let shared = AppleLinkDiscoveryManager()

    @Published var devices: [DiscoveredAndroidDevice] = []
    @Published var isScanning: Bool = false

    private var appleLinkBrowser: NWBrowser?
    private var adbTlsBrowser: NWBrowser?
    private let queue = DispatchQueue(label: "com.applelink.ios.discovery")
    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    func startDiscovery() {
        stopDiscovery()
        DispatchQueue.main.async { self.isScanning = true }

        let params = NWParameters()
        params.includePeerToPeer = true

        // 1. Discover AppleLink Android companion (_applelink._tcp)
        let alBrowser = NWBrowser(for: .bonjour(type: "_applelink._tcp", domain: "local."), using: params)
        alBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                self?.resolveEndpoint(result.endpoint, isAdbTls: false)
            }
        }
        alBrowser.start(queue: queue)
        appleLinkBrowser = alBrowser

        // 2. Discover native Android Wireless Debugging TLS (_adb-tls-connect._tcp)
        let adbBrowser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: "local."), using: params)
        adbBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            for result in results {
                self?.resolveEndpoint(result.endpoint, isAdbTls: true)
            }
        }
        adbBrowser.start(queue: queue)
        adbTlsBrowser = adbBrowser
    }

    func stopDiscovery() {
        appleLinkBrowser?.cancel()
        adbTlsBrowser?.cancel()
        appleLinkBrowser = nil
        adbTlsBrowser = nil
        DispatchQueue.main.async { self.isScanning = false }
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint, isAdbTls: Bool) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state,
               let remote = conn.currentPath?.remoteEndpoint,
               case let .hostPort(host, port) = remote {
                let hostStr = Self.cleanHost("\(host)")
                let portInt = Int(port.rawValue)
                conn.cancel()
                if isAdbTls {
                    self?.upsertRawAdbTls(host: hostStr, tlsPort: portInt)
                } else {
                    self?.fetchSynergySnapshot(host: hostStr, port: portInt)
                }
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: queue)
    }

    private func fetchSynergySnapshot(host: String, port: Int) {
        func tryFetch(_ protos: [String]) {
            guard let proto = protos.first,
                  let url = URL(string: "\(proto)://\(host):\(port)/api/applelink/v1/synergy") else { return }
            urlSession.dataTask(with: url) { [weak self] data, _, err in
                if err == nil,
                   let data = data,
                   let snap = try? JSONDecoder().decode(SynergySnapshotResponse.self, from: data) {
                    let resolvedHost = snap.ip.isEmpty ? host : snap.ip
                    let dev = DiscoveredAndroidDevice(
                        id: resolvedHost,
                        alias: snap.alias,
                        model: snap.model,
                        host: resolvedHost,
                        adbTlsPort: snap.adbTlsPort,
                        localSendPort: snap.localSendPort,
                        battery: snap.battery,
                        apps: snap.apps,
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
        tryFetch(["https", "http"])
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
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
                        localSendPort: 53317,
                        battery: -1,
                        apps: [],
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
            existing.lastSeen = incoming.lastSeen
            devices[idx] = existing
        } else {
            devices.append(incoming)
        }
    }

    func launchSynergySession(
        device: DiscoveredAndroidDevice,
        packageName: String? = nil,
        virtualDisplay: Bool = true,
        turnScreenOff: Bool = true
    ) {
        guard device.adbTlsPort > 0 else { return }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "video-codec", value: "h265"),
            URLQueryItem(name: "video-bit-rate", value: "8M"),
            URLQueryItem(name: "max-fps", value: "60"),
            URLQueryItem(name: "enable-audio", value: "true"),
            URLQueryItem(name: "audio-codec", value: "opus"),
            URLQueryItem(name: "clipboard-sync", value: "true"),
        ]
        if virtualDisplay {
            items.append(URLQueryItem(name: "start-new-display", value: "true"))
            items.append(URLQueryItem(name: "display-width", value: "1080"))
            items.append(URLQueryItem(name: "display-height", value: "2400"))
            items.append(URLQueryItem(name: "display-dpi", value: "420"))
        }
        if let pkg = packageName, !pkg.isEmpty {
            items.append(URLQueryItem(name: "start-app", value: pkg))
        }
        if turnScreenOff {
            items.append(URLQueryItem(name: "turn-screen-off", value: "true"))
        }
        var comps = URLComponents()
        comps.scheme = "scrcpy2"
        comps.host = device.host
        comps.port = device.adbTlsPort
        comps.queryItems = items
        if let url = comps.url {
            _ = AppSchemeManagerV2.shared.handleURL(url)
        }
    }

    private static func cleanHost(_ raw: String) -> String {
        if let pct = raw.firstIndex(of: "%") {
            return String(raw[..<pct])
        }
        return raw
    }
}
