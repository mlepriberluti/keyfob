import Foundation
import AppKit
import SwiftUI
import Combine

enum CleanupFilter: String, CaseIterable, Identifiable {
    case unmanaged = "Unmanaged"
    case duplicates = "Duplicates"
    case all = "All AWS Profiles"

    var id: String { rawValue }
}

final class CleanupProfilesViewModel: ObservableObject {
    @Published var report: AWSFilesAuditReport? = nil
    @Published var selectedNames: Set<String> = []
    @Published var searchText: String = ""
    @Published var filter: CleanupFilter = .unmanaged
    @Published var deduplicateAndPrune: Bool = true
    @Published var isLoading: Bool = false
    @Published var isCleaning: Bool = false
    @Published var errorMessage: String? = nil
    @Published var successMessage: String? = nil

    var allEntries: [AWSFileProfileEntry] {
        report?.profiles ?? []
    }

    var filteredEntries: [AWSFileProfileEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allEntries.filter { entry in
            switch filter {
            case .unmanaged:
                if entry.managed { return false }
            case .duplicates:
                if !entry.isDuplicate { return false }
            case .all:
                break
            }
            if q.isEmpty { return true }
            return entry.name.lowercased().contains(q)
                || (entry.account_id?.lowercased().contains(q) ?? false)
                || (entry.role_name?.lowercased().contains(q) ?? false)
                || (entry.duplicate_of?.lowercased().contains(q) ?? false)
        }
    }

    var duplicateCount: Int {
        allEntries.filter { !$0.managed && !$0.is_default && $0.duplicate_of != nil }.count
    }

    var unmanagedCount: Int {
        allEntries.filter { !$0.managed && !$0.is_default }.count
    }

    var hasStructuralCleanupWork: Bool {
        let hasDupSections = allEntries.contains(where: \.duplicate_section)
        let hasOrphanSessions = !(report?.orphaned_sso_sessions.isEmpty ?? true)
        return deduplicateAndPrune && (hasDupSections || hasOrphanSessions)
    }

    var canRunCleanup: Bool {
        !isLoading && !isCleaning && (!selectedNames.isEmpty || hasStructuralCleanupWork)
    }

    func selectDuplicates() {
        selectedNames = Set(
            allEntries
                .filter { !$0.managed && !$0.is_default && $0.duplicate_of != nil }
                .map(\.name)
        )
    }

    func selectUnmanaged() {
        selectedNames = Set(
            allEntries
                .filter { !$0.managed && !$0.is_default }
                .map(\.name)
        )
    }
}

struct CleanupProfilesView: View {
    @ObservedObject private var backend = KeyfobBackend.shared
    @ObservedObject var vm: CleanupProfilesViewModel

    let onConfirmCleanup: ([String], Bool, @escaping () -> Void) -> Void
    let onDismiss: () -> Void

