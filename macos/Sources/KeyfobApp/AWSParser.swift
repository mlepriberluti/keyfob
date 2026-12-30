import Foundation

public struct PythonStatus: Decodable {
    public struct SSO: Decodable {
        public let start_url: String?
        public let region: String?
        public let valid: Bool
        public let expires_at: String?
        public let session_name: String?
        public let refreshable: Bool?
    }
    public struct Tenant: Decodable {
        public let name: String
        public let start_url: String
        public let region: String
        public let session_name: String?
        public let valid: Bool
        public let expires_at: String?
        public let refreshable: Bool?
        public let ca_bundle: String?
        public let ca_bundle_mode: String?
    }
    public struct Profile: Decodable {
        public let name: String
        public let tenant: String?
        public let account_id: String
        public let role_name: String
        public let enabled: Bool
        public let credentials_expiration: String?
    }
    public let sso: SSO
    public let tenants: [Tenant]?
    public let global_ca_bundle: String?
    public let default_profile: String?
    public let profiles: [Profile]
}

public class AWSParser {
    public static let shared = AWSParser()

    private init() {}

    public func parsePythonStatusJSON(
        _ data: Data,
        now: Date = Date(),
        warningThresholdSeconds: TimeInterval? = nil
    ) -> StatusData? {
        let warnThreshold = warningThresholdSeconds
            ?? Double(max(ConfigManager.shared.warningThresholdMinutes, 1) * 60)

        do {
            let decoded = try JSONDecoder().decode(PythonStatus.self, from: data)
            var status = StatusData()
            status.isKnown = true

            status.ssoStartUrl = decoded.sso.start_url
            status.ssoRegion = decoded.sso.region
            status.ssoSessionName = decoded.sso.session_name
            status.ssoRefreshable = decoded.sso.refreshable ?? false
            status.globalCABundle = decoded.global_ca_bundle
            status.defaultProfile = decoded.default_profile

            if let expStr = decoded.sso.expires_at, let expDate = parseISO8601Date(expStr) {
                status.ssoExpiresAt = expDate
                if expDate > now {
                    status.ssoStatus = (expDate.timeIntervalSince(now) < warnThreshold) ? .warning : .active
                    status.ssoRemainingStr = formatTimeRemaining(expiry: expDate, now: now)
                } else {
                    status.ssoStatus = .expired
                    status.ssoRemainingStr = status.ssoRefreshable
                        ? "EXPIRED — attempting automatic renewal"
                        : "EXPIRED — sign-in required"
                }
            } else {
                status.ssoStatus = .missing
                status.ssoRemainingStr = "No active SSO session cache"
            }

            if let rawTenants = decoded.tenants, !rawTenants.isEmpty {
                status.tenants = rawTenants.map { t in
                    let tRefreshable = t.refreshable ?? false
                    var tExpDate: Date? = nil
                    let tStatus: HealthStatus
                    let tRemaining: String
                    if let expStr = t.expires_at, let expDate = parseISO8601Date(expStr) {
                        tExpDate = expDate
                        if expDate > now {
                            tStatus = (expDate.timeIntervalSince(now) < warnThreshold) ? .warning : .active
                            tRemaining = formatTimeRemaining(expiry: expDate, now: now)
                        } else {
                            tStatus = .expired
                            tRemaining = tRefreshable ? "Refreshing…" : "Expired"
                        }
                    } else {
                        tStatus = .missing
                        tRemaining = "No session"
                    }
                    return TenantStatus(
                        name: t.name,
                        startUrl: t.start_url,
                        region: t.region,
                        sessionName: t.session_name ?? "keyfob",
                        status: tStatus,
                        expiresAt: tExpDate,
                        remainingStr: tRemaining,
                        refreshable: tRefreshable,
                        caBundle: t.ca_bundle,
                        caBundleMode: t.ca_bundle_mode ?? "inherit"
                    )
                }
            } else if let startUrl = decoded.sso.start_url, let region = decoded.sso.region {
                status.tenants = [
                    TenantStatus(
                        name: "default",
                        startUrl: startUrl,
                        region: region,
                        sessionName: decoded.sso.session_name ?? "keyfob",
                        status: status.ssoStatus,
                        expiresAt: status.ssoExpiresAt,
                        remainingStr: status.ssoRemainingStr,
                        refreshable: status.ssoRefreshable,
                        caBundle: nil,
                        caBundleMode: "inherit"
                    )
                ]
            }

            var profileInfos: [ProfileInfo] = []
            var hasExpiredEnabledProfile = false
            var hasWarningEnabledProfile = false
            var hasMissingEnabledProfile = false
            var hasUnknownExpiryEnabledProfile = false

            for p in decoded.profiles {
                var expDate: Date? = nil
                var expStr = "Missing"
                var health: HealthStatus = p.enabled ? .missing : .disabled

                if let credsExpStr = p.credentials_expiration {
                    if let parsedDate = parseISO8601Date(credsExpStr) {
                        expDate = parsedDate
                        if parsedDate > now {
                            let remaining = parsedDate.timeIntervalSince(now)
                            expStr = formatTimeRemaining(expiry: parsedDate, now: now)
                            if p.enabled {
                                if remaining < warnThreshold {
                                    health = .warning
                                    hasWarningEnabledProfile = true
                                } else {
                                    health = .active
                                }
                            }
                        } else {
                            expStr = "EXPIRED"
                            if p.enabled {
                                health = .expired
                                hasExpiredEnabledProfile = true
                            }
                        }
                    } else {
                        expStr = "Unknown (\(credsExpStr))"
                        health = p.enabled ? .unknownExpiry : .disabled
                        if p.enabled { hasUnknownExpiryEnabledProfile = true }
                    }
                } else {
                    expStr = "No Credentials"
                    health = p.enabled ? .missing : .disabled
                    if p.enabled { hasMissingEnabledProfile = true }
                }

                profileInfos.append(
                    ProfileInfo(
                        name: p.name,
                        accountId: p.account_id,
                        roleName: p.role_name,
                        enabled: p.enabled,
                        expirationDate: expDate,
                        expirationStr: expStr,
                        status: health,
                        tenant: p.tenant ?? status.tenants.first?.name ?? "default"
                    )
                )
            }

            status.profiles = profileInfos

            let anyTenantExpired = status.tenants.contains { $0.status == .expired }
            let anyTenantMissing = status.tenants.contains { $0.status == .missing }
            let anyTenantWarning = status.tenants.contains { $0.status == .warning }
            let allTenantsActive = !status.tenants.isEmpty && status.tenants.allSatisfy { $0.status == .active }

            if status.ssoStatus == .expired || anyTenantExpired || hasExpiredEnabledProfile {
                status.overallStatus = .expired
            } else if status.ssoStatus == .warning || anyTenantWarning || hasWarningEnabledProfile || hasMissingEnabledProfile {
                status.overallStatus = .warning
            } else if hasUnknownExpiryEnabledProfile {
                status.overallStatus = .unknownExpiry
            } else if allTenantsActive || (status.tenants.isEmpty && status.ssoStatus == .active) {
                status.overallStatus = .active
            } else if anyTenantMissing {
                status.overallStatus = .missing
            } else {
                status.overallStatus = .missing
            }

            status.lastCheckedAt = now
            return status

        } catch {
            ProcessRunner.shared.appendLog("[Status] Could not decode status JSON: \(error)", isError: true)
            return nil
        }
    }

