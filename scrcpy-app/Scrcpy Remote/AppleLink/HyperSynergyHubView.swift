import SwiftUI
import UIKit

// MARK: - Tab 1: HyperOS + Liquid Glass Interconnectivity Hub ("互联")

struct AppleLinkConnectView: View {
    @StateObject private var discovery = AppleLinkDiscoveryManager.shared
    @StateObject private var localSend = LocalSendClientV2.shared

    let onConnectSession: (ScrcpySession) -> Void
    let onLaunchUltraStream: (HyperStreamLaunchConfig) -> Void
    let onOpenDesktopTab: () -> Void
    let onLaunchMoonlightForDevice: (String, String) -> Void
    let onOpenTransferTab: () -> Void
    let onOpenSettingsTab: () -> Void
    let onOpenSessionsView: () -> Void
    let onOpenActionsView: () -> Void

    @AppStorage("applelink_use_ultra_stream") private var useUltraStream = true
    @AppStorage("applelink_ultra_fec") private var ultraFecEnabled = true
    @AppStorage("applelink_virtual_display") private var useVirtualDisplay = true
    @AppStorage("applelink_turn_screen_off") private var turnScreenOff = true
    @AppStorage("applelink_clipboard_sync") private var enableClipboardSync = true
    @AppStorage("applelink_max_fps") private var maxFPS = 120
    @AppStorage("applelink_latency_mode") private var latencyModeRaw = AppleLinkDiscoveryManager.SynergyLatencyMode.ultraLow.rawValue
    @AppStorage("applelink_enable_audio") private var enableAudio = true

    @State private var refreshRotation: Double = 0
    @State private var selectedUnifiedDevice: AppleLinkUnifiedDevice?
    @State private var isAddIpPresented = false
    @State private var manualIpInput = ""
    @State private var isClipboardSheetPresented = false
    @State private var alertMessage: String?

    private var unifiedDevices: [AppleLinkUnifiedDevice] {
        AppleLinkUnifiedDevice.merge(androidDevices: discovery.devices, peers: localSend.peers)
    }

    private var primaryAndroidDevice: DiscoveredAndroidDevice? {
        discovery.devices.first(where: { $0.isAppleLinkCompanion }) ?? discovery.devices.first
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                topBar

                if discovery.isPreparingSynergy, let prepMsg = discovery.synergyPrepMessage {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(prepMsg)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                        Spacer()
                    }
                    .padding(14)
                    .liquidGlassCard(cornerRadius: 18, tint: Color(red: 0.16, green: 0.48, blue: 1.0))
                }

                AppleLinkTopologyHeroView(devices: unifiedDevices) { tapped in
                    selectedUnifiedDevice = tapped
                }

                quickCapabilitiesRow

                sectionHeader("我的设备")

                if unifiedDevices.isEmpty {
                    emptyDevicesCard
                } else {
                    VStack(spacing: 10) {
                        ForEach(unifiedDevices) { dev in
                            unifiedDeviceCard(dev)
                        }
                    }
                }

