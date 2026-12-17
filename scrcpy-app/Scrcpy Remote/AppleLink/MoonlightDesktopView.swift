import SwiftUI
import UIKit

// MARK: - Dedicated Tab 2: 妙享桌面 (Native Moonlight/Sunshine 120Hz Streaming + DDNS / IPv6 / IPv4)

struct MoonlightDesktopView: View {
    @StateObject private var ml = AppleLinkMoonlightManager.shared
    @StateObject private var discovery = AppleLinkDiscoveryManager.shared
    @StateObject private var localSend = LocalSendClientV2.shared

    let onLaunchStream: (MoonlightLaunchSession) -> Void

    @AppStorage("applelink_ml_fps") private var streamFps = 120
    @AppStorage("applelink_ml_bitrate") private var bitrateMbps = 16
    @AppStorage("applelink_ml_res_preset") private var resolutionPreset = "native"
    @AppStorage("applelink_ml_hevc") private var enableHevc = true
    @AppStorage("applelink_ml_audio") private var enableAudio = true

    @State private var isAddHostPresented = false
    @State private var draftAlias = ""
    @State private var draftAddress = ""
    @State private var draftPort = "47989"
    @State private var alertMessage: String?

    /// Merges manually saved hosts (DDNS / IPv6 / IPv4) with auto-discovered LAN Android devices.
    private var displayedHosts: [MoonlightRemoteHost] {
        var list = ml.savedHosts
        let existingKeys = Set(list.map { "\($0.address.lowercased()):\($0.httpPort)" })

        // Pull LAN Android devices from AppleLinkDiscoveryManager & LocalSend peers
        var lanCandidates: [(name: String, ip: String)] = []
        for dev in discovery.devices {
            if !dev.host.isEmpty {
                lanCandidates.append((dev.alias, dev.host))
            }
        }
        for peer in localSend.peers {
            let modelLower = peer.device.deviceModel.lowercased()
            let aliasLower = peer.device.alias.lowercased()
            if !peer.ip.isEmpty && (aliasLower.contains("applelink") || modelLower.contains("android") || modelLower.contains("zte")) {
                lanCandidates.append((peer.device.alias, peer.ip))
            }
        }

        var seenLan = Set<String>()
        for cand in lanCandidates {
            let k = "\(cand.ip.lowercased()):47989"
            if existingKeys.contains(k) || !seenLan.insert(k).inserted { continue }
            list.append(
                MoonlightRemoteHost(
                    id: "lan-\(cand.ip)",
                    name: cand.name,
                    address: cand.ip,
                    httpPort: 47989,
                    httpsPort: 47984,
                    uniqueId: nil,
                    isPaired: false,
                    isManual: false,
                    lastConnectedAt: nil
                )
            )
        }
        return list
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                topBar

                if let pin = ml.activePairingPin {
                    pairingPinBanner(pin: pin, hostName: ml.activePairingHostName ?? "远程主机")
                } else if ml.isBusy, let msg = ml.busyMessage {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(msg)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                        Spacer()
                    }
                    .padding(14)
                    .liquidGlassCard(cornerRadius: 18, tint: Color(red: 0.16, green: 0.48, blue: 1.0))
                }

                sectionTitle("串流主机（支持局域网 / IPv6 / DDNS）")

                if displayedHosts.isEmpty {
                    emptyHostsCard
                } else {
                    VStack(spacing: 10) {
                        ForEach(displayedHosts) { host in
                            hostCard(host)
                        }
                    }
                }

                sectionTitle("串流参数")
                qualitySettingsCard

