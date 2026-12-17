//
//  MainContentView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/5/24.
//

import SwiftUI

struct MainContentView: View {
    @StateObject private var connectionManager = SessionConnectionManager.shared

    @State private var selectedTab: AppleLinkTab = .connect
    @State private var isSettingsPresented = false
    @State private var isSessionsSheetPresented = false
    @State private var isActionsSheetPresented = false
    @State private var isSessionCreatePresented = false
    @State private var isNewActionPresented = false
    @State private var editingSession: ScrcpySession? = nil
    @State private var savedSessions: [ScrcpySession] = []
    @State private var currentStatusMessage: String?
    @State private var userDismissedConnection: Bool = false
    @State private var showMigrationAlert: Bool = false
    @State private var legacyDeviceInfo: (host: String, port: String)?
    @State private var hasStartedDiscovery = false
    @State private var activeUltraStreamConfig: HyperStreamLaunchConfig?
    @State private var activeMoonlightSession: MoonlightLaunchSession?
    @EnvironmentObject var appSettings: AppSettings

    init(sessions: [ScrcpySession] = []) {
        self._savedSessions = State(initialValue: sessions)
    }

    func reloadSessions() {
        savedSessions = SessionManager.shared.loadSessions().map {
            ScrcpySession(sessionModel: $0)
        }
    }

    private func connectToSession(_ session: ScrcpySession) {
        userDismissedConnection = false

        SessionConnectionManager.shared.connectToSession(
            session.sessionModel,
            statusCallback: { status, message, _ in
                DispatchQueue.main.async {
                    self.currentStatusMessage = message
                }
                if status == ScrcpyStatusSDLWindowAppeared {
                    print("✅ Connected to session:", session.title)
                }
            },
            errorCallback: { title, message in
                print("❌ [MainContentView] Connection error: \(title) - \(message)")
            }
        )
    }

    private func checkForMigration() {
        DispatchQueue.main.async {
            if SessionManager.shared.shouldShowMigrationPrompt() {
                self.legacyDeviceInfo = SessionManager.shared.getLegacyDeviceInfo()
                self.showMigrationAlert = true
            }
        }
    }

    private func performMigration() {
        SessionManager.shared.performUserRequestedMigration()
        reloadSessions()
        showMigrationAlert = false
    }

    private func declineMigration() {
        SessionManager.shared.declineMigration()
        showMigrationAlert = false
    }

