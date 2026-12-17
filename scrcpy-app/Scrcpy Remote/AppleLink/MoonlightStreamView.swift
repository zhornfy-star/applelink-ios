import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import SwiftUI
import UIKit
import VideoToolbox

// MARK: - Native 120Hz Metal + VideoToolbox Moonlight Video Pipeline

final class MoonlightStreamController: NSObject, ObservableObject, AppleLinkMoonlightBridgeDelegate {
    @Published var isConnected: Bool = false
    @Published var stageMessage: String = "正在握手…"
    @Published var errorMessage: String?
    @Published var fps: Int = 0
    @Published var rttMs: Int = 0

    let bridge = AppleLinkMoonlightBridge()
    private var session: MoonlightLaunchSession?

    private let decodeQueue = DispatchQueue(label: "com.applelink.moonlight.vt", qos: .userInteractive)
    private var isHevc: Bool = true
    private var formatDesc: CMVideoFormatDescription?
    private var vtSession: VTDecompressionSession?
    private var cachedVps: Data?
    private var cachedSps: Data?
    private var cachedPps: Data?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var frameCounter: Int = 0
    private var lastStatsTime: CFTimeInterval = 0
    private var targetFpsCap: Int = 120
    private var statsTimer: Timer?

    private var videoWidth: Int = 1080
    private var videoHeight: Int = 1920

    override init() {
        super.init()
        bridge.delegate = self
    }

