import Foundation
import AppKit
import SwiftUI
import Combine

struct DiscoveredProfileItem: Identifiable, Equatable {
    let id: String
    let accountId: String
    let accountName: String
    let emailAddress: String
    let roleName: String
    var profileName: String
    var selected: Bool
    let isExisting: Bool
}

enum WizardFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case selected = "Selected"
    case newOnly = "New"

    var id: String { rawValue }
}

enum SetupWizardMode {
    case initialOrReconfigure
    case addTenant
}

enum CABundleChoice: String, CaseIterable, Identifiable {
    case inherit = "Inherit global setting"
    case custom = "Custom CA bundle PEM"
    case none = "Standard public roots only"

    var id: String { rawValue }

    var cliMode: String {
        switch self {
        case .inherit: return "inherit"
        case .custom: return "custom"
        case .none: return "none"
        }
    }
}

final class SetupWizardViewModel: ObservableObject {
    enum Step {
        case connect
        case selectProfiles
    }

    let mode: SetupWizardMode
    @Published var step: Step = .connect
    @Published var tenantName: String = ""
    @Published var startUrl: String = ""
    @Published var region: String = "eu-west-1"
    @Published var caBundleChoice: CABundleChoice = .inherit
    @Published var caBundlePath: String = ""
    @Published var searchText: String = ""
    @Published var filter: WizardFilter = .all
    @Published var cacheInfoText: String = ""
    @Published var items: [DiscoveredProfileItem] = []
    @Published var renewAfterSave: Bool = true
    @Published var isBusy: Bool = false
    @Published var statusNote: String = ""
    @Published var errorMessage: String? = nil
    let hasExistingConfig: Bool

    static let commonRegions = [
        "us-east-1", "us-east-2", "us-west-2",
        "eu-west-1", "eu-west-2", "eu-central-1", "eu-north-1",
        "ap-southeast-1", "ap-southeast-2", "ap-northeast-1",
    ]

    init(
        mode: SetupWizardMode = .initialOrReconfigure,
        initialStartUrl: String? = nil,
        initialRegion: String? = nil,
        hasExistingConfig: Bool = false
    ) {
        self.mode = mode
        self.hasExistingConfig = hasExistingConfig
        if let u = initialStartUrl, !u.isEmpty { self.startUrl = u }
        if let r = initialRegion, !r.isEmpty { self.region = r }
    }

