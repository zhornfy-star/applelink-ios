import SwiftUI
import UIKit

enum AppleLinkTab: Int, CaseIterable, Identifiable {
    case connect = 0
    case desktop = 1
    case transfer = 2
    case settings = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .connect: return "互联"
        case .desktop: return "桌面"
        case .transfer: return "互传"
        case .settings: return "设置"
        }
    }

    var systemImage: String {
        switch self {
        case .connect: return "dot.radiowaves.left.and.right"
        case .desktop: return "display"
        case .transfer: return "paperplane.fill"
        case .settings: return "gearshape.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .connect: return Color(red: 0.16, green: 0.48, blue: 1.0)
        case .desktop: return Color(red: 0.36, green: 0.38, blue: 0.98)
        case .transfer: return Color(red: 0.12, green: 0.74, blue: 0.52)
        case .settings: return Color(red: 0.42, green: 0.50, blue: 0.96)
        }
    }
}

struct AppleLinkAmbientBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            (colorScheme == .dark
                ? Color(red: 0.055, green: 0.070, blue: 0.105)
                : Color(red: 0.945, green: 0.962, blue: 0.990))
                .ignoresSafeArea()

            RadialGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.15, green: 0.48, blue: 1.0).opacity(colorScheme == .dark ? 0.22 : 0.14),
                    .clear
                ]),
                center: .topLeading,
                startRadius: 20,
                endRadius: 380
            )
            .ignoresSafeArea()

            RadialGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.10, green: 0.76, blue: 0.56).opacity(colorScheme == .dark ? 0.18 : 0.12),
                    .clear
                ]),
                center: .bottomTrailing,
                startRadius: 20,
                endRadius: 420
            )
            .ignoresSafeArea()
        }
    }
}

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 22
    var tint: Color = .clear
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                    if tint != .clear {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(tint.opacity(colorScheme == .dark ? 0.14 : 0.10))
                    } else {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.white.opacity(colorScheme == .dark ? 0.03 : 0.26))
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(colorScheme == .dark ? 0.34 : 0.78),
                                Color.white.opacity(colorScheme == .dark ? 0.08 : 0.22),
                                Color.white.opacity(colorScheme == .dark ? 0.18 : 0.46)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.9
                    )
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.08),
                radius: 16,
                x: 0,
                y: 8
            )
    }
}

extension View {
    func liquidGlassCard(cornerRadius: CGFloat = 22, tint: Color = .clear) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, tint: tint))
    }
}

struct LiquidGlassCircleButton: View {
    let systemName: String
    var rotationDegrees: Double = 0
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.primary)
                .rotationEffect(.degrees(rotationDegrees))
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(colorScheme == .dark ? 0.28 : 0.72),
                            lineWidth: 0.85
                        )
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.08), radius: 8, x: 0, y: 4)
        }
        .buttonStyle(.plain)
    }
}

struct AppleLinkLiquidTabBar: View {
    @Binding var selectedTab: AppleLinkTab
    @Namespace private var dropletNamespace
    @Environment(\.colorScheme) private var colorScheme
    @GestureState private var isDragging = false

    private let tabs = AppleLinkTab.allCases

