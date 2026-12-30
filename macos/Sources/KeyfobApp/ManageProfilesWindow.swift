import Foundation
import AppKit
import SwiftUI
import Combine

enum ProfileFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case enabled = "Enabled"
    case attention = "Expiring / Missing"

    var id: String { rawValue }
}

enum ProfileSort: String, CaseIterable, Identifiable {
    case name = "Name"
    case status = "Status"
    case accountId = "Account ID"

    var id: String { rawValue }
}

final class ManageProfilesViewModel: ObservableObject {
    @Published var searchText: String = ""
    @Published var filter: ProfileFilter = .all
    @Published var tenantFilter: String = ""
    @Published var sort: ProfileSort = .name
    @Published var needsRenewBanner: Bool = false
    @Published var bannerError: String? = nil
    @Published var copiedProfileName: String? = nil
}

struct ManageProfilesView: View {
    @ObservedObject private var backend = KeyfobBackend.shared
    @ObservedObject private var config = ConfigManager.shared
    @ObservedObject var vm: ManageProfilesViewModel

    let onAddProfile: () -> Void
    let onDiscoverAccounts: () -> Void
    let onAddTenant: () -> Void
    let onCleanupAWSFiles: () -> Void
    let onConfirmRemove: (String) -> Void

    init(
        vm: ManageProfilesViewModel,
        onAddProfile: @escaping () -> Void,
        onDiscoverAccounts: @escaping () -> Void,
        onAddTenant: @escaping () -> Void = {},
        onCleanupAWSFiles: @escaping () -> Void = {},
        onConfirmRemove: @escaping (String) -> Void
    ) {
        self.vm = vm
        self.onAddProfile = onAddProfile
        self.onDiscoverAccounts = onDiscoverAccounts
        self.onAddTenant = onAddTenant
        self.onCleanupAWSFiles = onCleanupAWSFiles
        self.onConfirmRemove = onConfirmRemove
    }

    private var allProfiles: [ProfileInfo] { backend.currentStatus.profiles }
    private var isRunning: Bool { backend.isRunningOperation }

    private var effectiveQuick: String? {
        config.effectiveQuickRenewProfile(from: allProfiles)
    }

    private var filteredProfiles: [ProfileInfo] {
        let query = vm.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = allProfiles.filter { p in
            let matchesFilter: Bool
            switch vm.filter {
            case .all:
                matchesFilter = true
            case .enabled:
                matchesFilter = p.enabled
            case .attention:
                matchesFilter = p.enabled && (p.status != .active)
            }
            guard matchesFilter else { return false }

            if backend.currentStatus.isMultiTenant, !vm.tenantFilter.isEmpty, p.tenant != vm.tenantFilter {
                return false
            }

            if query.isEmpty { return true }
            return p.name.lowercased().contains(query)
                || p.accountId.lowercased().contains(query)
                || p.roleName.lowercased().contains(query)
                || p.tenant.lowercased().contains(query)
        }

        return filtered.sorted { lhs, rhs in
            switch vm.sort {
            case .name:
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .accountId:
                if lhs.accountId != rhs.accountId {
                    return lhs.accountId < rhs.accountId
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .status:
                let lRank = statusSortRank(lhs.status)
                let rRank = statusSortRank(rhs.status)
                if lRank != rRank { return lRank < rRank }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            if let err = vm.bannerError {
                errorBanner(err)
            } else if vm.needsRenewBanner {
                renewPromptBanner
            }

            tableHeader
            Divider()

            if filteredProfiles.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredProfiles) { profile in
                            profileRow(profile)
                            Divider().padding(.leading, 12)
                        }
                    }
                }
            }