                remoteHintCard
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 112)
        }
        .sheet(isPresented: $isAddHostPresented) {
            addHostSheet
        }
        .onAppear {
            consumePendingQuickConnectIfNeeded()
        }
        .onChange(of: ml.pendingQuickConnectHostId) { _ in
            consumePendingQuickConnectIfNeeded()
        }
        .alert("妙享桌面提示", isPresented: Binding(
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
            VStack(alignment: .leading, spacing: 2) {
                Text("妙享桌面")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(.primary)
                Text("原生 120Hz 极速串流 · 支持 IPv6 / DDNS 远程")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button {
                draftAlias = ""
                draftAddress = ""
                draftPort = "47989"
                isAddHostPresented = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .bold))
                    Text("添加主机")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    LinearGradient(
                        colors: [Color(red: 0.16, green: 0.48, blue: 1.0), Color(red: 0.34, green: 0.36, blue: 0.96)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func pairingPinBanner(pin: String, hostName: String) -> some View {
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "lock.shield.fill")
                    .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))
                Text("正在配对：\(hostName)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                ProgressView()
            }
            Text(pin)
                .font(.system(size: 38, weight: .bold, design: .monospaced))
                .kerning(8)
                .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))
                .padding(.vertical, 6)
            Text("请在安卓端 AppleLink「设置 → 配对 Moonlight 客户端」中输入上方 4 位 PIN 码。")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 20, tint: Color(red: 0.16, green: 0.48, blue: 1.0))
    }

    private var emptyHostsCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "display.2")
                .font(.system(size: 34))
                .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))
            Text("暂未发现可串流的安卓主机")
                .font(.headline)
            Text("同一局域网会自动发现开启 Moonlight 服务端的安卓设备；远程控制请点击右上角「添加主机」填入 IPv4、IPv6 或 DDNS 域名。")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button("手动添加 IP / IPv6 / DDNS") {
                isAddHostPresented = true
            }
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(Color(red: 0.16, green: 0.48, blue: 1.0), in: Capsule())
        }
        .frame(maxWidth: .infinity)
        .padding(22)
        .liquidGlassCard(cornerRadius: 22)
    }

    private func hostCard(_ host: MoonlightRemoteHost) -> some View {
        let isIpv6 = host.address.contains(":")
        let isDomain = !isIpv6 && host.address.range(of: "^[0-9.]+$", options: .regularExpression) == nil
        let badgeText = isDomain ? "DDNS" : (isIpv6 ? "IPv6" : (host.isManual ? "远程/手动" : "局域网"))

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(red: 0.16, green: 0.48, blue: 1.0).opacity(0.16))
                    .frame(width: 46, height: 46)
                Image(systemName: isDomain || isIpv6 ? "globe" : "iphone.and.arrow.forward")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(red: 0.16, green: 0.48, blue: 1.0).opacity(0.14), in: Capsule())
                }
                Text(host.displayEndpoint)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Text(host.isPaired ? "已配对 · 点击直连" : "未配对 · 点击自动发起配对")
                    .font(.system(size: 11))
                    .foregroundColor(host.isPaired ? .green : .orange)
            }

            Spacer()

            Button {
                connectOrPair(host)
            } label: {
                Text(host.isPaired ? "连接" : "配对")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        host.isPaired
                            ? Color(red: 0.12, green: 0.70, blue: 0.48)
                            : Color(red: 0.16, green: 0.48, blue: 1.0),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .disabled(ml.isBusy)
        }
        .padding(14)
        .liquidGlassCard(cornerRadius: 20)
        .contextMenu {
            Button {
                connectOrPair(host)
            } label: {
                Label("连接 / 配对", systemImage: "play.fill")
            }
            Button {
                Task {
                    let saved = ml.upsertHost(name: host.name, rawAddress: host.address, portOverride: host.httpPort, isManual: true) ?? host
                    let ok = await ml.pairHost(saved)
                    if !ok, let err = ml.lastError {
                        alertMessage = err
                    }
                }
            } label: {
                Label("重新配对（生成新 PIN）", systemImage: "key.fill")
            }
            if host.isManual {
                Button(role: .destructive) {
                    ml.removeHost(host)
                } label: {
                    Label("删除主机", systemImage: "trash")
                }
            }
        }
    }

    private var qualitySettingsCard: some View {
        VStack(spacing: 14) {
            HStack {
                Text("目标帧率")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("帧率", selection: $streamFps) {
                    Text("60 Hz").tag(60)
                    Text("120 Hz").tag(120)
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
            }

            Divider().opacity(0.35)

            HStack {
                Text("串流分辨率")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("分辨率", selection: $resolutionPreset) {
                    Text("原生").tag("native")
                    Text("1080P").tag("1080p")
                    Text("720P").tag("720p")
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
            }

            Divider().opacity(0.35)

            HStack {
                Text("视频码率")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("码率", selection: $bitrateMbps) {
                    Text("8M").tag(8)
                    Text("16M").tag(16)
                    Text("25M").tag(25)
                    Text("40M").tag(40)
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
            }

            Divider().opacity(0.35)

            Toggle("优先 H.265 (HEVC) 硬件编码", isOn: $enableHevc)
                .font(.subheadline.weight(.medium))

            Divider().opacity(0.35)

            Toggle("接收手机声音（仅 iPhone 出声）", isOn: $enableAudio)
                .font(.subheadline.weight(.medium))
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 20)
    }

    private var remoteHintCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "network")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(Color(red: 0.16, green: 0.48, blue: 1.0))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text("支持 IPv6 直连 / DDNS 域名 / 内网穿透")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                Text("保存 DDNS 域名后，每次连接会自动实时解析最新 IPv4/IPv6 地址。走端口映射或 FRP 时需转发 TCP 47984/47989/48010 与 UDP 47998-48000。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(14)
        .liquidGlassCard(cornerRadius: 18)
    }

    private var addHostSheet: some View {
        NavigationView {
            Form {
                Section(header: Text("主机地址（IPv4 / IPv6 / DDNS 域名）")) {
                    TextField("例如 192.168.5.3 / 240e:... / home.ddns.net", text: $draftAddress)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    TextField("HTTP 端口（默认 47989）", text: $draftPort)
                        .keyboardType(.numberPad)
                }
                Section(header: Text("备注名称（可选）")) {
                    TextField("例如：主力安卓 / 家里手机", text: $draftAlias)
                }
                Section(footer: Text("支持直接粘贴裸 IPv6、带方括号 [IPv6]:端口 或 DDNS 域名。添加后点击卡片即可自动发起 PIN 配对并直连。")) {
                    EmptyView()
                }
            }
            .navigationTitle("添加远程主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { isAddHostPresented = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let portNum = Int(draftPort.trimmingCharacters(in: .whitespaces)) ?? 47989
                        if ml.upsertHost(name: draftAlias, rawAddress: draftAddress, portOverride: portNum, isManual: true) != nil {
                            isAddHostPresented = false
                        } else {
                            alertMessage = "请输入有效的 IPv4、IPv6 或 DDNS 域名"
                        }
                    }
                    .disabled(draftAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 4)
    }

    private func consumePendingQuickConnectIfNeeded() {
        guard let hostId = ml.pendingQuickConnectHostId else { return }
        ml.pendingQuickConnectHostId = nil
        if let target = ml.savedHosts.first(where: { $0.id == hostId }) {
            connectOrPair(target)
        }
    }

    private func resolveStreamDimensions() -> (Int, Int) {
        let native = UIScreen.main.nativeBounds
        let natW = max(360.0, Double(native.width))
        let natH = max(360.0, Double(native.height))
        let shortEdgeTarget: Double
        switch resolutionPreset {
        case "1080p":
            shortEdgeTarget = min(1080.0, natW)
        case "720p":
            shortEdgeTarget = min(720.0, natW)
        default:
            shortEdgeTarget = natW
        }
        let scale = shortEdgeTarget / natW
        let w = (Int((natW * scale).rounded()) & ~1)
        let h = (Int((natH * scale).rounded()) & ~1)
        return (max(360, w), max(360, h))
    }

    private func connectOrPair(_ host: MoonlightRemoteHost) {
        let saved = ml.upsertHost(name: host.name, rawAddress: host.address, portOverride: host.httpPort, isManual: host.isManual) ?? host
        let (targetW, targetH) = resolveStreamDimensions()

        Task {
            if let launch = await ml.prepareLaunch(
                host: saved,
                width: targetW,
                height: targetH,
                fps: streamFps,
                bitrateMbps: bitrateMbps,
                enableHevc: enableHevc,
                enableAudio: enableAudio
            ) {
                onLaunchStream(launch)
                return
            }

            if ml.lastError == "NEED_PAIR" {
                let paired = await ml.pairHost(saved)
                if paired {
                    if let launch = await ml.prepareLaunch(
                        host: saved,
                        width: targetW,
                        height: targetH,
                        fps: streamFps,
                        bitrateMbps: bitrateMbps,
                        enableHevc: enableHevc,
                        enableAudio: enableAudio
                    ) {
                        onLaunchStream(launch)
                    } else if let err = ml.lastError {
                        alertMessage = err
                    }
                } else if let err = ml.lastError {
                    alertMessage = err
                }
            } else if let err = ml.lastError {
                alertMessage = err
            }
        }
    }
}
