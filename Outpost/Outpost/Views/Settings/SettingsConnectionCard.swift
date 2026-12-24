// Modified by Michael Tyson for Outpost.
// FILE: SettingsConnectionCard.swift
// Purpose: Presents paired-computer connection state and connection actions.
// Layer: Settings UI component
// Exports: SettingsConnectionCard
// Depends on: SwiftUI, CodexService connection state, SettingsSupportCards

import SwiftUI

struct SettingsConnectionCard: View {
    @Environment(CodexService.self) private var codex
    @State private var isShowingDisconnectConfirmation = false
    let onEditComputerName: () -> Void

    var body: some View {
        SettingsCard(
            title: "Device",
            footer: keepAwakeFooter
        ) {
            if let trustedPairPresentation = codex.trustedPairPresentation {
                SettingsTrustedComputerCard(
                    presentation: trustedPairPresentation,
                    connectionStatusLabel: connectionStatusLabel,
                    onEditName: onEditComputerName
                )
            } else {
                SettingsInlineMessage(text: "No paired device yet. Scan the QR code from your Mac to connect.")
            }

            if codex.isConnected {
                if let path = activePath { LabeledContent("Connection", value: path) }
                if let milliseconds = codex.routeRoundTripMilliseconds {
                    LabeledContent("Round trip", value: "\(milliseconds) ms")
                }
            }

            if let interruption = codex.lastRouteInterruption,
               interruption.macID == codex.currentTrustedMacRecord?.macDeviceId {
                LabeledContent("Last interruption") {
                    VStack(alignment: .trailing) {
                        Text(interruption.detail)
                        Text(interruption.time.formatted(date: .abbreviated, time: .standard)).font(.caption)
                    }
                }
            }

            if connectionPhaseShowsProgress {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(connectionProgressLabel)
                        .font(AppFont.subheadline())
                        .foregroundStyle(.secondary)
                }
            }

            if case .retrying(_, let message) = codex.connectionRecoveryState,
               !message.isEmpty {
                SettingsInlineMessage(text: message)
            }

            if let error = codex.lastErrorMessage, !error.isEmpty {
                SettingsInlineMessage(text: error, tint: .red)
            }

            if let mac = codex.currentTrustedMacRecord {
                if mac.managedRemote != nil || codex.supportsDirectRoute {
                    Toggle("Prefer direct Wi-Fi", isOn: Binding(
                        get: { codex.routeAutomationEnabled },
                        set: { codex.setRouteAutomationEnabled($0) }
                    ))
                    .tint(settingsToggleTintColor)
                }
                NavigationLink {
                    RemoteAccessSettings(macID: mac.macDeviceId)
                } label: {
                    LabeledContent("Remote access", value: remoteLabel(mac))
                }
                if codex.remoteAvailable == false && codex.isDirectWiFiSession {
                    SettingsInlineMessage(text: "Connected over Wi-Fi. Check remote access before leaving home.")
                }
            }

            if codex.isConnected, let access = codex.projectAccess {
                switch access {
                case .ready:
                    LabeledContent("Project folders", value: "Read access confirmed")
                case .checking:
                    LabeledContent("Project folders") { ProgressView().controlSize(.small) }
                case .unconfigured:
                    SettingsInlineMessage(text: "Before leaving, add project folders in Outpost’s Mac menu to check access at startup.")
                case .waiting:
                    SettingsInlineMessage(text: "The folder check is taking longer than usual. Look for a permission request on your Mac.")
                case .denied:
                    SettingsInlineMessage(text: "Folder access denied. On your Mac, review Privacy & Security → Files & Folders, then choose Check again in Outpost.")
                case .unavailable:
                    SettingsInlineMessage(text: "Outpost couldn’t verify all project folders. Check their locations in the Outpost menu on your Mac.")
                }
            }

            if codex.supportsKeepAwakeWhileBridgeRuns {
                Toggle("Keep device reachable", isOn: keepMacAwakeWhileBridgeRunsBinding)
                    .tint(settingsToggleTintColor)
            }

            if codex.isConnected {
                SettingsButton("Disconnect", role: .destructive) {
                    HapticFeedback.shared.triggerImpactFeedback()
                    isShowingDisconnectConfirmation = true
                }
            } else if codex.hasTrustedMacReconnectCandidate {
                SettingsButton("Forget Pair", role: .destructive) {
                    HapticFeedback.shared.triggerImpactFeedback()
                    codex.forgetTrustedMac()
                }
            }
        }
        .confirmationDialog("Disconnect from this Mac?", isPresented: $isShowingDisconnectConfirmation) {
            Button("Disconnect", role: .destructive) {
                disconnectRelay()
            }
        } message: {
            Text("Your pairing stays saved so you can reconnect later.")
        }

    }

    private func remoteLabel(_ mac: CodexTrustedMacRecord) -> String {
        if mac.homeOnly == true && mac.managedRemote == nil { return "Set up on Mac" }
        return mac.savedConnectionName ?? mac.managedRemote?.label ?? "Details"
    }

    private var activePath: String? {
        if codex.isDirectWiFiSession { return "Direct Wi-Fi" }
        if let override = codex.currentTrustedMacRecord?.savedConnectionName { return override }
        guard let remote = codex.activeRouteSocket?.remote else { return nil }
        return remote.provider == .unknown ? "Remote" : "Via " + remote.label
    }

    private var keepAwakeFooter: String? {
        if let mac = codex.currentTrustedMacRecord, mac.managedRemote != nil || codex.supportsDirectRoute {
            let name = mac.savedConnectionName ?? mac.managedRemote?.label ?? "the configured connection"
            return codex.routeAutomationEnabled
                ? "Outpost connects directly on the same network. Otherwise it uses \(name)."
                : "Outpost will use \(name) next time you connect. Your current connection stays active."
        }
        guard codex.supportsKeepAwakeWhileBridgeRuns else { return nil }

        if codex.keepMacAwakeWhileBridgeRuns {
            return "Keeps your Mac reachable while the bridge is running. Best while charging."
        }

        if !codex.isConnected {
            return "Preference is saved on this iPhone and syncs when the bridge reconnects."
        }

        return nil
    }

    private var keepMacAwakeWhileBridgeRunsBinding: Binding<Bool> {
        Binding(
            get: { codex.keepMacAwakeWhileBridgeRuns },
            set: { nextValue in
                codex.setKeepMacAwakeWhileBridgeRunsPreference(nextValue)
                Task { @MainActor in
                    await codex.syncBridgeKeepMacAwakePreferenceIfNeeded(showFailureInUI: true)
                }
            }
        )
    }

    private var connectionPhaseShowsProgress: Bool {
        switch codex.connectionPhase {
        case .connecting, .loadingChats, .syncing:
            return true
        case .offline, .connected:
            return false
        }
    }

    private var connectionStatusLabel: String {
        switch codex.connectionPhase {
        case .offline:
            return "Offline"
        case .connecting:
            return "Connecting"
        case .loadingChats:
            return "Loading"
        case .syncing:
            return "Syncing"
        case .connected:
            return "Connected"
        }
    }

    private var connectionProgressLabel: String {
        switch codex.connectionPhase {
        case .connecting:
            return "Connecting to Mac…"
        case .loadingChats:
            return "Loading chats…"
        case .syncing:
            return "Syncing workspace…"
        case .offline, .connected:
            return ""
        }
    }

    private func disconnectRelay() {
        Task { @MainActor in
            await codex.disconnect()
            codex.clearSavedRelaySession()
        }
    }
}

