// Modified by Michael Tyson for Outpost.
// FILE: BridgeMenuBarViews.swift
// Purpose: Renders the menu bar "control center" UI, including the global-CLI blocker, status cards, relay controls, and action buttons.
// Layer: Companion app view
// Exports: BridgeMenuBarContentView, BridgeMenuBarLabel
// Depends on: SwiftUI, AppKit, CoreImage, BridgeMenuBarStore, BridgeControlModels

import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import SystemConfiguration

struct BridgeMenuBarContentView: View {
    @ObservedObject var store: BridgeMenuBarStore
    @State private var relayDraft = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if store.offersSetup {
                    HomeSetupPanel(store: store)
                } else {
                    headerSection
                }
                if let snapshot = store.snapshot, snapshot.daemonConfig?.relayMode == "managed" {
                    if let control = HomePairingControl(snapshot) {
                        ManagedAccessPanel(control: control, root: snapshot.stateDirectoryPath)
                            .id(control.path)
                    } else {
                        if let grant = OfflineTerminalGrant(root: snapshot.stateDirectoryPath) {
                            OfflineTerminalPanel(grant: grant).id(grant.id)
                        }
                        if snapshot.installed {
                            Button("Start Outpost") { store.startManagedService() }
                                .disabled(store.isPerformingAction)
                        } else {
                            Text("Install the Outpost service on this Mac to pair an iPhone.")
                        }
                    }
                    if !store.errorMessage.isEmpty {
                        Text(store.errorMessage)
                    } else if let failure = snapshot.serviceFailure {
                        Text(failure)
                    }
                    Button("Refresh") { Task { await store.refresh(showSpinner: true) } }
                } else if !store.offersSetup && store.isCLIAvailable {
                    statusSection
                    relaySection
                    commandSection
                    qrSection
                    logsSection
                    feedbackSection
                } else if !store.offersSetup {
                    cliSetupCard
                }
            }
            .padding(14)
        }
        .frame(width: 360, height: 600)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            relayDraft = store.relayOverride
        }
        .onChange(of: store.relayOverride) { _, newValue in
            relayDraft = newValue
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Text("Outpost")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                statusIndicator
            }

            HStack(spacing: 8) {
                metricChip("Installed", store.snapshot?.currentVersion ?? store.cliAvailability.versionLabel ?? "—")
                if store.snapshot?.daemonConfig?.relayMode != "managed" {
                    metricChip("Relay", store.snapshot?.relayKindLabel ?? (store.isCLIAvailable ? "…" : "—"))
                }
            }
        }
        .padding(12)
        .background(cardFill, in: cardShape)
        .overlay(cardBorder)
    }

    private var statusIndicator: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusTint)
                .frame(width: 7, height: 7)
            Text(currentStatusTitle.uppercased())
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Status")

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    statusTile("Daemon", store.snapshot?.launchdLoaded == true ? "Loaded" : "Stopped")
                    statusTile("Connection", store.snapshot?.bridgeStatus?.connectionStatus ?? "unknown")
                }
                GridRow {
                    statusTile("PID", pidLabel)
                    statusTile("Updated", store.snapshot?.statusFootnote ?? "n/a")
                }
            }

            if let relay = store.snapshot?.effectiveRelayURL, !relay.isEmpty {
                LabelValueRow(label: "Relay URL", value: relay)
            } else {
                LabelValueRow(label: "Relay URL", value: "Not configured yet")
            }

            LabelValueRow(label: "Device", value: store.snapshot?.trustedPhoneStatusLabel ?? "Unknown")
        }
        .padding(12)
        .background(cardFill, in: cardShape)
        .overlay(cardBorder)
    }

    // MARK: - Relay

    private var relaySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Relay Override")

            Text("Optional. Leave empty to use whatever `outpost` resolves from your shell or saved daemon config.")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.secondary)

            TextField("ws://localhost:9000/relay", text: $relayDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                )

            HStack(spacing: 6) {
                CompactActionButton("Save", style: .primary) {
                    store.saveRelayOverride(relayDraft)
                }
                CompactActionButton("Defaults", style: .secondary) {
                    relayDraft = ""
                    store.clearRelayOverride()
                }
            }
        }
        .padding(12)
        .background(cardFill, in: cardShape)
        .overlay(cardBorder)
    }

    // MARK: - Commands

    private var commandSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Commands")

            HStack(spacing: 6) {
                CompactActionButton("Start", style: .primary) {
                    store.startBridge()
                }
                CompactActionButton("Restart", style: .secondary) {
                    store.restartBridge()
                }
                CompactActionButton("Stop", style: .destructive) {
                    store.stopBridge()
                }
            }

            HStack(spacing: 6) {
                CompactActionButton("Pair QR", style: .primary) {
                    store.refreshPairing()
                }
                CompactActionButton("Resume", style: .secondary) {
                    store.resumeLastThread()
                }
                CompactActionButton("Refresh", style: .secondary) {
                    Task { await store.refresh(showSpinner: true) }
                }
            }

            HStack(spacing: 6) {
                CompactActionButton("Reset Pair", style: .destructive) {
                    store.resetPairing()
                }
            }
        }
        .padding(12)
        .background(cardFill, in: cardShape)
        .overlay(cardBorder)
    }

    // MARK: - QR

    @ViewBuilder
    private var qrSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("Pairing")
                Spacer()
                if let payload = store.snapshot?.pairingSession?.pairingPayload {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(payload.isExpired ? Color.orange : Color.green)
                            .frame(width: 6, height: 6)
                        Text(payload.isExpired ? "Expired" : "Ready")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let payload = store.snapshot?.pairingSession?.pairingPayload {
                HStack(alignment: .top, spacing: 12) {
                    PairingQRCodeView(payload: payload)
                        .frame(width: 100, height: 100)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack(alignment: .leading, spacing: 6) {
                        LabelValueRow(label: "Session", value: payload.sessionId)
                        LabelValueRow(label: "Device", value: payload.macDeviceId)
                        LabelValueRow(label: "Expires", value: payload.expiryDate.formatted(date: .omitted, time: .shortened))
                    }
                }
            } else {
                Text("Start the bridge to generate a pairing QR.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .background(cardFill, in: cardShape)
        .overlay(cardBorder)
    }

    // MARK: - Logs

    private var logsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Logs")

            if let snapshot = store.snapshot {
                LabelValueRow(label: "Stdout", value: snapshot.stdoutLogPath)
                LabelValueRow(label: "Stderr", value: snapshot.stderrLogPath)
            }

            HStack(spacing: 6) {
                CompactActionButton("Folder", style: .secondary) {
                    store.openLogsFolder()
                }
                CompactActionButton("Stdout", style: .secondary) {
                    store.openStdoutLog()
                }
                CompactActionButton("Stderr", style: .secondary) {
                    store.openStderrLog()
                }
            }
        }
        .padding(12)
        .background(cardFill, in: cardShape)
        .overlay(cardBorder)
    }

    // MARK: - Feedback

    @ViewBuilder
    private var feedbackSection: some View {
        let hasBridgeError = !(store.snapshot?.lastErrorMessage ?? "").isEmpty
        if !store.errorMessage.isEmpty || !store.transientMessage.isEmpty || hasBridgeError {
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle("Feedback")

                if !store.transientMessage.isEmpty {
                    feedbackLine(store.transientMessage, tint: .green)
                }
                if !store.errorMessage.isEmpty {
                    feedbackLine(store.errorMessage, tint: .red)
                }
                if let bridgeError = store.snapshot?.lastErrorMessage, !bridgeError.isEmpty {
                    feedbackLine(bridgeError, tint: .pink)
                }
            }
            .padding(12)
            .background(cardFill, in: cardShape)
            .overlay(cardBorder)
        }
    }

    // MARK: - CLI Setup (when not installed)

    private var cliSetupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("Global CLI")
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(cliStatusTint)
                        .frame(width: 6, height: 6)
                    Text(store.cliAvailability.statusLabel.uppercased())
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Text(store.cliAvailability.setupTitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)

            Text(store.cliAvailability.setupMessage)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LabelValueRow(label: "Install", value: BridgeCLIAvailability.installCommand)

            Text("After installing, reopen the menu or press retry.")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)

            CompactActionButton("Retry", style: .primary) {
                store.retryCLISetup()
            }
        }
        .padding(12)
        .background(cardFill, in: cardShape)
        .overlay(cardBorder)
    }

    // MARK: - Shared primitives

    private let cardShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

    private var cardFill: Color {
        Color.clear
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10), lineWidth: 1)
    }

    private var statusTint: Color {
        if store.snapshot == nil && !store.isCLIAvailable { return cliStatusTint }

        let status = store.snapshot?.bridgeStatus?.connectionStatus?.lowercased()
        if status == "connected" { return .green }
        if status == "connecting" || status == "starting" { return .yellow }
        if status == "error" { return .red }

        return store.snapshot?.launchdLoaded == true ? .blue : .gray
    }

    private var cliStatusTint: Color {
        switch store.cliAvailability {
        case .checking: return .yellow
        case .available: return .green
        case .missing: return .orange
        case .broken: return .red
        }
    }

    private var currentStatusTitle: String {
        if let snapshot = store.snapshot { return snapshot.statusHeadline }
        switch store.cliAvailability {
        case .available: return "Loading"
        case .checking: return "Checking"
        case .missing: return "CLI Missing"
        case .broken: return "CLI Error"
        }
    }

    private var pidLabel: String {
        if let pid = store.snapshot?.launchdPid { return String(pid) }
        if let pid = store.snapshot?.bridgeStatus?.pid { return String(pid) }
        return "—"
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(.tertiary)
    }

    private func statusTile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func metricChip(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func feedbackLine(_ message: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
                .padding(.top, 4)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Menu bar icon

struct BridgeMenuBarLabel: View {
    let snapshot: BridgeSnapshot?
    let isBusy: Bool

    // MenuBarExtra can measure the underlying image before applying SwiftUI frames.
    // Resize a private copy so other uses retain the original asset dimensions.
    private static let icon: NSImage = {
        let image = NSImage(named: "AppLogo")?.copy() as? NSImage
            ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: "Outpost")
            ?? NSImage(size: NSSize(width: 17, height: 17))
        image.size = NSSize(width: 17, height: 17)
        image.isTemplate = true
        return image
    }()

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: Self.icon)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 17, height: 17)
                .foregroundStyle(isBusy ? Color.primary.opacity(0.7) : Color.primary)
            if snapshot?.bridgeStatus?.connectionStatus?.lowercased() == "connected" {
                Circle()
                    .fill(["waiting", "denied", "unavailable"].contains(snapshot?.bridgeStatus?.projectAccess ?? "") ? Color.orange : .green)
                    .frame(width: 7, height: 7)
                    .offset(x: 4, y: -2)
            }
        }
    }
}

