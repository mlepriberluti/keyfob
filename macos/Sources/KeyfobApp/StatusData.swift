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
    case signingInTenant(String)
    case resetting
    case updatingProfiles
    case addingProfile(String)
    case removingProfile(String)
    case addingTenant(String)
    case removingTenant(String)
    case updatingCABundle
    case settingDefault(String?)
    case runningDoctor
    case discoveringAccounts
    case savingConfig
    case cleaningUpAWSFiles

    public var menuBarLabel: String {
        switch self {
        case .renewingAll: return "Renewing..."
        case .renewingProfile(let name): return "Renewing \(name)..."
        case .signingIn: return "Signing in..."
        case .signingInTenant(let t): return "Signing in (\(t))..."
        case .resetting: return "Resetting..."
        case .updatingProfiles: return "Updating..."
        case .addingProfile: return "Adding..."
        case .removingProfile: return "Removing..."
        case .addingTenant: return "Adding tenant..."
        case .removingTenant: return "Removing tenant..."
        case .updatingCABundle: return "Updating TLS..."
        case .settingDefault: return "Switching..."
        case .runningDoctor: return "Diagnosing..."
        case .discoveringAccounts: return "Discovering..."
        case .savingConfig: return "Saving..."
        case .cleaningUpAWSFiles: return "Cleaning up..."
        }
    }

    public var statusDescription: String {
        switch self {
        case .renewingAll: return "Renewing all enabled profiles..."
        case .renewingProfile(let name): return "Renewing profile '\(name)'..."
        case .signingIn: return "Waiting for AWS SSO browser sign-in..."
        case .signingInTenant(let t): return "Waiting for AWS SSO browser sign-in (\(t))..."
        case .resetting: return "Clearing local AWS credentials and caches..."
        case .updatingProfiles: return "Updating profile configuration..."
        case .addingProfile(let name): return "Adding profile '\(name)'..."
        case .removingProfile(let name): return "Removing profile '\(name)'..."
        case .addingTenant(let name): return "Adding SSO tenant '\(name)'..."
        case .removingTenant(let name): return "Removing SSO tenant '\(name)'..."
        case .updatingCABundle: return "Updating TLS CA bundle configuration..."
        case .settingDefault(let name):
            if let name = name { return "Setting AWS [default] to '\(name)'..." }
            return "Clearing AWS [default] profile..."
        case .runningDoctor: return "Running environment diagnostics..."
        case .discoveringAccounts: return "Fetching AWS SSO accounts and roles..."
        case .savingConfig: return "Saving accounts.yaml..."
        case .cleaningUpAWSFiles: return "Cleaning up AWS CLI configuration files..."
        }
    }

    public var cancelTitle: String {
        switch self {
        case .renewingAll: return "Cancel Renewal"
        case .renewingProfile(let name): return "Cancel \(name) Renewal"
        case .signingIn: return "Cancel Sign-In"
        case .signingInTenant(let t): return "Cancel \(t) Sign-In"
        case .resetting: return "Cancel Reset"
        case .updatingProfiles: return "Cancel Update"
        case .addingProfile: return "Cancel Add Profile"
        case .removingProfile: return "Cancel Remove"
        case .addingTenant: return "Cancel Add Tenant"
        case .removingTenant: return "Cancel Remove Tenant"
        case .updatingCABundle: return "Cancel TLS Update"
        case .settingDefault: return "Cancel Switch"
        case .runningDoctor: return "Cancel Diagnostics"
        case .discoveringAccounts: return "Cancel Discovery"
        case .savingConfig: return "Cancel Save"
        case .cleaningUpAWSFiles: return "Cancel Cleanup"
        }
    }
}