    public func parseDoctorJSON(_ data: Data) -> DoctorReport? {
        try? JSONDecoder().decode(DoctorReport.self, from: data)
    }

    public func parseDiscoveryJSON(_ data: Data) -> DiscoveryReport? {
        try? JSONDecoder().decode(DiscoveryReport.self, from: data)
    }

    public func parseAWSFilesAuditJSON(_ data: Data) -> AWSFilesAuditReport? {
        try? JSONDecoder().decode(AWSFilesAuditReport.self, from: data)
    }

    public func parseAWSFilesCleanupJSON(_ data: Data) -> AWSFilesCleanupResult? {
        try? JSONDecoder().decode(AWSFilesCleanupResult.self, from: data)
    }

    public func parseISO8601Date(_ str: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: str) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: str)
    }

    public func formatTimeRemaining(expiry: Date, now: Date) -> String {
        guard expiry > now else { return "EXPIRED" }
        let diff = Int(expiry.timeIntervalSince(now))
        if diff < 60 { return "<1m" }
        let days = diff / 86400
        let hours = (diff % 86400) / 3600
        let minutes = (diff % 3600) / 60

        var parts: [String] = []
        if days > 0 { parts.append("\(days)d") }
        if hours > 0 || days > 0 { parts.append("\(hours)h") }
        parts.append("\(minutes)m")
        return parts.joined(separator: " ")
    }

    public func formatCompactTimeRemaining(expiry: Date, now: Date) -> String {
        guard expiry > now else { return "Expired" }
        let diff = Int(expiry.timeIntervalSince(now))
        if diff < 60 { return "<1m" }
        if diff < 3600 { return "\(diff / 60)m" }
        if diff < 86400 { return "\(diff / 3600)h" }
        return "\(diff / 86400)d"
    }
}
