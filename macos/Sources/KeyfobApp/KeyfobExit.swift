import Foundation

/// Mirror of `keyfob.errors.ExitCode`.
///
/// Control-flow decisions are made strictly on these exit codes, never by
/// substring-matching CLI output.
public enum KeyfobExit: Int32 {
    case success = 0
    case usageError = 1
    case partialSuccess = 2
    case failure = 3
    case ssoLoginRequired = 4
    case dependencyMissing = 5
    case filesystemError = 6
    case lockHeld = 7
    case interrupted = 130

    public var isSuccess: Bool { self == .success }
    public var needsSSOLogin: Bool { self == .ssoLoginRequired }
    public var isTransient: Bool { self == .lockHeld }
    public var isCancelled: Bool { self == .interrupted }

    public var describedForLog: String {
        switch self {
        case .success: return "success"
        case .usageError: return "usage error (invalid arguments or configuration)"
        case .partialSuccess: return "partial success — some profiles failed"
        case .failure: return "failure"
        case .ssoLoginRequired: return "SSO login required"
        case .dependencyMissing: return "keyfob CLI or Python dependency is missing (check Settings or run Doctor)"
        case .filesystemError: return "configuration or filesystem error"
        case .lockHeld: return "another keyfob run is in progress"
        case .interrupted: return "interrupted"
        }
    }

    public static func from(_ code: Int32) -> KeyfobExit? { KeyfobExit(rawValue: code) }
}