    init(
        vm: CleanupProfilesViewModel,
        onConfirmCleanup: @escaping ([String], Bool, @escaping () -> Void) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.vm = vm
        self.onConfirmCleanup = onConfirmCleanup
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            toolbar
            Divider()

            if let err = vm.errorMessage {
                statusBanner(icon: "exclamationmark.triangle.fill", color: .red, text: err) {
                    vm.errorMessage = nil
                }
                Divider()
            } else if let ok = vm.successMessage {
                statusBanner(icon: "checkmark.circle.fill", color: .green, text: ok) {
                    vm.successMessage = nil
                }
                Divider()
            }

            if let orphans = vm.report?.orphaned_sso_sessions, !orphans.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 11.5))
                    Text("Orphaned [sso-session] block(s) in ~/.aws/config: \(orphans.joined(separator: ", "))")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            tableHeader
            Divider()

            if vm.isLoading && vm.report == nil {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                    Text("Scanning ~/.aws/config and ~/.aws/credentials…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 26))
                        .foregroundColor(.green)
                    Text(emptyMessage)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(vm.filteredEntries) { entry in
                            entryRow(entry)
                            Divider().padding(.leading, 14)
                        }
                    }
                }
            }

            Divider()
            footerBar
        }
        .frame(minWidth: 800, minHeight: 460)
        .onAppear {
            if vm.report == nil {
                reloadAudit()
            }
        }
    }

    private var emptyMessage: String {
        if !vm.searchText.isEmpty {
            return "No AWS profiles match \"\(vm.searchText)\"."
        }
        switch vm.filter {
        case .unmanaged: return "No unmanaged profiles found in ~/.aws/config or ~/.aws/credentials."
        case .duplicates: return "No duplicate profiles or repeated sections detected."
        case .all: return "No profiles found in ~/.aws/config or ~/.aws/credentials."
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Clean Up AWS CLI Files")
                    .font(.system(size: 14, weight: .semibold))
                Text("Remove stale, unmanaged, or duplicate profiles across ~/.aws/config and ~/.aws/credentials. Backups are saved automatically to ~/.keyfob/backups/.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button {
                reloadAudit()
            } label: {
                Label("Rescan", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.isLoading || vm.isCleaning)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                    .font(.system(size: 11.5))
                TextField("Filter profile, account, or role…", text: $vm.searchText)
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
            .frame(minWidth: 185, maxWidth: 240)

            Picker("Filter", selection: $vm.filter) {
                ForEach(CleanupFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 265)

            Spacer()

            Button("Duplicates (\(vm.duplicateCount))") {
                vm.selectDuplicates()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.duplicateCount == 0 || vm.isCleaning)
            .help("Select unmanaged profiles that duplicate a managed account + role")

            Button("All Unmanaged (\(vm.unmanagedCount))") {
                vm.selectUnmanaged()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.unmanagedCount == 0 || vm.isCleaning)
            .help("Select all unmanaged profiles (keeps [default] unselected)")

            Button("None") {
                vm.selectedNames.removeAll()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.selectedNames.isEmpty || vm.isCleaning)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func statusBanner(icon: String, color: Color, text: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundColor(color)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundColor(color == .red ? .red : .primary)
                .lineLimit(2)
            Spacer()
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(color.opacity(0.10))
    }

    private var tableHeader: some View {
        HStack(spacing: 10) {
            Text("").frame(width: 24)
            Text("Profile").frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
            Text("AWS Files").frame(width: 135, alignment: .leading)
            Text("Details").frame(width: 225, alignment: .leading)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    private func entryRow(_ entry: AWSFileProfileEntry) -> some View {
        let isSelected = vm.selectedNames.contains(entry.name)
        let toggleBinding = Binding<Bool>(
            get: { vm.selectedNames.contains(entry.name) },
            set: { checked in
                if checked {
                    vm.selectedNames.insert(entry.name)
                } else {
                    vm.selectedNames.remove(entry.name)
                }
            }
        )

        return HStack(spacing: 10) {
            Toggle("", isOn: toggleBinding)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(vm.isCleaning)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(entry.name)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(entry.name)

                    if entry.is_default {
                        badge("AWS [default]", color: .yellow)
                    } else if entry.managed {
                        badge("Managed", color: .green)
                    } else {
                        badge("Unmanaged", color: .secondary)
                    }

                    if let dupOf = entry.duplicate_of {
                        badge("Duplicate of \(dupOf)", color: .orange)
                    }
                    if entry.duplicate_section {
                        badge("Repeated Section", color: .red)
                    }
                }
                if let session = entry.sso_session, !session.isEmpty {
                    Text("sso-session: \(session)")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                }
            }
            .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)

            Text(entry.filesSummary)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .frame(width: 135, alignment: .leading)

            Text(detailString(for: entry))
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 225, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(isSelected ? Color.red.opacity(0.06) : Color.clear)
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundColor(color == .secondary ? .secondary : color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.15)))
            .lineLimit(1)
    }

    private func detailString(for entry: AWSFileProfileEntry) -> String {
        if let src = entry.managed_default_source {
            return "mirrors \(src)"
        }
        if let acct = entry.account_id, let role = entry.role_name {
            return "\(acct) · \(role)"
        }
        if let acct = entry.account_id {
            return acct
        }
        if entry.has_static_keys {
            return "Static access keys"
        }
        return "Config settings only"
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Toggle("Deduplicate repeated sections & prune orphaned [sso-session] blocks", isOn: $vm.deduplicateAndPrune)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .disabled(vm.isCleaning)

            Spacer()

            if vm.isCleaning {
                ProgressView().controlSize(.small)
            }

            Button("Close") {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(vm.isCleaning)

            let count = vm.selectedNames.count
            let actionTitle = count > 0
                ? "Remove \(count) Profile\(count == 1 ? "" : "s")…"
                : "Clean Up Sections…"
            Button(actionTitle, role: .destructive) {
                let names = Array(vm.selectedNames).sorted()
                onConfirmCleanup(names, vm.deduplicateAndPrune) {
                    executeCleanup(names: names)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!vm.canRunCleanup || backend.isRunningOperation)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func reloadAudit() {
        vm.isLoading = true
        vm.errorMessage = nil
        backend.inspectAWSProfiles { report, err in
            DispatchQueue.main.async {
                vm.isLoading = false
                if let report = report {
                    vm.report = report
                    let existing = Set(report.profiles.map(\.name))
                    vm.selectedNames = vm.selectedNames.intersection(existing)
                } else {
                    vm.errorMessage = err ?? "Could not scan AWS CLI files."
                }
            }
        }
    }

    private func executeCleanup(names: [String]) {
        vm.isCleaning = true
        vm.errorMessage = nil
        vm.successMessage = nil

        backend.cleanupAWSProfiles(
            removeNames: names,
            deduplicate: vm.deduplicateAndPrune,
            pruneSSOSessions: vm.deduplicateAndPrune
        ) { result, err in
            DispatchQueue.main.async {
                vm.isCleaning = false
                if let result = result {
                    vm.selectedNames.removeAll()
                    let removedTotal = Set(result.removed_from_config + result.removed_from_credentials).count
                    let pruned = result.pruned_sso_sessions.count
                    var parts: [String] = []
                    if removedTotal > 0 { parts.append("removed \(removedTotal) profile(s)") }
                    if pruned > 0 { parts.append("pruned \(pruned) orphaned sso-session(s)") }
                    if !result.deduplicated_config.isEmpty || !result.deduplicated_credentials.isEmpty {
                        parts.append("deduplicated repeated sections")
                    }
                    vm.successMessage = parts.isEmpty
                        ? "AWS CLI files are already clean."
                        : "Done: \(parts.joined(separator: ", ")). Backups saved in ~/.keyfob/backups/."
                    reloadAudit()
                } else {
                    vm.errorMessage = err ?? "Cleanup failed. See Logs for details."
                }
            }
        }
    }
}

public class CleanupProfilesWindowController: NSWindowController {
    public static let shared = CleanupProfilesWindowController()
    private var currentVM: CleanupProfilesViewModel?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Clean Up AWS CLI Files"
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func showCleanupWindow() {
        let vm = CleanupProfilesViewModel()
        currentVM = vm
        let hosting = NSHostingController(rootView: CleanupProfilesView(
            vm: vm,
            onConfirmCleanup: { [weak self] names, prune, onProceed in
                self?.confirmCleanup(names: names, prune: prune, onProceed: onProceed)
            },
            onDismiss: { [weak self] in self?.window?.close() }
        ))
        window?.contentViewController = hosting
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func confirmCleanup(names: [String], prune: Bool, onProceed: @escaping () -> Void) {
        guard let window = self.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if names.isEmpty {
            alert.messageText = "Clean up AWS CLI files?"
            alert.informativeText = "This will deduplicate repeated sections and remove orphaned [sso-session] blocks in ~/.aws/config and ~/.aws/credentials. Timestamped backups are saved to ~/.keyfob/backups/."
        } else {
            alert.messageText = "Remove \(names.count) profile\(names.count == 1 ? "" : "s") from AWS CLI files?"
            let preview = names.prefix(8).joined(separator: ", ") + (names.count > 8 ? ", …" : "")
            var msg = "Removes \(preview) from ~/.aws/config and ~/.aws/credentials (and accounts.yaml if managed)."
            if names.contains("default") {
                msg += "\n\nNote: This includes the AWS [default] profile."
            }
            if prune {
                msg += "\n\nOrphaned [sso-session] blocks and repeated sections will also be cleaned up."
            }
            msg += "\n\nBackups are saved automatically to ~/.keyfob/backups/."
            alert.informativeText = msg
        }
        alert.addButton(withTitle: "Clean Up")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                onProceed()
            }
        }
    }
}
