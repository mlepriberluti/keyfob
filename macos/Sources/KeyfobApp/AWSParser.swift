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
    public struct Profile: Decodable {
        public let name: String
        public let account_id: String
        public let role_name: String
        public let enabled: Bool
        public let credentials_expiration: String?
    }
    public let sso: SSO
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
                        status: health
                    )
                )
            }

            status.profiles = profileInfos

            if status.ssoStatus == .expired || hasExpiredEnabledProfile {
                status.overallStatus = .expired
            } else if status.ssoStatus == .warning || hasWarningEnabledProfile || hasMissingEnabledProfile {
                status.overallStatus = .warning
            } else if hasUnknownExpiryEnabledProfile {
                status.overallStatus = .unknownExpiry
            } else if status.ssoStatus == .active {
                status.overallStatus = .active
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
