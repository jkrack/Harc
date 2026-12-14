import SwiftUI
import HarcPresenceUI

/// Role, pairing, connectivity, recovery, and transport diagnostics live in
/// one place. General Settings should not require users to understand the
/// Host/Client architecture just to change appearance or launch behavior.
public struct HostSyncSettingsView: View {
    @EnvironmentObject private var prefs: HarcPreferences
    @EnvironmentObject private var bridge: HarcAppBridge
    @State private var proposedRole: HarcPreferences.RuntimeRole?
    @State private var advancedRepairExpanded = false
    private let revealAdvancedRepair: Bool

    public init(revealAdvancedRepair: Bool = false) {
        self.revealAdvancedRepair = revealAdvancedRepair
    }

    public var body: some View {
        Group {
            roleSection

            switch prefs.activeRuntimeRole {
            case .standalone:
                standaloneSection
            case .client:
                clientConnectionSection
                clientRecoverySection
                clientPrivacySection
                clientDiagnosticsSection
                remoteSection
            case .host:
                hostSection
                remoteSection
            }
        }
        .onChange(of: revealAdvancedRepair, initial: true) { _, reveal in
            if reveal { advancedRepairExpanded = true }
        }
        .onChange(of: bridge.hostReceiptRepairInProgress) { _, active in
            if active { advancedRepairExpanded = true }
        }
        .onChange(of: bridge.hostLibraryMigrationInProgress) { _, active in
            if active { advancedRepairExpanded = true }
        }
        .task {
            guard prefs.activeRuntimeRole == .host else { return }
            while !Task.isCancelled {
                await bridge.refreshHostDevices()
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
            }
        }
        .confirmationDialog(
            "Change this Mac’s role?",
            isPresented: Binding(
                get: { proposedRole != nil },
                set: { if !$0 { proposedRole = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let role = proposedRole {
                Button("Use \(role.displayName) after restart") {
                    prefs.runtimeRole = role
                    proposedRole = nil
                }
            }
            Button("Cancel", role: .cancel) { proposedRole = nil }
        } message: {
            if proposedRole == .client {
                Text("Your current library remains local under On This Mac. Only recordings captured after Client mode starts enter the Host outbox.")
            } else {
                Text("Harc will preserve existing recordings and apply the new role on its next launch.")
            }
        }
    }

    private var roleSection: some View {
        Section {
            LabeledContent("Running now", value: prefs.activeRuntimeRole.displayName)
                .settingsAnchor(.role)
            Picker(
                "After restart",
                selection: Binding(
                    get: { prefs.runtimeRole },
                    set: { role in
                        guard role != prefs.runtimeRole else { return }
                        proposedRole = role
                    }
                )
            ) {
                ForEach(HarcPreferences.RuntimeRole.allCases) { role in
                    Text(role.displayName).tag(role)
                }
            }
            if prefs.activeRuntimeRole != prefs.runtimeRole {
                Text("Running as \(prefs.activeRuntimeRole.displayName). \(prefs.runtimeRole.displayName) starts after restart.")
                    .foregroundStyle(Color.harc(.attention))
                RestartControls(bridge: bridge)
            }
        } header: {
            Text("Role")
        } footer: {
            Text("Changing roles keeps your existing recordings in On This Mac. Your current role still handles recording and delivery until you restart.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
    }

    private var standaloneSection: some View {
        Section {
            Label("Everything stays on this Mac", systemImage: "checkmark.shield.fill")
                .foregroundStyle(Color.harc(.ready))
            Text("Choose Host to make this Mac the trusted library, or Client to send new captures to an adopted Host.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        } header: {
            Text("Standalone")
        }
    }

    private var clientConnectionSection: some View {
        Section {
            if !bridge.clientRuntimeReady {
                runtimeStartingOrFailed(role: "Client")
                    .settingsAnchor(.connection)
            } else {
                let state = bridge.clientHostConnectionState ?? .starting
                connectionStatusRow(state)
                    .settingsAnchor(.connection)
                if let snapshot = bridge.clientHostHealthSnapshot {
                    hostHealthAxes(snapshot)
                    DisclosureGroup("Connection details") {
                        hostHealthAxes(snapshot, technical: true)
                    }
                    if let retryAt = snapshot.nextAutomaticRetryAt {
                        HStack(spacing: HarcSpacing.xs) {
                            Text("Automatic retry")
                            Text(retryAt, style: .relative)
                        }
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                    }
                }
                HStack(spacing: HarcSpacing.sm) {
                    if state.canRetryConnection {
                        Button("Retry Connection") {
                            bridge.onRetryClientHostConnection()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button(connectionActionTitle) {
                        bridge.onOpenHostPairing()
                    }
                }
            }
        } header: {
            Text("Host Connection")
        } footer: {
            Text("Paired means this Mac trusts a Host. Connected means Harc authenticated that Host during a live operation. The connection closes when work is finished.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
    }

    private func hostHealthAxes(
        _ snapshot: ClientHostHealthSnapshot, technical: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            ForEach(healthLines(snapshot, technical: technical)) { line in
                HStack(alignment: .firstTextBaseline, spacing: HarcSpacing.sm) {
                    Image(systemName: line.symbol)
                        .foregroundStyle(line.color)
                        .frame(width: 18) // token-exempt: fixed health-axis icon column.
                    Text(line.title)
                        .font(.harcLabel.weight(.semibold))
                        .frame(width: 82, alignment: .leading) // token-exempt: scan-friendly status labels.
                    Text(line.detail)
                        .font(.harcLabel)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private func healthLines(
        _ snapshot: ClientHostHealthSnapshot, technical: Bool
    ) -> [HostHealthLine] {
        technical ? [
            trustLine(snapshot.trust),
            routeLine(snapshot.route),
            sessionLine(snapshot.session),
        ] : [
            workLine("Recordings", snapshot.recordings),
            workLine("Processing", snapshot.processing),
            speakerLine(snapshot.speakers),
        ]
    }

    private func trustLine(
        _ trust: ClientHostHealthSnapshot.Trust
    ) -> HostHealthLine {
        switch trust {
        case .checking:
            HostHealthLine("Trust", "Checking adoption", .working)
        case .notPaired:
            HostHealthLine("Trust", "No Host adopted", .neutral)
        case .adopted:
            HostHealthLine("Trust", "Host identity adopted", .ready)
        case .securityBlocked(let message):
            HostHealthLine("Trust", message, .failure)
        }
    }

    private func routeLine(
        _ route: ClientHostHealthSnapshot.Route
    ) -> HostHealthLine {
        switch route {
        case .unknown:
            HostHealthLine("Route", "No authenticated route yet", .neutral)
        case .discovering:
            HostHealthLine("Route", "Discovering direct and relay routes", .working)
        case .direct:
            HostHealthLine("Route", "Last authenticated directly", .ready)
        case .encryptedRelay:
            HostHealthLine("Route", "Last authenticated by encrypted relay", .ready)
        case .unavailable(let message):
            HostHealthLine("Route", message, .attention)
        }
    }

    private func sessionLine(
        _ session: ClientHostHealthSnapshot.Session
    ) -> HostHealthLine {
        switch session {
        case .idle:
            HostHealthLine("Session", "Idle until there’s work to send", .neutral)
        case .authenticating:
            HostHealthLine("Session", "Authenticating Host", .working)
        case .authenticated:
            HostHealthLine("Session", "Authenticated operation active", .ready)
        case .failed(let message):
            HostHealthLine("Session", message, .attention)
        }
    }

    private func workLine(
        _ title: String,
        _ work: ClientHostHealthSnapshot.Work
    ) -> HostHealthLine {
        switch work {
        case .current:
            HostHealthLine(title, "Current", .ready)
        case .pending(let count):
            HostHealthLine(title, "\(count) waiting on this Mac", .attention)
        case .syncing(let count):
            HostHealthLine(title, "Syncing \(count)", .working)
        case .retrying(let count, _):
            HostHealthLine(title, "\(count) queued for automatic retry", .attention)
        case .blocked(let count, let message):
            HostHealthLine(title, "\(count) blocked: \(message)", .failure)
        }
    }

    private func speakerLine(
        _ speakers: ClientHostHealthSnapshot.SpeakerSync
    ) -> HostHealthLine {
        switch speakers {
        case .current:
            return HostHealthLine("Speakers", "Observations current", .ready)
        case .pending(let count):
            return HostHealthLine(
                "Speakers",
                "\(count) waiting to sync",
                .attention
            )
        case .needsAttention(let repairing, let review):
            let repairText = repairing == 0
                ? nil : "\(repairing) retrying locally"
            let reviewText = review == 0 ? nil : "\(review) need review"
            return HostHealthLine(
                "Speakers",
                [repairText, reviewText].compactMap { $0 }
                    .joined(separator: "; "),
                review > 0 ? .failure : .attention
            )
        case .unknown:
            return HostHealthLine("Speakers", "Not checked yet", .neutral)
        }
    }

    @ViewBuilder
    private func connectionStatusRow(_ state: ClientHostConnectionState) -> some View {
        HStack(alignment: .top, spacing: HarcSpacing.md) {
            Image(systemName: connectionSymbol(state))
                .foregroundStyle(connectionColor(state))
                .font(.harcBody)
                .frame(width: 20) // token-exempt: aligns status symbols in a fixed settings column.
            VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                Text(Self.connectionTitle(state, snapshot: bridge.clientHostHealthSnapshot))
                    .font(.harcBody.weight(.semibold))
                Text(connectionDetail(state))
                    .font(.harcLabel)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let lastContact = state.lastContact {
                    HStack(spacing: HarcSpacing.xs) {
                        Text("Last authenticated")
                        Text(lastContact, style: .relative)
                    }
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .help(lastContact.formatted(date: .abbreviated, time: .standard))
                }
                if bridge.clientHostHealthSnapshot == nil, state.pendingCount > 0 {
                    Text(pendingText(state.pendingCount))
                        .font(.harcCaption)
                        .foregroundStyle(Color.harc(.attention))
                }
            }
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private var clientRecoverySection: some View {
        Section {
            HStack(alignment: .top, spacing: HarcSpacing.md) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20) // token-exempt: aligns action symbols in a fixed settings column.
                VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                    Text("Recover & Sync")
                        .font(.harcBody.weight(.semibold))
                    Text("Find recordings saved on this Mac, add them to the Library, transcribe them here and retry delivery to your paired Mac.")
                        .font(.harcLabel)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if case .completed(let report) = bridge.clientRecoverSyncState {
                        Text("Last result: \(report.headline)")
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                    } else if case .failed = bridge.clientRecoverSyncState {
                        Text("The last recovery needs attention. Open Activity for details.")
                            .font(.harcCaption)
                            .foregroundStyle(Color.harc(.attention))
                    }
                }
            }
            HStack(spacing: HarcSpacing.sm) {
                Button {
                    bridge.onRecoverAndSyncClient()
                } label: {
                    if bridge.clientRecoverSyncState?.isRunning == true {
                        HStack(spacing: HarcSpacing.sm) {
                            ProgressView().controlSize(.small)
                            Text("Recovering…")
                        }
                    } else {
                        Text("Recover & Sync")
                    }
                }
                .buttonStyle(.borderedProminent)
                .settingsAnchor(.recover)
                .disabled(
                    !bridge.clientRuntimeReady
                        || bridge.clientRecoverSyncState?.isRunning == true
                )
                Button("Open Activity") { bridge.onOpenActivity() }
            }
        } header: {
            Text("Recovery")
        } footer: {
            Text("Activity shows the full inventory report and every item that still needs attention.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
    }

    private var clientPrivacySection: some View {
        Section {
            Toggle("Allow Host audio downloads", isOn: $prefs.clientHostAudioDownloadEnabled)
                .disabled(prefs.clientHostAudioDownloadIsManaged)
            Toggle("Keep downloaded Host audio", isOn: $prefs.clientHostAudioRetentionEnabled)
                .disabled(
                    !prefs.clientHostAudioDownloadEnabled
                        || prefs.clientHostAudioRetentionIsManaged
                )
        } header: {
            Text("Client Privacy")
        } footer: {
            Text("Playback downloads verified audio only when allowed. Local capture and transcription remain available regardless of this setting.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
    }

    private var clientDiagnosticsSection: some View {
        Section {
            ClientDeveloperLogView(
                entries: bridge.clientDiagnosticLogEntries,
                onClear: bridge.onClearClientDiagnosticLog
            )
            .settingsAnchor(.log)
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Expand Developer Log to copy or save privacy-bounded connection and transfer events for troubleshooting.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
    }

    private var hostSection: some View {
        Section {
            if bridge.hostRuntimeReady {
                Label("Host is available to paired devices", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color.harc(.ready))
                HStack {
                    if bridge.hostDevicesError != nil {
                        Text("Device list unavailable. Previously loaded devices may be out of date.")
                        Button("Retry") { Task { await bridge.refreshHostDevices() } }
                    } else if bridge.hostDevicesLoaded {
                        let count = bridge.hostDevices.filter { !$0.isRevoked }.count
                        Text(count == 1 ? "1 paired device" : "\(count) paired devices")
                    } else {
                        Text("Checking devices…")
                    }
                    Text("Library on this Mac")
                }
                .font(.harcCaption)
                .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220))], spacing: HarcSpacing.md) { // token-exempt: responsive device-card minimum.
                ForEach(bridge.hostDevices) { device in
                    HStack(spacing: HarcSpacing.md) {
                        Image(systemName: device.isPhone ? "iphone" : "laptopcomputer")
                        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                            Text(device.name).font(.harcLabel)
                            if device.isRevoked {
                                Text("Access revoked").foregroundStyle(Color.harc(.attention))
                            } else if let seen = device.lastConnectedAt {
                                Text("Last connected \(seen, style: .relative) ago")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Paired · no connection recorded").foregroundStyle(.secondary)
                            }
                        }
                        .font(.harcCaption)
                    }
                    .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading) // token-exempt: device card target.
                    .padding(HarcSpacing.md)
                    .background(HarcLibraryStyle.surface, in: RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius)
                            .strokeBorder(HarcLibraryStyle.border, lineWidth: 1)
                    }
                }
                }
                if let error = bridge.hostDevicesError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.harc(.attention))
                }
                HStack(spacing: HarcSpacing.md) {
                    Button("Pair a Device…") { bridge.onOpenHostPairing() }
                        .buttonStyle(.borderedProminent)
                    Button("Manage Devices…") { bridge.onManageHostDevices() }
                }
                DisclosureGroup("Advanced repair tools", isExpanded: $advancedRepairExpanded) {
                    HostReceiptInspectionView(bridge: bridge, initiallyExpanded: revealAdvancedRepair)
                    Button("Verify and Repair Recording Receipts…") { bridge.onRepairHostReceipts() }
                        .disabled(
                            bridge.hostReceiptRepairInProgress
                                || bridge.hostLibraryMigrationInProgress
                                || bridge.hostReceiptInspectionInProgress
                        )
                    Button("Verify Moved Library…") {
                        bridge.onMigrateHostLibraryBindings()
                    }
                    .disabled(
                        bridge.hostReceiptRepairInProgress
                            || bridge.hostLibraryMigrationInProgress
                            || bridge.hostReceiptInspectionInProgress
                    )
                }
                .accessibilityIdentifier("harc.settings.host.advancedRepair")
                .settingsAnchor(.repair)
                if bridge.hostReceiptRepairInProgress {
                    ProgressView("Verifying recordings…")
                        .font(.harcLabel)
                }
                if let status = bridge.hostReceiptRepairStatus {
                    Text(status)
                        .font(.harcLabel)
                        .foregroundStyle(.secondary)
                }
                if bridge.hostLibraryMigrationInProgress {
                    ProgressView("Re-hashing moved recordings…")
                        .font(.harcLabel)
                }
                if let status = bridge.hostLibraryMigrationStatus {
                    Text(status)
                        .font(.harcLabel)
                        .foregroundStyle(.secondary)
                }
            } else {
                runtimeStartingOrFailed(role: "Host")
            }
        } header: {
            Text("Host")
        } footer: {
            Text("Pairing becomes available after Harc opens its local identity and network listeners.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
    }

    private var remoteSection: some View {
        Section {
            Toggle("Reach my Host from other networks", isOn: $prefs.remoteRelayEnabled)
                .settingsAnchor(.remote)
                .disabled(!bridge.remoteRelayAvailable)
            LabeledContent("Status") {
                Text(bridge.remoteRelayStatusText)
                    .foregroundStyle(.secondary)
            }
            if let detail = bridge.remoteRelayStatusDetail {
                Label(detail, systemImage: "key.horizontal.fill")
                    .font(.harcLabel)
                    .foregroundStyle(Color.harc(.attention))
                    .textSelection(.enabled)
                if prefs.activeRuntimeRole == .host,
                   bridge.remoteRelayStatusText == "Needs Keychain authorization" {
                    Button {
                        bridge.onAuthorizeRemoteRelay()
                    } label: {
                        if bridge.remoteRelayAuthorizationInProgress {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Authorize in Keychain…")
                        }
                    }
                    .disabled(bridge.remoteRelayAuthorizationInProgress)
                }
            }
        } header: {
            Text("Harc Remote")
        } footer: {
            Text(bridge.remoteRelayAvailable
                ? "An encrypted connection can travel through Cloudflare when direct access is unavailable. The relay cannot read your recordings. Changes take effect after restarting Harc."
                : "Harc Remote is not configured in this build. Direct LAN pairing and queued transfer remain available.")
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func runtimeStartingOrFailed(role: String) -> some View {
        if let error = bridge.runtimeStartupError {
            Label("\(role) could not start", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.harc(.attention))
            Text(error)
                .font(.harcLabel)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        } else {
            HStack(spacing: HarcSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("Starting \(role)…")
            }
        }
    }

    private var connectionActionTitle: String {
        bridge.clientHostConnectionState?.isPaired == true
            ? "Manage Pairing…"
            : "Pair with Host…"
    }

    static func connectionTitle(
        _ state: ClientHostConnectionState, snapshot: ClientHostHealthSnapshot?
    ) -> String {
        if state.isConnected, let snapshot {
            switch snapshot.recordings {
            case .blocked: return "Recording delivery needs attention"
            case .syncing: return "Connected • Sending recordings"
            case .pending, .retrying: return "Connected • Recordings waiting to send"
            case .current: break
            }
            switch snapshot.processing {
            case .blocked: return "Processing needs attention"
            case .pending, .retrying, .syncing: return "Recordings up to date • Processing pending"
            case .current: break
            }
        }
        return switch state {
        case .starting: "Checking Host connection…"
        case .notPaired: "Not paired with a Host"
        case .paired: "Paired — not currently connected"
        case .connecting: "Connecting securely to Host…"
        case .connected(_, let pending):
            pending > 0 ? "Connected • Recordings waiting to send" : "Connected securely to Host"
        case .needsAttention: "Host connection needs attention"
        case .securityBlocked: "Host connection blocked for security"
        }
    }

    private func connectionDetail(_ state: ClientHostConnectionState) -> String {
        switch state {
        case .starting:
            "Local Client storage is starting."
        case .notPaired:
            "Recordings stay protected on this Mac until you adopt a Host."
        case .paired(let lastContact, _):
            lastContact == nil
                ? "The Host is trusted, but Harc has not authenticated a live session yet."
                : "The Host is trusted. Harc reconnects automatically when work is waiting."
        case .connecting:
            "Checking the identity of your paired Mac."
        case .connected:
            "Harc is working with your paired Mac. Delivery is shown separately."
        case .needsAttention(let message, _, let pending):
            pending == 0
                ? "\(message) Harc will keep retrying automatically."
                : "\(message) The \(pending) pending recording\(pending == 1 ? " is" : "s are") protected on this Mac, and Harc will keep retrying automatically."
        case .securityBlocked(let message, _, _):
            message
        }
    }

    private func connectionSymbol(_ state: ClientHostConnectionState) -> String {
        switch state {
        case .starting, .connecting: "arrow.triangle.2.circlepath"
        case .notPaired, .paired: "circle"
        case .connected: "checkmark.circle.fill"
        case .needsAttention: "exclamationmark.triangle.fill"
        case .securityBlocked: "xmark.shield.fill"
        }
    }

    private func connectionColor(_ state: ClientHostConnectionState) -> Color {
        switch state {
        case .starting, .connecting: Color.harc(.working)
        case .notPaired, .paired: Color.secondary
        case .connected: Color.harc(.ready)
        case .needsAttention: Color.harc(.attention)
        case .securityBlocked: Color.harc(.failure)
        }
    }

    private func pendingText(_ count: Int) -> String {
        count == 0
            ? "No recordings waiting to sync"
            : "\(count) recording\(count == 1 ? "" : "s") waiting to sync"
    }
}

private struct HostHealthLine: Identifiable {
    enum Tone {
        case neutral
        case ready
        case working
        case attention
        case failure
    }

    let title: String
    let detail: String
    let tone: Tone

    init(_ title: String, _ detail: String, _ tone: Tone) {
        self.title = title
        self.detail = detail
        self.tone = tone
    }

    var id: String { title }
    var symbol: String {
        switch tone {
        case .neutral: "circle"
        case .ready: "checkmark.circle.fill"
        case .working: "arrow.triangle.2.circlepath"
        case .attention: "exclamationmark.triangle.fill"
        case .failure: "xmark.shield.fill"
        }
    }

    var color: Color {
        switch tone {
        case .neutral: .secondary
        case .ready: Color.harc(.ready)
        case .working: Color.harc(.working)
        case .attention: Color.harc(.attention)
        case .failure: Color.harc(.failure)
        }
    }
}
