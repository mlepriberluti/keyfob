import Foundation
import AppKit

/// Configures the NSStatusBarButton using native SF Symbols and monospaced digits.
public enum MenuBarIconRenderer {
    public struct Presentation {
        public let symbolName: String
        public let tintColor: NSColor?
        public let title: String
        public let tooltip: String
    }

    public static func presentation(
        status: StatusData,
        activeOperation: ActiveOperation?,
        signInRequired: Bool,
        lockContendedSince: Date?,
        displayStyle: MenuBarDisplayStyle,
        now: Date = Date()
    ) -> Presentation {
        let needsSignIn = status.errorReason == nil
            && !status.configMissing
            && (status.needsBrowserLogin || signInRequired)

        let symbolName: String
        let tintColor: NSColor?

        if activeOperation != nil {
            symbolName = "arrow.triangle.2.circlepath"
            tintColor = .controlAccentColor
        } else if status.configMissing {
            symbolName = "key.fill"
            tintColor = .controlAccentColor
        } else if status.errorReason != nil {
            symbolName = "exclamationmark.triangle.fill"
            tintColor = .systemRed
        } else if lockContendedSince != nil {
            symbolName = "lock.fill"
            tintColor = .systemOrange
        } else if needsSignIn {
            symbolName = "key.slash.fill"
            tintColor = .systemRed
        } else {
            switch status.overallStatus {
            case .active:
                symbolName = "key.fill"
                tintColor = nil
            case .warning:
                symbolName = "key.fill"
                tintColor = .systemOrange
            case .expired, .missing:
                symbolName = "key.slash.fill"
                tintColor = .systemRed
            case .disabled:
                symbolName = "key"
                tintColor = .secondaryLabelColor
            case .unknownExpiry:
                symbolName = "questionmark.key.filled"
                tintColor = .systemOrange
            }
        }

        let title = buildTitle(
            status: status,
            activeOperation: activeOperation,
            needsSignIn: needsSignIn,
            lockContendedSince: lockContendedSince,
            displayStyle: displayStyle,
            now: now
        )

        let tooltip = buildTooltip(
            status: status,
            activeOperation: activeOperation,
            needsSignIn: needsSignIn,
            lockContendedSince: lockContendedSince,
            now: now
        )

        return Presentation(
            symbolName: symbolName,
            tintColor: tintColor,
            title: title,
            tooltip: tooltip
        )
    }

    public static func apply(to button: NSStatusBarButton, presentation: Presentation) {
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let image = NSImage(
            systemSymbolName: presentation.symbolName,
            accessibilityDescription: "Keyfob"
        )?.withSymbolConfiguration(config)
            ?? NSImage(
                systemSymbolName: "key.fill",
                accessibilityDescription: "Keyfob"
            )?.withSymbolConfiguration(config)

        image?.isTemplate = true
        button.image = image
        button.imagePosition = presentation.title.isEmpty ? .imageOnly : .imageLeading
        button.contentTintColor = presentation.tintColor

        if presentation.title.isEmpty {
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
        } else {
            let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            button.attributedTitle = NSAttributedString(string: " \(presentation.title)", attributes: attrs)
        }

        button.toolTip = presentation.tooltip
    }

    private static func buildTitle(
        status: StatusData,
        activeOperation: ActiveOperation?,
        needsSignIn: Bool,
        lockContendedSince: Date?,
        displayStyle: MenuBarDisplayStyle,
        now: Date
    ) -> String {
        if displayStyle == .iconOnly {
            return ""
        }

        let compact = (displayStyle == .compactTimer)

        if let op = activeOperation {
            return compact ? "…" : op.menuBarLabel
        }
        if status.configMissing {
            return "Setup"
        }
        if status.errorReason != nil {
            return compact ? "Error" : "Status unavailable"
        }
        if lockContendedSince != nil {
            return compact ? "Blocked" : "Renewals blocked"
        }
        if needsSignIn {
            return compact ? "Sign in" : "Sign in required"
        }
        if status.overallStatus == .expired {
            return "Expired"
        }
        if !status.isKnown {
            return compact ? "…" : "Checking..."
        }

        if let next = status.nextExpiration(now: now) {
            return compact
                ? AWSParser.shared.formatCompactTimeRemaining(expiry: next.date, now: now)
                : AWSParser.shared.formatTimeRemaining(expiry: next.date, now: now)
        }
        return ""
    }

    private static func buildTooltip(
        status: StatusData,
        activeOperation: ActiveOperation?,
        needsSignIn: Bool,
        lockContendedSince: Date?,
        now: Date
    ) -> String {
        if let op = activeOperation {
            return "Keyfob — \(op.statusDescription)"
        }
        if status.configMissing {
            return "Keyfob — Click to set up AWS SSO and discover accounts"
        }
        if let err = status.errorReason {
            return "Keyfob — Status unavailable: \(err)"
        }
        if let since = lockContendedSince {
            let mins = max(1, Int(now.timeIntervalSince(since)) / 60)
            return "Keyfob — Renewals blocked (~\(mins)m): another keyfob process holds the lock"
        }
        if needsSignIn {
            return "Keyfob — AWS SSO sign-in required"
        }

        var parts: [String] = ["Keyfob"]
        if let next = status.nextExpiration(now: now) {
            let rem = AWSParser.shared.formatTimeRemaining(expiry: next.date, now: now)
            parts.append("Next expiry: \(next.label) in \(rem)")
        } else {
            parts.append("SSO: \(status.ssoRemainingStr)")
        }

        if !status.profiles.isEmpty {
            let enabledCount = status.profiles.filter { $0.enabled }.count
            let activeCount = status.profiles.filter { $0.enabled && ($0.status == .active || $0.status == .warning) }.count
            parts.append("\(activeCount)/\(enabledCount) enabled profiles active")
        }
        return parts.joined(separator: " · ")
    }
}
