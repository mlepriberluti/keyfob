import Foundation
import AppKit
import Combine
import Network

public class KeyfobBackend: ObservableObject {
    public static let shared = KeyfobBackend()

    @Published public private(set) var currentStatus = StatusData()
    @Published public private(set) var signInRequired: Bool = false
    @Published public private(set) var activeOperation: ActiveOperation? = nil
    public var isRunningOperation: Bool { activeOperation != nil }

    private static let ssoRenewLeadSeconds: TimeInterval = 1800
    private static let ssoRenewCooldownSeconds: TimeInterval = 600
    private static let lockHeldEscalationCount = 2

    @Published public private(set) var lockContendedSince: Date? = nil
    @Published public private(set) var lockHolders: [LockHolder] = []
    @Published public private(set) var consecutiveFailures: Int = 0
    @Published public private(set) var nextAutoRenewRetryAt: Date? = nil

    @Published public private(set) var lastDoctorReport: DoctorReport? = nil
    @Published public private(set) var lastDoctorError: String? = nil
    @Published public private(set) var lastDoctorRunAt: Date? = nil
    @Published public private(set) var lastDiscoveryReport: DiscoveryReport? = nil
    @Published public private(set) var lastDiscoveryReportsByKey: [String: DiscoveryReport] = [:]