    func start(session: MoonlightLaunchSession) {
        self.session = session
        self.videoWidth = session.width
        self.videoHeight = session.height
        self.isHevc = session.enableHevc
        self.targetFpsCap = max(30, session.fps)
        self.errorMessage = nil
        self.isConnected = false
        self.stageMessage = "正在连接 \(session.host.name)…"

        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
            self.lastStatsTime = CACurrentMediaTime()
            self.statsTimer?.invalidate()
            self.statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                let now = CACurrentMediaTime()
                let elapsed = max(0.25, now - self.lastStatsTime)
                self.lastStatsTime = now
                self.frameLock.lock()
                let count = self.frameCounter
                self.frameCounter = 0
                self.frameLock.unlock()
                let measured = Int((Double(count) / elapsed).rounded())
                self.fps = min(self.targetFpsCap, max(0, measured))
                self.rttMs = Int(self.bridge.estimatedRttMs())
            }
        }

        bridge.start(
            withAddress: session.host.address,
            appVersion: session.serverInfo.appVersion,
            gfeVersion: session.serverInfo.gfeVersion,
            rtspSessionUrl: session.rtspSessionUrl,
            serverCodecModeSupport: Int32(session.serverInfo.codecModeSupport),
            width: Int32(session.width),
            height: Int32(session.height),
            fps: Int32(session.fps),
            bitrateKbps: Int32(session.bitrateKbps),
            riKey: session.riKey,
            riKeyId: session.riKeyId,
            enableHevc: session.enableHevc,
            enableAudio: session.enableAudio
        )
    }

    func stop() {
        DispatchQueue.main.async {
            self.statsTimer?.invalidate()
            self.statsTimer = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        bridge.stop()
        if let s = session {
            AppleLinkMoonlightManager.shared.cancelRemoteSession(host: s.host)
        }
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            if let vt = self.vtSession {
                VTDecompressionSessionInvalidate(vt)
                self.vtSession = nil
            }
            self.formatDesc = nil
            self.cachedVps = nil
            self.cachedSps = nil
            self.cachedPps = nil
        }
        frameLock.lock()
        latestPixelBuffer = nil
        frameLock.unlock()
    }

    func consumeLatestPixelBuffer() -> CVPixelBuffer? {
        frameLock.lock()
        let pb = latestPixelBuffer
        latestPixelBuffer = nil
        frameLock.unlock()
        return pb
    }

    func videoAspectRatio() -> CGFloat {
        guard videoHeight > 0 else { return 9.0 / 19.5 }
        return CGFloat(videoWidth) / CGFloat(videoHeight)
    }

    func sendBackKey() {
        bridge.sendKeyCode(0x1B, down: true, modifiers: 0)
        bridge.sendKeyCode(0x1B, down: false, modifiers: 0)
    }

    func sendHomeKey() {
        bridge.sendKeyCode(0x5B, down: true, modifiers: 0)
        bridge.sendKeyCode(0x5B, down: false, modifiers: 0)
    }

    // ---- AppleLinkMoonlightBridgeDelegate ----

    func moonlightDidSetupVideo(withFormat videoFormat: Int32, width: Int32, height: Int32, fps: Int32) {
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.isHevc = (videoFormat & 0x0F00) != 0
            self.videoWidth = Int(width)
            self.videoHeight = Int(height)
            if let vt = self.vtSession {
                VTDecompressionSessionInvalidate(vt)
                self.vtSession = nil
            }
            self.formatDesc = nil
            self.cachedVps = nil
            self.cachedSps = nil
            self.cachedPps = nil
        }
    }

    func moonlightDidChangeStage(_ stageName: String) {
        DispatchQueue.main.async {
            self.stageMessage = "正在初始化：\(stageName)"
        }
    }

    func moonlightDidStartConnection() {
        DispatchQueue.main.async {
            self.isConnected = true
            self.errorMessage = nil
        }
    }

    func moonlightDidTerminate(withErrorCode errorCode: Int32, message: String) {
        DispatchQueue.main.async {
            self.isConnected = false
            if errorCode != 0 {
                self.errorMessage = message
            }
        }
    }

    func moonlightDidReceiveAccessUnit(_ annexBData: Data, isKeyFrame: Bool, ptsMs: Int64) {
        decodeQueue.async { [weak self] in
            self?.decodeAnnexB(annexBData, ptsMs: ptsMs)
        }
    }

    // ---- Annex-B -> AVCC/HVCC VideoToolbox Decoder ----

    private func decodeAnnexB(_ data: Data, ptsMs: Int64) {
        let nalus = splitAnnexBNalus(data)
        if nalus.isEmpty { return }

        var paramChanged = false
        var sliceNalus: [Data] = []
        sliceNalus.reserveCapacity(nalus.count)

        for nalu in nalus {
            guard !nalu.isEmpty else { continue }
            if isHevc {
                let nalType = (nalu[0] >> 1) & 0x3F
                switch nalType {
                case 32:
                    if cachedVps != nalu { cachedVps = nalu; paramChanged = true }
                case 33:
                    if cachedSps != nalu { cachedSps = nalu; paramChanged = true }
                case 34:
                    if cachedPps != nalu { cachedPps = nalu; paramChanged = true }
                default:
                    sliceNalus.append(nalu)
                }
            } else {
                let nalType = nalu[0] & 0x1F
                switch nalType {
                case 7:
                    if cachedSps != nalu { cachedSps = nalu; paramChanged = true }
                case 8:
                    if cachedPps != nalu { cachedPps = nalu; paramChanged = true }
                default:
                    sliceNalus.append(nalu)
                }
            }
        }

        if paramChanged || vtSession == nil {
            rebuildDecoderIfReady()
        }
        guard let vt = vtSession, let desc = formatDesc, !sliceNalus.isEmpty else { return }

        var totalBytes = 0
        for n in sliceNalus { totalBytes += 4 + n.count }
        var avcc = Data(capacity: totalBytes)
        for n in sliceNalus {
            var lenBE = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
            avcc.append(n)
        }

        var blockBuf: CMBlockBuffer?
        let status1 = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            var tmp: CMBlockBuffer?
            let s = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avcc.count,
                flags: 0,
                blockBufferOut: &tmp
            )
            if s != kCMBlockBufferNoErr || tmp == nil { return s }
            let r = CMBlockBufferReplaceDataBytes(with: base, blockBuffer: tmp!, offsetIntoDestination: 0, dataLength: avcc.count)
            if r == kCMBlockBufferNoErr { blockBuf = tmp }
            return r
        }
        guard status1 == kCMBlockBufferNoErr, let block = blockBuf else { return }

        var sampleBuf: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: CMTime(value: ptsMs, timescale: 1000),
            decodeTimeStamp: CMTime.invalid
        )
        var sampleSize = avcc.count
        let status2 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        )
        guard status2 == noErr, let sample = sampleBuf else { return }

        var infoFlags = VTDecodeInfoFlags()
        let decodeFlags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._1xRealTimePlayback]
        VTDecompressionSessionDecodeFrame(vt, sampleBuffer: sample, flags: decodeFlags, frameRefcon: nil, infoFlagsOut: &infoFlags)
    }

    private func rebuildDecoderIfReady() {
        var newDesc: CMVideoFormatDescription?
        let st: OSStatus
        if isHevc {
            guard let vps = cachedVps, let sps = cachedSps, let pps = cachedPps else { return }
            st = vps.withUnsafeBytes { vPtr in
                sps.withUnsafeBytes { sPtr in
                    pps.withUnsafeBytes { pPtr in
                        let ptrs: [UnsafePointer<UInt8>] = [
                            vPtr.bindMemory(to: UInt8.self).baseAddress!,
                            sPtr.bindMemory(to: UInt8.self).baseAddress!,
                            pPtr.bindMemory(to: UInt8.self).baseAddress!,
                        ]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        return ptrs.withUnsafeBufferPointer { pp in
                            sizes.withUnsafeBufferPointer { sp in
                                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                    allocator: kCFAllocatorDefault,
                                    parameterSetCount: 3,
                                    parameterSetPointers: pp.baseAddress!,
                                    parameterSetSizes: sp.baseAddress!,
                                    nalUnitHeaderLength: 4,
                                    extensions: nil,
                                    formatDescriptionOut: &newDesc
                                )
                            }
                        }
                    }
                }
            }
        } else {
            guard let sps = cachedSps, let pps = cachedPps else { return }
            st = sps.withUnsafeBytes { sPtr in
                pps.withUnsafeBytes { pPtr in
                    let ptrs: [UnsafePointer<UInt8>] = [
                        sPtr.bindMemory(to: UInt8.self).baseAddress!,
                        pPtr.bindMemory(to: UInt8.self).baseAddress!,
                    ]
                    let sizes: [Int] = [sps.count, pps.count]
                    return ptrs.withUnsafeBufferPointer { pp in
                        sizes.withUnsafeBufferPointer { sp in
                            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 2,
                                parameterSetPointers: pp.baseAddress!,
                                parameterSetSizes: sp.baseAddress!,
                                nalUnitHeaderLength: 4,
                                formatDescriptionOut: &newDesc
                            )
                        }
                    }
                }
            }
        }
        guard st == noErr, let desc = newDesc else { return }

        if let old = vtSession {
            VTDecompressionSessionInvalidate(old)
            vtSession = nil
        }
        formatDesc = desc
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        if dims.width > 0 && dims.height > 0 {
            videoWidth = Int(dims.width)
            videoHeight = Int(dims.height)
        }

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var cb = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, _, _ in
                guard status == noErr, let refCon = refCon, let pb = imageBuffer else { return }
                let ctrl = Unmanaged<MoonlightStreamController>.fromOpaque(refCon).takeUnretainedValue()
                ctrl.frameLock.lock()
                ctrl.latestPixelBuffer = pb
                ctrl.frameCounter += 1
                ctrl.frameLock.unlock()
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var sess: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &cb,
            decompressionSessionOut: &sess
        )
        if createStatus == noErr, let sess = sess {
            VTSessionSetProperty(sess, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            vtSession = sess
        }
    }

    private func splitAnnexBNalus(_ data: Data) -> [Data] {
        var result: [Data] = []
        let count = data.count
        if count < 4 { return result }
        data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0
            var naluStart = -1
            while i < count {
                let is4 = (i + 3 < count && b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 0 && b[i + 3] == 1)
                let is3 = (!is4 && i + 2 < count && b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1)
                if is4 || is3 {
                    if naluStart >= 0 && i > naluStart {
                        result.append(data.subdata(in: naluStart..<i))
                    }
                    i += is4 ? 4 : 3
                    naluStart = i
                } else {
                    i += 1
                }
            }
            if naluStart >= 0 && naluStart < count {
                result.append(data.subdata(in: naluStart..<count))
            }
        }
        return result
    }
}

