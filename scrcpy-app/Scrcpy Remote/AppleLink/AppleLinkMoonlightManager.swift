import CommonCrypto
import Foundation
import Security
import UIKit

// MARK: - Saved Host & Stream Models

struct MoonlightRemoteHost: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Raw IPv4, IPv6 (without brackets), or DDNS domain name (re-resolved fresh on each connect).
    var address: String
    var httpPort: Int
    var httpsPort: Int
    var uniqueId: String?
    var isPaired: Bool
    var isManual: Bool
    var lastConnectedAt: TimeInterval?

    var displayEndpoint: String {
        if address.contains(":") {
            return "[\(address)]:\(httpPort)"
        }
        return "\(address):\(httpPort)"
    }
}

struct MoonlightServerInfo {
    let hostname: String
    let uniqueId: String
    let appVersion: String
    let gfeVersion: String
    let httpsPort: Int
    let pairStatus: Bool
    let codecModeSupport: Int
    let currentGame: Int
}

struct MoonlightLaunchSession: Identifiable {
    let id = UUID()
    let host: MoonlightRemoteHost
    let serverInfo: MoonlightServerInfo
    let rtspSessionUrl: String
    let width: Int
    let height: Int
    let fps: Int
    let bitrateKbps: Int
    let riKey: Data
    let riKeyId: UInt32
    let enableHevc: Bool
    let enableAudio: Bool
}

// MARK: - Address / DDNS / IPv6 Helper

enum MoonlightAddressParser {
    /// Parses user input such as:
    /// - `192.168.5.3`
    /// - `192.168.5.3:47989`
    /// - `240e:390::1`
    /// - `[240e:390::1]:47989`
    /// - `home.ddns.net`
    /// - `home.ddns.net:47989`
    static func parse(_ rawInput: String, defaultPort: Int = 47989) -> (address: String, port: Int)? {
        var s = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        for prefix in ["https://", "http://", "rtsp://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
            }
        }
        if let slash = s.firstIndex(of: "/") {
            s = String(s[..<slash])
        }
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            let addr = String(s[s.index(after: s.startIndex)..<close]).trimmingCharacters(in: .whitespaces)
            guard !addr.isEmpty else { return nil }
            let rest = String(s[s.index(after: close)...])
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()), (1...65535).contains(p) {
                return (addr, p)
            }
            return (addr, defaultPort)
        }
        let colonCount = s.filter { $0 == ":" }.count
        if colonCount >= 2 {
            // Bare IPv6 address without brackets
            return (s, defaultPort)
        }
        if colonCount == 1, let idx = s.lastIndex(of: ":") {
            let hostPart = String(s[..<idx]).trimmingCharacters(in: .whitespaces)
            let portPart = String(s[s.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            if !hostPart.isEmpty, let p = Int(portPart), (1...65535).contains(p) {
                return (hostPart, p)
            }
        }
        return (s, defaultPort)
    }

    static func makeURL(scheme: String, address: String, port: Int, path: String, query: String? = nil) -> URL? {
        let hostFormatted = address.contains(":") ? "[\(address)]" : address
        var full = "\(scheme)://\(hostFormatted):\(port)\(path)"
        if let q = query, !q.isEmpty {
            full += "?\(q)"
        }
        return URL(string: full)
    }

    /// Rewrites an RTSP URL returned by the host (which may contain its LAN IP) to use the
    /// controller's actual target address (e.g., DDNS domain, public IPv6, or tunnel IP).
    static func rewriteRtspUrl(_ rawRtsp: String, targetAddress: String) -> String {
        let port: Int
        if let comps = URLComponents(string: rawRtsp), let p = comps.port {
            port = p
        } else {
            port = 48010
        }
        let formattedHost = targetAddress.contains(":") ? "[\(targetAddress)]" : targetAddress
        return "rtsp://\(formattedHost):\(port)"
    }
}

// MARK: - Pure iOS Keychain RSA-2048 X.509 mTLS Identity (Zero OpenSSL Dependency)

final class MoonlightClientIdentity {
    static let shared = MoonlightClientIdentity()

