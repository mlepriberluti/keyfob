import Foundation

public enum HealthStatus: String, Equatable {
    case active = "Active"
    case warning = "Expiring Soon"
    case expired = "Expired"
    case missing = "Missing"
    case disabled = "Disabled"
    case unknownExpiry = "Unknown Expiry"
}

public enum ActiveOperation: Equatable {
    case renewingAll
    case renewingProfile(String)
    case signingIn
    case resetting
    case updatingProfiles
    case addingProfile(String)
    case removingProfile(String)
    case settingDefault(String?)
    case runningDoctor
    case discoveringAccounts
    case savingConfig

    public var menuBarLabel: String {
        switch self {
        case .renewingAll: return "Renewing..."
        case .renewingProfile(let name): return "Renewing \(name)..."
        case .signingIn: return "Signing in..."
        case .resetting: return "Resetting..."
        case .updatingProfiles: return "Updating..."
        case .addingProfile: return "Adding..."
        case .removingProfile: return "Removing..."
        case .settingDefault: return "Switching..."
        case .runningDoctor: return "Diagnosing..."
        case .discoveringAccounts: return "Discovering..."
        case .savingConfig: return "Saving..."
        }
    }

    public var statusDescription: String {
        switch self {
        case .renewingAll: return "Renewing all enabled profiles..."
        case .renewingProfile(let name): return "Renewing profile '\(name)'..."
        case .signingIn: return "Waiting for AWS SSO browser sign-in..."
        case .resetting: return "Clearing local AWS credentials and caches..."
        case .updatingProfiles: return "Updating profile configuration..."
        case .addingProfile(let name): return "Adding profile '\(name)'..."
        case .removingProfile(let name): return "Removing profile '\(name)'..."
        case .settingDefault(let name):
            if let name = name { return "Setting AWS [default] to '\(name)'..." }
            return "Clearing AWS [default] profile..."
        case .runningDoctor: return "Running environment diagnostics..."
        case .discoveringAccounts: return "Fetching AWS SSO accounts and roles..."
        case .savingConfig: return "Saving accounts.yaml..."
        }
    }

    public var cancelTitle: String {
        switch self {
        case .renewingAll: return "Cancel Renewal"
        case .renewingProfile(let name): return "Cancel \(name) Renewal"
        case .signingIn: return "Cancel Sign-In"
        case .resetting: return "Cancel Reset"
        case .updatingProfiles: return "Cancel Update"
        case .addingProfile: return "Cancel Add Profile"
        case .removingProfile: return "Cancel Remove"
        case .settingDefault: return "Cancel Switch"
        case .runningDoctor: return "Cancel Diagnostics"
        case .discoveringAccounts: return "Cancel Discovery"
        case .savingConfig: return "Cancel Save"
        }
    }
}

public struct ProfileInfo: Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let accountId: String
    public let roleName: String
    public var enabled: Bool
    public var expirationDate: Date?
    public var expirationStr: String
    public var status: HealthStatus
}

public struct DoctorCheck: Decodable, Identifiable, Equatable {
    public var id: String { "\(name)::\(detail)" }
    public let name: String
    public let ok: Bool
    public let fatal: Bool
    public let detail: String
}

public struct DoctorReport: Decodable, Equatable {
    public let ok: Bool
    public let checks: [DoctorCheck]
}

public struct DiscoveryRole: Decodable, Equatable {
    public let role_name: String
    public let suggested_profile: String
}

public struct DiscoveryAccount: Decodable, Identifiable, Equatable {
    public var id: String { account_id }
    public let account_id: String
    public let account_name: String
    public let email_address: String
    public let roles: [DiscoveryRole]
}

public struct DiscoveryReport: Decodable, Equatable {
    public let sso_start_url: String
    public let sso_region: String
    public let sso_session_name: String
    public let cached: Bool?
    public let cached_at: String?
    public let accounts: [DiscoveryAccount]
}

public struct StatusData: Equatable {
    public var ssoStartUrl: String?
    public var ssoRegion: String?
    public var ssoExpiresAt: Date?
    public var ssoStatus: HealthStatus
    public var ssoRemainingStr: String
    public var defaultProfile: String?
    public var profiles: [ProfileInfo]
    public var overallStatus: HealthStatus
    public var lastCheckedAt: Date
    public var ssoRefreshable: Bool
    public var ssoSessionName: String?
    public var isKnown: Bool
    public var errorReason: String?
    /// True when accounts.yaml has not been created yet (triggers first-run setup UI).
    public var configMissing: Bool

    public var needsBrowserLogin: Bool {
        guard isKnown, errorReason == nil, !configMissing else { return false }
        return (ssoStatus == .expired || ssoStatus == .missing) && !ssoRefreshable
    }

    public init() {
        self.ssoStartUrl = nil
        self.ssoRegion = nil
        self.ssoExpiresAt = nil
        self.ssoStatus = .missing
        self.ssoRemainingStr = "Checking..."
        self.defaultProfile = nil
        self.profiles = []
        self.overallStatus = .missing
        self.lastCheckedAt = Date()
        self.errorReason = nil
        self.ssoRefreshable = false
        self.ssoSessionName = nil
        self.isKnown = false
        self.configMissing = false
    }

    public static func unavailable(reason: String, configMissing: Bool = false) -> StatusData {
        var data = StatusData()
        data.ssoRemainingStr = configMissing ? "Setup required" : "Status unavailable"
        data.errorReason = reason
        data.configMissing = configMissing
        data.isKnown = true
        return data
    }

    public func nextExpiration(now: Date = Date()) -> (label: String, date: Date)? {
        var candidates: [(String, Date)] = []
        if let ssoExp = ssoExpiresAt, ssoExp > now {
            candidates.append(("SSO session", ssoExp))
        }
        for p in profiles where p.enabled {
            if let exp = p.expirationDate, exp > now {
                candidates.append(("profile '\(p.name)'", exp))
            }
        }
        return candidates.min(by: { $0.1 < $1.1 })
    }
}
