import Foundation
import UserNotifications
import AppKit
import Combine

public class NotificationManager: NSObject, UNUserNotificationCenterDelegate, ObservableObject {
    public static let shared = NotificationManager()

    public var onNotificationAction: (() -> Void)?

    private var notificationCenter: UNUserNotificationCenter? {
        guard Bundle.main.bundleURL.pathExtension == "app",
              let id = Bundle.main.bundleIdentifier, !id.isEmpty else {
            return nil
        }
        return UNUserNotificationCenter.current()
    }

    private override init() {
        super.init()
        if let center = notificationCenter {
            center.delegate = self
            requestAuthorization()
        }
    }

    @Published public private(set) var isAuthorized = false
    @Published public private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    private var hasEscalatedSignIn = false
    private let escalationQueue = DispatchQueue(label: "io.github.mlepriberluti.keyfob.escalation")

    public var authorizationStatusDescription: String {
        switch authorizationStatus {
        case .authorized: return "Authorized"
        case .provisional: return "Provisional"
        case .denied: return "Denied in System Settings"
        case .notDetermined: return "Not authorized (ad-hoc build)"
        @unknown default: return "Unknown"
        }
    }

    public func refreshAuthorizationStatus() {
        guard let center = notificationCenter else { return }
        center.getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            DispatchQueue.main.async {
                self?.authorizationStatus = settings.authorizationStatus
                self?.isAuthorized = allowed
            }
        }
    }

    public func requestAuthorization() {
        guard let center = notificationCenter else { return }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            if let error = error {
                ProcessRunner.shared.appendLog("[Notifications] Permission error: \(error.localizedDescription)")
            }
            if !granted {
                ProcessRunner.shared.appendLog(
                    "[Notifications] Not authorised — alerts will not appear, so sign-in "
                    + "prompts fall back to a window. This is expected for an ad-hoc build."
                )
            }
            self?.refreshAuthorizationStatus()
        }
    }

    private func submit(
        _ request: UNNotificationRequest,
        label: String,
        onUndeliverable: (() -> Void)? = nil
    ) {
        guard let center = notificationCenter else {
            onUndeliverable?()
            return
        }
        center.getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            DispatchQueue.main.async {
                self?.authorizationStatus = settings.authorizationStatus
                self?.isAuthorized = allowed
            }

            guard allowed else {
                ProcessRunner.shared.appendLog(
                    "[Notifications] \(label) suppressed — notifications are not authorised for this build."
                )
                onUndeliverable?()
                return
            }

            center.add(request) { error in
                if let error = error {
                    ProcessRunner.shared.appendLog("[Notifications] \(label) failed: \(error.localizedDescription)")
                    onUndeliverable?()
                }
            }
        }
    }

    public func notifyRenewalSuccess(profileCount: Int) {
        let content = UNMutableNotificationContent()
        content.title = "AWS Credentials Renewed"
        content.body = "Updated temporary credentials for \(profileCount) profile(s)."
        content.sound = UNNotificationSound.default

        submit(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil),
            label: "renewal success"
        )
    }

    public func notifyRenewalFailure(reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "AWS Credential Renewal Failed"
        content.body = reason
        content.sound = UNNotificationSound.default

        submit(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil),
            label: "renewal failure",
            onUndeliverable: nil
        )
    }

    public func notifySSOLoginRequired(reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "AWS SSO Session Expired"
        content.body = "\(reason) Click this notification to sign in again."
        content.sound = UNNotificationSound.default
        content.userInfo = ["action": "open_sso_login"]

        submit(
            UNNotificationRequest(identifier: "sso_login_required", content: content, trigger: nil),
            label: "sso login required",
            onUndeliverable: { [weak self] in self?.escalateSignIn(reason: reason) }
        )
    }

    public func resetSignInEscalation() {
        escalationQueue.sync { hasEscalatedSignIn = false }
    }

    private func escalateSignIn(reason: String) {
        let shouldShow: Bool = escalationQueue.sync {
            if hasEscalatedSignIn { return false }
            hasEscalatedSignIn = true
            return true
        }
        guard shouldShow else { return }

        DispatchQueue.main.async { [weak self] in
            let alert = NSAlert()
            alert.messageText = "AWS SSO sign-in required"
            alert.informativeText = "\(reason) Keyfob cannot renew credentials until you sign in again."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Sign In")
            alert.addButton(withTitle: "Later")

            NSApp.activate(ignoringOtherApps: true)
            alert.window.level = .floating

            if alert.runModal() == .alertFirstButtonReturn {
                self?.onNotificationAction?()
            }
        }
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        if let action = userInfo["action"] as? String, action == "open_sso_login" {
            DispatchQueue.main.async { [weak self] in
                self?.onNotificationAction?()
            }
        }
        completionHandler()
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}