    private let keyTag = "com.applelink.moonlight.client.rsa2048.v1".data(using: .utf8)!
    private let certDerKey = "applelink_ml_client_cert_der_v1"
    private let certSigKey = "applelink_ml_client_cert_sig_v1"
    private let uidKey = "applelink_ml_client_uid_v1"

    private(set) var uniqueId: String = ""
    private(set) var certPemData: Data = Data()
    private(set) var certSignature: Data = Data()
    private(set) var privateKey: SecKey?
    private(set) var identity: SecIdentity?

    private init() {
        ensureLoaded()
    }

    func ensureLoaded() {
        let defaults = UserDefaults.standard
        if let existingUid = defaults.string(forKey: uidKey), existingUid.count == 16 {
            uniqueId = existingUid
        } else {
            var bytes = [UInt8](repeating: 0, count: 8)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            uniqueId = bytes.map { String(format: "%02X", $0) }.joined()
            defaults.set(uniqueId, forKey: uidKey)
        }

        if let priv = loadPrivateKey(),
           let der = defaults.data(forKey: certDerKey),
           let sig = defaults.data(forKey: certSigKey) {
            privateKey = priv
            certSignature = sig
            certPemData = Self.derToPem(der)
            identity = ensureKeychainIdentity(certDer: der)
            if identity != nil { return }
        }

        generateFreshIdentity()
    }

    private func loadPrivateKey() -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecReturnRef as String: true,
        ]
        var out: CFTypeRef?
        let st = SecItemCopyMatching(query as CFDictionary, &out)
        if st == errSecSuccess, let ref = out {
            return (ref as! SecKey)
        }
        return nil
    }

    private func generateFreshIdentity() {
        // Delete any old key/cert entries first
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
        ] as CFDictionary)

        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            ],
        ]
        var err: Unmanaged<CFError>?
        guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &err),
              let pub = SecKeyCopyPublicKey(priv),
              let pubPkcs1 = SecKeyCopyExternalRepresentation(pub, &err) as Data? else {
            return
        }

        guard let (der, sig) = buildSelfSignedX509(privateKey: priv, publicKeyPkcs1: pubPkcs1) else {
            return
        }

        privateKey = priv
        certSignature = sig
        certPemData = Self.derToPem(der)
        UserDefaults.standard.set(der, forKey: certDerKey)
        UserDefaults.standard.set(sig, forKey: certSigKey)
        identity = ensureKeychainIdentity(certDer: der)
    }

    private func ensureKeychainIdentity(certDer: Data) -> SecIdentity? {
        guard let cert = SecCertificateCreateWithData(nil, certDer as CFData) else { return nil }
        let addCert: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert,
            kSecAttrLabel as String: "AppleLink Moonlight Client",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let addStatus = SecItemAdd(addCert as CFDictionary, nil)
        if addStatus != errSecSuccess && addStatus != errSecDuplicateItem {
            return nil
        }

        let idQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrApplicationTag as String: keyTag,
            kSecReturnRef as String: true,
        ]
        var out: CFTypeRef?
        if SecItemCopyMatching(idQuery as CFDictionary, &out) == errSecSuccess, let ref = out {
            return (ref as! SecIdentity)
        }
        // Fallback: match by label across identities
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        if SecItemCopyMatching(listQuery as CFDictionary, &out) == errSecSuccess,
           let items = out as? [SecIdentity] {
            for cand in items {
                var c: SecCertificate?
                if SecIdentityCopyCertificate(cand, &c) == errSecSuccess,
                   let c = c,
                   (SecCertificateCopyData(c) as Data) == certDer {
                    return cand
                }
            }
        }
        return nil
    }

    func signSha256Rsa(_ data: Data) -> Data? {
        guard let priv = privateKey else { return nil }
        var err: Unmanaged<CFError>?
        return SecKeyCreateSignature(priv, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, &err) as Data?
    }

    private static func derToPem(_ der: Data) -> Data {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let pem = "-----BEGIN CERTIFICATE-----\n\(b64)\n-----END CERTIFICATE-----\n"
        return Data(pem.utf8)
    }

    // ---- Minimal ASN.1 DER X.509 v3 Builder ----

    private func buildSelfSignedX509(privateKey: SecKey, publicKeyPkcs1: Data) -> (Data, Data)? {
        func derLen(_ n: Int) -> [UInt8] {
            if n < 0x80 { return [UInt8(n)] }
            if n < 0x100 { return [0x81, UInt8(n)] }
            return [0x82, UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
        }
        func derWrap(_ tag: UInt8, _ body: Data) -> Data {
            var out = Data([tag])
            out.append(contentsOf: derLen(body.count))
            out.append(body)
            return out
        }
        func derInt(_ raw: Data) -> Data {
            var b = raw
            while b.count > 1 && b.first == 0 { b.removeFirst() }
            if (b.first ?? 0) & 0x80 != 0 { b.insert(0, at: 0) }
            return derWrap(0x02, b)
        }
        func derBitString(_ raw: Data) -> Data {
            var b = Data([0x00])
            b.append(raw)
            return derWrap(0x03, b)
        }
        func derSeq(_ parts: [Data]) -> Data {
            var body = Data()
            for p in parts { body.append(p) }
            return derWrap(0x30, body)
        }

        // OIDs
        let oidSha256Rsa = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])
        let oidRsaEnc = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
        let oidCN = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let derNull = Data([0x05, 0x00])

        let algSha256Rsa = derSeq([oidSha256Rsa, derNull])
        let algRsaEnc = derSeq([oidRsaEnc, derNull])

        var serialBytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, serialBytes.count, &serialBytes)
        serialBytes[0] = (serialBytes[0] & 0x7F) | 0x01
        let serial = derInt(Data(serialBytes))

        let version = derWrap(0xA0, derInt(Data([0x02]))) // v3
        let cnAttr = derSeq([oidCN, derWrap(0x0C, Data("AppleLink iOS".utf8))])
        let name = derSeq([derWrap(0x31, cnAttr)])

        let notBefore = derWrap(0x17, Data("240101000000Z".utf8))
        let notAfter = derWrap(0x17, Data("491231235959Z".utf8))
        let validity = derSeq([notBefore, notAfter])

        let spki = derSeq([algRsaEnc, derBitString(publicKeyPkcs1)])
        let tbs = derSeq([version, serial, algSha256Rsa, name, validity, name, spki])

        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, tbs as CFData, &err) as Data? else {
            return nil
        }
        let cert = derSeq([tbs, algSha256Rsa, derBitString(sig)])
        return (cert, sig)
    }
}