                advancedScrcpyRow
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 104)
        }
        .sheet(item: $selectedUnifiedDevice) { dev in
            AppleLinkDeviceDetailSheet(
                device: dev,
                useVirtualDisplay: $useVirtualDisplay,
                turnScreenOff: $turnScreenOff,
                enableClipboardSync: $enableClipboardSync,
                maxFPS: $maxFPS,
                onOpenMoonlight: { androidDev in
                    selectedUnifiedDevice = nil
                    onLaunchMoonlightForDevice(androidDev.alias, androidDev.host)
                },
                onLaunchSynergy: { androidDev, pkg, portOverride in
                    selectedUnifiedDevice = nil
                    launchAndroidSynergy(androidDev, packageName: pkg, portOverride: portOverride)
                },
                onSwitchToTransfer: {
                    selectedUnifiedDevice = nil
                    onOpenTransferTab()
                }
            )
        }
        .sheet(isPresented: $isAddIpPresented) {
            AppleLinkAddIpSheet(manualIp: $manualIpInput) { ip in
                localSend.probeAndRegisterIp(ip, saveIfSuccess: true) { ok, msg in
                    if !ok { alertMessage = msg }
                }
            }
        }
        .sheet(isPresented: $isClipboardSheetPresented) {
            AppleLinkClipboardSheet(peers: localSend.peers)
        }
        .alert("AppleLink 提示", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Text("AppleLink")
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(.primary)
            Spacer()
            LiquidGlassCircleButton(systemName: "plus") {
                isAddIpPresented = true
            }
            .accessibilityLabel("手动添加设备 IP")

            LiquidGlassCircleButton(systemName: "arrow.clockwise", rotationDegrees: refreshRotation) {
                withAnimation(.easeInOut(duration: 0.48)) {
                    refreshRotation += 360
                }
                discovery.startDiscovery()
                localSend.startDiscovery()
            }
            .accessibilityLabel("刷新发现")

            LiquidGlassCircleButton(systemName: "gearshape") {
                onOpenSettingsTab()
            }
            .accessibilityLabel("设置")
        }
        .padding(.vertical, 4)
    }

    private var quickCapabilitiesRow: some View {
        HStack(spacing: 10) {
            quickCapsule(
                icon: "macwindow.on.rectangle",
                title: "妙享桌面",
                subtitle: primaryAndroidDevice != nil ? "120Hz 原生屏" : "前往桌面",
                tint: Color(red: 0.16, green: 0.48, blue: 1.0)
            ) {
                if let androidDev = primaryAndroidDevice {
                    onLaunchMoonlightForDevice(androidDev.alias, androidDev.host)
                } else {
                    onOpenDesktopTab()
                }
            }

            quickCapsule(
                icon: "paperplane.fill",
                title: "文件互传",
                subtitle: localSend.peers.isEmpty ? "LocalSend" : "\(localSend.peers.count) 台在线",
                tint: Color(red: 0.12, green: 0.74, blue: 0.52)
            ) {
                onOpenTransferTab()
            }

            quickCapsule(
                icon: "doc.on.clipboard",
                title: "剪贴板",
                subtitle: "一键推送",
                tint: Color(red: 0.42, green: 0.50, blue: 0.96)
            ) {
                isClipboardSheetPresented = true
            }
        }
    }

    private func quickCapsule(
        icon: String,
        title: String,
        subtitle: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .liquidGlassCard(cornerRadius: 18, tint: tint)
        }
        .buttonStyle(.plain)
    }

    private var emptyDevicesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("正在发现同一 Wi-Fi 下的设备...")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.primary)
            Text("打开安卓端 AppleLink 或 PC 端 LocalSend / NekoDrop 后将自动显示；也可点右上角 + 直接输入局域网 IP。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .liquidGlassCard(cornerRadius: 20)
    }

    private func unifiedDeviceCard(_ dev: AppleLinkUnifiedDevice) -> some View {
        Button {
            selectedUnifiedDevice = dev
        } label: {
            HStack(spacing: 12) {
                Image(systemName: dev.isDesktop ? "desktopcomputer" : (dev.isAndroid ? "smartphone" : "ipad.and.iphone"))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(dev.hasSynergyCapability ? Color(red: 0.16, green: 0.48, blue: 1.0) : Color(red: 0.12, green: 0.74, blue: 0.52))
                    .frame(width: 44, height: 44)
                    .background(
                        (dev.hasSynergyCapability ? Color(red: 0.16, green: 0.48, blue: 1.0) : Color(red: 0.12, green: 0.74, blue: 0.52))
                            .opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(dev.alias)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(dev.capabilitySummary)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if let androidDev = dev.androidDevice {
                    Button("进入桌面") {
                        onLaunchMoonlightForDevice(androidDev.alias, androidDev.host)
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(red: 0.16, green: 0.48, blue: 1.0), in: Capsule())
                    .foregroundColor(.white)
                    .buttonStyle(.plain)
                    .disabled(discovery.isPreparingSynergy)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(14)
            .liquidGlassCard(cornerRadius: 20)
        }
        .buttonStyle(.plain)
    }

    private var advancedScrcpyRow: some View {
        HStack(spacing: 10) {
            Button(action: onOpenSessionsView) {
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Scrcpy 会话")
                        .font(.system(size: 13.5, weight: .medium))
                }
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .liquidGlassCard(cornerRadius: 16)
            }
            .buttonStyle(.plain)

            Button(action: onOpenActionsView) {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text("快捷动作")
                        .font(.system(size: 13.5, weight: .medium))
                }
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .liquidGlassCard(cornerRadius: 16)
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 4)
            .padding(.top, 4)
    }

    private func launchAndroidSynergy(_ device: DiscoveredAndroidDevice, packageName: String?, portOverride: Int?) {
        let mode = AppleLinkDiscoveryManager.SynergyLatencyMode(rawValue: latencyModeRaw) ?? .ultraLow
        if useUltraStream && portOverride == nil {
            let clampedFps = max(30, min(120, maxFPS))
            let native = UIScreen.main.nativeBounds
            let natW = max(360.0, Double(native.width))
            let natH = max(360.0, Double(native.height))
            let targetShort: Double
            let dpi: Int
            let bitrate: Int
            let codec: String
            switch mode {
            case .ultraLow:
                targetShort = min(900.0, natW); dpi = 360
                bitrate = clampedFps >= 120 ? 8_000_000 : (clampedFps >= 90 ? 6_000_000 : 5_000_000)
                codec = "h264"
            case .balanced:
                targetShort = min(1080.0, natW); dpi = 420
                bitrate = clampedFps >= 120 ? 12_000_000 : (clampedFps >= 90 ? 10_000_000 : 8_000_000)
                codec = "h264"
            case .hevc:
                targetShort = natW; dpi = 480
                bitrate = clampedFps >= 120 ? 16_000_000 : (clampedFps >= 90 ? 12_000_000 : 8_000_000)
                codec = "hevc"
            }
            let scale = targetShort / natW
            let width = max(360, Int((natW * scale).rounded()) & ~1)
            let height = max(360, Int((natH * scale).rounded()) & ~1)
            let apiPort = device.localSendPort > 0 ? device.localSendPort : 53317
            let cfg = HyperStreamLaunchConfig(
                host: device.host,
                httpPort: apiPort,
                alias: device.alias,
                packageName: packageName,
                width: width,
                height: height,
                dpi: dpi,
                fps: clampedFps,
                bitrate: bitrate,
                codec: codec,
                virtualDisplay: useVirtualDisplay,
                turnScreenOff: turnScreenOff,
                enableAudio: enableAudio,
                enableFec: ultraFecEnabled
            )
            onLaunchUltraStream(cfg)
            return
        }

        discovery.prepareAndBuildSynergySession(
            device: device,
            packageName: packageName,
            virtualDisplay: useVirtualDisplay,
            turnScreenOff: turnScreenOff,
            enableClipboardSync: enableClipboardSync,
            maxFPS: maxFPS,
            latencyMode: mode,
            enableAudio: enableAudio,
            portOverride: portOverride
        ) { result in
            switch result {
            case .success(let session):
                onConnectSession(session)
            case .failure(let error):
                alertMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Tab 2: LocalSend File Transfer Center ("设备互传")

struct AppleLinkTransferView: View {
    @StateObject private var localSend = LocalSendClientV2.shared

    @State private var isPhotoPickerPresented = false
    @State private var isDocPickerPresented = false
    @State private var isTextComposerPresented = false
    @State private var isAddIpPresented = false
    @State private var isHistoryPresented = false
    @State private var isClipboardSheetPresented = false
    @State private var clipboardInitialPeerId: String?
    @State private var manualIpInput = ""
    @State private var textDraft = ""
    @State private var peerForDirectSend: LocalSendPeerItem?
    @State private var isDirectPickerChoicePresented = false
    @State private var directPickerMode: DirectPickMode = .photo
    @State private var alertMessage: String?

    private enum DirectPickMode {
        case photo, file
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                topBar
                heroSendCard
                stagedFilesCard
                activeTransfersCard
                nearbyPeersSection
                localNodeFooter
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 104)
        }
        .sheet(isPresented: $isPhotoPickerPresented) {
            NativePhotoPicker { items in
                if let target = peerForDirectSend, !items.isEmpty {
                    peerForDirectSend = nil
                    localSend.stagedFiles.removeAll { item in items.contains(where: { $0.id == item.id }) }
                    localSend.sendFiles(items: items, to: target)
                }
            }
        }
        .sheet(isPresented: $isDocPickerPresented) {
            NativeDocumentPicker { items in
                if let target = peerForDirectSend, !items.isEmpty {
                    peerForDirectSend = nil
                    localSend.stagedFiles.removeAll { item in items.contains(where: { $0.id == item.id }) }
                    localSend.sendFiles(items: items, to: target)
                }
            }
        }
        .sheet(isPresented: $isTextComposerPresented) {
            AppleLinkTextStageSheet(textDraft: $textDraft) { text in
                _ = localSend.stageTextAsFile(text: text, title: "AppleLink文本")
            }
        }
        .sheet(isPresented: $isAddIpPresented) {
            AppleLinkAddIpSheet(manualIp: $manualIpInput) { ip in
                localSend.probeAndRegisterIp(ip, saveIfSuccess: true) { ok, msg in
                    if !ok { alertMessage = msg }
                }
            }
        }
        .sheet(isPresented: $isHistoryPresented) {
            AppleLinkReceivedHistorySheet()
        }
        .sheet(isPresented: $isClipboardSheetPresented) {
            AppleLinkClipboardSheet(peers: localSend.peers, initialPeerId: clipboardInitialPeerId)
        }
        .confirmationDialog("选择要发送到 \(peerForDirectSend?.device.alias ?? "") 的内容", isPresented: $isDirectPickerChoicePresented) {
            Button("从相册选照片/视频") { isPhotoPickerPresented = true }
            Button("从「文件」选文档/安装包") { isDocPickerPresented = true }
            Button("取消", role: .cancel) { peerForDirectSend = nil }
        }
        .alert("互传提示", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var topBar: some View {
        HStack {
            Text("设备互传")
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(.primary)
            Spacer()
            ZStack(alignment: .topTrailing) {
                LiquidGlassCircleButton(systemName: "clock.arrow.circlepath") {
                    isHistoryPresented = true
                }
                if !localSend.receivedFiles.isEmpty {
                    Text("\(min(localSend.receivedFiles.count, 99))")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color(red: 0.12, green: 0.74, blue: 0.52), in: Capsule())
                        .offset(x: 4, y: -4)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var heroSendCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color(red: 0.12, green: 0.74, blue: 0.52).opacity(0.18))
                    .frame(width: 62, height: 62)
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(Color(red: 0.12, green: 0.74, blue: 0.52))
            }

            VStack(spacing: 4) {
                Text("发送文件")
                    .font(.system(size: 18.5, weight: .bold))
                    .foregroundColor(.primary)
                Text("照片、视频、文档及其他文件")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 14) {
                heroPickButton(icon: "photo.on.rectangle.angled", title: "照片") {
                    peerForDirectSend = nil
                    isPhotoPickerPresented = true
                }
                heroPickButton(icon: "doc.fill", title: "文件") {
                    peerForDirectSend = nil
                    isDocPickerPresented = true
                }
                heroPickButton(icon: "text.alignleft", title: "文本") {
                    isTextComposerPresented = true
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
        .liquidGlassCard(cornerRadius: 24)
    }

    private func heroPickButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(.primary)
                    .frame(width: 56, height: 56)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.8)
                    )
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var stagedFilesCard: some View {
        if !localSend.stagedFiles.isEmpty {
            let totalSize = localSend.stagedFiles.reduce(Int64(0)) { $0 + $1.sizeBytes }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("待发送文件（\(localSend.stagedFiles.count) · \(LocalSendClientV2.formatBytes(totalSize))）")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button("清空") {
                        localSend.clearStagedFiles()
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }

                ForEach(localSend.stagedFiles) { item in
                    HStack(spacing: 10) {
                        Image(systemName: "doc")
                            .font(.system(size: 14))
                            .foregroundColor(Color(red: 0.12, green: 0.74, blue: 0.52))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.fileName)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text(LocalSendClientV2.formatBytes(item.sizeBytes))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button {
                            localSend.removeStagedFile(item)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if let onlyPeer = localSend.peers.first, localSend.peers.count == 1 {
                    Button {
                        localSend.sendStagedFiles(to: onlyPeer)
                    } label: {
                        Text("发送给 \(onlyPeer.device.alias)")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color(red: 0.12, green: 0.74, blue: 0.52), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(localSend.isSending)
                }
            }
            .padding(14)
            .liquidGlassCard(cornerRadius: 20)
        }
    }

    @ViewBuilder
    private var activeTransfersCard: some View {
        if !localSend.transfers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("传输队列")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button("清除已完成") {
                        localSend.clearCompletedTransfers()
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }

                ForEach(localSend.transfers.prefix(6)) { task in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(task.isIncoming ? "接收" : "发送") · \(task.fileName)")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text(statusLabel(for: task))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(statusColor(for: task))
                        }
                        if task.status == .transferring || task.status == .preparing {
                            ProgressView(value: task.progress)
                                .tint(Color(red: 0.12, green: 0.74, blue: 0.52))
                        }
                        if let err = task.error, !err.isEmpty {
                            Text(err)
                                .font(.caption2)
                                .foregroundColor(.red)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            .padding(14)
            .liquidGlassCard(cornerRadius: 20)
        }
    }

    private var nearbyPeersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("附近设备")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button("+ IP") {
                    isAddIpPresented = true
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))

                Button(localSend.isScanningSubnet ? "扫描中..." : "扫描网段") {
                    localSend.scanSubnet()
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Color(red: 0.12, green: 0.74, blue: 0.52))
                .disabled(localSend.isScanningSubnet)
            }
            .padding(.horizontal, 4)

            if localSend.peers.isEmpty {
                Text("未发现设备时可点上方「扫描网段」或「+ IP」直接添加安卓手机或 PC（LocalSend / NekoDrop）。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .liquidGlassCard(cornerRadius: 18)
            } else {
                ForEach(localSend.peers) { peer in
                    HStack(spacing: 12) {
                        Image(systemName: peer.device.deviceType == "desktop" ? "laptopcomputer" : "smartphone")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundColor(Color(red: 0.12, green: 0.74, blue: 0.52))
                            .frame(width: 40, height: 40)
                            .background(Color(red: 0.12, green: 0.74, blue: 0.52).opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.device.alias)
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(1)
                            Text("\(peer.ip) · \(peer.device.protocolName.uppercased())")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Button {
                            clipboardInitialPeerId = peer.id
                            isClipboardSheetPresented = true
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 34, height: 34)
                                .background(.regularMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)

                        Button(localSend.stagedFiles.isEmpty ? "发送" : "发队列(\(localSend.stagedFiles.count))") {
                            if localSend.stagedFiles.isEmpty {
                                peerForDirectSend = peer
                                isDirectPickerChoicePresented = true
                            } else {
                                localSend.sendStagedFiles(to: peer)
                            }
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color(red: 0.12, green: 0.74, blue: 0.52), in: Capsule())
                        .foregroundColor(.white)
                        .buttonStyle(.plain)
                        .disabled(localSend.isSending)
                    }
                    .padding(13)
                    .liquidGlassCard(cornerRadius: 18)
                }
            }
        }
    }

    private var localNodeFooter: some View {
        HStack(spacing: 8) {
            Image(systemName: localSend.isServerListening ? "checkmark.shield.fill" : "antenna.radiowaves.left.and.right")
                .foregroundColor(Color(red: 0.12, green: 0.74, blue: 0.52))
            let ipLabel = localSend.localIpAddress.isEmpty ? "未连接 Wi-Fi" : "\(localSend.localIpAddress):53317"
            Text("局域网直连 · 本机 \(ipLabel) · \(localSend.statusText)")
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .liquidGlassCard(cornerRadius: 16, tint: Color(red: 0.12, green: 0.74, blue: 0.52))
    }

    private func statusLabel(for task: TransferTaskItem) -> String {
        switch task.status {
        case .preparing: return "准备中"
        case .transferring: return "\(Int(task.progress * 100))%"
        case .completed: return "完成"
        case .failed: return "失败"
        }
    }

    private func statusColor(for task: TransferTaskItem) -> Color {
        switch task.status {
        case .preparing: return .secondary
        case .transferring: return Color(red: 0.16, green: 0.48, blue: 1.0)
        case .completed: return Color(red: 0.12, green: 0.74, blue: 0.52)
        case .failed: return .red
        }
    }
}

// MARK: - Tab 3: Settings ("设置")

struct AppleLinkSettingsView: View {
    @StateObject private var localSend = LocalSendClientV2.shared
    @StateObject private var discovery = AppleLinkDiscoveryManager.shared

    let onOpenUpstreamSettings: () -> Void
    let onOpenSessionsView: () -> Void
    let onOpenActionsView: () -> Void

    @AppStorage("applelink_use_ultra_stream") private var useUltraStream = true
    @AppStorage("applelink_ultra_fec") private var ultraFecEnabled = true
    @AppStorage("applelink_virtual_display") private var useVirtualDisplay = true
    @AppStorage("applelink_turn_screen_off") private var turnScreenOff = true
    @AppStorage("applelink_clipboard_sync") private var enableClipboardSync = true
    @AppStorage("applelink_max_fps") private var maxFPS = 120
    @AppStorage("applelink_latency_mode") private var latencyModeRaw = AppleLinkDiscoveryManager.SynergyLatencyMode.ultraLow.rawValue
    @AppStorage("applelink_enable_audio") private var enableAudio = true
    @AppStorage("applelink_edge_gestures_enabled") private var edgeGesturesEnabled = true

    @State private var aliasDraft = ""
    @State private var isHistoryPresented = false
    @State private var isPairSheetPresented = false

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text("设置")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(.primary)
                    .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 12) {
                    Text("本机互联身份")
                        .font(.headline)
                    HStack {
                        TextField("设备名称", text: $aliasDraft)
                            .textFieldStyle(.roundedBorder)
                        Button("保存") {
                            localSend.updateAlias(aliasDraft)
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color(red: 0.16, green: 0.48, blue: 1.0), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundColor(.white)
                        .buttonStyle(.plain)
                    }
                    HStack {
                        Text("局域网收件服务")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(localSend.isServerListening ? "在线 (\(localSend.localIpAddress):53317)" : "未监听")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(localSend.isServerListening ? Color(red: 0.12, green: 0.74, blue: 0.52) : .orange)
                    }
                    Button {
                        isHistoryPresented = true
                    } label: {
                        HStack {
                            Text("已接收文件（存至「文件」App）")
                                .font(.subheadline)
                            Spacer()
                            Text("\(localSend.receivedFiles.count) 个")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
                .liquidGlassCard(cornerRadius: 22)

                VStack(alignment: .leading, spacing: 10) {
                    Text("妙享桌面默认参数")
                        .font(.headline)
                    HStack {
                        Text("投屏引擎")
                            .font(.subheadline)
                        Spacer()
                        Picker("投屏引擎", selection: $useUltraStream) {
                            Text("极速内核 (UDP)").tag(true)
                            Text("兼容 (Scrcpy)").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                    }
                    if useUltraStream {
                        Toggle("UDP 前向纠错 (抗 Wi-Fi 丢包)", isOn: $ultraFecEnabled)
                    }
                    HStack {
                        Text("投屏帧率")
                            .font(.subheadline)
                        Spacer()
                        Picker("投屏帧率", selection: $maxFPS) {
                            Text("60 Hz").tag(60)
                            Text("90 Hz").tag(90)
                            Text("120 Hz").tag(120)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                    }
                    HStack {
                        Text("延迟与画质")
                            .font(.subheadline)
                        Spacer()
                        Picker("延迟与画质", selection: $latencyModeRaw) {
                            ForEach(AppleLinkDiscoveryManager.SynergyLatencyMode.allCases) { mode in
                                Text(mode.title).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Toggle("使用独立虚拟屏", isOn: $useVirtualDisplay)
                    Toggle("连接后自动熄灭安卓物理屏", isOn: $turnScreenOff)
                    Toggle("同步传输设备音频 (Opus 低延迟)", isOn: $enableAudio)
                    Toggle("全屏手势导航 (左/右返回 · 底部桌面/多任务)", isOn: $edgeGesturesEnabled)
                    Toggle("启用 Scrcpy 双向剪贴板同步", isOn: $enableClipboardSync)
                }
                .padding(16)
                .liquidGlassCard(cornerRadius: 22)

                VStack(alignment: .leading, spacing: 12) {
                    Text("高级工具")
                        .font(.headline)
                    settingsRow(icon: "slider.horizontal.3", title: "Scrcpy 核心与解码设置", action: onOpenUpstreamSettings)
                    Divider()
                    settingsRow(icon: "rectangle.stack", title: "管理已保存的 Scrcpy 会话", action: onOpenSessionsView)
                    Divider()
                    settingsRow(icon: "bolt.fill", title: "管理快捷动作 (Actions)", action: onOpenActionsView)
                    Divider()
                    settingsRow(icon: "qrcode", title: "非 Root 安卓手动无线调试配对") {
                        isPairSheetPresented = true
                    }
                }
                .padding(16)
                .liquidGlassCard(cornerRadius: 22)
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 104)
        }
        .onAppear {
            aliasDraft = localSend.deviceAlias
        }
        .sheet(isPresented: $isHistoryPresented) {
            AppleLinkReceivedHistorySheet()
        }
        .sheet(isPresented: $isPairSheetPresented) {
            AppleLinkManualAdbPairSheet(devices: discovery.devices)
        }
    }

    private func settingsRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))
                    .frame(width: 24)
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Supporting Sheets

struct AppleLinkDeviceDetailSheet: View {
    let device: AppleLinkUnifiedDevice
    @Binding var useVirtualDisplay: Bool
    @Binding var turnScreenOff: Bool
    @Binding var enableClipboardSync: Bool
    @Binding var maxFPS: Int
    let onOpenMoonlight: (DiscoveredAndroidDevice) -> Void
    let onLaunchSynergy: (DiscoveredAndroidDevice, String?, Int?) -> Void
    let onSwitchToTransfer: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var localSend = LocalSendClientV2.shared
    @State private var manualAdbPort = ""
    @State private var customClipText = ""
    @State private var feedbackText: String?

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("设备信息")) {
                    LabeledContentRow(label: "名称", value: device.alias)
                    LabeledContentRow(label: "IP 地址", value: device.ip)
                    LabeledContentRow(label: "型号", value: device.model)
                    if device.battery >= 0 {
                        LabeledContentRow(label: "电量", value: "\(device.battery)%")
                    }
                }

                if let androidDev = device.androidDevice {
                    Section(header: Text("妙享桌面（Moonlight 120Hz 原生屏 · 推荐）")) {
                        Button {
                            onOpenMoonlight(androidDev)
                        } label: {
                            HStack {
                                Image(systemName: "sparkles.tv")
                                Text("进入妙享桌面（完整应用抽屉 · 无黑边）")
                                    .fontWeight(.semibold)
                            }
                        }
                    }

                    Section(header: Text("旧版兼容投屏（HyperStream / Scrcpy 备用）")) {
                        Picker("投屏帧率", selection: $maxFPS) {
                            Text("60 Hz").tag(60)
                            Text("90 Hz").tag(90)
                            Text("120 Hz").tag(120)
                        }
                        .pickerStyle(.segmented)
                        Toggle("独立虚拟屏（跟随后端/原生比例）", isOn: $useVirtualDisplay)
                        Toggle("安卓熄屏运行", isOn: $turnScreenOff)
                        Toggle("剪贴板同步", isOn: $enableClipboardSync)
                        HStack {
                            Text("手动指定端口")
                            Spacer()
                            TextField(androidDev.adbTlsPort > 0 ? "\(androidDev.adbTlsPort)" : "自动", text: $manualAdbPort)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                        }
                        Button {
                            let portOverride = Int(manualAdbPort.trimmingCharacters(in: .whitespacesAndNewlines))
                            onLaunchSynergy(androidDev, nil, portOverride)
                        } label: {
                            HStack {
                                Image(systemName: "macwindow.on.rectangle")
                                Text("启动旧版极速投屏（免配对备用）")
                                    .fontWeight(.medium)
                            }
                        }
                    }

                    if !androidDev.apps.isEmpty {
                        Section(header: Text("在虚拟屏直接打开安卓应用")) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(androidDev.apps) { app in
                                        Button(app.label) {
                                            let portOverride = Int(manualAdbPort.trimmingCharacters(in: .whitespacesAndNewlines))
                                            onLaunchSynergy(androidDev, app.packageName, portOverride)
                                        }
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }

                if let peer = device.localSendPeer {
                    Section(header: Text("互传与剪贴板")) {
                        Button("前往「互传」发送文件给 \(peer.device.alias)") {
                            onSwitchToTransfer()
                        }
                        if #available(iOS 16.0, *) {
                            PasteButton(payloadType: String.self) { strings in
                                if let first = strings.first {
                                    localSend.pushClipboardText(first, to: peer) { _, msg in
                                        feedbackText = msg
                                    }
                                }
                            }
                        }
                        HStack {
                            TextField("输入要推送到安卓的文本", text: $customClipText)
                            Button("推送") {
                                localSend.pushClipboardText(customClipText, to: peer) { ok, msg in
                                    feedbackText = msg
                                    if ok { customClipText = "" }
                                }
                            }
                            .disabled(customClipText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if let fb = feedbackText {
                            Text(fb)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(device.alias)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct LabeledContentRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .foregroundColor(.primary)
        }
    }
}

private struct AppleLinkAddIpSheet: View {
    @Binding var manualIp: String
    let onSubmit: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section(
                    header: Text("输入目标设备局域网 IP"),
                    footer: Text("默认探测端口 53317，自动适配 HTTPS / HTTP，并同步查询安卓妙享桌面服务。")
                ) {
                    TextField("例如 192.168.5.8", text: $manualIp)
                        .keyboardType(.decimalPad)
                }
            }
            .navigationTitle("添加局域网设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("探测并添加") {
                        onSubmit(manualIp)
                        dismiss()
                    }
                    .disabled(manualIp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct AppleLinkClipboardSheet: View {
    let peers: [LocalSendPeerItem]
    var initialPeerId: String? = nil
    @StateObject private var localSend = LocalSendClientV2.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPeerId: String = ""
    @State private var customText: String = ""
    @State private var feedback: String?

    private var targetPeer: LocalSendPeerItem? {
        peers.first(where: { $0.id == selectedPeerId }) ?? peers.first
    }

    var body: some View {
        NavigationView {
            Form {
                if peers.isEmpty {
                    Section {
                        Text("暂未发现支持局域网的在线设备，请先在「互传」或首页刷新发现。")
                            .foregroundColor(.secondary)
                    }
                } else {
                    Section(header: Text("目标设备")) {
                        Picker("发送给", selection: $selectedPeerId) {
                            ForEach(peers) { peer in
                                Text("\(peer.device.alias) (\(peer.ip))").tag(peer.id)
                            }
                        }
                    }

                    Section(header: Text("快速推送剪贴板")) {
                        if #available(iOS 16.0, *) {
                            PasteButton(payloadType: String.self) { strings in
                                if let first = strings.first, let peer = targetPeer {
                                    localSend.pushClipboardText(first, to: peer) { _, msg in
                                        feedback = msg
                                    }
                                }
                            }
                        }
                        Button("读取系统剪贴板并推送") {
                            if let peer = targetPeer {
                                localSend.pushSystemClipboard(to: peer) { _, msg in
                                    feedback = msg
                                }
                            }
                        }
                    }

                    Section(
                        header: Text("或手动输入文本推送"),
                        footer: Text("若使用百度等第三方输入法内置剪贴板，请直接点击上方输入框并用输入法剪贴板粘贴后发送。")
                    ) {
                        TextEditor(text: $customText)
                            .frame(minHeight: 80)
                        Button("发送文本到目标剪贴板") {
                            if let peer = targetPeer {
                                localSend.pushClipboardText(customText, to: peer) { ok, msg in
                                    feedback = msg
                                    if ok { customText = "" }
                                }
                            }
                        }
                        .disabled(customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let fb = feedback {
                        Section(header: Text("结果")) {
                            Text(fb)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("局域网剪贴板推送")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if let initial = initialPeerId, peers.contains(where: { $0.id == initial }) {
                    selectedPeerId = initial
                } else if selectedPeerId.isEmpty, let first = peers.first {
                    selectedPeerId = first.id
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct AppleLinkTextStageSheet: View {
    @Binding var textDraft: String
    let onStage: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("将长文本打包为 .txt 加入待发队列")) {
                    TextEditor(text: $textDraft)
                        .frame(minHeight: 140)
                }
            }
            .navigationTitle("暂存文本文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("加入队列") {
                        onStage(textDraft)
                        textDraft = ""
                        dismiss()
                    }
                    .disabled(textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct AppleLinkReceivedHistorySheet: View {
    @StateObject private var localSend = LocalSendClientV2.shared
    @Environment(\.dismiss) private var dismiss
    @State private var shareURL: URL?

    var body: some View {
        NavigationView {
            List {
                if localSend.receivedFiles.isEmpty {
                    Text("尚未收到任何文件。接收到的文件会自动保存到「文件」App -> 我的 iPhone -> Screen Remote -> AppleLinkReceived。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(localSend.receivedFiles) { item in
                        Button {
                            if FileManager.default.fileExists(atPath: item.fileURL.path) {
                                shareURL = item.fileURL
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.fileName)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(.primary)
                                    Text("来自 \(item.senderAlias) · \(LocalSendClientV2.formatBytes(item.sizeBytes))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "square.and.arrow.up")
                                    .font(.caption)
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                }
            }
            .navigationTitle("已接收文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .destructiveAction) {
                    if !localSend.receivedFiles.isEmpty {
                        Button("清空") {
                            localSend.clearReceivedHistory()
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )) {
                if let url = shareURL {
                    NativeShareSheet(activityItems: [url])
                }
            }
        }
    }
}

private struct AppleLinkManualAdbPairSheet: View {
    let devices: [DiscoveredAndroidDevice]
    @Environment(\.dismiss) private var dismiss

    @State private var host = ""
    @State private var port = ""
    @State private var code = ""
    @State private var resultText: String?
    @State private var isPairing = false

    var body: some View {
        NavigationView {
            Form {
                Section(
                    header: Text("仅用于未 Root 设备"),
                    footer: Text("已 Root 的安卓设备无需使用此页面，直接在首页点「进入桌面」即可免配对直连。")
                ) {
                    TextField("安卓 IP", text: $host)
                    TextField("配对端口", text: $port)
                        .keyboardType(.numberPad)
                    TextField("6 位无线配对码", text: $code)
                        .keyboardType(.numberPad)
                }

                Section {
                    Button(isPairing ? "正在配对..." : "立即配对") {
                        isPairing = true
                        AppleLinkDiscoveryManager.shared.pairWirelessDebugging(host: host, port: port, code: code) { _, msg in
                            isPairing = false
                            resultText = msg
                        }
                    }
                    .disabled(isPairing || host.isEmpty || port.isEmpty || code.isEmpty)
                }

                if let res = resultText {
                    Section(header: Text("输出")) {
                        Text(res).font(.footnote)
                    }
                }
            }
            .navigationTitle("无线调试配对")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if let first = devices.first {
                    host = first.host
                    if first.adbPairingPort > 0 {
                        port = "\(first.adbPairingPort)"
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// Compatibility wrapper if referenced externally
struct HyperSynergyHubView: View {
    var body: some View {
        AppleLinkConnectView(
            onConnectSession: { session in
                NotificationCenter.default.post(
                    name: .startSchemeConnection,
                    object: nil,
                    userInfo: ["session": session.sessionModel]
                )
            },
            onLaunchUltraStream: { _ in },
            onOpenDesktopTab: {},
            onLaunchMoonlightForDevice: { _, _ in },
            onOpenTransferTab: {},
            onOpenSettingsTab: {},
            onOpenSessionsView: {},
            onOpenActionsView: {}
        )
    }
}