    var body: some View {
        GeometryReader { geo in
            let innerWidth = max(120, geo.size.width - 12)
            let slotWidth = innerWidth / CGFloat(tabs.count)

            HStack(spacing: 0) {
                ForEach(tabs) { tab in
                    let isSelected = tab == selectedTab
                    Button {
                        select(tab)
                    } label: {
                        ZStack {
                            if isSelected {
                                Capsule()
                                    .fill(.regularMaterial)
                                    .overlay(
                                        Capsule()
                                            .fill(tab.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12))
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(
                                                LinearGradient(
                                                    colors: [
                                                        Color.white.opacity(colorScheme == .dark ? 0.55 : 0.92),
                                                        Color.white.opacity(0.12)
                                                    ],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing
                                                ),
                                                lineWidth: 1.0
                                            )
                                    )
                                    .shadow(color: tab.accentColor.opacity(0.24), radius: 8, x: 0, y: 3)
                                    .matchedGeometryEffect(id: "liquidTabDroplet", in: dropletNamespace)
                            }

                            VStack(spacing: 3) {
                                Image(systemName: tab.systemImage)
                                    .font(.system(size: 17, weight: isSelected ? .semibold : .medium))
                                Text(tab.title)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            }
                            .foregroundColor(isSelected ? tab.accentColor : .secondary)
                            .scaleEffect(isSelected && isDragging ? 1.08 : 1.0)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            .background(
                ZStack {
                    Capsule().fill(.ultraThinMaterial)
                    Capsule().fill(Color.white.opacity(colorScheme == .dark ? 0.04 : 0.28))
                }
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(colorScheme == .dark ? 0.42 : 0.85),
                                Color.white.opacity(colorScheme == .dark ? 0.10 : 0.25),
                                Color.white.opacity(colorScheme == .dark ? 0.22 : 0.55)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.0
                    )
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 20, x: 0, y: 10)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .updating($isDragging) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        let x = min(max(0, value.location.x - 6), innerWidth - 1)
                        let idx = min(tabs.count - 1, max(0, Int(x / slotWidth)))
                        let target = tabs[idx]
                        if target != selectedTab {
                            select(target)
                        }
                    }
            )
        }
        .frame(height: 62)
        .padding(.horizontal, 24)
        .padding(.bottom, 6)
    }

    private func select(_ tab: AppleLinkTab) {
        guard tab != selectedTab else { return }
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            selectedTab = tab
        }
    }
}

struct AppleLinkUnifiedDevice: Identifiable, Hashable {
    var id: String { ip }
    let ip: String
    var alias: String
    var model: String
    var isAndroid: Bool
    var isDesktop: Bool
    var battery: Int
    var androidDevice: DiscoveredAndroidDevice?
    var localSendPeer: LocalSendPeerItem?

    var hasSynergyCapability: Bool {
        androidDevice != nil
    }

    var capabilitySummary: String {
        var tags: [String] = []
        if let ad = androidDevice {
            if ad.isAppleLinkCompanion {
                tags.append(ad.adbTlsPort > 0 ? "妙享桌面 · 就绪" : "妙享桌面 · 免配对")
            } else if ad.adbTlsPort > 0 {
                tags.append("无线调试 \(ad.adbTlsPort)")
            }
        }
        if let peer = localSendPeer {
            tags.append("LocalSend (\(peer.device.protocolName.uppercased()))")
        }
        if battery >= 0 {
            tags.append("电量 \(battery)%")
        }
        return tags.isEmpty ? ip : tags.joined(separator: " · ")
    }

    static func merge(
        androidDevices: [DiscoveredAndroidDevice],
        peers: [LocalSendPeerItem]
    ) -> [AppleLinkUnifiedDevice] {
        var map: [String: AppleLinkUnifiedDevice] = [:]

        for dev in androidDevices {
            map[dev.host] = AppleLinkUnifiedDevice(
                ip: dev.host,
                alias: dev.alias,
                model: dev.model,
                isAndroid: true,
                isDesktop: false,
                battery: dev.battery,
                androidDevice: dev,
                localSendPeer: nil
            )
        }

        for peer in peers {
            let isDesktop = peer.device.deviceType.lowercased() == "desktop"
                || peer.device.deviceType.lowercased() == "laptop"
            let looksAndroid = peer.device.alias.lowercased().contains("applelink")
                || peer.device.deviceModel.lowercased().contains("zte")
                || peer.device.deviceModel.lowercased().contains("xiaomi")
                || peer.device.deviceModel.lowercased().contains("android")

            if var existing = map[peer.ip] {
                existing.localSendPeer = peer
                if existing.alias.hasPrefix("Android (") {
                    existing.alias = peer.device.alias
                }
                map[peer.ip] = existing
            } else {
                map[peer.ip] = AppleLinkUnifiedDevice(
                    ip: peer.ip,
                    alias: peer.device.alias,
                    model: peer.device.deviceModel,
                    isAndroid: looksAndroid || !isDesktop,
                    isDesktop: isDesktop,
                    battery: -1,
                    androidDevice: nil,
                    localSendPeer: peer
                )
            }
        }

        return map.values.sorted { lhs, rhs in
            if lhs.hasSynergyCapability != rhs.hasSynergyCapability {
                return lhs.hasSynergyCapability && !rhs.hasSynergyCapability
            }
            return lhs.alias.localizedCaseInsensitiveCompare(rhs.alias) == .orderedAscending
        }
    }
}