// MARK: - Shared components

private struct LabelValueRow: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 10, weight: .regular, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }
}

private struct CompactActionButton: View {
    let title: String
    let style: Style
    let action: () -> Void

    enum Style { case primary, secondary, destructive }

    init(_ title: String, style: Style = .secondary, action: @escaping () -> Void) {
        self.title = title
        self.style = style
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(foregroundColor)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(backgroundColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(borderColor, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private var backgroundColor: Color {
        switch style {
        case .primary, .secondary, .destructive: return .clear
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .primary: return .primary
        case .secondary: return .primary
        case .destructive: return .red
        }
    }

    private var borderColor: Color {
        switch style {
        case .primary: return .primary.opacity(0.18)
        case .secondary: return .primary.opacity(0.08)
        case .destructive: return .red.opacity(0.15)
        }
    }
}

private struct PairingQRCodeView: View {
    let data: Data?

    init(payload: BridgePairingPayload) {
        data = try? JSONEncoder().encode(payload)
    }

    init(invitation: HomePairingControl.Invitation) {
        data = try? JSONEncoder().encode(invitation)
    }
    private let context = CIContext()
    private let filter = CIFilter.qrCodeGenerator()

    var body: some View {
        Group {
            if let image = qrImage {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(8)
            } else {
                Text("QR unavailable")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var qrImage: NSImage? {
        guard let data else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: .zero)
    }
}

private struct HomePairingPanel: View {
    let control: HomePairingControl
    let expected: HomePairingControl.Access
    private var paired: Bool { expected.paired }
    @State private var invitation: HomePairingControl.Invitation?
    @State private var confirmReplacement = false
    @State private var justPaired = false
    @State private var busy = false
    @State private var replacing = false
    @State private var showing = false
    @State private var rotate = false
    @State private var notice = ""

    var body: some View {
        VStack(spacing: 12) {
            Text(Host.current().localizedName ?? "This Mac").font(.headline)
            if showing {
                if let invitation {
                    Text(invitation.remote == nil
                        ? "Connect your iPhone to Wi-Fi on this Mac’s network. Scan this code with Outpost 4.0 or later."
                        : "Scan with Outpost 4.0 or later on your iPhone while connected to this network or your VPN.")
                    PairingQRCodeView(invitation: invitation)
                        .frame(width: 260, height: 260)
                        .padding(8)
                        .background(.white, in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Outpost pairing code")
                    let expiry = Date(timeIntervalSince1970: Double(invitation.expiresAt) / 1000)
                    Text("Expires at \(expiry.formatted(date: .omitted, time: .standard))")
                        .foregroundStyle(.secondary)
                    Button("New Code") { rotate = true }.disabled(rotate)
                } else {
                    ProgressView("Preparing code…")
                }
                Button("Cancel") { showing = false }
            } else {
                if !notice.isEmpty { Text(notice) }
                Button(paired || justPaired ? "Replace iPhone" : "Pair iPhone") {
                    if paired || justPaired { confirmReplacement = true } else { begin(replace: false) }
                }.buttonStyle(.borderedProminent).disabled(busy)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .confirmationDialog("Replace your paired iPhone?", isPresented: $confirmReplacement) {
            Button("Replace iPhone", role: .destructive) { begin(replace: true) }
        } message: {
            Text("Pair on Wi-Fi. Your current iPhone keeps access until the new phone finishes pairing. Any Outpost terminal sessions will end and their scrollback will be deleted. Set up remote access again for the new phone.")
        }
        .task(id: showing) {
            if showing { await presentCode() }
        }
        .onDisappear { showing = false }
    }

    private func begin(replace: Bool) {
        replacing = replace
        notice = ""
        rotate = false
        showing = true
    }

    private func presentCode() async {
        busy = true
        defer { busy = false }
        var current: HomePairingControl.Invitation?
        do {
            var action = "open"
            while !Task.isCancelled {
                let reply = try await control.request(action, id: current?.invitationId, replacing: replacing, expected: expected)
                if let payload = reply.payload { current = payload }
                try Task.checkCancellation()
                guard reply.ok else {
                    if reply.error == "confirm_replacement" { confirmReplacement = true }
                    else { notice = "Check that your Mac is connected to the home network, then try again." }
                    break
                }
                if reply.active == false {
                    if reply.paired != true, let code = current,
                       Double(code.expiresAt) <= Date().timeIntervalSince1970 * 1000 {
                        invitation = nil
                        current = nil
                        rotate = false
                        action = "open"
                        continue
                    }
                    justPaired = reply.paired == true
                    notice = justPaired ? "iPhone paired." : "This code is no longer active."
                    break
                }
                invitation = current
                try await Task.sleep(for: .seconds(1))
                guard let current else { break }
                let expired = Double(current.expiresAt) <= Date().timeIntervalSince1970 * 1000
                action = rotate && !expired ? "rotate" : "status"
                rotate = false
            }
        } catch {
            if !Task.isCancelled { notice = "Couldn’t reach Outpost on this Mac. Check the service and try again." }
        }
        invitation = nil
        showing = false
        if let current { _ = try? await control.request("close", id: current.invitationId) }
    }
}

private struct HomeSetupPanel: View {
    @ObservedObject var store: BridgeMenuBarStore
    @State private var selection = ""
    @State private var port = "9000"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Set up Outpost", systemImage: "macbook.and.iphone")
                .font(.title2.weight(.semibold))
            Text("Pair your iPhone on your home network. Outpost will run in the background when you sign in, even if you quit this menu bar app.")
            if let setup = store.setup {
                if let message = setup.message {
                    Label(message, systemImage: "info.circle")
                } else {
                    networkControls(setup)
                }
            } else if store.isRefreshing {
                ProgressView("Checking this Mac…")
            }
            if !store.errorMessage.isEmpty {
                Label(store.errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Button("Refresh") { Task { await store.refresh(showSpinner: true) } }
                Spacer()
                Button("Quit Outpost") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(10)
        .disabled(store.isPerformingAction || store.isRefreshing)
    }

    @ViewBuilder
    private func networkControls(_ setup: HomeSetup) -> some View {
        let network = setup.networks.first { $0.name == selection }
            ?? (setup.networks.count == 1 ? setup.networks.first : nil)
        if !setup.provider {
            Label("Install ChatGPT with Codex or the Codex CLI, then refresh.", systemImage: "terminal")
        }
        if setup.networks.isEmpty {
            Text("Connect this Mac to Wi-Fi or Ethernet, then refresh.")
        } else {
            Text("Choose the connection this Mac uses to reach your iPhone.")
                .foregroundStyle(.secondary)
            Picker("Network", selection: Binding(get: { network?.name ?? "" }, set: { selection = $0 })) {
                if setup.networks.count > 1 { Text("Choose a network").tag("") }
                ForEach(setup.networks, id: \.name) { entry in
                    Text("\(displayName(entry.name)) · \(entry.ip)").tag(entry.name)
                }
            }
            DisclosureGroup("Advanced") {
                TextField("Service port", text: $port)
                    .textFieldStyle(.roundedBorder)
                if !(1024...65535).contains(Int(port) ?? 0) {
                    Text("Enter a port from 1024 to 65535.")
                }
            }
            Button(store.isPerformingAction ? "Starting…" : "Start Outpost") {
                if let network, let number = Int(port) {
                    store.startManagedService(network: network.name, port: number)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!setup.provider || network == nil || !(1024...65535).contains(Int(port) ?? 0))
        }
    }

    private func displayName(_ name: String) -> String {
        let devices = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        guard let device = devices.first(where: { SCNetworkInterfaceGetBSDName($0) as String? == name }),
              let label = SCNetworkInterfaceGetLocalizedDisplayName(device) as String? else { return name }
        return label
    }
}

private struct ManagedAccessPanel: View {
    let control: HomePairingControl
    let root: String
    @State private var unreachable = false
    @State private var access: HomePairingControl.Access?
    @State private var editing = false
    @State private var host = ""
    @State private var peer = ""
    @State private var provider = ""
    @State private var busy = false
    @State private var confirmTerminal = false
    @State private var revoke = false
    @State private var disable = false
    @State private var confirmedAccess: HomePairingControl.Access?
    @State private var message = ""
    @State private var commandID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if unreachable, let grant = OfflineTerminalGrant(root: root) {
                OfflineTerminalPanel(grant: grant).id(grant.id)
            } else if !unreachable, let access {
                // A system dialog can take focus and dismiss the MenuBarExtra window.
                if confirmTerminal, let pending = confirmedAccess {
                    terminalConfirmation(pending)
                } else if editing {
                    editor(access)
                } else {
                    if !access.paired && access.profile.remote == nil {
                        Text("Where will you use Outpost?").font(.headline)
                        Picker("Access", selection: Binding(
                            get: { editing },
                            set: { if $0 { edit(access) } else { editing = false } }
                        )) {
                            Text("At home").tag(false)
                            Text("At home and away").tag(true)
                        }.pickerStyle(.segmented).labelsHidden()
                        Text("Connect when your iPhone and Mac share a network. You can add a VPN later.")
                            .foregroundStyle(.secondary)
                    }
                    if access.paired {
                        LabeledContent("iPhone", value: access.activePath == "lan" ? "Direct Wi-Fi"
                            : access.activePath == "vpn" ? access.profile.remote?.label ?? "Remote" : "Paired")
                    }
                    HomePairingPanel(control: control, expected: access)
                        .id(access.generation)
                        .disabled(access.changing || busy)
                    Divider()
                    if let remote = access.profile.remote {
                        LabeledContent("Remote access", value: remote.label)
                        Text(access.listening
                            ? (access.activePath == "vpn" ? "Connected over \(remote.label)." : "Mac ready. Check \(remote.label) on your iPhone.")
                            : "Remote access unavailable. Check the VPN on your Mac.")
                            .foregroundStyle(.secondary)
                        Button("Change remote access") { edit(access) }
                        Button("Disable remote access", role: .destructive) { confirmedAccess = access; disable = true }
                    } else if access.paired {
                        Button("Set up remote access") { edit(access) }
                    }
                    if let projects = access.projects {
                        Divider()
                        projectChecks(projects)
                    }
                    if access.paired, let permission = access.terminal, let phone = access.phoneFingerprint {
                        Divider()
                        LabeledContent("Terminal", value: permission == "allowed" ? "Allowed" :
                            permission == "off" ? "Off" : "Needs attention")
                        if permission == "off" {
                            Button("Allow Terminal…") { confirmedAccess = access; confirmTerminal = true }
                        } else {
                            Button(permission == "allowed" ? "Disable Terminal…" : "Clear Terminal Permission…",
                                   role: .destructive) { confirmedAccess = access; confirmTerminal = true }
                        }
                        Text("Paired iPhone · \(phone)").font(.caption).foregroundStyle(.secondary)
                        Divider()
                    }
                    if access.paired {
                        Button("Revoke access", role: .destructive) { confirmedAccess = access; revoke = true }
                    }
                }
                if access.changing {
                    ProgressView("Checking remote access…")
                    Button("Cancel check") { perform("cancelChange") }
                }
            } else if message.isEmpty {
                ProgressView("Checking connections…")
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
        }
        .padding(10)
        .disabled(busy)
        .onDisappear { confirmTerminal = false }
        .confirmationDialog("Disable remote access?", isPresented: $disable) {
            Button("Disable remote access", role: .destructive) { perform("disableVPN") }
        } message: { Text("This closes the VPN connection immediately. Your iPhone stays paired over Wi-Fi.") }
        .confirmationDialog("Revoke iPhone access?", isPresented: $revoke) {
            Button("Revoke access", role: .destructive) { perform("revoke") }
        } message: { Text("The iPhone will disconnect and lose access on both networks. Any Outpost terminal sessions will end and their scrollback will be deleted.") }
        .task {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    @ViewBuilder
    private func terminalConfirmation(_ pending: HomePairingControl.Access) -> some View {
        let allowing = pending.terminal == "off"
        Text(allowing ? "Allow Terminal?" : "Disable Terminal?").font(.headline)
        if allowing {
            Text("Paired iPhone \(pending.phoneFingerprint ?? "") will be able to run commands as \(NSUserName()), read files and make changes on this Mac, even when you’re away.")
        } else {
            Text("This ends all Outpost terminal sessions and deletes their scrollback. Your iPhone stays paired.")
        }
        HStack {
            Button("Cancel", role: .cancel) { confirmTerminal = false }
            Spacer()
            Button(allowing ? "Allow Terminal" : "Disable Terminal", role: allowing ? nil : .destructive) {
                confirmTerminal = false
                perform(allowing ? "allowTerminal" : "disableTerminal")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func edit(_ access: HomePairingControl.Access) {
        host = access.profile.remote?.host ?? ""
        provider = access.profile.remote?.provider ?? ""
        peer = ""
        message = ""
        editing = true
    }

    @ViewBuilder
    private func editor(_ access: HomePairingControl.Access) -> some View {
        let selected = access.tunnels.contains(host) ? host : (access.tunnels.count == 1 ? access.tunnels[0] : "")
        Text("Set up remote access").font(.headline)
        Text("Connect both devices to your VPN. Outpost needs their VPN addresses. Keep your VPN keys private.")
        if access.paired && access.activePath != "lan" {
            Text("On your iPhone, open Outpost settings and choose Connect over Wi-Fi to make changes.")
        }
        if access.tunnels.isEmpty {
            Text("Waiting for a VPN address on this Mac…")
        } else {
            Picker("Mac VPN address", selection: Binding(get: { selected }, set: { host = $0 })) {
                if access.tunnels.count > 1 { Text("Choose an address").tag("") }
                ForEach(access.tunnels, id: \.self) { Text($0).tag($0) }
            }
        }
        TextField("iPhone VPN address", text: $peer)
        Text("Find the iPhone’s IPv4 address in its VPN app.").font(.caption)
        Picker("Which VPN do you use?", selection: $provider) {
            Text("Choose a name").tag("")
            Text("WireGuard").tag("wireguard")
            Text("Other VPN").tag("vpn")
        }
        Text("This names the connection on your iPhone.").font(.caption)
        HStack {
            Button("Set up later") {
                if access.changing { perform("cancelChange") }
                editing = false
                message = ""
            }
            Button(access.paired ? "Check connection" : "Check Mac setup") {
                perform("configureVPN", draft: .init(host: selected,
                    peer: peer.trimmingCharacters(in: .whitespacesAndNewlines), provider: provider))
            }
            .buttonStyle(.borderedProminent)
            .disabled(selected.isEmpty || peer.isEmpty || provider.isEmpty || access.changing
                || (access.paired && access.activePath != "lan"))
        }
    }

    private func refresh() async {
        let requestID = commandID
        do {
            let reply = try await control.request("access")
            guard requestID == commandID, !Task.isCancelled else { return }
            unreachable = reply.access == nil
            guard let next = reply.access else {
                message = "Update and restart the Outpost service on this Mac."
                return
            }
            if let previous = access, next.generation != previous.generation {
                editing = false
                host = ""
                provider = ""
                peer = ""
                message = previous.paired == next.paired
                    ? "The pairing changed. Review the current settings before making changes."
                    : next.paired ? "iPhone paired." : "iPhone access revoked."
            } else if let previous = access, next.paired != previous.paired {
                editing = false
                message = next.paired ? "iPhone paired." : "iPhone access revoked."
            } else if let previous = access, next.profile.revision != previous.profile.revision {
                editing = false
                message = next.profile.remote == nil ? "Remote access disabled."
                    : next.paired ? "Remote access verified." : "Your Mac is ready. We’ll check the connection from your iPhone."
            } else if next.failure != nil && access?.changing == true {
                message = "Couldn’t verify the VPN. Check both addresses and try again."
            }
            if confirmTerminal, let pending = confirmedAccess,
               !next.paired || next.generation != pending.generation
                || next.phoneFingerprint != pending.phoneFingerprint || next.terminal != pending.terminal {
                confirmTerminal = false
            }
            access = next
        } catch {
            if requestID == commandID {
                unreachable = true
                message = "Couldn’t reach the service. Refresh to check its status."
            }
        }
    }

    @ViewBuilder
    private func projectChecks(_ projects: HomePairingControl.Projects) -> some View {
        HStack {
            Text("Project folders").font(.headline)
            Spacer()
            if !projects.folders.isEmpty {
                Button("Check again") { perform("checkProjects") }
                    .disabled(["checking", "waiting"].contains(projects.status))
            }
        }
        ForEach(projects.folders) { item in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text((item.folder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).help(item.folder)
                    Text(folderResult(item.status)).font(.caption)
                        .foregroundStyle(item.status == "ready" ? Color.secondary : .orange)
                }
                Spacer()
                Button {
                    perform("removeProject", folderID: item.id)
                } label: {
                    Image(systemName: "minus.circle")
                }.buttonStyle(.plain).help("Stop checking this folder")
                    .accessibilityLabel("Stop checking " + (item.folder as NSString).lastPathComponent)
            }
        }
        if projects.status == "denied" {
            Button("Open Files & Folders settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        if projects.status == "unavailable" && projects.folders.isEmpty {
            Text("Couldn’t read the saved folder list.").foregroundStyle(.secondary)
        } else if projects.folders.count < 8 {
            Button("Add project folder…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.prompt = "Check folder"
                panel.message = "Outpost checks this folder at startup so you can respond to Mac permission requests before leaving."
                NSApp.activate(ignoringOtherApps: true)
                if panel.runModal() == .OK, let folder = panel.url?.path {
                    perform("addProject", folder: folder)
                }
            }
        }
        Text("Check read access at startup. This list doesn’t restrict which folders Outpost can use.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func folderResult(_ status: String) -> String {
        switch status {
        case "ready": return "Read access confirmed"
        case "checking": return "Checking…"
        case "waiting": return "Waiting · Look for a macOS permission request"
        case "denied": return "Access denied · Review Files & Folders"
        case "missing": return "Folder missing · Check its location"
        default: return "Couldn’t check this folder"
        }
    }

    private func perform(_ action: String, draft: HomePairingControl.Draft? = nil,
                         folder: String? = nil, folderID: String? = nil) {
        guard !busy else { return }
        let expected = ["revoke", "disableVPN", "allowTerminal", "disableTerminal"].contains(action) ? confirmedAccess : access
        busy = true
        commandID = UUID()
        message = ""
        Task {
            defer { busy = false }
            do {
                let reply = try await control.request(action, draft: draft, expected: expected, folder: folder, folderID: folderID)
                if !reply.ok {
                    switch reply.error {
                    case "stale_access": message = "Pairing or access changed. Check the current settings and try again."
                    case "invalid_folder", "folder_limit": message = "Choose a shorter folder path or remove a folder first."
                    case "need_wifi": message = "Connect your iPhone over Wi-Fi and try again."
                    case "tunnel_missing": message = "Reconnect your VPN and confirm the Mac address."
                    case "invalid_settings" where draft != nil: message = "Enter two different IPv4 addresses from your VPN."
                    default: message = "Couldn’t save the change. Check the service and try again."
                    }
                }
                await refresh()
                if action == "configureVPN", reply.ok, access?.failure != nil, access?.changing == false {
                    message = "Couldn’t verify the VPN. Check both addresses and try again."
                }
            } catch { message = "Couldn’t reach the service. Refresh and try again." }
        }
    }
}

private struct OfflineTerminalPanel: View {
    let grant: OfflineTerminalGrant
    @State private var confirm = false
    @State private var result: Bool?

    var body: some View {
        if result == true {
            Text("Terminal access disabled.")
        } else {
            Text("Terminal sessions can keep running while Outpost is stopped.")
            Button("Disable Terminal…", role: .destructive) { confirm = true }
                .confirmationDialog("Disable Terminal?", isPresented: $confirm) {
                    Button("Disable Terminal", role: .destructive) { result = grant.revoke() }
                } message: {
                    Text("This ends all Outpost terminal sessions and deletes their scrollback. Your iPhone stays paired.")
                }
            if result == false {
                Text("Couldn’t disable Terminal. Refresh to check the current permission.")
            }
        }
    }
}