    var trimmedTenantName: String {
        tenantName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isTenantNameValid: Bool {
        guard mode == .addTenant else { return true }
        let n = trimmedTenantName
        guard !n.isEmpty, n.count <= 64 else { return false }
        return n.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil
    }

    var trimmedStartUrl: String {
        startUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedRegion: String {
        region.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var selectedItems: [DiscoveredProfileItem] {
        items.filter(\.selected)
    }

    var duplicateSelectedNames: Set<String> {
        var seen: Set<String> = []
        var dupes: Set<String> = []
        for item in selectedItems {
            let key = item.profileName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key.isEmpty || !seen.insert(key).inserted {
                dupes.insert(key)
            }
        }
        return dupes
    }

    var canDiscover: Bool {
        !isBusy && isTenantNameValid && trimmedStartUrl.hasPrefix("https://") && !trimmedRegion.isEmpty
    }

    var canSave: Bool {
        if mode == .addTenant {
            return !isBusy
                && isTenantNameValid
                && duplicateSelectedNames.isEmpty
                && selectedItems.allSatisfy {
                    let n = $0.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
                    return !n.isEmpty && n.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
                }
        }
        return !isBusy
            && !selectedItems.isEmpty
            && duplicateSelectedNames.isEmpty
            && selectedItems.allSatisfy {
                let n = $0.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
                return !n.isEmpty && n.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
            }
    }

    static func buildItems(
        from report: DiscoveryReport,
        existingProfiles: [ProfileInfo],
        hasExistingConfig: Bool
    ) -> [DiscoveredProfileItem] {
        var existingByKey: [String: ProfileInfo] = [:]
        for existing in existingProfiles {
            existingByKey["\(existing.accountId)::\(existing.roleName)"] = existing
        }

        let totalRoles = report.accounts.reduce(0) { $0 + $1.roles.count }
        let defaultSelectNew = !hasExistingConfig && totalRoles <= 10

        var usedNames: Set<String> = Set(existingByKey.values.map { $0.name.lowercased() })
        var built: [DiscoveredProfileItem] = []

        for acct in report.accounts {
            for role in acct.roles {
                let key = "\(acct.account_id)::\(role.role_name)"
                if let existing = existingByKey[key] {
                    built.append(
                        DiscoveredProfileItem(
                            id: key,
                            accountId: acct.account_id,
                            accountName: acct.account_name,
                            emailAddress: acct.email_address,
                            roleName: role.role_name,
                            profileName: existing.name,
                            selected: existing.enabled,
                            isExisting: true
                        )
                    )
                } else {
                    var candidate = role.suggested_profile
                    var suffix = 2
                    while usedNames.contains(candidate.lowercased()) {
                        candidate = "\(role.suggested_profile)-\(suffix)"
                        suffix += 1
                    }
                    usedNames.insert(candidate.lowercased())
                    built.append(
                        DiscoveredProfileItem(
                            id: key,
                            accountId: acct.account_id,
                            accountName: acct.account_name,
                            emailAddress: acct.email_address,
                            roleName: role.role_name,
                            profileName: candidate,
                            selected: defaultSelectNew,
                            isExisting: false
                        )
                    )
                }
            }
        }
        return built
    }
}

struct SetupWizardView: View {
    @ObservedObject private var backend = KeyfobBackend.shared
    @ObservedObject var vm: SetupWizardViewModel

    let onDismiss: () -> Void
    let onBrowseCABundle: () -> Void

    init(vm: SetupWizardViewModel, onDismiss: @escaping () -> Void, onBrowseCABundle: @escaping () -> Void) {
        self.vm = vm
        self.onDismiss = onDismiss
        self.onBrowseCABundle = onBrowseCABundle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            Group {
                switch vm.step {
                case .connect:
                    connectStep
                case .selectProfiles:
                    selectProfilesStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let err = vm.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.08))
            }

            Divider()
            footer
        }
        .frame(width: 640, height: 480)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.step == .connect
                     ? (vm.mode == .addTenant ? "Add Another AWS SSO Tenant" : "Connect AWS IAM Identity Center")
                     : "Choose Accounts & Roles")
                    .font(.system(size: 14, weight: .semibold))
                Text(vm.step == .connect
                     ? (vm.mode == .addTenant
                        ? "Step 1 of 2 · Existing tenants and profiles in \(ConfigManager.shared.displayConfigFilePath) will be preserved."
                        : "Step 1 of 2 · Sign in via your browser to discover accessible accounts automatically.")
                     : "Step 2 of 2 · Pick the profiles you want in \(ConfigManager.shared.displayConfigFilePath).")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Step 1

    private var connectStep: some View {
        Form {
            Section("IAM Identity Center") {
                if vm.mode == .addTenant {
                    TextField(
                        "Tenant Name",
                        text: $vm.tenantName,
                        prompt: Text("e.g. personal, sandbox, client-b")
                    )
                    .disabled(vm.isBusy)
                }

                TextField(
                    "SSO Start URL",
                    text: $vm.startUrl,
                    prompt: Text("https://d-0000000000.awsapps.com/start")
                )
                .disabled(vm.isBusy)

                HStack {
                    TextField("SSO Region", text: $vm.region, prompt: Text("eu-west-1"))
                        .disabled(vm.isBusy)
                    Menu("Common") {
                        ForEach(SetupWizardViewModel.commonRegions, id: \.self) { reg in
                            Button(reg) { vm.region = reg }
                        }
                    }
                    .controlSize(.small)
                    .disabled(vm.isBusy)
                }
            }

            Section("TLS / Corporate CA Bundle (Optional)") {
                if vm.mode == .addTenant {
                    Picker("CA Bundle Scope", selection: $vm.caBundleChoice) {
                        ForEach(CABundleChoice.allCases) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }
                    .disabled(vm.isBusy)
                }

                if vm.mode == .initialOrReconfigure || vm.caBundleChoice == .custom {
                    HStack {
                        TextField("CA Bundle PEM", text: $vm.caBundlePath, prompt: Text("Optional path to root CA .pem"))
                            .disabled(vm.isBusy)
                        Button("Browse…") {
                            onBrowseCABundle()
                        }
                        .controlSize(.small)
                        .disabled(vm.isBusy)
                    }
                }
                Text(vm.mode == .addTenant
                     ? "Choose whether this tenant inherits your global CA bundle, uses its own PEM, or uses standard public roots directly."
                     : "Leave blank unless your network intercepts TLS with a custom root certificate.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Destination") {
                LabeledContent("Config file", value: ConfigManager.shared.displayConfigFilePath)
                    .font(.system(size: 11))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Step 2

    private var filteredIndices: [Int] {
        let q = vm.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return vm.items.indices.filter { idx in
            let item = vm.items[idx]
            switch vm.filter {
            case .all:
                break
            case .selected:
                if !item.selected { return false }
            case .newOnly:
                if item.isExisting { return false }
            }
            if q.isEmpty { return true }
            return item.accountName.lowercased().contains(q)
                || item.accountId.lowercased().contains(q)
                || item.roleName.lowercased().contains(q)
                || item.profileName.lowercased().contains(q)
        }
    }

    private var selectProfilesStep: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                        .font(.system(size: 11.5))
                    TextField("Filter accounts or roles…", text: $vm.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !vm.searchText.isEmpty {
                        Button { vm.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor), lineWidth: 0.75))
                .frame(maxWidth: 200)

                Picker("Filter", selection: $vm.filter) {
                    ForEach(WizardFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 175)

                Spacer()

                Text("\(vm.selectedItems.count)/\(vm.items.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)

                Button {
                    runDiscovery(refresh: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.isBusy || backend.isRunningOperation)
                .help(vm.cacheInfoText.isEmpty ? "Refresh from AWS" : "\(vm.cacheInfoText) — click to refresh live from AWS")

                Button("All") {
                    for idx in filteredIndices { vm.items[idx].selected = true }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("None") {
                    for idx in filteredIndices { vm.items[idx].selected = false }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            if vm.hasExistingConfig {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.accentColor)
                        .font(.system(size: 11.5))
                    Text("Existing profile names and enabled states are pre-filled; newly discovered roles are marked New. Saving updates accounts.yaml.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.08))
                Divider()
            }

            HStack(spacing: 8) {
                Text("").frame(width: 24)
                Text("Profile Name").frame(width: 175, alignment: .leading)
                Text("Account").frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                Text("Role").frame(width: 150, alignment: .leading)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))

            Divider()

            if filteredIndices.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Text(vm.items.isEmpty ? "No accessible AWS accounts were returned." : "No matching accounts.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredIndices, id: \.self) { idx in
                            discoveryRow(index: idx)
                            Divider().padding(.leading, 14)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Toggle("Renew credentials right after saving", isOn: $vm.renewAfterSave)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Spacer()
                if !vm.duplicateSelectedNames.isEmpty {
                    Text("Selected profiles must have unique, non-empty names.")
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func discoveryRow(index: Int) -> some View {
        let item = vm.items[index]
        return HStack(spacing: 8) {
            Toggle("", isOn: $vm.items[index].selected)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .frame(width: 24)

            TextField("profile", text: $vm.items[index].profileName)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 175)
                .disabled(!item.selected || vm.isBusy)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(item.accountName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if vm.hasExistingConfig {
                        Text(item.isExisting ? "Existing" : "New")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(item.isExisting ? .secondary : .accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(
                                    item.isExisting
                                        ? Color.secondary.opacity(0.14)
                                        : Color.accentColor.opacity(0.15)
                                )
                            )
                    }
                }
                Text(item.accountId)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)

            Text(item.roleName)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 150, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .opacity(item.selected ? 1.0 : 0.6)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if vm.isBusy {
                ProgressView().controlSize(.small)
                Text(vm.statusNote)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if vm.step == .selectProfiles {
                Button("Back") {
                    vm.errorMessage = nil
                    vm.step = .connect
                }
                .disabled(vm.isBusy)
            }

            Button("Cancel") {
                if vm.isBusy {
                    backend.cancelCurrentOperation()
                }
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)

            if vm.step == .connect {
                Button("Sign In & Discover Accounts") {
                    runDiscovery(refresh: false)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!vm.canDiscover || backend.isRunningOperation)
            } else {
                let saveTitle = vm.mode == .addTenant
                    ? "Add Tenant '\(vm.trimmedTenantName)' (\(vm.selectedItems.count) Profile\(vm.selectedItems.count == 1 ? "" : "s"))"
                    : "Save \(vm.selectedItems.count) Profile\(vm.selectedItems.count == 1 ? "" : "s")"
                Button(saveTitle) {
                    saveSelection()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!vm.canSave || backend.isRunningOperation)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Operations

    private func runDiscovery(refresh: Bool) {
        vm.errorMessage = nil
        vm.isBusy = true
        vm.statusNote = refresh
            ? "Refreshing accounts and roles live from AWS..."
            : "Loading AWS SSO accounts and roles..."

        let discoverCA: String? = (vm.mode == .addTenant && vm.caBundleChoice != .custom) ? nil : vm.caBundlePath
        let discoverNoCA = (vm.mode == .addTenant && vm.caBundleChoice == .none)

        backend.discoverAccounts(
            startUrl: vm.trimmedStartUrl,
            region: vm.trimmedRegion,
            caBundle: discoverCA,
            noCABundle: discoverNoCA,
            refresh: refresh
        ) { report, err in
            DispatchQueue.main.async {
                vm.isBusy = false
                vm.statusNote = ""
                if let report = report {
                    let built = SetupWizardViewModel.buildItems(
                        from: report,
                        existingProfiles: vm.mode == .addTenant ? [] : backend.currentStatus.profiles,
                        hasExistingConfig: vm.mode == .addTenant ? false : vm.hasExistingConfig
                    )
                    if let cachedAt = report.cached_at, let dt = AWSParser.shared.parseISO8601Date(cachedAt) {
                        let mins = max(0, Int(Date().timeIntervalSince(dt)) / 60)
                        let ageStr = mins < 1 ? "just now" : (mins < 60 ? "\(mins)m ago" : "\(mins / 60)h ago")
                        vm.cacheInfoText = report.cached == true ? "Cached \(ageStr)" : "Updated \(ageStr)"
                    } else {
                        vm.cacheInfoText = ""
                    }
                    vm.items = built
                    vm.step = .selectProfiles
                } else {
                    vm.errorMessage = err ?? "Discovery failed. See Logs for details."
                }
            }
        }
    }

    private func saveSelection() {
        vm.errorMessage = nil
        vm.isBusy = true
        vm.statusNote = "Writing accounts.yaml..."

        let payload: [[String: Any]] = vm.selectedItems.map { item in
            [
                "profile": item.profileName.trimmingCharacters(in: .whitespacesAndNewlines),
                "account_id": item.accountId,
                "role_name": item.roleName,
                "enabled": true,
            ]
        }

        if vm.mode == .addTenant {
            backend.addTenant(
                name: vm.trimmedTenantName,
                startUrl: vm.trimmedStartUrl,
                region: vm.trimmedRegion,
                caBundleMode: vm.caBundleChoice.cliMode,
                caBundlePath: vm.caBundleChoice == .custom ? vm.caBundlePath : nil,
                profiles: payload,
                renewAfter: vm.renewAfterSave
            ) { success, err in
                DispatchQueue.main.async {
                    vm.isBusy = false
                    vm.statusNote = ""
                    if success {
                        onDismiss()
                    } else {
                        vm.errorMessage = err ?? "Could not add tenant."
                    }
                }
            }
            return
        }

        backend.saveInitialConfig(
            startUrl: vm.trimmedStartUrl,
            region: vm.trimmedRegion,
            caBundle: vm.caBundlePath,
            profiles: payload,
            renewAfter: vm.renewAfterSave
        ) { success, err in
            DispatchQueue.main.async {
                vm.isBusy = false
                vm.statusNote = ""
                if success {
                    onDismiss()
                } else {
                    vm.errorMessage = err ?? "Could not save accounts.yaml."
                }
            }
        }
    }
}

public class SetupWizardWindowController: NSWindowController {
    public static let shared = SetupWizardWindowController()
    private var currentVM: SetupWizardViewModel?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Keyfob Setup & Account Discovery"
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func showWizard() {
        let status = KeyfobBackend.shared.currentStatus
        let vm = SetupWizardViewModel(
            mode: .initialOrReconfigure,
            initialStartUrl: status.ssoStartUrl,
            initialRegion: status.ssoRegion,
            hasExistingConfig: ConfigManager.shared.configFileExists && !status.profiles.isEmpty
        )
        presentWizard(vm: vm, title: "Keyfob Setup & Account Discovery")
    }

    public func showAddTenantWizard() {
        let vm = SetupWizardViewModel(
            mode: .addTenant,
            initialStartUrl: nil,
            initialRegion: "eu-west-1",
            hasExistingConfig: false
        )
        presentWizard(vm: vm, title: "Add AWS SSO Tenant")
    }

    private func presentWizard(vm: SetupWizardViewModel, title: String) {
        currentVM = vm
        let hosting = NSHostingController(rootView: SetupWizardView(
            vm: vm,
            onDismiss: { [weak self] in self?.window?.close() },
            onBrowseCABundle: { [weak self] in self?.browseCABundle() }
        ))
        window?.title = title
        window?.contentViewController = hosting
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func browseCABundle() {
        guard let window = self.window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose CA Bundle PEM"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.currentVM?.caBundlePath = url.path
        }
    }
}
