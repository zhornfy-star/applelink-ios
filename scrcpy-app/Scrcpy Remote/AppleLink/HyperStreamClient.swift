import AVFoundation
import CoreMedia
import Darwin
import Foundation
import UIKit
import VideoToolbox

struct HyperStreamLaunchConfig: Identifiable, Hashable {
    let id = UUID().uuidString
    let host: String
    let httpPort: Int
    let alias: String
    let packageName: String?
    let width: Int
    let height: Int
    let dpi: Int
    let fps: Int
    let bitrate: Int
    let codec: String
    let virtualDisplay: Bool
    let turnScreenOff: Bool
    let enableAudio: Bool
    let enableFec: Bool
}

final class HyperStreamAudioPlayer {
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private let lock = NSLock()
    private var ringBuffer: [Int16]
    private let capacity = 48000 * 2 // 1s max storage, capped at 35ms active
    private let maxBufferedSamples = 3360 // 35ms @ 48kHz stereo
    private var writeIdx = 0
    private var readIdx = 0
    private var available = 0
    private var isStarted = false

    init() {
        self.ringBuffer = [Int16](repeating: 0, count: capacity)
    }

    func start() {
        guard !isStarted else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            // Non-fatal
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else { return }
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self = self else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            let samplesNeeded = frames * 2

            self.lock.lock()
            let toRead = min(samplesNeeded, self.available)
            if abl.count >= 2 {
                // Non-interleaved Float32 (standard AVAudioFormat)
                let left = abl[0].mData?.assumingMemoryBound(to: Float.self)
                let right = abl[1].mData?.assumingMemoryBound(to: Float.self)
                for f in 0..<frames {
                    if f * 2 + 1 < toRead {
                        let l = Float(self.ringBuffer[self.readIdx]) / 32768.0
                        self.readIdx = (self.readIdx + 1) % self.capacity
                        let r = Float(self.ringBuffer[self.readIdx]) / 32768.0
                        self.readIdx = (self.readIdx + 1) % self.capacity
                        left?[f] = l
                        right?[f] = r
                    } else {
                        left?[f] = 0
                        right?[f] = 0
                    }
                }
            } else if let buf = abl.first?.mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<samplesNeeded {
                    if i < toRead {
                        buf[i] = Float(self.ringBuffer[self.readIdx]) / 32768.0
                        self.readIdx = (self.readIdx + 1) % self.capacity
                    } else {
                        buf[i] = 0
                    }
                }
            }
            self.available -= toRead
            self.lock.unlock()
            return noErr
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        sourceNode = node
        do {
            try engine.start()
            isStarted = true
        } catch {
            isStarted = false
        }
    }

    func enqueuePcm16(_ data: Data) {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return }
        lock.lock()
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<sampleCount {
                let sample = Int16(littleEndian: ptr[i])
                ringBuffer[writeIdx] = sample
                writeIdx = (writeIdx + 1) % capacity
                if available < capacity {
                    available += 1
                } else {
                    readIdx = (readIdx + 1) % capacity
                }
            }
            if available > maxBufferedSamples {
                let drop = available - (maxBufferedSamples / 2)
                readIdx = (readIdx + drop) % capacity
                available -= drop
            }
        }
        lock.unlock()
    }

    func stop() {
        guard isStarted else { return }
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
        }
        sourceNode = nil
        isStarted = false
    }
}

final class HyperStreamClient: ObservableObject {
    @Published var isConnected = false
    @Published var statusMessage = "正在建立直连 UDP 通道..."
    @Published var errorMessage: String?
    @Published var fps: Int = 0
    @Published var rttMs: Double = 0
    @Published var bitrateMbps: Double = 0
    @Published var fecRecoveredCount: Int = 0
    @Published var streamSize: CGSize = CGSize(width: 864, height: 1920)
    @Published var isScreenOff: Bool = true

    weak var displayLayer: AVSampleBufferDisplayLayer?

    private var config: HyperStreamLaunchConfig?
    private var udpFd: Int32 = -1
    private var controlPort: UInt16 = 0
    private var serverAddr = sockaddr_in()
    private var isRunning = false
    private var recvThread: Thread?
    private var pingTimer: Timer?

    private let assembler = AlspFrameAssembler()
    private let audioPlayer = HyperStreamAudioPlayer()
    private var lastIdrRequestTime: CFTimeInterval = 0

    // VideoToolbox / FormatDescription state
    private var formatDesc: CMVideoFormatDescription?
    private var isHevc = false
    private var cachedVps: Data?
    private var cachedSps: Data?
    private var cachedPps: Data?
    private var frameTimestampCounter: Int64 = 0

