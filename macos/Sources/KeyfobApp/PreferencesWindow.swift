import Foundation
import AppKit
import SwiftUI
import Combine

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case autoRenew = "Auto-Renew & Alerts"
    case advanced = "Advanced"

    var id: String { rawValue }
}

final class PreferencesViewModel: ObservableObject {
    @Published var selectedTab: SettingsTab = .general
    @Published var launchAtLoginError: String? = nil
}

struct PreferencesView: View {
    @ObservedObject private var config = ConfigManager.shared
    @ObservedObject private var backend = KeyfobBackend.shared
    @ObservedObject private var notifications = NotificationManager.shared
    @ObservedObject var vm: PreferencesViewModel

    let onChooseCLI: () -> Void
    let onResetCredentials: () -> Void

    init(
        vm: PreferencesViewModel,
        onChooseCLI: @escaping () -> Void,
        onResetCredentials: @escaping () -> Void
    ) {
        self.vm = vm
        self.onChooseCLI = onChooseCLI
        self.onResetCredentials = onResetCredentials
    }

    private var quickRenewChoices: [String] {
        var names = backend.currentStatus.profiles.map(\.name)
        if !config.quickRenewProfileName.isEmpty, !names.contains(config.quickRenewProfileName) {
            names.insert(config.quickRenewProfileName, at: 0)
        }
        return names
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $vm.selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            Group {
                switch vm.selectedTab {
                case .general:
                    generalTab
                case .autoRenew:
                    autoRenewTab
                case .advanced:
                    advancedTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 550, height: 545)
    }

    private var generalTab: some View {
        Form {
            Section("Startup") {
                Toggle("Launch Keyfob automatically at login", isOn: Binding(
                    get: { config.launchAtLogin },
                    set: { newValue in
                        vm.launchAtLoginError = nil
                        let result = config.setLaunchAtLogin(newValue)
                        if !result.success {
                            vm.launchAtLoginError = result.error ?? "Failed to update LaunchAgent."
                        }
                    }
                ))

                if let err = vm.launchAtLoginError {
                    Text(err).font(.caption).foregroundColor(.red)
                } else {
                    Text("Managed via LaunchAgent (\(ConfigManager.launchAgentLabel)).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("Menu Bar") {
                Picker("Display style", selection: $config.menuBarDisplayStyle) {
                    ForEach(MenuBarDisplayStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }

                if quickRenewChoices.isEmpty {
                    LabeledContent("Quick Renew profile", value: "Set up profiles first")
                } else {
                    Picker("Quick Renew profile", selection: Binding(
                        get: { config.effectiveQuickRenewProfile(from: backend.currentStatus.profiles) ?? quickRenewChoices[0] },
                        set: { config.quickRenewProfileName = $0 }
                    )) {
                        ForEach(quickRenewChoices, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }

                    Picker("AWS [default] profile", selection: Binding(
                        get: { backend.currentStatus.defaultProfile ?? "" },
                        set: { newVal in
                            if newVal.isEmpty {
                                backend.clearDefaultProfile()
                            } else {
                                backend.setDefaultProfile(newVal)
                            }
                        }
                    )) {
                        Text("None (do not manage [default])").tag("")
                        ForEach(quickRenewChoices, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .disabled(backend.isRunningOperation)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var autoRenewTab: some View {
        Form {
            Section("Background Renewal") {
                Toggle("Enable automatic background credential renewal", isOn: $config.autoRenewEnabled)

                Picker("Renew when expiring within", selection: $config.autoRenewThresholdMinutes) {
                    Text("5 minutes").tag(5)
                    Text("15 minutes").tag(15)
                    Text("30 minutes").tag(30)
                    Text("60 minutes").tag(60)
                }
                .disabled(!config.autoRenewEnabled)

                Picker("Show warning state within", selection: Binding(
                    get: { config.warningThresholdMinutes },
                    set: { newVal in
                        config.warningThresholdMinutes = newVal
                        backend.refreshStatus()
                    }
                )) {
                    Text("15 minutes").tag(15)
                    Text("30 minutes").tag(30)
                    Text("60 minutes").tag(60)
                }
            }

            Section("Notifications") {
                Toggle("Notify when SSO session expires", isOn: $config.notifyOnSSOExpiry)
                Toggle("Notify on successful automatic renewal", isOn: $config.notifyOnSuccess)

                HStack(spacing: 8) {
                    Circle()
                        .fill(notifications.isAuthorized ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("macOS Permission: \(notifications.authorizationStatusDescription)")
                            .font(.system(size: 12, weight: .medium))
                        if !notifications.isAuthorized {
                            Text("Ad-hoc signed builds may be blocked by Notification Center; sign with CODESIGN_IDENTITY or rely on the modal sign-in fallback.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Button("Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)

                    Button {
                        notifications.refreshAuthorizationStatus()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("Re-check notification permission")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var advancedTab: some View {
        let resolvedCLI = config.resolveCLI()

        return Form {
            Section("CLI & Configuration") {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("keyfob CLI executable")
                            .font(.system(size: 12.5, weight: .medium))
                        Text(resolvedCLI.map { ConfigManager.abbreviateHomePath($0.displayPath) }
                             ?? "Not found — install `keyfob` or locate binary")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(resolvedCLI == nil ? .red : .secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    if !config.customCLIPath.isEmpty {
                        Button("Auto") {
                            _ = config.setCustomCLIPath("")
                            backend.refreshStatus()
                        }
                        .controlSize(.small)
                    }
                    Button("Locate…") {
                        onChooseCLI()
                    }
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    Button("Setup & Discover…") {
                        SetupWizardWindowController.shared.showWizard()
                    }

                    Button("Open accounts.yaml") {
                        let path = config.configFilePath
                        if FileManager.default.fileExists(atPath: path) {
                            NSWorkspace.shared.open(URL(fileURLWithPath: path))
                        } else {
                            let parent = (path as NSString).deletingLastPathComponent
                            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(URL(fileURLWithPath: parent))
                        }
                    }

                    Button("Run Doctor") {
                        DoctorWindowController.shared.showDoctorWindow()
                    }

                    Button("Logs") {
                        LogWindowController.shared.showLogWindow()
                    }
                }
            }

            Section("Credentials") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clean Up AWS CLI Files")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Remove unmanaged or duplicate profiles across ~/.aws/config and ~/.aws/credentials.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Clean Up…") {
                        CleanupProfilesWindowController.shared.showCleanupWindow()
                    }
                    .disabled(backend.isRunningOperation)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reset All Credentials")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Clears local ~/.aws credentials and cached SSO tokens.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Reset…", role: .destructive) {
                        onResetCredentials()
                    }
                    .disabled(backend.isRunningOperation)
                }
            }

            Section("About") {
                LabeledContent("Version", value: config.appVersionString)
                LabeledContent("Config file", value: config.displayConfigFilePath)
                    .font(.system(size: 11))
            }
        }
        .formStyle(.grouped)
    }
}

public class PreferencesWindowController: NSWindowController {
    public static let shared = PreferencesWindowController()
    private let viewModel = PreferencesViewModel()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 550, height: 545),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Keyfob Settings"
        window.center()
        super.init(window: window)

        let hosting = NSHostingController(rootView: PreferencesView(
            vm: viewModel,
            onChooseCLI: { [weak self] in self?.chooseCLIClicked() },
            onResetCredentials: { [weak self] in self?.resetClicked() }
        ))
        window.contentViewController = hosting
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func showPreferences() {
        ConfigManager.shared.reloadExternalState()
        NotificationManager.shared.refreshAuthorizationStatus()
        viewModel.launchAtLoginError = nil
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func chooseCLIClicked() {
        guard let window = self.window else { return }
        let panel = NSOpenPanel()
        panel.title = "Locate the `keyfob` CLI executable"
        panel.message = "Select the executable `keyfob` binary."
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false

        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            if ConfigManager.shared.setCustomCLIPath(url.path) {
                KeyfobBackend.shared.refreshStatus()
            } else {
                let alert = NSAlert()
                alert.messageText = "Not an executable file"
                alert.informativeText = "Choose an executable `keyfob` binary."
                alert.alertStyle = .warning
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    private func resetClicked() {
        guard let window = self.window else { return }
        let alert = NSAlert()
        alert.messageText = "Reset Credentials"
        alert.informativeText = "Are you sure you want to reset all AWS credentials? This clears local credentials and cached SSO tokens."
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                KeyfobBackend.shared.resetCredentials()
            }
        }
    }
}
