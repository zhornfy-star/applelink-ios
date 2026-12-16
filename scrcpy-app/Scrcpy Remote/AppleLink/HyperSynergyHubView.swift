import SwiftUI
import UniformTypeIdentifiers

struct HyperSynergyHubView: View {
    @StateObject private var discovery = AppleLinkDiscoveryManager.shared
    @StateObject private var localSend = LocalSendClientV2.shared

    @State private var turnScreenOff = true
    @State private var useVirtualDisplay = true
    @State private var selectedPeerForDirectSend: LocalSendPeerItem?
    @State private var isFileImporterPresented = false
    @State private var isAddIpPresented = false
    @State private var manualIpInput = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerBanner
                stagedFilesSection
                discoveredDevicesSection
                localSendSection
            }
            .padding(16)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("AppleLink 互联")
        .onAppear {
            discovery.startDiscovery()
            localSend.startDiscovery()
        }
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result, !urls.isEmpty {
                if let peer = selectedPeerForDirectSend {
                    selectedPeerForDirectSend = nil
                    localSend.sendFiles(urls: urls, to: peer)
                } else {
                    localSend.stageFiles(urls: urls)
                }
            } else {
                selectedPeerForDirectSend = nil
            }
        }
        .sheet(isPresented: $isAddIpPresented) {
            NavigationView {
                Form {
                    Section(header: Text("输入安卓 / Windows 局域网 IP"), footer: Text("默认探测端口 53317，自动适配 HTTPS/HTTP")) {
                        TextField("例如 192.168.5.8", text: $manualIpInput)
                            .keyboardType(.decimalPad)
                    }
                }
                .navigationTitle("添加局域网设备")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { isAddIpPresented = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("添加") {
                            localSend.probeAndRegisterIp(manualIpInput)
                            isAddIpPresented = false
                        }
                        .disabled(manualIpInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }

    private var headerBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("妙享桌面 · 文件互传")
                        .font(.headline)
                    Text("H.265 60fps 独立虚拟屏 · LocalSend v2.1 · 剪贴板共享")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    discovery.startDiscovery()
                    localSend.announce()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 12) {
                Button {
                    selectedPeerForDirectSend = nil
                    isFileImporterPresented = true
                } label: {
                    Label("预选文件", systemImage: "paperplane.fill")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    isAddIpPresented = true
                } label: {
                    Label("手动 + IP", systemImage: "plus.circle")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 16) {
                Toggle("独立虚拟屏", isOn: $useVirtualDisplay)
                    .font(.subheadline)
                Toggle("安卓熄屏", isOn: $turnScreenOff)
                    .font(.subheadline)
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(20)
    }

    @ViewBuilder
    private var stagedFilesSection: some View {
        if !localSend.stagedFiles.isEmpty {
            let totalSize = localSend.stagedFiles.reduce(Int64(0)) { $0 + $1.sizeBytes }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("待发送文件 (\(localSend.stagedFiles.count) · \(LocalSendClientV2.formatBytes(totalSize)))")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("+ 添加") {
                        selectedPeerForDirectSend = nil
                        isFileImporterPresented = true
                    }
                    .font(.caption.weight(.medium))
                    Button("清空") {
                        localSend.clearStagedFiles()
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }

                ForEach(localSend.stagedFiles) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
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
                    }
                    .padding(.vertical, 4)
                }

                if let onlyPeer = localSend.peers.first, localSend.peers.count == 1 {
                    Button {
                        localSend.sendStagedFiles(to: onlyPeer)
                    } label: {
                        Text("立即发送至 \(onlyPeer.device.alias)")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(localSend.isSending)
                }
            }
            .padding(14)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(18)
        }
    }

    private var discoveredDevicesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("妙享桌面 · 安卓设备")
                .font(.headline)

            if discovery.devices.isEmpty {
                Text("正在通过 Bonjour/mDNS 扫描局域网内的 AppleLink 与原生无线调试设备...")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(16)
            } else {
                ForEach(discovery.devices) { device in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.alias)
                                    .font(.headline)
                                Text("\(device.host):\(device.adbTlsPort > 0 ? "\(device.adbTlsPort)" : "未开无线调试")\(device.battery >= 0 ? " · 电量 \(device.battery)%" : "")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("进入桌面") {
                                discovery.launchSynergySession(
                                    device: device,
                                    packageName: nil,
                                    virtualDisplay: useVirtualDisplay,
                                    turnScreenOff: turnScreenOff
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(device.adbTlsPort <= 0)
                        }

                        if !device.apps.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(device.apps) { app in
                                        Button {
                                            discovery.launchSynergySession(
                                                device: device,
                                                packageName: app.packageName,
                                                virtualDisplay: useVirtualDisplay,
                                                turnScreenOff: turnScreenOff
                                            )
                                        } label: {
                                            Text(app.label)
                                                .font(.caption.weight(.medium))
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .background(Color.accentColor.opacity(0.14))
                                                .cornerRadius(12)
                                        }
                                        .disabled(device.adbTlsPort <= 0)
                                    }
                                }
                            }
                        }
                    }
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(16)
                }
            }
        }
    }

    private var localSendSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("附近互传设备（LocalSend v2.1）")
                    .font(.headline)
                Spacer()
                Text(localSend.statusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            if localSend.peers.isEmpty {
                Text("同 Wi-Fi 下打开安卓 AppleLink 或桌面端 LocalSend，或点击上方「手动 + IP」添加设备。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(16)
            } else {
                ForEach(localSend.peers) { peer in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.device.alias)
                                .font(.subheadline.weight(.semibold))
                            Text("\(peer.ip) · \(peer.device.deviceModel)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button {
                            localSend.pushClipboard(to: peer)
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("推送剪贴板")

                        Button(localSend.stagedFiles.isEmpty ? "发文件" : "发队列(\(localSend.stagedFiles.count))") {
                            if localSend.stagedFiles.isEmpty {
                                selectedPeerForDirectSend = peer
                                isFileImporterPresented = true
                            } else {
                                localSend.sendStagedFiles(to: peer)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .disabled(localSend.isSending)
                    }
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(16)
                }
            }
        }
    }
}