// MARK: - 120Hz CAMetalLayer + Multi-Touch UIView

final class MoonlightMetalTouchView: UIView {
    private let controller: MoonlightStreamController
    private let targetFps: Int

    private var metalDevice: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private var displayLink: CADisplayLink?

    private var activeTouches: [ObjectIdentifier: UInt32] = [:]
    private var nextPointerId: UInt32 = 1

    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    init(controller: MoonlightStreamController, targetFps: Int) {
        self.controller = controller
        self.targetFps = max(60, min(120, targetFps))
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .black
        setupMetal()
        startDisplayLink()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    deinit {
        displayLink?.invalidate()
        displayLink = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = UIScreen.main.nativeScale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    private func setupMetal() {
        guard let dev = MTLCreateSystemDefaultDevice() else { return }
        metalDevice = dev
        metalLayer.device = dev
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        commandQueue = dev.makeCommandQueue()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)

        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 pos [[position]]; float2 uv; };
        vertex VOut mlVertex(uint vid [[vertex_id]], constant float4 *rects [[buffer(0)]]) {
            float2 corners[4] = { float2(0,0), float2(1,0), float2(0,1), float2(1,1) };
            float2 c = corners[vid];
            float4 r = rects[0]; // (x0, y0, x1, y1) in NDC
            VOut o;
            o.pos = float4(mix(r.x, r.z, c.x), mix(r.y, r.w, c.y), 0.0, 1.0);
            o.uv = float2(c.x, 1.0 - c.y);
            return o;
        }
        fragment float4 mlFragment(VOut in [[stage_in]],
                                   texture2d<float> texY [[texture(0)]],
                                   texture2d<float> texCbCr [[texture(1)]]) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float y = texY.sample(s, in.uv).r;
            float2 cbcr = texCbCr.sample(s, in.uv).rg - float2(0.5, 0.5);
            float yv = (y - 16.0/255.0) * 1.16438356;
            float r = yv + 1.79274107 * cbcr.y;
            float g = yv - 0.21324861 * cbcr.x - 0.53290933 * cbcr.y;
            float b = yv + 2.11240179 * cbcr.x;
            return float4(saturate(float3(r, g, b)), 1.0);
        }
        """
        if let lib = try? dev.makeLibrary(source: shaderSource, options: nil) {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "mlVertex")
            desc.fragmentFunction = lib.makeFunction(name: "mlFragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineState = try? dev.makeRenderPipelineState(descriptor: desc)
        }
    }

    private func startDisplayLink() {
        let link = CADisplayLink(target: self, selector: #selector(onVSync))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: Float(targetFps), preferred: Float(targetFps))
        } else {
            link.preferredFramesPerSecond = targetFps
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func onVSync() {
        guard let pb = controller.consumeLatestPixelBuffer(),
              let cache = textureCache,
              let queue = commandQueue,
              let pso = pipelineState,
              let drawable = metalLayer.nextDrawable() else { return }

        let wY = CVPixelBufferGetWidthOfPlane(pb, 0)
        let hY = CVPixelBufferGetHeightOfPlane(pb, 0)
        let wC = CVPixelBufferGetWidthOfPlane(pb, 1)
        let hC = CVPixelBufferGetHeightOfPlane(pb, 1)

        var cvTexY: CVMetalTexture?
        var cvTexC: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .r8Unorm, wY, hY, 0, &cvTexY)
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .rg8Unorm, wC, hC, 1, &cvTexC)
        guard let tY = cvTexY.flatMap(CVMetalTextureGetTexture),
              let tC = cvTexC.flatMap(CVMetalTextureGetTexture) else { return }

        let ndc = computeVideoNdcRect(videoW: CGFloat(wY), videoH: CGFloat(hY))
        var rectVec = SIMD4<Float>(ndc.x0, ndc.y0, ndc.x1, ndc.y1)

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rpd.colorAttachments[0].storeAction = .store

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setRenderPipelineState(pso)
        enc.setVertexBytes(&rectVec, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        enc.setFragmentTexture(tY, index: 0)
        enc.setFragmentTexture(tC, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    private func computeVideoFrameInBounds() -> CGRect {
        let bw = max(1, bounds.width)
        let bh = max(1, bounds.height)
        let vidAspect = controller.videoAspectRatio()
        let viewAspect = bw / bh
        if abs(vidAspect - viewAspect) < 0.02 {
            return bounds
        }
        if vidAspect > viewAspect {
            let h = bw / vidAspect
            return CGRect(x: 0, y: (bh - h) * 0.5, width: bw, height: h)
        } else {
            let w = bh * vidAspect
            return CGRect(x: (bw - w) * 0.5, y: 0, width: w, height: bh)
        }
    }

    private func computeVideoNdcRect(videoW: CGFloat, videoH: CGFloat) -> (x0: Float, y0: Float, x1: Float, y1: Float) {
        let bw = max(1, bounds.width)
        let bh = max(1, bounds.height)
        let vidAspect = videoW / max(1, videoH)
        let viewAspect = bw / bh
        if abs(vidAspect - viewAspect) < 0.02 {
            return (-1, -1, 1, 1)
        }
        if vidAspect > viewAspect {
            let scaleY = Float(viewAspect / vidAspect)
            return (-1, -scaleY, 1, scaleY)
        } else {
            let scaleX = Float(vidAspect / viewAspect)
            return (-scaleX, -1, scaleX, 1)
        }
    }

    // ---- Native Multi-Touch -> LiSendTouchEvent ----

    private func normalizedPoint(for touch: UITouch) -> (Float, Float) {
        let pt = touch.location(in: self)
        let rect = computeVideoFrameInBounds()
        let nx = Float((pt.x - rect.minX) / max(1, rect.width)).clamped(to: 0...1)
        let ny = Float((pt.y - rect.minY) / max(1, rect.height)).clamped(to: 0...1)
        return (nx, ny)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            let pid = nextPointerId
            nextPointerId &+= 1
            if nextPointerId == 0 { nextPointerId = 1 }
            activeTouches[key] = pid
            let (nx, ny) = normalizedPoint(for: t)
            controller.bridge.sendTouchEvent(0x01, pointerId: pid, x: nx, y: ny, pressure: 1.0)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            guard let pid = activeTouches[key] else { continue }
            let (nx, ny) = normalizedPoint(for: t)
            controller.bridge.sendTouchEvent(0x03, pointerId: pid, x: nx, y: ny, pressure: 1.0)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            guard let pid = activeTouches.removeValue(forKey: key) else { continue }
            let (nx, ny) = normalizedPoint(for: t)
            controller.bridge.sendTouchEvent(0x02, pointerId: pid, x: nx, y: ny, pressure: 0.0)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            guard let pid = activeTouches.removeValue(forKey: key) else { continue }
            let (nx, ny) = normalizedPoint(for: t)
            controller.bridge.sendTouchEvent(0x04, pointerId: pid, x: nx, y: ny, pressure: 0.0)
        }
    }
}

private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

private struct MoonlightMetalRepresentable: UIViewRepresentable {
    let controller: MoonlightStreamController
    let targetFps: Int

    func makeUIView(context: Context) -> MoonlightMetalTouchView {
        MoonlightMetalTouchView(controller: controller, targetFps: targetFps)
    }

    func updateUIView(_ uiView: MoonlightMetalTouchView, context: Context) {}
}

// MARK: - Full-Screen Moonlight Stream SwiftUI View

struct MoonlightStreamView: View {
    let session: MoonlightLaunchSession
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = MoonlightStreamController()

    @State private var isHudExpanded = false
    @State private var isTextInputPresented = false
    @State private var textDraft = ""

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            MoonlightMetalRepresentable(controller: controller, targetFps: session.fps)
                .ignoresSafeArea()

            if !controller.isConnected && controller.errorMessage == nil {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text(controller.stageMessage)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                }
                .padding(18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let err = controller.errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32))
                        .foregroundColor(.orange)
                    Text("妙享桌面连接中断")
                        .font(.headline)
                        .foregroundColor(.white)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    Button("返回") {
                        controller.stop()
                        dismiss()
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 9)
                    .background(Color(red: 0.16, green: 0.48, blue: 1.0), in: Capsule())
                    .foregroundColor(.white)
                }
                .padding(22)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            hudOverlay
                .padding(.top, 12)
                .padding(.trailing, 14)
        }
        .statusBarHidden(true)
        .onAppear {
            controller.start(session: session)
        }
        .onDisappear {
            controller.stop()
        }
        .alert("发送到远程输入框", isPresented: $isTextInputPresented) {
            TextField("输入要发送的文本", text: $textDraft)
            Button("发送") {
                controller.bridge.sendUtf8Text(textDraft)
                textDraft = ""
            }
            Button("取消", role: .cancel) {
                textDraft = ""
            }
        }
    }

    @ViewBuilder
    private var hudOverlay: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    isHudExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.isConnected ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text("\(controller.fps) FPS · \(controller.rttMs)ms")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    Image(systemName: isHudExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(0.8))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.62), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            if isHudExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(session.host.name) · \(session.width)×\(session.height)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))

                    HStack(spacing: 8) {
                        hudButton(icon: "chevron.backward", title: "返回") {
                            controller.sendBackKey()
                        }
                        hudButton(icon: "circle", title: "桌面") {
                            controller.sendHomeKey()
                        }
                        hudButton(icon: "keyboard", title: "输入") {
                            isTextInputPresented = true
                        }
                    }

                    Button {
                        controller.stop()
                        dismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Image(systemName: "xmark.circle.fill")
                            Text("断开连接")
                                .font(.system(size: 12.5, weight: .semibold))
                            Spacer()
                        }
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.82), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
                .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8))
                .transition(.scale(scale: 0.92, anchor: .topTrailing).combined(with: .opacity))
            }
        }
    }

    private func hudButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundColor(.white)
            .frame(width: 58, height: 44)
            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