private struct RemoteAccessSettings: View {
    @Environment(CodexService.self) private var codex
    @Environment(\.openURL) private var openURL
    @State private var displayName = ""
    let macID: String

    var body: some View {
        Form {
            if let mac = codex.currentTrustedMacRecord, mac.macDeviceId == macID {
                if let remote = mac.managedRemote {
                    Section {
                        LabeledContent("Provider", value: remote.label)
                        LabeledContent("Status", value: status)
                        if let checked = codex.connectionCheckedAt {
                            LabeledContent("Last checked", value: checked.formatted(date: .abbreviated, time: .shortened))
                        }
                        Button("Test connection") { codex.checkRemote(remote) }
                            .disabled(codex.checkingConnection || codex.isRequestingWiFi)
                    } footer: {
                        Text("This checks your current network. To check cellular access, turn off Wi-Fi and test again.")
                    }
                }
                if mac.homeOnly == true {
                    Section {
                        if codex.isDirectWiFiSession {
                            Label("Connected over Wi-Fi", systemImage: "wifi")
                        } else {
                            Button(codex.isRequestingWiFi ? "Connecting…" : "Connect over Wi-Fi") {
                                Task { await codex.connectOverWiFiOnce() }
                            }
                            .disabled(codex.isRequestingWiFi || codex.isConnecting)
                        }
                        if let message = codex.connectionCheckMessage { Text(message) }
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    } header: {
                        Text(mac.managedRemote == nil ? "Set up on Mac" : "Change remote access")
                    } footer: {
                        Text("Allow Local Network access and join your Mac’s network. Connect over Wi-Fi once, then open Outpost in the Mac menu bar to configure your VPN. Your Wi-Fi preference won’t change.")
                    }
                } else {
                    Section {
                        Text("This Mac uses an earlier pairing. Manage the connection on your Mac.")
                    }
                }
                if mac.managedRemote != nil || mac.homeOnly != true {
                    Section("Advanced") {
                        if let remote = mac.managedRemote {
                            LabeledContent("Endpoint", value: "\(remote.host):\(remote.port)")
                        } else if let host = mac.relayURL.flatMap({ URL(string: $0)?.host }) {
                            LabeledContent("Host", value: host)
                        }
                        TextField("Display name on this iPhone", text: $displayName)
                            .autocorrectionDisabled()
                            .onChange(of: displayName) { _, value in
                                if value.count > 64 { displayName = String(value.prefix(64)) }
                            }
                        Button("Save name") { codex.setSavedConnectionName(displayName, for: mac) }
                            .disabled(displayName == (mac.savedConnectionName ?? ""))
                        Text("Clear the name and save to restore the default.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .onAppear { displayName = mac.savedConnectionName ?? "" }
                }
            } else {
                Text("Open Settings for the currently selected Mac.")
            }
        }
        .navigationTitle("Remote access")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var status: String {
        if codex.checkingConnection { return "Checking…" }
        if codex.isConnected && codex.activeRouteSocket?.remote != nil { return "Connected" }
        guard let available = codex.remoteAvailable else { return "Not checked" }
        return available ? "Available" : "Unavailable"
    }
}