// MARK: - mTLS URLSession Delegate

private final class MoonlightTLSDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        if method == NSURLAuthenticationMethodClientCertificate {
            if let id = MoonlightClientIdentity.shared.identity {
                completionHandler(.useCredential, URLCredential(identity: id, certificates: nil, persistence: .forSession))
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

// MARK: - Moonlight Host & Protocol Manager

final class AppleLinkMoonlightManager: ObservableObject {
    static let shared = AppleLinkMoonlightManager()

    private let savedHostsKey = "applelink_moonlight_saved_hosts_v1"
    private let tlsDelegate = MoonlightTLSDelegate()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 180
        return URLSession(configuration: cfg, delegate: tlsDelegate, delegateQueue: nil)
    }()

    @Published var savedHosts: [MoonlightRemoteHost] = []
    @Published var isBusy: Bool = false
    @Published var busyMessage: String?
    @Published var activePairingPin: String?
    @Published var activePairingHostName: String?
    @Published var lastError: String?
    @Published var pendingQuickConnectHostId: String?

    private init() {
        loadSavedHosts()
        MoonlightClientIdentity.shared.ensureLoaded()
    }

    // ---- Host Persistence ----

    private func loadSavedHosts() {
        guard let data = UserDefaults.standard.data(forKey: savedHostsKey),
              let list = try? JSONDecoder().decode([MoonlightRemoteHost].self, from: data) else {
            savedHosts = []
            return
        }
        savedHosts = list
    }

    private func persistHosts() {
        if let data = try? JSONEncoder().encode(savedHosts) {
            UserDefaults.standard.set(data, forKey: savedHostsKey)
        }
    }

    func upsertHost(name: String, rawAddress: String, portOverride: Int? = nil, isManual: Bool = true) -> MoonlightRemoteHost? {
        guard let parsed = MoonlightAddressParser.parse(rawAddress, defaultPort: portOverride ?? 47989) else {
            return nil
        }
        let port = portOverride ?? parsed.port
        let httpsPort = (port == 47989) ? 47984 : max(1, port - 5)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? parsed.address : cleanName

        if let idx = savedHosts.firstIndex(where: { $0.address.lowercased() == parsed.address.lowercased() && $0.httpPort == port }) {
            savedHosts[idx].name = finalName
            savedHosts[idx].isManual = savedHosts[idx].isManual || isManual
            persistHosts()
            return savedHosts[idx]
        }

        let host = MoonlightRemoteHost(
            id: UUID().uuidString,
            name: finalName,
            address: parsed.address,
            httpPort: port,
            httpsPort: httpsPort,
            uniqueId: nil,
            isPaired: false,
            isManual: isManual,
            lastConnectedAt: nil
        )
        savedHosts.insert(host, at: 0)
        persistHosts()
        return host
    }

    func removeHost(_ host: MoonlightRemoteHost) {
        savedHosts.removeAll { $0.id == host.id }
        persistHosts()
    }

    @MainActor
    func requestQuickConnect(name: String, address: String, port: Int = 47989) {
        if let saved = upsertHost(name: name, rawAddress: address, portOverride: port, isManual: false) {
            pendingQuickConnectHostId = saved.id
        }
    }

    func markHostInfo(_ host: MoonlightRemoteHost, info: MoonlightServerInfo) {
        if let idx = savedHosts.firstIndex(where: { $0.id == host.id || ($0.address.lowercased() == host.address.lowercased() && $0.httpPort == host.httpPort) }) {
            savedHosts[idx].uniqueId = info.uniqueId
            savedHosts[idx].httpsPort = info.httpsPort
            savedHosts[idx].isPaired = info.pairStatus
            if savedHosts[idx].name == savedHosts[idx].address && !info.hostname.isEmpty {
                savedHosts[idx].name = info.hostname
            }
            persistHosts()
        }
    }

    // ---- Server Info ----

    func fetchServerInfo(address: String, httpPort: Int, httpsPort: Int? = nil) async throws -> MoonlightServerInfo {
        let uid = MoonlightClientIdentity.shared.uniqueId
        // Try HTTPS first to get accurate PairStatus via client cert; fallback to HTTP
        let hp = httpsPort ?? (httpPort == 47989 ? 47984 : max(1, httpPort - 5))
        if let httpsUrl = MoonlightAddressParser.makeURL(scheme: "https", address: address, port: hp, path: "/serverinfo", query: "uniqueid=\(uid)"),
           let xml = try? await httpGetString(httpsUrl, timeout: 5) {
            if let parsed = parseServerInfoXml(xml, fallbackHttpsPort: hp) {
                return parsed
            }
        }
        guard let httpUrl = MoonlightAddressParser.makeURL(scheme: "http", address: address, port: httpPort, path: "/serverinfo", query: "uniqueid=\(uid)") else {
            throw NSError(domain: "AppleLinkMoonlight", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的主机地址：\(address)"])
        }
        let xml = try await httpGetString(httpUrl, timeout: 8)
        guard let parsed = parseServerInfoXml(xml, fallbackHttpsPort: hp) else {
            throw NSError(domain: "AppleLinkMoonlight", code: -2, userInfo: [NSLocalizedDescriptionKey: "服务器返回格式异常，请确认 47989 端口已开放"])
        }
        return parsed
    }

    // ---- 5-Step Pairing ----

    @MainActor
    func pairHost(_ host: MoonlightRemoteHost) async -> Bool {
        lastError = nil
        isBusy = true
        busyMessage = "正在与 \(host.name) 发起配对…"
        let pin = String(format: "%04d", Int.random(in: 0...9999))
        activePairingPin = pin
        activePairingHostName = host.name

        defer {
            isBusy = false
            busyMessage = nil
            activePairingPin = nil
            activePairingHostName = nil
        }

        do {
            let info = try await fetchServerInfo(address: host.address, httpPort: host.httpPort, httpsPort: host.httpsPort)
            markHostInfo(host, info: info)
            if info.pairStatus {
                return true
            }

            let id = MoonlightClientIdentity.shared
            let uid = id.uniqueId
            let devName = (UIDevice.current.name).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "iPhone"

            // Step 1: getservercert (blocks on host until user enters PIN)
            let salt = randomBytes(16)
            let certHex = hexEncode(id.certPemData)
            let q1 = "uniqueid=\(uid)&devicename=\(devName)&updateState=1&phrase=getservercert&salt=\(hexEncode(salt))&clientcert=\(certHex)"
            guard let u1 = MoonlightAddressParser.makeURL(scheme: "http", address: host.address, port: host.httpPort, path: "/pair", query: q1) else {
                throw pairError("地址格式无效")
            }
            let r1 = try await httpGetString(u1, timeout: 180)
            guard xmlTag(r1, "paired") == "1", let plainCertHex = xmlTag(r1, "plaincert"), !plainCertHex.isEmpty else {
                throw pairError(xmlAttr(r1, "status_message") ?? "配对已取消或被拒绝")
            }

            var saltPin = Data(salt)
            saltPin.append(contentsOf: pin.utf8)
            let aesKey = sha256(saltPin).prefix(16)

            // Step 2: clientchallenge
            let clientChallenge = randomBytes(16)
            let encChallenge = try aesEcb(encrypt: true, key: Data(aesKey), data: clientChallenge)
            let q2 = "uniqueid=\(uid)&devicename=\(devName)&updateState=1&clientchallenge=\(hexEncode(encChallenge))"
            guard let u2 = MoonlightAddressParser.makeURL(scheme: "http", address: host.address, port: host.httpPort, path: "/pair", query: q2) else {
                throw pairError("地址格式无效")
            }
            let r2 = try await httpGetString(u2, timeout: 15)
            guard xmlTag(r2, "paired") == "1",
                  let challengeRespHex = xmlTag(r2, "challengeresponse"),
                  let challengeRespEnc = hexDecode(challengeRespHex) else {
                throw pairError("配对挑战失败，请检查 PIN 是否输入正确")
            }
            let challengeRespDec = try aesEcb(encrypt: false, key: Data(aesKey), data: challengeRespEnc)
            guard challengeRespDec.count >= 48 else {
                throw pairError("服务器挑战响应长度异常")
            }
            let serverChallenge = challengeRespDec.subdata(in: 32..<48)

            // Step 3: serverchallengeresp
            let clientSecret = randomBytes(16)
            var hashInput = Data()
            hashInput.append(serverChallenge)
            hashInput.append(id.certSignature)
            hashInput.append(clientSecret)
            let clientHash = sha256(hashInput)
            let encClientHash = try aesEcb(encrypt: true, key: Data(aesKey), data: clientHash)
            let q3 = "uniqueid=\(uid)&devicename=\(devName)&updateState=1&serverchallengeresp=\(hexEncode(encClientHash))"
            guard let u3 = MoonlightAddressParser.makeURL(scheme: "http", address: host.address, port: host.httpPort, path: "/pair", query: q3) else {
                throw pairError("地址格式无效")
            }
            let r3 = try await httpGetString(u3, timeout: 15)
            guard xmlTag(r3, "paired") == "1" else {
                throw pairError("PIN 校验失败，请重试")
            }

            // Step 4: clientpairingsecret
            guard let clientSig = id.signSha256Rsa(clientSecret) else {
                throw pairError("客户端密钥签名失败")
            }
            var pairingSecret = Data(clientSecret)
            pairingSecret.append(clientSig)
            let q4 = "uniqueid=\(uid)&devicename=\(devName)&updateState=1&clientpairingsecret=\(hexEncode(pairingSecret))"
            guard let u4 = MoonlightAddressParser.makeURL(scheme: "http", address: host.address, port: host.httpPort, path: "/pair", query: q4) else {
                throw pairError("地址格式无效")
            }
            let r4 = try await httpGetString(u4, timeout: 15)
            guard xmlTag(r4, "paired") == "1" else {
                throw pairError("配对密钥确认失败（请检查 PIN 是否一致）")
            }

            // Step 5: HTTPS pairchallenge (verify mTLS)
            let q5 = "uniqueid=\(uid)&devicename=\(devName)&updateState=1&phrase=pairchallenge"
            if let u5 = MoonlightAddressParser.makeURL(scheme: "https", address: host.address, port: info.httpsPort, path: "/pair", query: q5) {
                let r5 = try await httpGetString(u5, timeout: 12)
                guard xmlTag(r5, "paired") == "1" else {
                    throw pairError("HTTPS 证书校验未通过")
                }
            }

            let updatedInfo = MoonlightServerInfo(
                hostname: info.hostname,
                uniqueId: info.uniqueId,
                appVersion: info.appVersion,
                gfeVersion: info.gfeVersion,
                httpsPort: info.httpsPort,
                pairStatus: true,
                codecModeSupport: info.codecModeSupport,
                currentGame: info.currentGame
            )
            markHostInfo(host, info: updatedInfo)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // ---- Launch / Cancel Stream ----

    @MainActor
    func prepareLaunch(
        host: MoonlightRemoteHost,
        width: Int,
        height: Int,
        fps: Int,
        bitrateMbps: Int,
        enableHevc: Bool,
        enableAudio: Bool
    ) async -> MoonlightLaunchSession? {
        lastError = nil
        isBusy = true
        busyMessage = "正在连接 \(host.name)…"
        defer {
            isBusy = false
            busyMessage = nil
        }

        do {
            let info = try await fetchServerInfo(address: host.address, httpPort: host.httpPort, httpsPort: host.httpsPort)
            markHostInfo(host, info: info)
            if !info.pairStatus {
                lastError = "NEED_PAIR"
                return nil
            }

            let riKey = randomBytes(16)
            let riKeyId = UInt32.random(in: 1...UInt32(Int32.max))
            let uid = MoonlightClientIdentity.shared.uniqueId
            let evenW = max(360, width & ~1)
            let evenH = max(360, height & ~1)
            let verb = (info.currentGame != 0) ? "/resume" : "/launch"
            let query = "uniqueid=\(uid)&appid=1&mode=\(evenW)x\(evenH)x\(fps)&additionalStates=1&sops=0&rikey=\(hexEncode(riKey))&rikeyid=\(riKeyId)&localAudioPlayMode=0&surroundAudioInfo=196610&remoteControllersBitmap=0&gcmap=0&gcpersist=0"

            guard let url = MoonlightAddressParser.makeURL(scheme: "https", address: host.address, port: info.httpsPort, path: verb, query: query) else {
                throw pairError("无效的连接地址")
            }
            let xml = try await httpGetString(url, timeout: 15)
            let rawRtsp = xmlTag(xml, "sessionUrl0") ?? "rtsp://\(host.address):48010"
            // Rewrite RTSP host to targetAddress so DDNS / IPv6 / NAT / FRP always reaches the host
            let effectiveRtsp = MoonlightAddressParser.rewriteRtspUrl(rawRtsp, targetAddress: host.address)

            var updatedHost = host
            updatedHost.httpsPort = info.httpsPort
            updatedHost.isPaired = true
            updatedHost.lastConnectedAt = Date().timeIntervalSince1970
            if let idx = savedHosts.firstIndex(where: { $0.id == host.id }) {
                savedHosts[idx].lastConnectedAt = updatedHost.lastConnectedAt
                persistHosts()
            }

            return MoonlightLaunchSession(
                host: updatedHost,
                serverInfo: info,
                rtspSessionUrl: effectiveRtsp,
                width: evenW,
                height: evenH,
                fps: fps,
                bitrateKbps: max(2000, bitrateMbps * 1000),
                riKey: riKey,
                riKeyId: riKeyId,
                enableHevc: enableHevc,
                enableAudio: enableAudio
            )
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func cancelRemoteSession(host: MoonlightRemoteHost) {
        let uid = MoonlightClientIdentity.shared.uniqueId
        guard let url = MoonlightAddressParser.makeURL(scheme: "https", address: host.address, port: host.httpsPort, path: "/cancel", query: "uniqueid=\(uid)") else {
            return
        }
        Task.detached { [weak self] in
            _ = try? await self?.httpGetString(url, timeout: 4)
        }
    }

    // ---- HTTP & XML Helpers ----

    private func httpGetString(_ url: URL, timeout: TimeInterval) async throws -> String {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "AppleLinkMoonlight", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func parseServerInfoXml(_ xml: String, fallbackHttpsPort: Int) -> MoonlightServerInfo? {
        guard xml.contains("<root") else { return nil }
        let hostname = xmlTag(xml, "hostname") ?? "AppleLink Host"
        let uniqueId = xmlTag(xml, "uniqueid") ?? ""
        let appVersion = xmlTag(xml, "appversion") ?? "7.1.431.0"
        let gfeVersion = xmlTag(xml, "GfeVersion") ?? "3.23.0.74"
        let httpsPort = Int(xmlTag(xml, "HttpsPort") ?? "") ?? fallbackHttpsPort
        let pairStatus = (xmlTag(xml, "PairStatus") == "1")
        let codecSupport = Int(xmlTag(xml, "ServerCodecModeSupport") ?? "") ?? 259
        let currentGame = Int(xmlTag(xml, "currentgame") ?? "") ?? 0
        return MoonlightServerInfo(
            hostname: hostname,
            uniqueId: uniqueId,
            appVersion: appVersion,
            gfeVersion: gfeVersion,
            httpsPort: httpsPort,
            pairStatus: pairStatus,
            codecModeSupport: codecSupport,
            currentGame: currentGame
        )
    }

    private func xmlTag(_ xml: String, _ tag: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let r1 = xml.range(of: open), let r2 = xml.range(of: close, range: r1.upperBound..<xml.endIndex) else {
            return nil
        }
        return String(xml[r1.upperBound..<r2.lowerBound])
    }

    private func xmlAttr(_ xml: String, _ attr: String) -> String? {
        let needle = "\(attr)=\""
        guard let r1 = xml.range(of: needle), let r2 = xml.range(of: "\"", range: r1.upperBound..<xml.endIndex) else {
            return nil
        }
        return String(xml[r1.upperBound..<r2.lowerBound])
    }

    // ---- Crypto Helpers ----

    private func pairError(_ msg: String) -> NSError {
        NSError(domain: "AppleLinkMoonlight", code: -10, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    private func randomBytes(_ count: Int) -> Data {
        var b = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &b)
        return Data(b)
    }

    private func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA256(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }

    private func aesEcb(encrypt: Bool, key: Data, data: Data) throws -> Data {
        let paddedLen = ((data.count + kCCBlockSizeAES128 - 1) / kCCBlockSizeAES128) * kCCBlockSizeAES128
        var input = data
        if input.count < paddedLen {
            input.append(Data(count: paddedLen - input.count))
        }
        var out = Data(count: paddedLen)
        var outLen: size_t = 0
        let op = CCOperation(encrypt ? kCCEncrypt : kCCDecrypt)
        let status = out.withUnsafeMutableBytes { outBuf in
            input.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    CCCrypt(
                        op,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuf.baseAddress,
                        kCCKeySizeAES128,
                        nil,
                        inBuf.baseAddress,
                        input.count,
                        outBuf.baseAddress,
                        outBuf.count,
                        &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw pairError("AES 运算失败 (\(status))")
        }
        return out.prefix(outLen)
    }

    private func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func hexDecode(_ hex: String) -> Data? {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }
}