    private var shouldShowConnectionStatusView: Bool {
        guard !userDismissedConnection else {
            return false
        }
        return connectionManager.isConnecting ||
            (connectionManager.connectionStatus == ScrcpyStatusConnectingFailed && currentStatusMessage != nil) ||
            (connectionManager.currentSession != nil &&
                connectionManager.connectionStatus != ScrcpyStatusDisconnected &&
                connectionManager.connectionStatus != ScrcpyStatusConnectingFailed &&
                connectionManager.connectionStatus.rawValue < ScrcpyStatusSDLWindowAppeared.rawValue)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            AppleLinkAmbientBackground()

            Group {
                switch selectedTab {
                case .connect:
                    AppleLinkConnectView(
                        onConnectSession: { session in
                            connectToSession(session)
                        },
                        onLaunchUltraStream: { cfg in
                            activeUltraStreamConfig = cfg
                        },
                        onOpenDesktopTab: {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                selectedTab = .desktop
                            }
                        },
                        onLaunchMoonlightForDevice: { alias, host in
                            AppleLinkMoonlightManager.shared.requestQuickConnect(name: alias, address: host)
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                selectedTab = .desktop
                            }
                        },
                        onOpenTransferTab: {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                selectedTab = .transfer
                            }
                        },
                        onOpenSettingsTab: {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                selectedTab = .settings
                            }
                        },
                        onOpenSessionsView: {
                            isSessionsSheetPresented = true
                        },
                        onOpenActionsView: {
                            isActionsSheetPresented = true
                        }
                    )
                case .desktop:
                    MoonlightDesktopView(
                        onLaunchStream: { session in
                            activeMoonlightSession = session
                        }
                    )
                case .transfer:
                    AppleLinkTransferView()
                case .settings:
                    AppleLinkSettingsView(
                        onOpenUpstreamSettings: {
                            isSettingsPresented = true
                        },
                        onOpenSessionsView: {
                            isSessionsSheetPresented = true
                        },
                        onOpenActionsView: {
                            isActionsSheetPresented = true
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !shouldShowConnectionStatusView {
                AppleLinkLiquidTabBar(selectedTab: $selectedTab)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .fullScreenCover(item: $activeUltraStreamConfig) { cfg in
            HyperStreamCanvasView(config: cfg)
        }
        .fullScreenCover(item: $activeMoonlightSession) { mlSession in
            MoonlightStreamView(session: mlSession)
        }
        .overlay {
            if shouldShowConnectionStatusView {
                ConnectionStatusView(
                    session: ScrcpySession(sessionModel: connectionManager.currentSession ?? ScrcpySessionModel()),
                    connectionStatus: connectionManager.connectionStatus,
                    statusMessage: currentStatusMessage,
                    onCancel: {
                        userDismissedConnection = true
                        currentStatusMessage = nil
                        SessionConnectionManager.shared.disconnectCurrent()
                        if connectionManager.connectionStatus == ScrcpyStatusConnectingFailed {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                SessionConnectionManager.shared.clearCurrentSession()
                            }
                        }
                    }
                )
                .transition(.opacity.combined(with: .scale))
                .animation(.easeInOut(duration: 0.3), value: shouldShowConnectionStatusView)
            }
        }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView()
                .environmentObject(appSettings)
        }
        .sheet(isPresented: $isSessionsSheetPresented) {
            sessionsModalView
        }
        .sheet(isPresented: $isActionsSheetPresented) {
            actionsModalView
        }
        .sheet(isPresented: $isSessionCreatePresented, onDismiss: {
            editingSession = nil
            reloadSessions()
        }) {
            SessionCreateView()
                .environmentObject(appSettings)
        }
        .sheet(isPresented: $isNewActionPresented) {
            NewActionView { action in
                ActionManager.shared.saveAction(action)
            }
        }
        .sheet(item: $editingSession, onDismiss: {
            editingSession = nil
            reloadSessions()
        }) { item in
            SessionCreateView(sessionModel: item.sessionModel)
                .environmentObject(appSettings)
        }
        .onReceive(NotificationCenter.default.publisher(for: .startSchemeConnection)) { notification in
            guard let session = notification.userInfo?["session"] as? ScrcpySessionModel else {
                return
            }
            let scrcpySession = ScrcpySession(sessionModel: session)
            connectToSession(scrcpySession)
        }
        .onAppear {
            if !hasStartedDiscovery {
                hasStartedDiscovery = true
                AppleLinkDiscoveryManager.shared.startDiscovery()
                LocalSendClientV2.shared.startDiscovery()
            }
            if savedSessions.isEmpty {
                reloadSessions()
            }
            checkForMigration()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ScrcpySessionStoreChanged"))) { _ in
            reloadSessions()
        }
        .onChange(of: connectionManager.isConnecting) { isConnecting in
            if !isConnecting && connectionManager.connectionStatus != ScrcpyStatusConnectingFailed {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    currentStatusMessage = nil
                }
            }
        }
        .onChange(of: connectionManager.connectionStatus) { newStatus in
            switch newStatus {
            case ScrcpyStatusSDLWindowAppeared:
                userDismissedConnection = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    currentStatusMessage = nil
                }
            case ScrcpyStatusConnected:
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    currentStatusMessage = nil
                }
            case ScrcpyStatusDisconnected:
                userDismissedConnection = false
                currentStatusMessage = nil
            default:
                break
            }
        }
        .alert("Legacy Data Found", isPresented: $showMigrationAlert) {
            Button("Migrate") {
                performMigration()
            }
            Button("Skip", role: .cancel) {
                declineMigration()
            }
        } message: {
            if let deviceInfo = legacyDeviceInfo {
                Text("We found device settings from the previous versions:\n\n📱 Device: \(deviceInfo.host):\(deviceInfo.port)\n\nWould you like to migrate this device to the new app?")
            } else {
                Text("We found settings from the previous versions. Would you like to migrate them to the new version?")
            }
        }
    }

    private var sessionsModalView: some View {
        NavigationView {
            SessionsView(
                savedSessions: $savedSessions,
                onDeleteSession: { id in
                    SessionManager.shared.deleteSession(id: id)
                    reloadSessions()
                },
                onConnectSession: { session in
                    isSessionsSheetPresented = false
                    connectToSession(session)
                },
                onEditSession: { session in
                    isSessionsSheetPresented = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        editingSession = session
                    }
                },
                onDuplicateSession: { duplicatedSession in
                    SessionManager.shared.saveSession(duplicatedSession.sessionModel)
                    reloadSessions()
                }
            )
            .navigationTitle("Scrcpy Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { isSessionsSheetPresented = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        isSessionsSheetPresented = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            isSessionCreatePresented = true
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }

    private var actionsModalView: some View {
        NavigationView {
            ActionsView()
                .navigationTitle("Scrcpy Actions")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { isActionsSheetPresented = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            isActionsSheetPresented = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                isNewActionPresented = true
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
        }
    }
}

#Preview {
    MainContentView(sessions: [
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "test.abc.com", port: "5555", sessionName: "Test Server"))
    ])
}
