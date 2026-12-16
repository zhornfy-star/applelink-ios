import QuartzCore
import SwiftUI
import UIKit

struct HyperStreamCanvasView: View {
    let config: HyperStreamLaunchConfig
    @Environment(\.dismiss) private var dismiss
    @StateObject private var client = HyperStreamClient()

    @State private var isHudExpanded = false
    @State private var isTextInputPresented = false
    @State private var textInputDraft = ""

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            HyperStreamRepresentable(client: client, targetFps: config.fps)
                .ignoresSafeArea()

            if !client.isConnected && client.errorMessage == nil {
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    Text(client.statusMessage)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                }
                .padding(18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let err = client.errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32))
                        .foregroundColor(.orange)
                    Text("极速投屏连接失败")
                        .font(.headline)
                        .foregroundColor(.white)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    Button("返回") {
                        client.stop()
                        dismiss()
                    }
                    .padding(.horizontal, 20)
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
            client.start(config: config)
        }
        .onDisappear {
            client.stop()
        }
        .alert("发送到远程输入框", isPresented: $isTextInputPresented) {
            TextField("输入要发送的文本", text: $textInputDraft)
            Button("发送") {
                client.sendText(textInputDraft)
                textInputDraft = ""
            }
            Button("取消", role: .cancel) {
                textInputDraft = ""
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
                        .fill(client.isConnected ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text("\(client.fps) FPS · \(Int(round(client.rttMs)))ms")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    Image(systemName: isHudExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(0.8))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.62), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)

            if isHudExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(config.alias) · \(String(format: "%.1f", client.bitrateMbps)) Mbps · FEC \(client.fecRecoveredCount)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))

                    HStack(spacing: 8) {
                        hudButton(icon: "chevron.backward", title: "返回") {
                            client.sendKey(keyCode: 4)
                        }
                        hudButton(icon: "circle", title: "桌面") {
                            client.sendKey(keyCode: 3)
                        }
                        hudButton(icon: "square.on.square", title: "多任务") {
                            client.sendKey(keyCode: 187)
                        }
                    }

                    HStack(spacing: 8) {
                        hudButton(icon: "keyboard", title: "输入") {
                            isTextInputPresented = true
                        }
                        hudButton(icon: "rotate.right", title: "旋转") {
                            client.toggleOrientation()
                        }
                        hudButton(icon: client.isScreenOff ? "sun.max" : "moon", title: client.isScreenOff ? "亮屏" : "熄屏") {
                            client.toggleScreenPower()
                        }
                    }

                    Button {
                        client.stop()
                        dismiss()
                    } label: {
                        HStack {
                            Image(systemName: "xmark.circle.fill")
                            Text("断开极速投屏")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.82), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
                .frame(width: 242)
                .background(Color.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.8)
                )
            }
        }
    }

    private func hudButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                Text(title)
                    .font(.system(size: 10.5))
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct HyperStreamRepresentable: UIViewControllerRepresentable {
    @ObservedObject var client: HyperStreamClient
    let targetFps: Int

    func makeUIViewController(context: Context) -> HyperStreamViewController {
        HyperStreamViewController(client: client, targetFps: targetFps)
    }

    func updateUIViewController(_ uiViewController: HyperStreamViewController, context: Context) {
        uiViewController.streamSize = client.streamSize
    }
}

final class HyperStreamViewController: UIViewController {
    private let client: HyperStreamClient
    private let targetFps: Int
    private let metalLayer = CAMetalLayer()
    private var renderer: HyperStreamMetalRenderer?
    var streamSize: CGSize = CGSize(width: 864, height: 1920)

    private var activeTouches: [UITouch: UInt8] = [:]
    private var bottomHoldTimer: Timer?
    private var bottomTriggeredSwitch = false
    private var gesturePill: UILabel?

    init(client: HyperStreamClient, targetFps: Int) {
        self.client = client
        self.targetFps = targetFps
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        renderer?.stopDisplayLink()
    }

    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.isMultipleTouchEnabled = true

        metalLayer.contentsScale = UIScreen.main.scale
        metalLayer.frame = view.bounds
        view.layer.addSublayer(metalLayer)

        let r = HyperStreamMetalRenderer(metalLayer: metalLayer, targetFps: targetFps)
        renderer = r
        client.renderer = r