struct AppleLinkTopologyHeroView: View {
    let devices: [AppleLinkUnifiedDevice]
    let onTapDevice: (AppleLinkUnifiedDevice) -> Void

    @State private var pulse = false
    @Environment(\.colorScheme) private var colorScheme

    private let nodeOffsets: [(CGFloat, CGFloat)] = [
        (-102, -56),
        (102, -52),
        (-96, 52),
        (96, 52)
    ]

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .stroke(
                        Color(red: 0.16, green: 0.48, blue: 1.0).opacity(pulse ? 0.08 : 0.24),
                        lineWidth: 1.2
                    )
                    .frame(width: pulse ? 196 : 158, height: pulse ? 196 : 158)
                    .animation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true), value: pulse)

                Circle()
                    .stroke(
                        Color(red: 0.16, green: 0.48, blue: 1.0).opacity(0.20),
                        style: StrokeStyle(lineWidth: 1.1, dash: [5, 5])
                    )
                    .frame(width: 146, height: 146)

                Circle()
                    .stroke(
                        Color(red: 0.16, green: 0.48, blue: 1.0).opacity(0.28),
                        lineWidth: 1.2
                    )
                    .frame(width: 96, height: 96)

                // Center iPhone node
                VStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.22, green: 0.56, blue: 1.0),
                                        Color(red: 0.12, green: 0.36, blue: 0.88)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 44, height: 64)
                            .shadow(color: Color(red: 0.16, green: 0.48, blue: 1.0).opacity(0.35), radius: 10, x: 0, y: 4)
                        Image(systemName: "iphone")
                            .font(.system(size: 26, weight: .light))
                            .foregroundColor(.white)
                    }
                    Circle()
                        .fill(Color(red: 0.12, green: 0.80, blue: 0.52))
                        .frame(width: 8, height: 8)
                        .shadow(color: Color(red: 0.12, green: 0.80, blue: 0.52).opacity(0.6), radius: 4)
                }

                // Floating orbit device pills (max 4)
                ForEach(Array(devices.prefix(4).enumerated()), id: \.element.id) { idx, dev in
                    let offset = nodeOffsets[idx]
                    Button {
                        onTapDevice(dev)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(dev.hasSynergyCapability ? Color(red: 0.12, green: 0.78, blue: 0.52) : Color(red: 0.20, green: 0.54, blue: 1.0))
                                .frame(width: 7, height: 7)
                            Text(dev.alias)
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                                .foregroundColor(.primary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: 126)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    Color.white.opacity(colorScheme == .dark ? 0.34 : 0.82),
                                    lineWidth: 0.8
                                )
                        )
                        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 3)
                    }
                    .buttonStyle(.plain)
                    .offset(x: offset.0, y: offset.1)
                }
            }
            .frame(height: 196)
            .onAppear { pulse = true }

            VStack(spacing: 3) {
                Text(UIDevice.current.name)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.primary)
                Text(devices.isEmpty ? "正在发现局域网互联设备..." : "\(devices.count) 台设备在线")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(devices.isEmpty ? .secondary : Color(red: 0.16, green: 0.52, blue: 0.98))
            }
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .liquidGlassCard(cornerRadius: 24, tint: Color(red: 0.16, green: 0.48, blue: 1.0))
    }
}