            Divider()
            footerBar
        }
        .frame(minWidth: 860, minHeight: 480)
    }

    private var toolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("AWS Profiles")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("\(allProfiles.filter(\.enabled).count) of \(allProfiles.count) enabled")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer(minLength: 8)

                Menu {
                    Button("Enable All Filtered (\(filteredProfiles.filter { !$0.enabled }.count))") {
                        let targets = filteredProfiles.filter { !$0.enabled }.map(\.name)
                        batchSetEnabled(names: targets, enable: true)
                    }
                    .disabled(isRunning || filteredProfiles.allSatisfy(\.enabled))

                    Button("Disable All Filtered (\(filteredProfiles.filter { $0.enabled }.count))") {
                        let targets = filteredProfiles.filter { $0.enabled }.map(\.name)
                        batchSetEnabled(names: targets, enable: false)
                    }
                    .disabled(isRunning || filteredProfiles.allSatisfy { !$0.enabled })
                } label: {
                    Label("Bulk", systemImage: "checklist")
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(isRunning || filteredProfiles.isEmpty)

                Button {
                    onCleanupAWSFiles()
                } label: {
                    Label("Clean Up…", systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(isRunning)
                .help("Inspect and remove unmanaged or duplicate profiles in ~/.aws/config & ~/.aws/credentials")

                Menu {
                    Button("Discover / Reconfigure SSO…") {
                        onDiscoverAccounts()
                    }
                    Button("Add Another SSO Tenant…") {
                        onAddTenant()
                    }
                } label: {
                    Label("Discover…", systemImage: "sparkles")
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(isRunning)

                Button {
                    onAddProfile()
                } label: {
                    Label("Add…", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .disabled(isRunning)
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                        .font(.system(size: 11.5))
                    TextField("Filter by profile, account ID, or role…", text: $vm.searchText)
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
                .frame(minWidth: 200, maxWidth: .infinity)

                Picker("Filter", selection: $vm.filter) {
                    ForEach(ProfileFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 245)

                if backend.currentStatus.isMultiTenant {
                    Picker("Tenant", selection: $vm.tenantFilter) {
                        Text("All Tenants").tag("")
                        ForEach(backend.currentStatus.tenants) { t in
                            Text(t.name).tag(t.name)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }

                Picker("Sort", selection: $vm.sort) {
                    ForEach(ProfileSort.allCases) { s in
                        Text("Sort: \(s.rawValue)").tag(s)
                    }
                }
                .labelsHidden()
                .frame(width: 128)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var renewPromptBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundColor(.accentColor)
            Text("Profile selection updated. Renew enabled profiles to mint credentials for newly enabled accounts.")
                .font(.system(size: 12))
            Spacer()
            Button("Renew All") {
                vm.needsRenewBanner = false
                backend.renewAll()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isRunning)

            Button("Dismiss") { vm.needsRenewBanner = false }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.10))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
            Text(message)
                .font(.system(size: 12))
                .foregroundColor(.red)
                .lineLimit(2)
            Spacer()
            Button("Dismiss") { vm.bannerError = nil }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.10))
    }

    private var tableHeader: some View {
        HStack(spacing: 10) {
            Text("On").frame(width: 28, alignment: .center)
            Text("Profile").frame(minWidth: 240, maxWidth: .infinity, alignment: .leading)
            Text("Account ID").frame(width: 110, alignment: .leading)
            Text("Role").frame(width: 155, alignment: .leading)
            Text("Status / Expiration").frame(width: 128, alignment: .leading)
            Text("Actions").frame(width: 146, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
    }

    private func profileRow(_ profile: ProfileInfo) -> some View {
        let isQuick = (profile.name == effectiveQuick)
        let isDefault = (profile.name == backend.currentStatus.defaultProfile)
        let isCopied = (vm.copiedProfileName == profile.name)
        let isRenewingThis = (backend.activeOperation == .renewingProfile(profile.name))

        let enabledBinding = Binding<Bool>(
            get: { profile.enabled },
            set: { newValue in toggleSingle(profile: profile, enable: newValue) }
        )

        return HStack(spacing: 10) {
            Toggle("", isOn: enabledBinding)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(isRunning)
                .frame(width: 28, alignment: .center)

            HStack(spacing: 5) {
                Text(profile.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(profile.enabled ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(profile.name)
                if backend.currentStatus.isMultiTenant {
                    Text(profile.tenant)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.16)))
                        .fixedSize()
                }
                if isDefault {
                    Text("DEFAULT")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.yellow)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.yellow.opacity(0.18)))
                        .fixedSize()
                }
                if isQuick {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                        .help("Quick Renew profile")
                }
            }
            .frame(minWidth: 240, maxWidth: .infinity, alignment: .leading)

            Text(profile.accountId)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .frame(width: 110, alignment: .leading)

            Text(profile.roleName)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 155, alignment: .leading)

            HStack(spacing: 5) {
                Image(systemName: statusIcon(profile.status))
                    .font(.system(size: 11))
                    .foregroundColor(statusColor(profile.status))
                Text(profile.enabled ? profile.expirationStr : "Disabled")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(profile.enabled ? statusTextColor(profile.status) : .secondary)
                    .lineLimit(1)
            }
            .frame(width: 128, alignment: .leading)

            HStack(spacing: 5) {
                Button {
                    if isDefault {
                        backend.clearDefaultProfile()
                    } else {
                        backend.setDefaultProfile(profile.name)
                    }
                } label: {
                    Image(systemName: isDefault ? "star.fill" : "star")
                        .font(.system(size: 11.5))
                        .foregroundColor(isDefault ? .yellow : .secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(isRunning)
                .help(isDefault
                      ? "Unset '\(profile.name)' as AWS [default] profile"
                      : "Set '\(profile.name)' as AWS [default] profile")

                Button {
                    copyProfileExport(profile.name)
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5))
                        .foregroundColor(isCopied ? .green : .secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help("Copy: export AWS_PROFILE=\(profile.name)")

                if isRenewingThis {
                    ProgressView().controlSize(.mini).frame(width: 22, height: 22)
                } else {
                    Button {
                        backend.renewProfile(profile.name)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRunning || !profile.enabled)
                    .help("Renew '\(profile.name)'")
                }

                Button {
                    config.quickRenewProfileName = profile.name
                } label: {
                    Image(systemName: isQuick ? "bolt.fill" : "bolt")
                        .font(.system(size: 11.5))
                        .foregroundColor(isQuick ? .orange : .secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help(isQuick ? "Current Quick Renew profile" : "Set '\(profile.name)' as Quick Renew profile")

                Button {
                    onConfirmRemove(profile.name)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(isRunning)
                .help("Remove '\(profile.name)' from accounts.yaml")
            }
            .frame(width: 146, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            isDefault
                ? Color.yellow.opacity(0.06)
                : (profile.enabled ? Color.clear : Color.secondary.opacity(0.04))
        )
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "tray").font(.system(size: 26)).foregroundColor(.secondary)
            Text(allProfiles.isEmpty ? "No profiles configured yet." : "No profiles match your filter.")
                .font(.subheadline)
                .foregroundColor(.secondary)
            if allProfiles.isEmpty {
                Button("Discover AWS Accounts…") {
                    onDiscoverAccounts()
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerBar: some View {
        let enabledCount = allProfiles.filter(\.enabled).count
        let activeCount = allProfiles.filter { $0.enabled && ($0.status == .active || $0.status == .warning) }.count

        return HStack(spacing: 12) {
            Text("\(enabledCount) of \(allProfiles.count) enabled · \(activeCount) with valid credentials")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize()
            Spacer(minLength: 8)
            if let op = backend.activeOperation {
                ProgressView().controlSize(.mini)
                Text(op.statusDescription)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            } else {
                if let def = backend.currentStatus.defaultProfile {
                    HStack(spacing: 4) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(.yellow)
                        Text("Default: \(def)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: 260, alignment: .trailing)
                }
                if let quick = effectiveQuick {
                    Text("Quick: \(quick)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 240, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func toggleSingle(profile: ProfileInfo, enable: Bool) {
        vm.bannerError = nil
        backend.setProfilesEnabled(names: [profile.name], enable: enable) { success, err in
            DispatchQueue.main.async {
                if success {
                    if enable { vm.needsRenewBanner = true }
                } else {
                    vm.bannerError = "Could not \(enable ? "enable" : "disable") '\(profile.name)': \(err ?? "see Logs")"
                }
            }
        }
    }

    private func batchSetEnabled(names: [String], enable: Bool) {
        guard !names.isEmpty else { return }
        vm.bannerError = nil
        backend.setProfilesEnabled(names: names, enable: enable) { success, err in
            DispatchQueue.main.async {
                if success {
                    if enable { vm.needsRenewBanner = true }
                } else {
                    vm.bannerError = "Bulk update failed: \(err ?? "see Logs")"
                }
            }
        }
    }

    private func copyProfileExport(_ name: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("export AWS_PROFILE=\(name)", forType: .string)
        vm.copiedProfileName = name
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if vm.copiedProfileName == name { vm.copiedProfileName = nil }
        }
    }

    private func statusSortRank(_ status: HealthStatus) -> Int {
        switch status {
        case .expired: return 0
        case .missing: return 1
        case .unknownExpiry: return 2
        case .warning: return 3
        case .active: return 4
        case .disabled: return 5
        }
    }

    private func statusIcon(_ status: HealthStatus) -> String {
        switch status {
        case .active: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .expired: return "xmark.circle.fill"
        case .missing: return "minus.circle.fill"
        case .disabled: return "circle.dashed"
        case .unknownExpiry: return "questionmark.circle.fill"
        }
    }

    private func statusColor(_ status: HealthStatus) -> Color {
        switch status {
        case .active: return .green
        case .warning, .unknownExpiry: return .orange
        case .expired, .missing: return .red
        case .disabled: return .secondary.opacity(0.55)
        }
    }

    private func statusTextColor(_ status: HealthStatus) -> Color {
        switch status {
        case .active: return .primary
        case .warning, .unknownExpiry: return .orange
        case .expired, .missing: return .red
        case .disabled: return .secondary
        }
    }
}

public class ManageProfilesWindowController: NSWindowController {
    public static let shared = ManageProfilesWindowController()
    private let viewModel = ManageProfilesViewModel()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Manage AWS Profiles"
        window.contentMinSize = NSSize(width: 860, height: 480)
        window.center()
        super.init(window: window)

        let hosting = NSHostingController(rootView: ManageProfilesView(
            vm: viewModel,
            onAddProfile: { AddProfileWindowController.shared.showAddWindow() },
            onDiscoverAccounts: { SetupWizardWindowController.shared.showWizard() },
            onAddTenant: { SetupWizardWindowController.shared.showAddTenantWizard() },
            onCleanupAWSFiles: { CleanupProfilesWindowController.shared.showCleanupWindow() },
            onConfirmRemove: { [weak self] name in self?.confirmRemove(name) }
        ))
        window.contentViewController = hosting
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func showManageWindow() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func confirmRemove(_ profileName: String) {
        guard let window = self.window else { return }
        let alert = NSAlert()
        alert.messageText = "Remove '\(profileName)'?"
        alert.informativeText = "This removes '\(profileName)' from accounts.yaml. You can re-add or re-discover it later."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            KeyfobBackend.shared.removeProfile(name: profileName) { success, err in
                if !success {
                    DispatchQueue.main.async {
                        self?.viewModel.bannerError = err ?? "Failed to remove '\(profileName)'."
                    }
                }
            }
        }
    }
}
