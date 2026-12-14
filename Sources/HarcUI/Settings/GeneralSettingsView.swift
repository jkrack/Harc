import SwiftUI
import ServiceManagement

public struct GeneralSettingsView: View {
    @EnvironmentObject private var prefs: HarcPreferences
    @EnvironmentObject private var bridge: HarcAppBridge

    public init() {}

    public var body: some View {
        Section {
            Picker("Appearance", selection: $prefs.appearance) {
                ForEach(HarcPreferences.Appearance.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .settingsAnchor(.appearance)
            .pickerStyle(.segmented)
            LaunchAtLoginControl(title: "Launch at login")
        } header: {
            Text("Appearance & startup")
        } footer: {
            Button("Manage pairing in Devices & Sync") { bridge.onOpenSettingsPane(.hostSync) }
                .buttonStyle(.link)
        }
    }
}

/// Read the status when returning from System Settings. Only an explicit
/// toggle writes it. Observing the status must never register a login item.
struct LaunchAtLoginControl: View {
    let title: String
    @State private var state = LaunchAtLoginState(actual: .notRegistered)

    var body: some View {
        // Swift 6.3.3 crashes in IR generation when the setter is a method reference.
        Toggle(title, isOn: Binding(get: { state.enabled }, set: { change($0) }))
            .settingsAnchor(.login)
            .onAppear(perform: refresh)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refresh()
            }
        if let error = state.message {
            VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                Text(error).font(.harcCaption).foregroundStyle(.secondary)
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    .controlSize(.small)
            }
        }
    }

    private func refresh() {
        state = LaunchAtLoginState(actual: SMAppService.mainApp.status)
    }

    private func change(_ requested: Bool) {
        do {
            if requested {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            state = LaunchAtLoginState(actual: SMAppService.mainApp.status, requested: requested)
        } catch {
            state = LaunchAtLoginState(
                actual: SMAppService.mainApp.status,
                requested: requested,
                registrationError: error.localizedDescription
            )
        }
    }
}

struct LaunchAtLoginState {
    let enabled: Bool
    let message: String?

    init(actual: SMAppService.Status, requested: Bool? = nil, registrationError: String? = nil) {
        enabled = actual == .enabled
        if actual == .requiresApproval {
            message = "Allow Harc in Login Items to finish setting this up."
        } else if let registrationError {
            message = "Couldn’t change Launch at login. \(registrationError)"
        } else if let requested, enabled != requested {
            message = "macOS did not apply this change. Check whether Login Items are managed on this Mac."
        } else {
            message = nil
        }
    }
}
