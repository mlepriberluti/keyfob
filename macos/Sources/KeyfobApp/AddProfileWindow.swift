import Foundation
import AppKit
import SwiftUI
import Combine

enum AddProfileMode: String, CaseIterable, Identifiable {
    case fromSSO = "From AWS SSO"
    case manual = "Manual Entry"

    var id: String { rawValue }
}

struct AddCandidateRow: Identifiable, Equatable {
    let id: String
    let accountId: String
    let accountName: String
    let roleName: String
    var profileName: String
    var selected: Bool
    let alreadyAdded: Bool
}

final class AddProfileViewModel: ObservableObject {
    @Published var mode: AddProfileMode
    @Published var selectedTenant: String = ""

    // From AWS SSO mode
    @Published var searchText: String = ""
    @Published var hideAlreadyAdded: Bool = true
    @Published var candidates: [AddCandidateRow] = []
    @Published var isLoadingDiscovery: Bool = false
    @Published var cacheInfoText: String = ""

    // Manual mode
    @Published var profileName: String = ""
    @Published var accountId: String = ""
    @Published var roleName: String = "ReadOnlyAccess"

    // Shared
    @Published var renewAfterAdding: Bool = true
    @Published var isSubmitting: Bool = false
    @Published var errorMessage: String? = nil

    init(hasSSOConfigured: Bool, initialTenant: String = "") {
        self.mode = hasSSOConfigured ? .fromSSO : .manual
        self.selectedTenant = initialTenant
    }