public struct TenantStatus: Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let startUrl: String
    public let region: String
    public let sessionName: String
    public var status: HealthStatus
    public var expiresAt: Date?
    public var remainingStr: String
    public var refreshable: Bool
    public var caBundle: String?
    public var caBundleMode: String

    public var needsBrowserLogin: Bool {
        (status == .expired || status == .missing) && !refreshable
    }

    public init(
        name: String,
        startUrl: String,
        region: String,
        sessionName: String,
        status: HealthStatus,
        expiresAt: Date?,
        remainingStr: String,
        refreshable: Bool,
        caBundle: String? = nil,
        caBundleMode: String = "inherit"
    ) {
        self.name = name
        self.startUrl = startUrl
        self.region = region
        self.sessionName = sessionName
        self.status = status
        self.expiresAt = expiresAt
        self.remainingStr = remainingStr
        self.refreshable = refreshable
        self.caBundle = caBundle
        self.caBundleMode = caBundleMode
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
    public var tenant: String

    public init(
        name: String,
        accountId: String,
        roleName: String,
        enabled: Bool,
        expirationDate: Date?,
        expirationStr: String,
        status: HealthStatus,
        tenant: String = "default"
    ) {
        self.name = name
        self.accountId = accountId
        self.roleName = roleName
        self.enabled = enabled
        self.expirationDate = expirationDate
        self.expirationStr = expirationStr
        self.status = status
        self.tenant = tenant
    }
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

public struct AWSFileProfileEntry: Decodable, Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let managed: Bool
    public let in_config: Bool
    public let in_credentials: Bool
    public let config_occurrences: Int
    public let credentials_occurrences: Int
    public let account_id: String?
    public let role_name: String?
    public let sso_session: String?
    public let has_static_keys: Bool
    public let duplicate_of: String?
    public let duplicate_section: Bool
    public let is_default: Bool
    public let managed_default_source: String?

    public var filesSummary: String {
        if in_config && in_credentials { return "config + credentials" }
        if in_config { return "config" }
        if in_credentials { return "credentials" }
        return "none"
    }

    public var isDuplicate: Bool {
        duplicate_of != nil || duplicate_section
    }
}

public struct AWSFilesAuditReport: Decodable, Equatable {
    public let config_path: String
    public let credentials_path: String
    public let profiles: [AWSFileProfileEntry]
    public let orphaned_sso_sessions: [String]
}

public struct AWSFilesCleanupResult: Decodable, Equatable {
    public let removed_from_config: [String]
    public let removed_from_credentials: [String]
    public let deduplicated_config: [String]
    public let deduplicated_credentials: [String]
    public let pruned_sso_sessions: [String]
    public let removed_from_accounts: [String]?
    public let config_backup: String?
    public let credentials_backup: String?
    public let changed: Bool
    public let dry_run: Bool
}

public struct StatusData: Equatable {
    public var ssoStartUrl: String?
    public var ssoRegion: String?
    public var ssoExpiresAt: Date?
    public var ssoStatus: HealthStatus
    public var ssoRemainingStr: String
    public var tenants: [TenantStatus]
    public var globalCABundle: String?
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

    public var isMultiTenant: Bool { tenants.count > 1 }

    public var tenantsNeedingLogin: [TenantStatus] {
        tenants.filter(\.needsBrowserLogin)
    }

    public var needsBrowserLogin: Bool {
        guard isKnown, errorReason == nil, !configMissing else { return false }
        if !tenants.isEmpty {
            return !tenantsNeedingLogin.isEmpty
        }
        return (ssoStatus == .expired || ssoStatus == .missing) && !ssoRefreshable
    }

    public var hasAnyValidOrRefreshableTenant: Bool {
        if !tenants.isEmpty {
            return tenants.contains { !$0.needsBrowserLogin }
        }
        return !needsBrowserLogin
    }

    public init() {
        self.ssoStartUrl = nil
        self.ssoRegion = nil
        self.ssoExpiresAt = nil
        self.ssoStatus = .missing
        self.ssoRemainingStr = "Checking..."
        self.tenants = []
        self.globalCABundle = nil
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
        if !tenants.isEmpty {
            let multi = tenants.count > 1
            for t in tenants {
                if let exp = t.expiresAt, exp > now {
                    candidates.append((multi ? "SSO (\(t.name))" : "SSO session", exp))
                }
            }
        } else if let ssoExp = ssoExpiresAt, ssoExp > now {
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