    public func cachedDiscoveryReport(startUrl: String, region: String) -> DiscoveryReport? {
        let key = "\(startUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")))|\(region)"
        return lastDiscoveryReportsByKey[key]
    }

    private var lockContentionGeneration: Int = 0
    private var pollTimer: Timer?
    private var isRefreshingStatus: Bool = false
    private var lastAutoRenewAttempt: Date? = nil
    private var consecutiveLockHeld: Int = 0
    private var lastSSONotificationTime: Date? = nil
    private var lastSSODrivenRenew: Date? = nil

    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "io.github.mlepriberluti.keyfob.network")
    private var wasNetworkUnavailable: Bool = false
    private var pendingLifecyclePoll: DispatchWorkItem?

    private init() {
        NotificationManager.shared.onNotificationAction = { [weak self] in
            self?.triggerSSOBrowserLogin()
        }
    }

    public func start() {
        pollCheck()

        let timer = Timer(timeInterval: 60.0, repeats: true) { [weak self] _ in
            self?.pollCheck()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        startLifecycleObservers()
    }

    public func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        stopLifecycleObservers()
    }

    /// Inject deterministic in-memory state for headless UI layout tests and visual snapshots.
    public func applySyntheticStateForTesting(
        status: StatusData,
        discoveryReport: DiscoveryReport? = nil,
        activeOperation: ActiveOperation? = nil,
        signInRequired: Bool = false,
        lockContendedSince: Date? = nil,
        lockHolders: [LockHolder] = []
    ) {
        self.currentStatus = status
        self.lastDiscoveryReport = discoveryReport
        self.activeOperation = activeOperation
        self.signInRequired = signInRequired
        self.lockContendedSince = lockContendedSince
        self.lockHolders = lockHolders
    }

    // MARK: - Wake & Network Lifecycle

    private func startLifecycleObservers() {
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleSystemWakeOrReconnect(reason: "System woke from sleep")
            }
        }

        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self = self else { return }
                let isSatisfied = (path.status == .satisfied)
                if !isSatisfied {
                    self.wasNetworkUnavailable = true
                } else if self.wasNetworkUnavailable {
                    self.wasNetworkUnavailable = false
                    DispatchQueue.main.async {
                        self.handleSystemWakeOrReconnect(reason: "Network connection restored")
                    }
                }
            }
            monitor.start(queue: pathMonitorQueue)
            pathMonitor = monitor
        }
    }

    private func stopLifecycleObservers() {
        pendingLifecyclePoll?.cancel()
        pendingLifecyclePoll = nil
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleSystemWakeOrReconnect(reason: String) {
        ProcessRunner.shared.appendLog("[Lifecycle] \(reason); refreshing status.")
        resetBackoff()
        pendingLifecyclePoll?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pollCheck()
        }
        pendingLifecyclePoll = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private func resetBackoff() {
        consecutiveFailures = 0
        lastAutoRenewAttempt = nil
        nextAutoRenewRetryAt = nil
    }

    // MARK: - Polling & Status

    public func pollCheck() {
        refreshStatus { [weak self] _ in
            self?.checkAutoRenewIfNeeded()
        }
    }

    public func refreshStatus(completion: ((StatusData) -> Void)? = nil) {
        guard !isRunningOperation, !isRefreshingStatus else { return }
        isRefreshingStatus = true

        ProcessRunner.shared.runKeyfob(
            args: ["--non-interactive", "status", "--json"],
            operationLabel: "status"
        ) { [weak self] code, output, errorOutput in
            guard let self = self else { return }
            self.isRefreshingStatus = false

            let exit = KeyfobExit.from(code)
            var newStatus: StatusData

            if exit?.isSuccess == true, let data = output.data(using: .utf8),
               let parsed = AWSParser.shared.parsePythonStatusJSON(data) {
                newStatus = parsed
            } else {
                let isMissingConfig = (exit == .filesystemError && !ConfigManager.shared.configFileExists)
                let reason = exit?.describedForLog ?? "unrecognised exit code \(code)"
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                newStatus = StatusData.unavailable(
                    reason: detail.isEmpty ? reason : "\(reason): \(detail)",
                    configMissing: isMissingConfig
                )
                ProcessRunner.shared.appendLog(
                    "[Status] Refresh failed — \(newStatus.errorReason ?? reason)",
                    isError: !isMissingConfig
                )
            }

            self.currentStatus = newStatus

            if !newStatus.needsBrowserLogin {
                self.signInRequired = false
                NotificationManager.shared.resetSignInEscalation()
            }

            completion?(newStatus)
        }
    }

    private func ssoRenewCooldownElapsed(_ now: Date) -> Bool {
        guard let last = lastSSODrivenRenew else { return true }
        return now.timeIntervalSince(last) >= Self.ssoRenewCooldownSeconds
    }

    private func checkAutoRenewIfNeeded() {
        guard ConfigManager.shared.autoRenewEnabled, !isRunningOperation else { return }
        guard currentStatus.errorReason == nil, currentStatus.isKnown, !currentStatus.configMissing else { return }

        let now = Date()

        if consecutiveFailures > 0, let last = lastAutoRenewAttempt {
            let backoffSeconds = min(300.0 * pow(2.0, Double(consecutiveFailures - 1)), 3600.0)
            let retryAt = last.addingTimeInterval(backoffSeconds)
            if now < retryAt {
                nextAutoRenewRetryAt = retryAt
                return
            }
            nextAutoRenewRetryAt = nil
        } else {
            lastAutoRenewAttempt = nil
            nextAutoRenewRetryAt = nil
        }

        var shouldRenew = false
        var reason = ""

        if !currentStatus.tenants.isEmpty {
            let blockedTenants = Set(currentStatus.tenantsNeedingLogin.map(\.name))
            if !blockedTenants.isEmpty {
                if ConfigManager.shared.notifyOnSSOExpiry {
                    if lastSSONotificationTime == nil || now.timeIntervalSince(lastSSONotificationTime!) > 14400 {
                        let names = blockedTenants.sorted().joined(separator: ", ")
                        let msg = currentStatus.isMultiTenant
                            ? "AWS SSO session expired for: \(names)."
                            : "AWS SSO session has expired."
                        NotificationManager.shared.notifySSOLoginRequired(reason: msg)
                        lastSSONotificationTime = now
                    }
                }
                if !currentStatus.hasAnyValidOrRefreshableTenant {
                    return
                }
            } else {
                lastSSONotificationTime = nil
            }

            for t in currentStatus.tenants where !shouldRenew {
                if (t.status == .expired || t.status == .missing),
                   t.refreshable,
                   !signInRequired,
                   ssoRenewCooldownElapsed(now) {
                    shouldRenew = true
                    reason = "SSO session (\(t.name)) expired but holds a refresh token; renewing silently."
                    lastSSODrivenRenew = now
                    break
                }
                if t.refreshable,
                   let exp = t.expiresAt,
                   exp.timeIntervalSince(now) < Self.ssoRenewLeadSeconds,
                   ssoRenewCooldownElapsed(now) {
                    shouldRenew = true
                    reason = "SSO session (\(t.name)) expires in "
                        + "\(AWSParser.shared.formatTimeRemaining(expiry: exp, now: now)); "
                        + "renewing while still valid."
                    lastSSODrivenRenew = now
                    break
                }
            }
        } else {
            if currentStatus.ssoStatus == .expired || currentStatus.ssoStatus == .missing {
                guard currentStatus.ssoRefreshable, !signInRequired else {
                    if ConfigManager.shared.notifyOnSSOExpiry {
                        if lastSSONotificationTime == nil || now.timeIntervalSince(lastSSONotificationTime!) > 14400 {
                            NotificationManager.shared.notifySSOLoginRequired(reason: "AWS SSO session has expired.")
                            lastSSONotificationTime = now
                        }
                    }
                    return
                }
                guard ssoRenewCooldownElapsed(now) else { return }
                shouldRenew = true
                reason = "SSO session expired but holds a refresh token; renewing silently."
                lastSSODrivenRenew = now
            }

            if currentStatus.ssoStatus == .active || currentStatus.ssoStatus == .warning {
                lastSSONotificationTime = nil
            }

            if !shouldRenew,
               currentStatus.ssoRefreshable,
               let ssoExpiry = currentStatus.ssoExpiresAt,
               ssoExpiry.timeIntervalSince(now) < Self.ssoRenewLeadSeconds,
               ssoRenewCooldownElapsed(now) {
                shouldRenew = true
                reason = "SSO session expires in "
                    + "\(AWSParser.shared.formatTimeRemaining(expiry: ssoExpiry, now: now)); "
                    + "renewing while it is still valid."
                lastSSODrivenRenew = now
            }
        }

        let blockedTenants = Set(currentStatus.tenantsNeedingLogin.map(\.name))
        let thresholdSecs = Double(ConfigManager.shared.autoRenewThresholdMinutes * 60)
        for p in currentStatus.profiles where p.enabled && !blockedTenants.contains(p.tenant) && !shouldRenew {
            if let expDate = p.expirationDate {
                if expDate.timeIntervalSince(now) < thresholdSecs {
                    shouldRenew = true
                    reason = "Profile '\(p.name)' credentials expire in \(AWSParser.shared.formatTimeRemaining(expiry: expDate, now: now))."
                    break
                }
            } else if p.status == .unknownExpiry {
                ProcessRunner.shared.appendLog(
                    "[Auto-Renew] Skipping '\(p.name)': expiry could not be parsed (\(p.expirationStr))."
                )
            } else {
                shouldRenew = true
                reason = "Profile '\(p.name)' has no credentials."
                break
            }
        }

        if shouldRenew {
            ProcessRunner.shared.appendLog("[Auto-Renew] Triggering automatic renewal. Reason: \(reason)")
            lastAutoRenewAttempt = now
            renewAll(isAuto: true)
        }
    }

    // MARK: - Actions

    private func handleFailure(_ exit: KeyfobExit?, code: Int32, context: String, isAuto: Bool) {
        if isAuto, exit?.isTransient != true, exit?.isCancelled != true {
            consecutiveFailures += 1
            let backoffSeconds = min(300.0 * pow(2.0, Double(consecutiveFailures - 1)), 3600.0)
            let anchor = lastAutoRenewAttempt ?? Date()
            nextAutoRenewRetryAt = anchor.addingTimeInterval(backoffSeconds)
        }

        if exit != .lockHeld {
            clearLockContention()
        }

        guard let exit = exit else {
            ProcessRunner.shared.appendLog("[\(context)] Unrecognised exit code \(code).", isError: true)
            return
        }

        switch exit {
        case .ssoLoginRequired:
            signInRequired = true
            if ConfigManager.shared.notifyOnSSOExpiry {
                NotificationManager.shared.notifySSOLoginRequired(reason: "AWS SSO sign-in is required.")
            }
        case .interrupted:
            ProcessRunner.shared.appendLog("[\(context)] Cancelled.")
        case .lockHeld:
            consecutiveLockHeld += 1
            if lockContendedSince == nil { lockContendedSince = Date() }
            ProcessRunner.shared.appendLog(
                "[\(context)] Another run holds the lock (\(consecutiveLockHeld) consecutive); will retry."
            )
            identifyLockHolders(context: context)
            if consecutiveLockHeld == Self.lockHeldEscalationCount {
                NotificationManager.shared.notifyRenewalFailure(
                    reason: "Blocked by another keyfob run for \(consecutiveLockHeld) attempts."
                )
            }
        case .partialSuccess:
            NotificationManager.shared.notifyRenewalFailure(
                reason: "Some profiles could not be renewed. See Logs for details."
            )
        default:
            NotificationManager.shared.notifyRenewalFailure(
                reason: "\(context) failed: \(exit.describedForLog)."
            )
        }
    }

    public func renewAll(isAuto: Bool = false) {
        guard !isRunningOperation else { return }
        activeOperation = .renewingAll

        let enabledCount = max(1, currentStatus.profiles.filter(\.enabled).count)
        let adaptiveTimeout = min(600.0, max(ProcessRunner.processTimeout, Double(enabledCount) * 2.0))

        ProcessRunner.shared.runKeyfob(
            args: ["--non-interactive", "renew"],
            operationLabel: "renew",
            timeout: adaptiveTimeout,
            cancellable: true
        ) { [weak self] code, _, _ in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.resetBackoff()
                self.signInRequired = false
                self.clearLockContention()
                self.refreshStatus { freshStatus in
                    if isAuto && ConfigManager.shared.notifyOnSuccess {
                        let renewed = freshStatus.profiles.filter { $0.enabled }.count
                        NotificationManager.shared.notifyRenewalSuccess(profileCount: renewed)
                    }
                }
            } else {
                self.handleFailure(exit, code: code, context: "Renew All", isAuto: isAuto)
                self.refreshStatus()
            }
        }
    }

    public func quickRenew() {
        guard let target = ConfigManager.shared.effectiveQuickRenewProfile(from: currentStatus.profiles) else {
            return
        }
        renewProfile(target)
    }

    public func renewProfile(_ profileName: String) {
        guard !isRunningOperation else { return }
        activeOperation = .renewingProfile(profileName)

        ProcessRunner.shared.runKeyfob(
            args: ["--non-interactive", "renew", "--profile", profileName],
            operationLabel: "renew \(profileName)",
            cancellable: true
        ) { [weak self] code, _, _ in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus()
            } else {
                self.handleFailure(exit, code: code, context: "Renew '\(profileName)'", isAuto: false)
                self.refreshStatus()
            }
        }
    }

    public func resetCredentials() {
        guard !isRunningOperation else { return }
        activeOperation = .resetting

        ProcessRunner.shared.runKeyfob(
            args: ["--non-interactive", "reset", "--yes"],
            operationLabel: "reset",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.resetBackoff()
                self.lastDiscoveryReport = nil
                self.lastDiscoveryReportsByKey.removeAll()
                ProcessRunner.shared.appendLog("Local credentials cleared.")
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                ProcessRunner.shared.appendLog(
                    "[Reset] Failed (\(exit?.describedForLog ?? "code \(code)")). \(detail)",
                    isError: true
                )
                NotificationManager.shared.notifyRenewalFailure(reason: "Reset failed. See Logs.")
            }
            self.refreshStatus()
        }
    }

    public func setProfilesEnabled(
        names: [String],
        enable: Bool,
        completion: ((Bool, String?) -> Void)? = nil
    ) {
        guard !names.isEmpty else {
            completion?(true, nil)
            return
        }
        guard !isRunningOperation else {
            completion?(false, "Another operation is in progress.")
            return
        }
        activeOperation = .updatingProfiles

        let cmd = enable ? "enable" : "disable"

        ProcessRunner.shared.runKeyfob(
            args: [cmd] + names,
            operationLabel: "\(cmd) profiles",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus { _ in completion?(true, nil) }
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                let msg = detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail
                ProcessRunner.shared.appendLog(
                    "[Toggle] Could not \(cmd) \(names.joined(separator: ", ")) (\(msg)).",
                    isError: true
                )
                self.refreshStatus { _ in completion?(false, msg) }
            }
        }
    }

    public func triggerSSOBrowserLogin(tenant: String? = nil) {
        guard !isRunningOperation else { return }
        if let tenant = tenant, !tenant.isEmpty {
            activeOperation = .signingInTenant(tenant)
            let loginTenantArgs = ["login", "--tenant", tenant]
            ProcessRunner.shared.runKeyfob(
                args: loginTenantArgs,
                operationLabel: "sign in (\(tenant))",
                timeout: ProcessRunner.interactiveTimeout,
                cancellable: true
            ) { [weak self] code, _, _ in
                guard let self = self else { return }
                self.activeOperation = nil

                if KeyfobExit.from(code)?.isSuccess == true {
                    self.resetBackoff()
                    self.signInRequired = false
                    self.clearLockContention()
                    self.renewTenant(tenant)
                } else {
                    self.handleFailure(KeyfobExit.from(code), code: code, context: "Sign in (\(tenant))", isAuto: false)
                    self.refreshStatus()
                }
            }
            return
        }

        activeOperation = .signingIn

        ProcessRunner.shared.runKeyfob(
            args: ["login"],
            operationLabel: "sign in",
            timeout: ProcessRunner.interactiveTimeout,
            cancellable: true
        ) { [weak self] code, _, _ in
            guard let self = self else { return }
            self.activeOperation = nil

            if KeyfobExit.from(code)?.isSuccess == true {
                self.resetBackoff()
                self.signInRequired = false
                self.clearLockContention()
                self.renewAll(isAuto: false)
            } else {
                self.handleFailure(KeyfobExit.from(code), code: code, context: "Sign in", isAuto: false)
                self.refreshStatus()
            }
        }
    }

    public func renewTenant(_ tenantName: String) {
        guard !isRunningOperation else { return }
        activeOperation = .renewingAll
        let enabledCount = max(1, currentStatus.profiles.filter { $0.enabled && $0.tenant == tenantName }.count)
        let adaptiveTimeout = min(600.0, max(ProcessRunner.processTimeout, Double(enabledCount) * 2.0))
        let renewTenantArgs = ["--non-interactive", "renew", "--tenant", tenantName]
        ProcessRunner.shared.runKeyfob(
            args: renewTenantArgs,
            operationLabel: "renew \(tenantName)",
            timeout: adaptiveTimeout,
            cancellable: true
        ) { [weak self] code, _, _ in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.resetBackoff()
                self.clearLockContention()
                self.refreshStatus()
            } else {
                self.handleFailure(exit, code: code, context: "Renew '\(tenantName)'", isAuto: false)
                self.refreshStatus()
            }
        }
    }

    public func addNewProfile(
        name: String,
        accountId: String,
        roleName: String,
        tenant: String? = nil,
        renewAfter: Bool = false,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard !isRunningOperation else {
            completion(false, "Another operation is in progress. Try again in a moment.")
            return
        }
        activeOperation = .addingProfile(name)

        var addArgs = ["add-profile", "--name", name, "--account-id", accountId, "--role", roleName]
        if let tenant = tenant, !tenant.isEmpty {
            addArgs.append(contentsOf: ["--tenant", tenant])
        }
        ProcessRunner.shared.runKeyfob(
            args: addArgs,
            operationLabel: "add-profile",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                if renewAfter {
                    self.renewProfile(name)
                } else {
                    self.refreshStatus()
                }
                completion(true, nil)
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    public func removeProfile(
        name: String,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard !isRunningOperation else {
            completion(false, "Another operation is in progress.")
            return
        }
        activeOperation = .removingProfile(name)

        ProcessRunner.shared.runKeyfob(
            args: ["remove-profile", name],
            operationLabel: "remove-profile",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus { _ in completion(true, nil) }
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    /// Set the profile copied into AWS `[default]` credentials.
    public func setDefaultProfile(
        _ profileName: String,
        completion: ((Bool, String?) -> Void)? = nil
    ) {
        guard !isRunningOperation else {
            completion?(false, "Another operation is in progress.")
            return
        }
        activeOperation = .settingDefault(profileName)

        ProcessRunner.shared.runKeyfob(
            args: ["set-default", profileName],
            operationLabel: "set-default",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus { _ in completion?(true, nil) }
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion?(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    /// Clear the configured AWS `[default]` profile selection.
    public func clearDefaultProfile(completion: ((Bool, String?) -> Void)? = nil) {
        guard !isRunningOperation else {
            completion?(false, "Another operation is in progress.")
            return
        }
        activeOperation = .settingDefault(nil)

        ProcessRunner.shared.runKeyfob(
            args: ["set-default", "--clear"],
            operationLabel: "set-default",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus { _ in completion?(true, nil) }
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion?(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    /// Append one or more profiles atomically without overwriting existing entries in accounts.yaml.
    public func addProfiles(
        _ items: [(name: String, accountId: String, roleName: String)],
        tenant: String? = nil,
        renewAfter: Bool = true,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard !items.isEmpty else {
            completion(true, nil)
            return
        }
        if items.count == 1 {
            let only = items[0]
            addNewProfile(
                name: only.name,
                accountId: only.accountId,
                roleName: only.roleName,
                tenant: tenant,
                renewAfter: renewAfter,
                completion: completion
            )
            return
        }
        guard !isRunningOperation else {
            completion(false, "Another operation is in progress. Try again in a moment.")
            return
        }

        let payload: [[String: Any]] = items.map { item in
            var obj: [String: Any] = [
                "profile": item.name,
                "account_id": item.accountId,
                "role_name": item.roleName,
                "enabled": true,
            ]
            if let tenant = tenant, !tenant.isEmpty {
                obj["tenant"] = tenant
            }
            return obj
        }
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyfob-add-\(UUID().uuidString).json")
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
            try jsonData.write(to: tmpURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
        } catch {
            completion(false, "Could not serialize profiles: \(error.localizedDescription)")
            return
        }

        activeOperation = .updatingProfiles
        let addedNames = items.map(\.name)
        let batchAddArgs = ["add-profile", "--profiles-json", tmpURL.path]

        ProcessRunner.shared.runKeyfob(
            args: batchAddArgs,
            operationLabel: "add-profile",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            try? FileManager.default.removeItem(at: tmpURL)
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                if renewAfter {
                    self.renewProfiles(addedNames)
                } else {
                    self.refreshStatus()
                }
                completion(true, nil)
            } else {
                self.refreshStatus()
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    public func renewProfiles(_ names: [String]) {
        guard !names.isEmpty, !isRunningOperation else { return }
        if names.count == 1 {
            renewProfile(names[0])
            return
        }
        activeOperation = .renewingAll
        let adaptiveTimeout = min(600.0, max(ProcessRunner.processTimeout, Double(names.count) * 2.0))
        let renewManyArgs = ["--non-interactive", "renew", "--profile"] + names
        ProcessRunner.shared.runKeyfob(
            args: renewManyArgs,
            operationLabel: "renew profiles",
            timeout: adaptiveTimeout,
            cancellable: true
        ) { [weak self] code, _, _ in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus()
            } else {
                self.handleFailure(exit, code: code, context: "Renew Profiles", isAuto: false)
                self.refreshStatus()
            }
        }
    }

    /// Sign in (if needed) and list all accessible AWS SSO accounts & roles.
    /// Uses the 24h local discovery cache unless `refresh` is true.
    public func discoverAccounts(
        startUrl: String,
        region: String,
        tenant: String? = nil,
        caBundle: String? = nil,
        noCABundle: Bool = false,
        refresh: Bool = false,
        completion: @escaping (DiscoveryReport?, String?) -> Void
    ) {
        guard !isRunningOperation else {
            completion(nil, "Another operation is currently in progress.")
            return
        }
        activeOperation = .discoveringAccounts

        var discoverArgs = ["discover", "--start-url", startUrl, "--region", region, "--json"]
        if let tenant = tenant, !tenant.isEmpty {
            discoverArgs.append(contentsOf: ["--tenant", tenant])
        }
        if refresh {
            discoverArgs.append("--refresh")
        }
        if noCABundle {
            discoverArgs.append("--no-ca-bundle")
        } else if let ca = caBundle?.trimmingCharacters(in: .whitespacesAndNewlines), !ca.isEmpty {
            discoverArgs.append(contentsOf: ["--ca-bundle", ca])
        }

        ProcessRunner.shared.runKeyfob(
            args: discoverArgs,
            operationLabel: "discover",
            timeout: ProcessRunner.interactiveTimeout,
            cancellable: true
        ) { [weak self] code, output, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true,
               let data = output.data(using: .utf8),
               let report = AWSParser.shared.parseDiscoveryJSON(data) {
                self.lastDiscoveryReport = report
                let cacheKey = "\(report.sso_start_url.trimmingCharacters(in: CharacterSet(charactersIn: "/")))|\(report.sso_region)"
                self.lastDiscoveryReportsByKey[cacheKey] = report
                completion(report, nil)
            } else {
                let reason = exit?.describedForLog ?? "exit code \(code)"
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(nil, detail.isEmpty ? reason : detail)
            }
        }
    }

    /// Add another SSO tenant (and optional discovered profiles) without overwriting existing tenants.
    public func addTenant(
        name: String,
        startUrl: String,
        region: String,
        caBundleMode: String = "inherit",
        caBundlePath: String? = nil,
        profiles: [[String: Any]] = [],
        renewAfter: Bool = true,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard !isRunningOperation else {
            completion(false, "Another operation is currently in progress.")
            return
        }

        var tmpURL: URL? = nil
        if !profiles.isEmpty {
            let url = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("keyfob-tenant-\(UUID().uuidString).json")
            do {
                let jsonData = try JSONSerialization.data(withJSONObject: profiles, options: [.prettyPrinted])
                try jsonData.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                tmpURL = url
            } catch {
                completion(false, "Could not serialize profiles: \(error.localizedDescription)")
                return
            }
        }

        activeOperation = .addingTenant(name)

        var addTenantArgs = [
            "add-tenant",
            "--name", name,
            "--start-url", startUrl,
            "--region", region,
        ]
        if caBundleMode == "none" {
            addTenantArgs.append("--disable-ca-bundle")
        } else if caBundleMode == "custom",
                  let ca = caBundlePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !ca.isEmpty {
            addTenantArgs.append(contentsOf: ["--ca-bundle-config", ca])
        }
        if let tmpPath = tmpURL?.path {
            addTenantArgs.append(contentsOf: ["--profiles-json", tmpPath])
        }

        ProcessRunner.shared.runKeyfob(
            args: addTenantArgs,
            operationLabel: "add-tenant",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            if let url = tmpURL { try? FileManager.default.removeItem(at: url) }
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                if renewAfter && !profiles.isEmpty {
                    self.renewTenant(name)
                } else {
                    self.refreshStatus()
                }
                completion(true, nil)
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    public func removeTenant(
        name: String,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard !isRunningOperation else {
            completion(false, "Another operation is currently in progress.")
            return
        }
        activeOperation = .removingTenant(name)
        let removeTenantArgs = ["remove-tenant", name]
        ProcessRunner.shared.runKeyfob(
            args: removeTenantArgs,
            operationLabel: "remove-tenant",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus { _ in completion(true, nil) }
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    /// Update global (`tenant == nil`) or per-tenant (`tenant != nil`) CA bundle settings in accounts.yaml.
    public func setCABundle(
        tenant: String? = nil,
        mode: String,
        path: String? = nil,
        completion: ((Bool, String?) -> Void)? = nil
    ) {
        guard !isRunningOperation else {
            completion?(false, "Another operation is currently in progress.")
            return
        }
        activeOperation = .updatingCABundle

        var setCAArgs = ["set-ca-bundle"]
        if let tenant = tenant, !tenant.isEmpty {
            setCAArgs.append(contentsOf: ["--tenant", tenant])
        }
        if mode == "inherit" {
            setCAArgs.append("--inherit")
        } else if mode == "none" {
            setCAArgs.append("--disable")
        } else if let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            setCAArgs.append(contentsOf: ["--path", path])
        }

        ProcessRunner.shared.runKeyfob(
            args: setCAArgs,
            operationLabel: "set-ca-bundle",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.refreshStatus { _ in completion?(true, nil) }
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion?(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    /// Persist a newly discovered or configured accounts.yaml via `keyfob init`.
    public func saveInitialConfig(
        startUrl: String,
        region: String,
        caBundle: String? = nil,
        profiles: [[String: Any]],
        renewAfter: Bool = true,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard !isRunningOperation else {
            completion(false, "Another operation is currently in progress.")
            return
        }

        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyfob-init-\(UUID().uuidString).json")
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: profiles, options: [.prettyPrinted])
            try jsonData.write(to: tmpURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
        } catch {
            completion(false, "Could not serialize profiles: \(error.localizedDescription)")
            return
        }

        activeOperation = .savingConfig

        var initArgs = [
            "init",
            "--start-url", startUrl,
            "--region", region,
            "--profiles-json", tmpURL.path,
            "--force",
        ]
        if let ca = caBundle?.trimmingCharacters(in: .whitespacesAndNewlines), !ca.isEmpty {
            initArgs.append(contentsOf: ["--ca-bundle-config", ca])
        }

        ProcessRunner.shared.runKeyfob(
            args: initArgs,
            operationLabel: "init",
            cancellable: true
        ) { [weak self] code, _, errorOutput in
            try? FileManager.default.removeItem(at: tmpURL)
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true {
                self.clearLockContention()
                self.resetBackoff()
                if renewAfter && !profiles.isEmpty {
                    self.renewAll(isAuto: false)
                } else {
                    self.refreshStatus()
                }
                completion(true, nil)
            } else {
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(false, detail.isEmpty ? (exit?.describedForLog ?? "code \(code)") : detail)
            }
        }
    }

    /// Inspect every profile across `~/.aws/config` and `~/.aws/credentials`.
    public func inspectAWSProfiles(
        completion: @escaping (AWSFilesAuditReport?, String?) -> Void
    ) {
        let cleanupListArgs = ["--non-interactive", "cleanup", "--list", "--json"]
        ProcessRunner.shared.runKeyfob(
            args: cleanupListArgs,
            operationLabel: "cleanup --list"
        ) { code, output, errorOutput in
            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true,
               let data = output.data(using: .utf8),
               let report = AWSParser.shared.parseAWSFilesAuditJSON(data) {
                completion(report, nil)
            } else {
                let reason = exit?.describedForLog ?? "exit code \(code)"
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                completion(nil, detail.isEmpty ? reason : detail)
            }
        }
    }

    /// Remove selected profiles from `~/.aws/config` & `~/.aws/credentials` (with automatic backups).
    public func cleanupAWSProfiles(
        removeNames: [String],
        deduplicate: Bool = true,
        pruneSSOSessions: Bool = true,
        completion: @escaping (AWSFilesCleanupResult?, String?) -> Void
    ) {
        guard !isRunningOperation else {
            completion(nil, "Another operation is currently in progress.")
            return
        }
        activeOperation = .cleaningUpAWSFiles

        var cleanupApplyArgs = ["--non-interactive", "cleanup", "--yes", "--json"]
        if !removeNames.isEmpty {
            cleanupApplyArgs.append("--remove")
            cleanupApplyArgs.append(contentsOf: removeNames)
        } else if pruneSSOSessions {
            cleanupApplyArgs.append("--prune-sso-sessions")
        } else {
            cleanupApplyArgs.append("--duplicates")
        }
        if !pruneSSOSessions {
            cleanupApplyArgs.append("--no-prune-sso-sessions")
        }
        if !deduplicate {
            cleanupApplyArgs.append("--no-deduplicate")
        }

        ProcessRunner.shared.runKeyfob(
            args: cleanupApplyArgs,
            operationLabel: "cleanup",
            cancellable: true
        ) { [weak self] code, output, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil

            let exit = KeyfobExit.from(code)
            if exit?.isSuccess == true,
               let data = output.data(using: .utf8),
               let result = AWSParser.shared.parseAWSFilesCleanupJSON(data) {
                self.clearLockContention()
                self.refreshStatus { _ in completion(result, nil) }
            } else {
                let reason = exit?.describedForLog ?? "exit code \(code)"
                let detail = errorOutput.split(separator: "\n").last.map(String.init) ?? ""
                self.refreshStatus { _ in completion(nil, detail.isEmpty ? reason : detail) }
            }
        }
    }

    public func runDoctor(completion: ((DoctorReport?, String?) -> Void)? = nil) {
        guard !isRunningOperation else {
            completion?(nil, "Another operation is currently in progress.")
            return
        }
        activeOperation = .runningDoctor

        ProcessRunner.shared.runKeyfob(
            args: ["doctor", "--json"],
            operationLabel: "doctor",
            cancellable: true
        ) { [weak self] code, output, errorOutput in
            guard let self = self else { return }
            self.activeOperation = nil
            self.lastDoctorRunAt = Date()

            if let data = output.data(using: .utf8),
               let report = AWSParser.shared.parseDoctorJSON(data) {
                self.lastDoctorReport = report
                self.lastDoctorError = nil
                completion?(report, nil)
            } else {
                let exit = KeyfobExit.from(code)
                let reason = exit?.describedForLog ?? "exit code \(code)"
                let detail = errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = detail.isEmpty ? reason : "\(reason)\n\n\(detail)"
                self.lastDoctorReport = nil
                self.lastDoctorError = msg
                completion?(nil, msg)
            }
        }
    }

    public func cancelCurrentOperation() {
        guard isRunningOperation else { return }
        ProcessRunner.shared.cancelCurrentOperation(reason: "cancelled by the user")
    }

    private func clearLockContention() {
        consecutiveLockHeld = 0
        lockContendedSince = nil
        lockHolders = []
        lockContentionGeneration &+= 1
    }

    private func identifyLockHolders(context: String) {
        let generation = lockContentionGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = LockInspector.holders()
            DispatchQueue.main.async {
                guard let self = self, self.lockContentionGeneration == generation else { return }
                self.lockHolders = found
                ProcessRunner.shared.appendLog(
                    found.isEmpty
                        ? "[\(context)] Lock holder could not be identified."
                        : "[\(context)] Lock held by "
                          + found.map { "PID \($0.pid) \($0.command)" }.joined(separator: "; ")
                )
            }
        }
    }

    public func stopLockHolder(pid: pid_t) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let stillHolds = LockInspector.holders().contains { $0.pid == pid }
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard stillHolds else {
                    ProcessRunner.shared.appendLog("[Lock] PID \(pid) no longer holds the lock.")
                    self.clearLockContention()
                    self.refreshStatus()
                    return
                }
                ProcessRunner.shared.appendLog("[Lock] Stopping holder PID \(pid) at user's request.")
                ProcessRunner.terminateTree(pid: pid, log: { ProcessRunner.shared.appendLog($0) })
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    self.clearLockContention()
                    self.renewAll(isAuto: false)
                }
            }
        }
    }
}