        installEdgeGestures()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        renderer?.startDisplayLink()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        renderer?.stopDisplayLink()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = view.bounds
        let scale = UIScreen.main.scale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
        CATransaction.commit()
    }

    // MARK: - Native Multi-Touch -> ALSP UDP

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let pid = allocatePointerId()
            activeTouches[touch] = pid
            let actionMasked: UInt8 = activeTouches.count == 1 ? 0 : 5 // ACTION_DOWN / ACTION_POINTER_DOWN
            emitTouchEvent(actionMasked: actionMasked, targetTouch: touch)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let anyTouch = touches.first else { return }
        emitTouchEvent(actionMasked: 2, targetTouch: anyTouch) // ACTION_MOVE
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let actionMasked: UInt8 = activeTouches.count <= 1 ? 1 : 6 // ACTION_UP / ACTION_POINTER_UP
            emitTouchEvent(actionMasked: actionMasked, targetTouch: touch)
            activeTouches.removeValue(forKey: touch)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            emitTouchEvent(actionMasked: 3, targetTouch: touch) // ACTION_CANCEL
            activeTouches.removeValue(forKey: touch)
        }
    }

    private func allocatePointerId() -> UInt8 {
        let used = Set(activeTouches.values)
        for i: UInt8 in 0..<10 where !used.contains(i) {
            return i
        }
        return 0
    }

    private func emitTouchEvent(actionMasked: UInt8, targetTouch: UITouch) {
        let sorted = activeTouches.sorted { $0.value < $1.value }
        var actionIndex: UInt8 = 0
        var pointers: [(id: UInt8, action: UInt8, normX: Float, normY: Float)] = []
        let videoRect = aspectFitRect(videoSize: streamSize, in: view.bounds)

        for (idx, entry) in sorted.enumerated() {
            if entry.key === targetTouch {
                actionIndex = UInt8(idx)
            }
            let pt = entry.key.location(in: view)
            let nx = Float(min(1.0, max(0.0, (pt.x - videoRect.minX) / max(1.0, videoRect.width))))
            let ny = Float(min(1.0, max(0.0, (pt.y - videoRect.minY) / max(1.0, videoRect.height))))
            pointers.append((id: entry.value, action: actionMasked, normX: nx, normY: ny))
        }
        if !pointers.isEmpty {
            client.sendTouch(actionMasked: actionMasked, actionIndex: actionIndex, pointers: pointers)
        }
    }

    private func aspectFitRect(videoSize: CGSize, in bounds: CGRect) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let w = videoSize.width * scale
        let h = videoSize.height * scale
        return CGRect(x: (bounds.width - w) * 0.5, y: (bounds.height - h) * 0.5, width: w, height: h)
    }

    // MARK: - Full-Screen Edge Navigation Gestures

    private func edgeGesturesEnabled() -> Bool {
        if let val = UserDefaults.standard.object(forKey: "applelink_edge_gestures_enabled") as? Bool {
            return val
        }
        return true
    }

    private func installEdgeGestures() {
        let left = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleBackEdge(_:)))
        left.edges = .left
        left.cancelsTouchesInView = false
        left.delaysTouchesBegan = false
        view.addGestureRecognizer(left)

        let right = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleBackEdge(_:)))
        right.edges = .right
        right.cancelsTouchesInView = false
        right.delaysTouchesBegan = false
        view.addGestureRecognizer(right)

        let bottom = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleBottomEdge(_:)))
        bottom.edges = .bottom
        bottom.cancelsTouchesInView = false
        bottom.delaysTouchesBegan = false
        view.addGestureRecognizer(bottom)
    }

    @objc private func handleBackEdge(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard edgeGesturesEnabled(), gesture.state == .ended else { return }
        let tr = gesture.translation(in: view)
        let vel = gesture.velocity(in: view)
        if abs(tr.x) > 36 || abs(vel.x) > 300 {
            showPill("返回")
            client.sendKey(keyCode: 4)
        }
    }

    @objc private func handleBottomEdge(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard edgeGesturesEnabled() else {
            bottomHoldTimer?.invalidate()
            bottomHoldTimer = nil
            return
        }
        switch gesture.state {
        case .began:
            bottomTriggeredSwitch = false
            bottomHoldTimer?.invalidate()
            bottomHoldTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self, weak gesture] _ in
                guard let self = self, let g = gesture else { return }
                if g.state == .began || g.state == .changed {
                    let tr = g.translation(in: self.view)
                    if -tr.y > 24 {
                        self.bottomTriggeredSwitch = true
                        self.showPill("多任务")
                        self.client.sendKey(keyCode: 187)
                    }
                }
            }
        case .changed:
            if !bottomTriggeredSwitch {
                let tr = gesture.translation(in: view)
                let vel = gesture.velocity(in: view)
                if -tr.y > 115 && abs(vel.y) < 260 {
                    bottomHoldTimer?.invalidate()
                    bottomHoldTimer = nil
                    bottomTriggeredSwitch = true
                    showPill("多任务")
                    client.sendKey(keyCode: 187)
                }
            }
        case .ended:
            bottomHoldTimer?.invalidate()
            bottomHoldTimer = nil
            if !bottomTriggeredSwitch {
                let tr = gesture.translation(in: view)
                let vel = gesture.velocity(in: view)
                if -tr.y > 36 || -vel.y > 300 {
                    showPill("桌面")
                    client.sendKey(keyCode: 3)
                }
            }
            bottomTriggeredSwitch = false
        case .cancelled, .failed:
            bottomHoldTimer?.invalidate()
            bottomHoldTimer = nil
            bottomTriggeredSwitch = false
        default:
            break
        }
    }

    private func showPill(_ title: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let pill = gesturePill ?? {
            let l = UILabel()
            l.backgroundColor = UIColor.black.withAlphaComponent(0.68)
            l.textColor = .white
            l.font = .systemFont(ofSize: 13, weight: .semibold)
            l.textAlignment = .center
            l.layer.cornerRadius = 15
            l.layer.masksToBounds = true
            l.alpha = 0
            view.addSubview(l)
            gesturePill = l
            return l
        }()
        pill.text = title
        let textW = (title as NSString).size(withAttributes: [.font: pill.font as Any]).width
        let w = max(72, textW + 28)
        let topY = max(24, view.safeAreaInsets.top + 8)
        pill.frame = CGRect(x: (view.bounds.width - w) * 0.5, y: topY, width: w, height: 30)
        view.bringSubviewToFront(pill)
        UIView.animate(withDuration: 0.12) {
            pill.alpha = 1
        } completion: { _ in
            UIView.animate(withDuration: 0.25, delay: 0.35, options: .curveEaseOut) {
                pill.alpha = 0
            }
        }
    }
}