    // Telemetry counters
    private var framesInWindow = 0
    private var bytesInWindow = 0
    private var lastTelemetryTime: CFTimeInterval = CACurrentMediaTime()

    private let httpSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 10
        return URLSession(configuration: cfg)
    }()

    func start(config: HyperStreamLaunchConfig) {
        stop()
        self.config = config
        self.isHevc = config.codec.lowercased() == "hevc"
        self.isScreenOff = config.turnScreenOff
        self.streamSize = CGSize(width: config.width, height: config.height)
        self.errorMessage = nil
        self.statusMessage = "正在初始化 UDP 端口..."

        guard let localPort = openAndBindUdpSocket() else {
            DispatchQueue.main.async {
                self.errorMessage = "无法绑定本地 UDP 端口"
            }
            return
        }

        let clientIp = LocalSendClientV2.resolveLocalIPv4()
        guard !clientIp.isEmpty else {
            closeSocket()
            DispatchQueue.main.async {
                self.errorMessage = "未检测到 Wi-Fi 局域网 IP"
            }
            return
        }

        assembler.reset()
        assembler.onPacketLoss = { [weak self] in
            self?.requestIdrThrottled()
        }

        let payload: [String: Any] = [
            "clientIp": clientIp,
            "videoPort": Int(localPort),
            "width": config.width,
            "height": config.height,
            "dpi": config.dpi,
            "fps": config.fps,
            "bitrate": config.bitrate,
            "codec": config.codec,
            "virtualDisplay": config.virtualDisplay,
            "turnScreenOff": config.turnScreenOff,
            "enableAudio": config.enableAudio,
            "enableFec": config.enableFec,
            "packageName": config.packageName ?? ""
        ]

        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else { return }

        DispatchQueue.main.async {
            self.statusMessage = "正在通过 Root 启动极速投屏守护进程..."
        }

        func tryStart(_ protos: [String], lastErr: String?) {
            guard let proto = protos.first,
                  let url = URL(string: "\(proto)://\(config.host):\(config.httpPort)/api/applelink/v1/stream/start") else {
                self.closeSocket()
                DispatchQueue.main.async {
                    self.errorMessage = lastErr ?? "无法连接安卓 HyperStream 服务"
                }
                return
            }

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 8
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.setValue("close", forHTTPHeaderField: "Connection")
            req.httpBody = bodyData

            httpSession.dataTask(with: req) { [weak self] data, _, err in
                guard let self = self else { return }
                if let err = err {
                    tryStart(Array(protos.dropFirst()), lastErr: err.localizedDescription)
                    return
                }
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["ok"] as? Bool) == true,
                      let ctrlPort = obj["controlPort"] as? Int, ctrlPort > 0 else {
                    let msg = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["message"] as? String)
                    tryStart(Array(protos.dropFirst()), lastErr: msg ?? "安卓端启动 HyperStream 失败")
                    return
                }

                let actualW = (obj["width"] as? Int) ?? config.width
                let actualH = (obj["height"] as? Int) ?? config.height
                self.configureServerAddress(host: config.host, port: UInt16(ctrlPort))
                self.isRunning = true

                if config.enableAudio {
                    self.audioPlayer.start()
                }

                let t = Thread { [weak self] in
                    self?.receiveLoop()
                }
                t.name = "ALSP-Recv"
                t.qualityOfService = .userInteractive
                self.recvThread = t
                t.start()

                DispatchQueue.main.async {
                    self.streamSize = CGSize(width: actualW, height: actualH)
                    self.isConnected = true
                    self.statusMessage = "极速直连已就绪"
                    self.startPingTimer()
                    self.sendControl(AlspControlBuilder.ping(clientTimeUs: Self.nowUs()))
                    self.sendControl(AlspControlBuilder.requestIdr())
                }
            }.resume()
        }

        tryStart(["http", "https"], lastErr: nil)
    }

    func stop() {
        let wasRunning = isRunning
        isRunning = false
        pingTimer?.invalidate()
        pingTimer = nil

        if wasRunning {
            sendControl(AlspControlBuilder.stop())
            if let cfg = config,
               let url = URL(string: "http://\(cfg.host):\(cfg.httpPort)/api/applelink/v1/stream/stop") {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 2
                httpSession.dataTask(with: req) { _, _, _ in }.resume()
            }
        }

        closeSocket()
        audioPlayer.stop()
        formatDesc = nil
        cachedVps = nil
        cachedSps = nil
        cachedPps = nil

        DispatchQueue.main.async {
            self.isConnected = false
        }
    }

    func sendTouch(
        actionMasked: UInt8,
        actionIndex: UInt8,
        pointers: [(id: UInt8, action: UInt8, normX: Float, normY: Float)]
    ) {
        guard isRunning else { return }
        sendControl(AlspControlBuilder.touch(actionMasked: actionMasked, actionIndex: actionIndex, pointers: pointers))
    }

    func sendKey(keyCode: Int32, action: Int32 = 2) {
        guard isRunning else { return }
        sendControl(AlspControlBuilder.key(keyCode: keyCode, action: action))
    }

    func sendText(_ text: String) {
        guard isRunning, !text.isEmpty else { return }
        sendControl(AlspControlBuilder.textInput(text))
    }

    func toggleScreenPower() {
        guard isRunning else { return }
        let nextOff = !isScreenOff
        isScreenOff = nextOff
        sendControl(AlspControlBuilder.setScreenPower(mode: nextOff ? 0 : 2))
    }

    func toggleOrientation() {
        guard isRunning else { return }
        let wantLandscape = streamSize.height > streamSize.width
        sendControl(AlspControlBuilder.setOrientation(landscape: wantLandscape))
    }

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isRunning else { return }
            self.sendControl(AlspControlBuilder.ping(clientTimeUs: Self.nowUs()))
        }
    }

    private func requestIdrThrottled() {
        let now = CACurrentMediaTime()
        if now - lastIdrRequestTime >= 0.12 {
            lastIdrRequestTime = now
            sendControl(AlspControlBuilder.requestIdr())
        }
    }

    private func openAndBindUdpSocket() -> UInt16? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        var rcvBuf: Int32 = 2 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            return nil
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gs = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard gs == 0 else {
            Darwin.close(fd)
            return nil
        }
        self.udpFd = fd
        return UInt16(bigEndian: bound.sin_port)
    }

    private func configureServerAddress(host: String, port: UInt16) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        self.serverAddr = addr
        self.controlPort = port
    }

    private func sendControl(_ data: Data) {
        let fd = udpFd
        guard fd >= 0, controlPort > 0 else { return }
        var dst = serverAddr
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = Darwin.sendto(fd, ptr, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func closeSocket() {
        let fd = udpFd
        udpFd = -1
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private func receiveLoop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while isRunning {
            let fd = udpFd
            if fd < 0 { break }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 {
                continue
            }
            let packet = Data(bytes: buf, count: n)
            guard let header = AlspServerHeader(data: packet) else { continue }
            let payload = packet.subdata(in: AlspConstants.serverHeaderSize..<packet.count)

            switch header.type {
            case AlspConstants.typeVideoData, AlspConstants.typeVideoFec:
                bytesInWindow += n
                if let frame = assembler.feed(header: header, payload: payload) {
                    if frame.recoveredByFec {
                        DispatchQueue.main.async {
                            self.fecRecoveredCount += 1
                        }
                    }
                    processEncodedFrame(frame)
                }

            case AlspConstants.typeAudioPcm:
                audioPlayer.enqueuePcm16(payload)

            case AlspConstants.typePong:
                let rtt = max(0.0, Double(Self.nowUs() - header.timestampUs) / 1000.0)
                if payload.count >= 8 {
                    let w = Int(Int32(bitPattern: payload.readUInt32BE(at: 0)))
                    let h = Int(Int32(bitPattern: payload.readUInt32BE(at: 4)))
                    DispatchQueue.main.async {
                        self.rttMs = self.rttMs == 0 ? rtt : (self.rttMs * 0.6 + rtt * 0.4)
                        if w > 0 && h > 0 && (Int(self.streamSize.width) != w || Int(self.streamSize.height) != h) {
                            self.streamSize = CGSize(width: w, height: h)
                        }
                    }
                } else {
                    DispatchQueue.main.async {
                        self.rttMs = self.rttMs == 0 ? rtt : (self.rttMs * 0.6 + rtt * 0.4)
                    }
                }

            default:
                break
            }

            let now = CACurrentMediaTime()
            let dt = now - lastTelemetryTime
            if dt >= 1.0 {
                let measuredFps = Int(round(Double(framesInWindow) / dt))
                let measuredMbps = (Double(bytesInWindow) * 8.0 / dt) / 1_000_000.0
                framesInWindow = 0
                bytesInWindow = 0
                lastTelemetryTime = now
                DispatchQueue.main.async {
                    self.fps = measuredFps
                    self.bitrateMbps = measuredMbps
                }
            }
        }
    }

    private func processEncodedFrame(_ frame: AlspCompletedFrame) {
        let useHevc = (frame.flags & AlspConstants.flagHevc) != 0
        if useHevc != isHevc {
            isHevc = useHevc
            formatDesc = nil
            cachedVps = nil
            cachedSps = nil
            cachedPps = nil
        }

        let nalUnits = splitAnnexBNalUnits(frame.payload)
        var vclNals: [Data] = []
        var paramsChanged = false

        for nal in nalUnits where !nal.isEmpty {
            let firstByte = nal[nal.startIndex]
            if isHevc {
                let nalType = (firstByte >> 1) & 0x3F
                if nalType == 32 {
                    if cachedVps != nal { cachedVps = nal; paramsChanged = true }
                } else if nalType == 33 {
                    if cachedSps != nal { cachedSps = nal; paramsChanged = true }
                } else if nalType == 34 {
                    if cachedPps != nal { cachedPps = nal; paramsChanged = true }
                } else if nalType != 39 && nalType != 40 {
                    vclNals.append(nal)
                }
            } else {
                let nalType = firstByte & 0x1F
                if nalType == 7 {
                    if cachedSps != nal { cachedSps = nal; paramsChanged = true }
                } else if nalType == 8 {
                    if cachedPps != nal { cachedPps = nal; paramsChanged = true }
                } else if nalType != 6 {
                    vclNals.append(nal)
                }
            }
        }

        if paramsChanged || formatDesc == nil {
            rebuildFormatDescription()
        }
        guard !vclNals.isEmpty, let fmt = formatDesc else { return }

        var totalAvccLen = 0
        for nal in vclNals {
            totalAvccLen += 4 + nal.count
        }
        var avccData = Data(capacity: totalAvccLen)
        for nal in vclNals {
            var bigLen = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &bigLen) { avccData.append(contentsOf: $0) }
            avccData.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        let statusBlock = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard statusBlock == kCMBlockBufferNoErr, let bb = blockBuffer else { return }

        let copyStatus = avccData.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: bb, offsetIntoDestination: 0, dataLength: avccData.count)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        frameTimestampCounter += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: CMTime(value: frameTimestampCounter, timescale: 1000),
            decodeTimeStamp: CMTime.invalid
        )
        var sampleSize = avccData.count
        var sampleBuffer: CMSampleBuffer?
        let statusSample = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard statusSample == noErr, let sb = sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        framesInWindow += 1
        DispatchQueue.main.async { [weak self] in
            guard let layer = self?.displayLayer else { return }
            if layer.status == .failed {
                layer.flush()
                self?.requestIdrThrottled()
                return
            }
            if !layer.isReadyForMoreMediaData {
                layer.flush()
            }
            layer.enqueue(sb)
        }
    }

    private func rebuildFormatDescription() {
        var newDesc: CMVideoFormatDescription?
        if isHevc {
            guard let vps = cachedVps, let sps = cachedSps, let pps = cachedPps else { return }
            let status = vps.withUnsafeBytes { vpsRaw in
                sps.withUnsafeBytes { spsRaw in
                    pps.withUnsafeBytes { ppsRaw -> OSStatus in
                        guard let vp = vpsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let sp = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let pp = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            return -1
                        }
                        var ptrs = [vp, sp, pp]
                        var sizes = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: &ptrs,
                            parameterSetSizes: &sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &newDesc
                        )
                    }
                }
            }
            if status == noErr, let desc = newDesc {
                formatDesc = desc
                updateDimFromDesc(desc)
            }
        } else {
            guard let sps = cachedSps, let pps = cachedPps else { return }
            let status = sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw -> OSStatus in
                    guard let sp = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let pp = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return -1
                    }
                    var ptrs = [sp, pp]
                    var sizes = [sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: &ptrs,
                        parameterSetSizes: &sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &newDesc
                    )
                }
            }
            if status == noErr, let desc = newDesc {
                formatDesc = desc
                updateDimFromDesc(desc)
            }
        }
    }

    private func updateDimFromDesc(_ desc: CMVideoFormatDescription) {
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        if dims.width > 0 && dims.height > 0 {
            let sz = CGSize(width: Int(dims.width), height: Int(dims.height))
            DispatchQueue.main.async {
                self.streamSize = sz
            }
        }
    }

    private func splitAnnexBNalUnits(_ data: Data) -> [Data] {
        var result: [Data] = []
        let bytes = [UInt8](data)
        let n = bytes.count
        var i = 0
        var nalStart = -1

        while i < n {
            let is4Byte = i + 3 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1
            let is3Byte = !is4Byte && i + 2 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1
            if is4Byte || is3Byte {
                if nalStart >= 0 && i > nalStart {
                    result.append(Data(bytes[nalStart..<i]))
                }
                i += is4Byte ? 4 : 3
                nalStart = i
            } else {
                i += 1
            }
        }
        if nalStart >= 0 && n > nalStart {
            result.append(Data(bytes[nalStart..<n]))
        }
        return result
    }

    private static func nowUs() -> Int64 {
        Int64(CACurrentMediaTime() * 1_000_000.0)
    }
}