    var trimmedName: String { profileName.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedAccountId: String { accountId.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedRole: String { roleName.trimmingCharacters(in: .whitespacesAndNewlines) }
    var nameHasWhitespace: Bool { trimmedName.rangeOfCharacter(from: .whitespacesAndNewlines) != nil }
    var isAccountIdValid: Bool { trimmedAccountId.count == 12 && trimmedAccountId.allSatisfy(\.isNumber) }

    var selectedCandidates: [AddCandidateRow] {
        candidates.filter { $0.selected && !$0.alreadyAdded }
    }

    static func buildCandidates(
        from report: DiscoveryReport,
        existingProfiles: [ProfileInfo]
    ) -> [AddCandidateRow] {
        var existingByKey: [String: ProfileInfo] = [:]
        for p in existingProfiles {
            existingByKey["\(p.accountId)::\(p.roleName)"] = p
        }
        var usedNames = Set(existingProfiles.map { $0.name.lowercased() })
        var rows: [AddCandidateRow] = []

        for acct in report.accounts {
            for role in acct.roles {
                let key = "\(acct.account_id)::\(role.role_name)"
                if let existing = existingByKey[key] {
                    rows.append(
                        AddCandidateRow(
                            id: key,
                            accountId: acct.account_id,
                            accountName: acct.account_name,
                            roleName: role.role_name,
                            profileName: existing.name,
                            selected: false,
                            alreadyAdded: true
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
                    rows.append(
                        AddCandidateRow(
                            id: key,
                            accountId: acct.account_id,
                            accountName: acct.account_name,
                            roleName: role.role_name,
                            profileName: candidate,
                            selected: false,
                            alreadyAdded: false
                        )
                    )
                }
            }
        }
        return rows
    }
}

struct AddProfileView: View {
    @ObservedObject private var backend = KeyfobBackend.shared
    @ObservedObject var vm: AddProfileViewModel

    let onDismiss: () -> Void

    @FocusState private var focusedField: Field?
    private enum Field { case name, accountId, role }

    init(vm: AddProfileViewModel, onDismiss: @escaping () -> Void) {
        self.vm = vm
        self.onDismiss = onDismiss
    }

    private var existingNamesLower: Set<String> {
        Set(backend.currentStatus.profiles.map { $0.name.lowercased() })
    }

    private var isDuplicateManualName: Bool {
        !vm.trimmedName.isEmpty && existingNamesLower.contains(vm.trimmedName.lowercased())
    }

    private var canSubmitManual: Bool {
        !vm.isSubmitting
            && !backend.isRunningOperation
            && !vm.trimmedName.isEmpty
            && !vm.nameHasWhitespace
            && !isDuplicateManualName
            && vm.isAccountIdValid
            && !vm.trimmedRole.isEmpty
    }

    private var duplicateOrConflictingCandidateNames: Set<String> {
        var seen = existingNamesLower
        var bad: Set<String> = []
        for row in vm.selectedCandidates {
            let trimmed = row.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            if trimmed.isEmpty
                || trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
                || !seen.insert(key).inserted {
                bad.insert(row.id)
            }
        }
        return bad
    }

    private var canSubmitSSO: Bool {
        !vm.isSubmitting
            && !vm.isLoadingDiscovery
            && !backend.isRunningOperation
            && !vm.selectedCandidates.isEmpty
            && duplicateOrConflictingCandidateNames.isEmpty
    }

    private var filteredCandidateIndices: [Int] {
        let q = vm.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return vm.candidates.indices.filter { idx in
            let row = vm.candidates[idx]
            if vm.hideAlreadyAdded && row.alreadyAdded { return false }
            if q.isEmpty { return true }
            return row.accountName.lowercased().contains(q)
                || row.accountId.lowercased().contains(q)
                || row.roleName.lowercased().contains(q)
                || row.profileName.lowercased().contains(q)
        }
    }

    private var activeTenantStatus: TenantStatus? {
        let tenants = backend.currentStatus.tenants
        if let match = tenants.first(where: { $0.name == vm.selectedTenant }) {
            return match
        }
        return tenants.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Add AWS Profile")
                    .font(.system(size: 14, weight: .semibold))
                if backend.currentStatus.isMultiTenant {
                    Picker("Tenant", selection: Binding(
                        get: { activeTenantStatus?.name ?? "" },
                        set: { newTenant in
                            vm.selectedTenant = newTenant
                            if vm.mode == .fromSSO {
                                vm.candidates = []
                                loadCandidates(refresh: false)
                            }
                        }
                    )) {
                        ForEach(backend.currentStatus.tenants) { t in
                            Text(t.name).tag(t.name)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 135)
                }
                Spacer()
                Picker("Mode", selection: Binding(
                    get: { vm.mode },
                    set: { newMode in
                        vm.mode = newMode
                        if newMode == .fromSSO && vm.candidates.isEmpty {
                            loadCandidates(refresh: false)
                        } else if newMode == .manual {
                            DispatchQueue.main.async { focusedField = .name }
                        }
                    }
                )) {
                    ForEach(AddProfileMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            Group {
                switch vm.mode {
                case .fromSSO:
                    ssoPickerBody
                case .manual:
                    manualEntryBody
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let errorMessage = vm.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            footerBar
        }
        .frame(width: 600, height: 470)
        .onAppear {
            if vm.mode == .fromSSO && vm.candidates.isEmpty {
                loadCandidates(refresh: false)
            } else if vm.mode == .manual {
                DispatchQueue.main.async { focusedField = .name }
            }
        }
    }

    // MARK: - From AWS SSO Tab

    private var ssoPickerBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                        .font(.system(size: 11.5))
                    TextField("Search AWS accounts, IDs, or roles…", text: $vm.searchText)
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
                .frame(maxWidth: 260)

                Toggle("Hide already added", isOn: $vm.hideAlreadyAdded)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)

                Spacer()

                if !vm.cacheInfoText.isEmpty {
                    Text(vm.cacheInfoText)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }

                Button {
                    loadCandidates(refresh: true)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.isLoadingDiscovery || vm.isSubmitting || backend.isRunningOperation)
                .help("Re-fetch accounts and roles live from AWS IAM Identity Center")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Divider()

            if vm.isLoadingDiscovery {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                    Text("Loading AWS SSO accounts and roles…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.candidates.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "person.badge.key").font(.system(size: 24)).foregroundColor(.secondary)
                    Text("No cached AWS SSO accounts loaded.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Button("Discover from AWS SSO") {
                        loadCandidates(refresh: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(backend.isRunningOperation)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredCandidateIndices.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Text(vm.hideAlreadyAdded && vm.searchText.isEmpty
                         ? "All discovered accounts are already added to accounts.yaml."
                         : "No accounts match your search.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    Text("").frame(width: 24)
                    Text("Profile Name").frame(width: 175, alignment: .leading)
                    Text("Account").frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                    Text("Role").frame(width: 145, alignment: .leading)
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))

                Divider()

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredCandidateIndices, id: \.self) { idx in
                            candidateRow(index: idx)
                            Divider().padding(.leading, 14)
                        }
                    }
                }
            }
        }
    }

    private func candidateRow(index: Int) -> some View {
        let row = vm.candidates[index]
        let hasConflict = duplicateOrConflictingCandidateNames.contains(row.id)
        return HStack(spacing: 8) {
            Toggle("", isOn: $vm.candidates[index].selected)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(row.alreadyAdded || vm.isSubmitting)
                .frame(width: 24)

            TextField("profile", text: $vm.candidates[index].profileName)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 175)
                .disabled(!row.selected || row.alreadyAdded || vm.isSubmitting)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(hasConflict ? Color.red : Color.clear, lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(row.accountName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if row.alreadyAdded {
                        Text("Added")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                }
                Text(row.accountId)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)

            Text(row.roleName)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 145, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .opacity(row.alreadyAdded ? 0.55 : 1.0)
    }

    // MARK: - Manual Entry Tab

    private var manualEntryBody: some View {
        Form {
            Section("Profile Details") {
                VStack(alignment: .leading, spacing: 3) {
                    TextField("Profile Name", text: $vm.profileName, prompt: Text("e.g. dev-admin"))
                        .focused($focusedField, equals: .name)
                        .disabled(vm.isSubmitting)
                    if vm.nameHasWhitespace {
                        Text("Profile name cannot contain spaces.").font(.caption2).foregroundColor(.red)
                    } else if isDuplicateManualName {
                        Text("A profile named '\(vm.trimmedName)' already exists.").font(.caption2).foregroundColor(.red)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        TextField("Account ID", text: $vm.accountId, prompt: Text("12 digits, e.g. 111111111111"))
                            .focused($focusedField, equals: .accountId)
                            .disabled(vm.isSubmitting)
                        if !vm.trimmedAccountId.isEmpty {
                            Image(systemName: vm.isAccountIdValid ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundColor(vm.isAccountIdValid ? .green : .orange)
                        }
                    }
                    if !vm.trimmedAccountId.isEmpty && !vm.isAccountIdValid {
                        Text("Must be exactly 12 numeric digits (\(vm.trimmedAccountId.count)/12).")
                            .font(.caption2)
                            .foregroundColor(.red)
                    }
                }

                TextField("SSO Role Name", text: $vm.roleName, prompt: Text("e.g. PowerUserAccess"))
                    .focused($focusedField, equals: .role)
                    .disabled(vm.isSubmitting)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Toggle("Renew credentials after adding", isOn: $vm.renewAfterAdding)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .disabled(vm.isSubmitting)

            if vm.isSubmitting {
                ProgressView().controlSize(.small)
            }

            Spacer()

            Button("Cancel") {
                if vm.isLoadingDiscovery {
                    backend.cancelCurrentOperation()
                }
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(vm.isSubmitting)

            if vm.mode == .fromSSO {
                let count = vm.selectedCandidates.count
                Button(count <= 1 ? "Add Profile" : "Add \(count) Profiles") {
                    submitSSO()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmitSSO)
            } else {
                Button("Add Profile") {
                    submitManual()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmitManual)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Actions

    private func loadCandidates(refresh: Bool) {
        let startUrl = activeTenantStatus?.startUrl ?? backend.currentStatus.ssoStartUrl ?? ""
        let region = activeTenantStatus?.region ?? backend.currentStatus.ssoRegion ?? ""
        let tenantArg = backend.currentStatus.isMultiTenant ? activeTenantStatus?.name : nil

        guard !startUrl.isEmpty, !region.isEmpty else {
            vm.mode = .manual
            return
        }

        if !refresh, let mem = backend.cachedDiscoveryReport(startUrl: startUrl, region: region) {
            populate(from: mem)
            return
        }

        vm.errorMessage = nil
        vm.isLoadingDiscovery = true
        backend.discoverAccounts(
            startUrl: startUrl,
            region: region,
            tenant: tenantArg,
            refresh: refresh
        ) { report, err in
            DispatchQueue.main.async {
                vm.isLoadingDiscovery = false
                if let report = report {
                    populate(from: report)
                } else {
                    vm.errorMessage = err ?? "Could not load accounts from AWS SSO."
                }
            }
        }
    }

    private func populate(from report: DiscoveryReport) {
        let targetTenant = activeTenantStatus?.name
        let relevantExisting = backend.currentStatus.isMultiTenant && targetTenant != nil
            ? backend.currentStatus.profiles.filter { $0.tenant == targetTenant }
            : backend.currentStatus.profiles
        let rows = AddProfileViewModel.buildCandidates(
            from: report,
            existingProfiles: relevantExisting
        )
        vm.candidates = rows
        if let cachedAt = report.cached_at, let dt = AWSParser.shared.parseISO8601Date(cachedAt) {
            let mins = max(0, Int(Date().timeIntervalSince(dt)) / 60)
            let ageStr = mins < 1 ? "just now" : (mins < 60 ? "\(mins)m ago" : "\(mins / 60)h ago")
            vm.cacheInfoText = (report.cached == true ? "Cached \(ageStr)" : "Updated \(ageStr)")
        } else {
            vm.cacheInfoText = "\(rows.count) roles"
        }
    }

    private func submitSSO() {
        guard canSubmitSSO else { return }
        vm.errorMessage = nil
        vm.isSubmitting = true

        let items = vm.selectedCandidates.map {
            (
                name: $0.profileName.trimmingCharacters(in: .whitespacesAndNewlines),
                accountId: $0.accountId,
                roleName: $0.roleName
            )
        }

        let tenantArg = backend.currentStatus.isMultiTenant ? activeTenantStatus?.name : nil
        backend.addProfiles(items, tenant: tenantArg, renewAfter: vm.renewAfterAdding) { success, errMsg in
            DispatchQueue.main.async {
                vm.isSubmitting = false
                if success {
                    onDismiss()
                } else {
                    vm.errorMessage = errMsg ?? "Failed to add selected profile(s)."
                }
            }
        }
    }

    private func submitManual() {
        guard canSubmitManual else { return }
        vm.errorMessage = nil
        vm.isSubmitting = true

        let tenantArg = backend.currentStatus.isMultiTenant ? activeTenantStatus?.name : nil
        backend.addNewProfile(
            name: vm.trimmedName,
            accountId: vm.trimmedAccountId,
            roleName: vm.trimmedRole,
            tenant: tenantArg,
            renewAfter: vm.renewAfterAdding
        ) { success, errMsg in
            DispatchQueue.main.async {
                vm.isSubmitting = false
                if success {
                    onDismiss()
                } else {
                    vm.errorMessage = errMsg ?? "Unknown error occurred while adding profile."
                }
            }
        }
    }
}

public class AddProfileWindowController: NSWindowController {
    public static let shared = AddProfileWindowController()
    private var currentViewModel: AddProfileViewModel?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 470),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Add AWS Profile"
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func showAddWindow() {
        let status = KeyfobBackend.shared.currentStatus
        let hasSSO = !status.tenants.isEmpty
            || (status.ssoStartUrl?.isEmpty == false && status.ssoRegion?.isEmpty == false)
        let vm = AddProfileViewModel(
            hasSSOConfigured: hasSSO,
            initialTenant: status.tenants.first?.name ?? ""
        )
        currentViewModel = vm
        let hosting = NSHostingController(rootView: AddProfileView(vm: vm, onDismiss: { [weak self] in
            self?.window?.close()
        }))
        window?.contentViewController = hosting
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
