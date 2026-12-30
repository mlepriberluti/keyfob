import Foundation
import SwiftUI
import AppKit
import Combine

public final class PopoverViewModel: ObservableObject {
    @Published public var showDisabledProfiles: Bool = false
    @Published public var selectedTenant: String? = nil
    @Published public var searchText: String = ""
    @Published public var copiedProfileName: String? = nil
    @Published public var copiedStartURL: Bool = false

    public init() {}
}

public struct PopoverActions {
    public let onClose: () -> Void
    public let onOpenSetupWizard: () -> Void
    public let onOpenProfiles: () -> Void
    public let onOpenAddProfile: () -> Void
    public let onOpenPreferences: () -> Void
    public let onOpenLogs: () -> Void
    public let onOpenDoctor: () -> Void
    public let onChooseCLI: () -> Void
    public let onStopLockHolder: (LockHolder) -> Void
    public let onQuit: () -> Void
}

public struct PopoverView: View {
    @ObservedObject private var backend = KeyfobBackend.shared
    @ObservedObject private var config = ConfigManager.shared
    @ObservedObject private var vm: PopoverViewModel

    let actions: PopoverActions

    public init(vm: PopoverViewModel, actions: PopoverActions) {
        self.vm = vm
        self.actions = actions
    }

    private var status: StatusData { backend.currentStatus }
    private var isRunning: Bool { backend.isRunningOperation }

    private var needsSignIn: Bool {
        status.errorReason == nil
            && !status.configMissing
            && (status.needsBrowserLogin || backend.signInRequired)
    }

    /// Up to this many profiles render without a scrollbar (fits even 13" MacBooks cleanly).
    /// Above this count, an inline search field and bounded ScrollView take over.
    public static let inlineScrollThreshold = 10

    private var baseDisplayedProfiles: [ProfileInfo] {
        var list = vm.showDisabledProfiles ? status.profiles : status.profiles.filter { $0.enabled }
        if status.isMultiTenant, let t = vm.selectedTenant,
           status.tenants.contains(where: { $0.name == t }) {
            list = list.filter { $0.tenant == t }
        }
        return list
    }

    private var showInlineSearch: Bool {
        status.profiles.count > Self.inlineScrollThreshold
    }

    private var displayedProfiles: [ProfileInfo] {
        let base = baseDisplayedProfiles
        let q = vm.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard showInlineSearch, !q.isEmpty else { return base }
        return base.filter { p in
            p.name.lowercased().contains(q)
                || p.accountId.lowercased().contains(q)
                || p.roleName.lowercased().contains(q)
        }
    }

