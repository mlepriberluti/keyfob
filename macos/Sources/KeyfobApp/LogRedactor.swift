import Foundation

/// Mirror of `keyfob.logger.redact`.
public enum LogRedactor {
    private static let mask = "<<redacted>>"

    private static let keyValuePattern = try? NSRegularExpression(
        pattern: "((?:access|secret|session)[-_ ]?(?:key|token)[^\\n]{0,12}[=:]\\s*)(\\S+)",
        options: [.caseInsensitive]
    )
    private static let keyIdPattern = try? NSRegularExpression(
        pattern: "(?<![A-Z0-9])((?:AKIA|ASIA)[0-9A-Z]{16})(?![A-Z0-9])"
    )
    private static let opaqueBlobPattern = try? NSRegularExpression(
        pattern: "(?<![A-Za-z0-9/+=])([A-Za-z0-9/+=]{64,})(?![A-Za-z0-9/+=])"
    )

    public static func redact(_ text: String) -> String {
        var result = text
        let full = { NSRange(result.startIndex..<result.endIndex, in: result) }

        if let regex = keyValuePattern {
            result = regex.stringByReplacingMatches(
                in: result, range: full(), withTemplate: "$1\(mask)"
            )
        }
        if let regex = keyIdPattern {
            result = regex.stringByReplacingMatches(
                in: result, range: full(), withTemplate: mask
            )
        }
        if let regex = opaqueBlobPattern {
            result = regex.stringByReplacingMatches(
                in: result, range: full(), withTemplate: mask
            )
        }
        return result
    }
}

public final class AtomicFlag {
    private let lock = NSLock()
    private var value = false

    public init() {}

    public func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    public var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