    private var effectiveQuickProfile: String? {
        config.effectiveQuickRenewProfile(from: status.profiles)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if status.configMissing {
                welcomeSetupCard
            } else if status.isMultiTenant {
                multiTenantHeaderCard
            } else {
                headerCard
            }

            if let op = backend.activeOperation {
                activeOperationBanner(op)
            }

            if let since = backend.lockContendedSince, !isRunning {
                lockContentionBanner(since: since)
            }

            if !status.configMissing {
                if let reason = status.errorReason {
                    errorBanner(reason: reason)
                } else if needsSignIn && !status.isMultiTenant {
                    signInBanner
                }

                primaryActionsRow

                if status.errorReason == nil {
                    profilesSection
                }
            }

            Divider()

            footerBar
        }
        .padding(12)
        .frame(width: 416)
    }

    // MARK: - First-Run Welcome Card

    private var welcomeSetupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 34, height: 34)
                    Image(systemName: "key.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Keyfob")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("No accounts.yaml found yet.")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
            }

            Text("Sign in with your AWS IAM Identity Center start URL to automatically discover your accounts and roles.")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                actions.onClose()
                actions.onOpenSetupWizard()
            } label: {
                Label("Set Up & Discover Accounts…", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(isRunning)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.75)
        )
    }

    private var multiTenantHeaderCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(headerStatusColor.opacity(0.16))
                        .frame(width: 28, height: 28)
                    Image(systemName: headerSymbol)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(headerStatusColor)
                }
                Text("AWS SSO Sessions")
                    .font(.system(size: 13, weight: .semibold))
                Text("(\(status.tenants.count) tenants)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                autoRenewChip
            }

            VStack(spacing: 4) {
                ForEach(status.tenants) { tenant in
                    HStack(spacing: 7) {
                        Circle()
                            .fill(profileColor(tenant.status))
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 0.5) {
                            Text(tenant.name)
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                            Text("\(shortenedURL(tenant.startUrl)) · \(tenant.region)")
                                .font(.system(size: 9.5))
                                .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        if tenant.needsBrowserLogin {
                            Button("Sign In") {
                                backend.triggerSSOBrowserLogin(tenant: tenant.name)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(isRunning)
                        } else {
                            Text(tenant.remainingStr)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(.secondary)
                            if tenant.refreshable {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 9))
                                    .foregroundColor(.green)
                                    .help("Silent refresh token available")
                            }
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .windowBackgroundColor).opacity(0.45)))
                }
            }

            if status.isKnown {
                HStack(spacing: 6) {
                    Text("Checked \(formattedTime(status.lastCheckedAt))")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                    if let def = status.defaultProfile {
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 8.5))
                                .foregroundColor(.yellow)
                            Text("default: \(def)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.75)
        )
    }

    // MARK: - Header Card

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(headerStatusColor.opacity(0.16))
                        .frame(width: 32, height: 32)
                    Image(systemName: headerSymbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(headerStatusColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("AWS SSO Session")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        statusPill
                    }
                    Text(status.ssoRemainingStr)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }

            if let expiry = status.ssoExpiresAt, status.errorReason == nil, expiry > Date() {
                ssoProgressBar(expiry: expiry)
            }

            HStack(spacing: 6) {
                if let urlStr = status.ssoStartUrl, !urlStr.isEmpty {
                    Button {
                        if let url = URL(string: urlStr) {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text(shortenedURL(urlStr))
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .help("Open \(urlStr) in browser")

                    Button {
                        copyToPasteboard(urlStr)
                        vm.copiedStartURL = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            vm.copiedStartURL = false
                        }
                    } label: {
                        Image(systemName: vm.copiedStartURL ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10))
                            .foregroundColor(vm.copiedStartURL ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy SSO Start URL")
                }

                Spacer()

                autoRenewChip
            }

            if status.isKnown {
                HStack(spacing: 6) {
                    Text("Checked \(formattedTime(status.lastCheckedAt))")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                    if let def = status.defaultProfile {
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 8.5))
                                .foregroundColor(.yellow)
                            Text("default: \(def)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Spacer()
                    if let retryAt = backend.nextAutoRenewRetryAt, retryAt > Date() {
                        Text("Next retry \(formattedTime(retryAt))")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.75)
        )
    }

    private var headerSymbol: String {
        if isRunning { return "arrow.triangle.2.circlepath" }
        if status.errorReason != nil { return "exclamationmark.triangle.fill" }
        if backend.lockContendedSince != nil { return "lock.fill" }
        if needsSignIn { return "key.slash.fill" }
        switch status.overallStatus {
        case .active, .warning, .unknownExpiry: return "key.fill"
        case .expired, .missing: return "key.slash.fill"
        case .disabled: return "key"
        }
    }

    private var headerStatusColor: Color {
        if isRunning { return .accentColor }
        if status.errorReason != nil { return .red }
        if backend.lockContendedSince != nil { return .orange }
        if needsSignIn { return .red }
        switch status.overallStatus {
        case .active: return .green
        case .warning, .unknownExpiry: return .orange
        case .expired, .missing: return .red
        case .disabled: return .secondary
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        let (label, color): (String, Color) = {
            if status.errorReason != nil { return ("Unavailable", .red) }
            if needsSignIn { return ("Sign-In Needed", .red) }
            if status.ssoRefreshable && (status.ssoStatus == .active || status.ssoStatus == .warning) {
                return ("Refreshable", .green)
            }
            if !status.isKnown { return ("Checking", .secondary) }
            switch status.ssoStatus {
            case .active: return ("Active", .green)
            case .warning: return ("Expiring", .orange)
            case .expired: return ("Expired", .red)
            case .missing: return ("No Session", .red)
            case .disabled: return ("Disabled", .secondary)
            case .unknownExpiry: return ("Unknown", .orange)
            }
        }()

        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private var autoRenewChip: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(config.autoRenewEnabled ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(config.autoRenewEnabled ? "Auto-Renew" : "Manual")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
        }
        .help(config.autoRenewEnabled
              ? "Automatic background renewal is enabled (threshold: \(config.autoRenewThresholdMinutes)m)"
              : "Automatic background renewal is off — enable in Settings")
    }

    private func ssoProgressBar(expiry: Date) -> some View {
        let remaining = max(0, expiry.timeIntervalSinceNow)
        let fraction = min(1.0, remaining / (8.0 * 3600.0))
        let barColor: Color = status.ssoStatus == .warning ? .orange : .green

        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(barColor)
                    .frame(width: max(4, geo.size.width * fraction))
            }
        }
        .frame(height: 4)
    }

    // MARK: - Banners

    private func activeOperationBanner(_ op: ActiveOperation) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(op.statusDescription)
                .font(.system(size: 12))
                .lineLimit(2)
            Spacer()
            Button("Cancel") {
                backend.cancelCurrentOperation()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(op.cancelTitle)
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.35), lineWidth: 0.75))
    }

    private func lockContentionBanner(since: Date) -> some View {
        let minutes = max(1, Int(Date().timeIntervalSince(since)) / 60)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill").foregroundColor(.orange)
                Text("Renewals blocked (~\(minutes)m)")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            Text("Another keyfob run holds \(LockInspector.lockPath).")
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            if backend.lockHolders.isEmpty {
                Text("Holder could not be identified — check Logs.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            } else {
                ForEach(backend.lockHolders, id: \.pid) { holder in
                    HStack(spacing: 6) {
                        Text("PID \(holder.pid) — \(holder.displayName)")
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(holder.command)
                        Spacer()
                        Button("Stop") {
                            actions.onStopLockHolder(holder)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(!holder.ownedByUs)
                        .help(holder.ownedByUs ? "Stop PID \(holder.pid)" : "Owned by another user")
                    }
                }
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.4), lineWidth: 0.75))
    }

    private var signInBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "person.badge.key.fill").foregroundColor(.red)
                Text("AWS SSO sign-in required")
                    .font(.system(size: 12, weight: .semibold))
            }
            Text("Credentials cannot renew until you complete a browser sign-in.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Button {
                backend.triggerSSOBrowserLogin()
            } label: {
                Label("Sign In to AWS SSO", systemImage: "safari")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(isRunning)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.35), lineWidth: 0.75))
    }

    private func errorBanner(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                Text("Status unavailable")
                    .font(.system(size: 12, weight: .semibold))
            }
            Text(reason)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                if config.needsCLIPath {
                    Button("Locate CLI…") {
                        actions.onClose()
                        actions.onChooseCLI()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                Button("Run Doctor") {
                    actions.onClose()
                    actions.onOpenDoctor()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Open Logs") {
                    actions.onClose()
                    actions.onOpenLogs()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.35), lineWidth: 0.75))
    }

    // MARK: - Primary Actions

    private var primaryActionsRow: some View {
        HStack(spacing: 6) {
            Button {
                backend.renewAll()
            } label: {
                Label("Renew All", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(isRunning || !status.hasAnyValidOrRefreshableTenant || status.profiles.isEmpty)
            .keyboardShortcut("r", modifiers: .command)

            if let quick = effectiveQuickProfile {
                Button {
                    backend.quickRenew()
                } label: {
                    Label(quick, systemImage: "bolt.fill")
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(isRunning || !status.hasAnyValidOrRefreshableTenant)
                .help("Quick renew profile '\(quick)'")
                .keyboardShortcut("k", modifiers: .command)
            }

            Button {
                backend.refreshStatus()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(isRunning)
            .help("Refresh status now")
        }
    }

    // MARK: - Inline Profiles List

    private var profilesSection: some View {
        let enabledCount = status.profiles.filter { $0.enabled }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Profiles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.secondary)
                Text("(\(enabledCount)/\(status.profiles.count) enabled)")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                Spacer()

                if status.profiles.count > enabledCount {
                    Button(vm.showDisabledProfiles ? "Enabled" : "All") {
                        vm.showDisabledProfiles.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help(vm.showDisabledProfiles ? "Show enabled profiles only" : "Show disabled profiles too")
                }

                Button {
                    actions.onClose()
                    actions.onOpenAddProfile()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Add Profile (from cached SSO accounts or manual)")

                Button("Manage…") {
                    actions.onClose()
                    actions.onOpenProfiles()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if status.isMultiTenant {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        tenantFilterChip(label: "All", tenant: nil)
                        ForEach(status.tenants) { tenant in
                            tenantFilterChip(label: tenant.name, tenant: tenant.name)
                        }
                    }
                }
            }

            if showInlineSearch {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                        .font(.system(size: 11))
                    TextField("Filter \(baseDisplayedProfiles.count) profiles…", text: $vm.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                    if !vm.searchText.isEmpty {
                        Text("\(displayedProfiles.count)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                        Button { vm.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                                .font(.system(size: 10.5))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor), lineWidth: 0.75))
            }

            if status.profiles.isEmpty {
                VStack(spacing: 6) {
                    Text(status.isKnown ? "No profiles configured yet." : "Loading profiles...")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    if status.isKnown {
                        Button("Discover AWS Accounts…") {
                            actions.onClose()
                            actions.onOpenSetupWizard()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            } else if baseDisplayedProfiles.isEmpty {
                Text("All \(status.profiles.count) profiles are disabled.")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else if displayedProfiles.isEmpty {
                Text("No profiles match \"\(vm.searchText)\".")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else if !showInlineSearch {
                // Render without a scrollbar for typical profile lists (up to 10).
                VStack(spacing: 3) {
                    ForEach(displayedProfiles) { profile in
                        profileRow(profile)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(displayedProfiles) { profile in
                            profileRow(profile)
                        }
                    }
                }
                .frame(height: min(380, max(52, CGFloat(displayedProfiles.count) * 48)))
            }
        }
    }

    private func profileRow(_ profile: ProfileInfo) -> some View {
        let isQuick = (profile.name == effectiveQuickProfile)
        let isDefault = (profile.name == status.defaultProfile)
        let isCopied = (vm.copiedProfileName == profile.name)
        let isRenewingThis = (backend.activeOperation == .renewingProfile(profile.name))

        return HStack(spacing: 7) {
            Circle()
                .fill(profileColor(profile.status))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(profile.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(profile.enabled ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if isDefault {
                        Text("DEFAULT")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(.yellow)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.yellow.opacity(0.18)))
                            .help("Active AWS [default] credentials profile")
                    }
                    if isQuick {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9))
                            .foregroundColor(.orange)
                            .help("Quick Renew profile")
                    }
                }
                HStack(spacing: 4) {
                    if status.isMultiTenant && vm.selectedTenant == nil {
                        Text(profile.tenant)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.secondary.opacity(0.16)))
                    }
                    Text("\(profile.accountId) · \(profile.roleName)")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 4)

            Text(profile.enabled ? profile.expirationStr : "Disabled")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(profileExpiryColor(profile))
                .lineLimit(1)

            Button {
                if isDefault {
                    backend.clearDefaultProfile()
                } else {
                    backend.setDefaultProfile(profile.name)
                }
            } label: {
                Image(systemName: isDefault ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundColor(isDefault ? .yellow : .secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(isRunning)
            .help(isDefault
                  ? "Unset '\(profile.name)' as AWS [default] profile"
                  : "Use '\(profile.name)' as AWS [default] profile")

            Button {
                copyToPasteboard("export AWS_PROFILE=\(profile.name)")
                vm.copiedProfileName = profile.name
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if vm.copiedProfileName == profile.name {
                        vm.copiedProfileName = nil
                    }
                }
            } label: {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundColor(isCopied ? .green : .secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("Copy: export AWS_PROFILE=\(profile.name)")

            if isRenewingThis {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 20, height: 20)
            } else {
                Button {
                    backend.renewProfile(profile.name)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(isRunning || !profile.enabled || status.tenantsNeedingLogin.contains(where: { $0.name == profile.tenant }))
                .help("Renew '\(profile.name)'")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isDefault
                        ? Color.yellow.opacity(0.08)
                        : Color(nsColor: .controlBackgroundColor).opacity(0.45)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isDefault ? Color.yellow.opacity(0.32) : Color.clear, lineWidth: 0.75)
        )
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 12) {
            Button {
                actions.onClose()
                actions.onOpenDoctor()
            } label: {
                Label("Doctor", systemImage: "stethoscope")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Run environment diagnostics")

            Button {
                actions.onClose()
                actions.onOpenLogs()
            } label: {
                Label("Logs", systemImage: "doc.text")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Open execution logs (⌘L)")

            Button {
                actions.onClose()
                actions.onOpenPreferences()
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Open Settings (⌘,)")

            Spacer()

            Button {
                actions.onQuit()
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Quit Keyfob (⌘Q)")
        }
    }

    private func tenantFilterChip(label: String, tenant: String?) -> some View {
        let active = (vm.selectedTenant == tenant)
        return Button {
            vm.selectedTenant = tenant
        } label: {
            Text(label)
                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                .foregroundColor(active ? .white : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(
                        active ? Color.accentColor : Color(nsColor: .controlBackgroundColor).opacity(0.65)
                    )
                )
        }
        .buttonStyle(.plain)
    }

    private func profileColor(_ health: HealthStatus) -> Color {
        switch health {
        case .active: return .green
        case .warning, .unknownExpiry: return .orange
        case .expired, .missing: return .red
        case .disabled: return .secondary.opacity(0.45)
        }
    }

    private func profileExpiryColor(_ profile: ProfileInfo) -> Color {
        guard profile.enabled else { return .secondary }
        switch profile.status {
        case .active: return .secondary
        case .warning, .unknownExpiry: return .orange
        case .expired, .missing: return .red
        case .disabled: return .secondary
        }
    }

    private func shortenedURL(_ url: String) -> String {
        url.replacingOccurrences(of: "https://", with: "")
           .replacingOccurrences(of: "http://", with: "")
    }

    private func formattedTime(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.timeStyle = .short
        fmt.dateStyle = .none
        return fmt.string(from: date)
    }

    private func copyToPasteboard(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }
}
