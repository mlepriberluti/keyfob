import Foundation
import AppKit
import SwiftUI

private struct WindowChromeFrame<Content: View>: View {
    let title: String?
    let cornerRadius: CGFloat
    let content: Content

    init(title: String? = nil, cornerRadius: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.title = title
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            if let title = title {
                ZStack {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary.opacity(0.9))
                    HStack(spacing: 7) {
                        Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 11.5, height: 11.5)
                        Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 11.5, height: 11.5)
                        Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25)).frame(width: 11.5, height: 11.5)
                        Spacer()
                    }
                    .padding(.leading, 13)
                }
                .frame(height: 30)
                .background(Color(nsColor: .windowBackgroundColor))
                Divider()
            }
            content
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.45), radius: 14, x: 0, y: 8)
        .padding(20)
    }
}

private func renderToRetinaPNG<V: View>(_ view: V, to outputURL: URL, width: CGFloat? = nil, height: CGFloat? = nil) throws {
    let dark = NSAppearance(named: .darkAqua)!
    let styledView = view
        .environment(\.colorScheme, .dark)
        .environment(\.controlActiveState, .key)
    let hosting = NSHostingView(rootView: styledView)
    hosting.appearance = dark

    let targetWidth = width ?? hosting.fittingSize.width
    hosting.frame = NSRect(x: 0, y: 0, width: targetWidth, height: height ?? 1000)
    hosting.layoutSubtreeIfNeeded()
    let fitted = hosting.fittingSize
    let finalSize = NSSize(
        width: width ?? ceil(fitted.width),
        height: height ?? ceil(fitted.height)
    )
    hosting.frame = NSRect(origin: .zero, size: finalSize)

    // Host inside a hidden offscreen window so AppKit controls draw in active key state.
    let window = NSWindow(
        contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: finalSize),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.appearance = dark
    window.backgroundColor = .clear
    window.isOpaque = false
    window.contentView = hosting
    window.displayIfNeeded()
    hosting.layoutSubtreeIfNeeded()

    // Let SwiftUI run one layout pass on the main runloop.
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    hosting.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    let scale: CGFloat = 2.0
    let pxW = Int(ceil(finalSize.width * scale))
    let pxH = Int(ceil(finalSize.height * scale))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "CaptureScreenshots", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not allocate bitmap"])
    }
    rep.size = finalSize

    dark.performAsCurrentDrawingAppearance {
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
    }

    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "CaptureScreenshots", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not encode PNG"])
    }
    try pngData.write(to: outputURL, options: .atomic)
    window.orderOut(nil)
}

@main
enum CaptureScreenshots {
    static func main() {
        guard CommandLine.arguments.count >= 2 else {
            fputs("Usage: CaptureScreenshots <output-dir>\n", stderr)
            exit(1)
        }
        let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try! FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: .darkAqua)

        let now = Date()
        var status = StatusData()
        status.isKnown = true
        status.lastCheckedAt = now
        status.ssoStartUrl = "https://acme-cloud.awsapps.com/start"
        status.ssoRegion = "eu-west-1"
        status.ssoSessionName = "keyfob"
        status.ssoStatus = .active
        status.ssoRefreshable = true
        status.ssoExpiresAt = now.addingTimeInterval(3 * 3600 + 42 * 60)
        status.ssoRemainingStr = "3h 42m"
        status.overallStatus = .active
        status.defaultProfile = "sandbox"
        status.profiles = [
            ProfileInfo(
                name: "sandbox",
                accountId: "111111111111",
                roleName: "PowerUserAccess",
                enabled: true,
                expirationDate: now.addingTimeInterval(7 * 3600 + 54 * 60),
                expirationStr: "7h 54m",
                status: .active
            ),
            ProfileInfo(
                name: "dev-app",
                accountId: "222222222222",
                roleName: "PowerUserAccess",
                enabled: true,
                expirationDate: now.addingTimeInterval(7 * 3600 + 54 * 60),
                expirationStr: "7h 54m",
                status: .active
            ),
            ProfileInfo(
                name: "staging-app",
                accountId: "333333333333",
                roleName: "PowerUserAccess",
                enabled: true,
                expirationDate: now.addingTimeInterval(7 * 3600 + 54 * 60),
                expirationStr: "7h 54m",
                status: .active
            ),
            ProfileInfo(
                name: "prod-app",
                accountId: "444444444444",
                roleName: "ReadOnlyAccess",
                enabled: true,
                expirationDate: now.addingTimeInterval(7 * 3600 + 54 * 60),
                expirationStr: "7h 54m",
                status: .active
            ),
            ProfileInfo(
                name: "data-analytics",
                accountId: "555555555555",
                roleName: "ReadOnlyAccess",
                enabled: true,
                expirationDate: now.addingTimeInterval(7 * 3600 + 54 * 60),
                expirationStr: "7h 54m",
                status: .active
            ),
            ProfileInfo(
                name: "security-audit",
                accountId: "666666666666",
                roleName: "SecurityAudit",
                enabled: false,
                expirationDate: nil,
                expirationStr: "Disabled",
                status: .disabled
            ),
        ]

        let discovery = DiscoveryReport(
            sso_start_url: "https://acme-cloud.awsapps.com/start",
            sso_region: "eu-west-1",
            sso_session_name: "keyfob",
            cached: true,
            cached_at: ISO8601DateFormatter().string(from: now.addingTimeInterval(-14 * 60)),
            accounts: [
                DiscoveryAccount(
                    account_id: "111111111111",
                    account_name: "Sandbox",
                    email_address: "sandbox@example.com",
                    roles: [DiscoveryRole(role_name: "PowerUserAccess", suggested_profile: "sandbox")]
                ),
                DiscoveryAccount(
                    account_id: "700000000001",
                    account_name: "Network Hub",
                    email_address: "network@example.com",
                    roles: [
                        DiscoveryRole(role_name: "NetworkAdministrator", suggested_profile: "network-hub-admin"),
                        DiscoveryRole(role_name: "ReadOnlyAccess", suggested_profile: "network-hub-readonly"),
                    ]
                ),
                DiscoveryAccount(
                    account_id: "700000000002",
                    account_name: "Billing & FinOps",
                    email_address: "finops@example.com",
                    roles: [DiscoveryRole(role_name: "BillingReadOnly", suggested_profile: "billing-finops")]
                ),
                DiscoveryAccount(
                    account_id: "700000000003",
                    account_name: "Payments Dev",
                    email_address: "payments-dev@example.com",
                    roles: [DiscoveryRole(role_name: "PowerUserAccess", suggested_profile: "payments-dev")]
                ),
                DiscoveryAccount(
                    account_id: "700000000004",
                    account_name: "Payments Prod",
                    email_address: "payments-prod@example.com",
                    roles: [DiscoveryRole(role_name: "ReadOnlyAccess", suggested_profile: "payments-prod")]
                ),
                DiscoveryAccount(
                    account_id: "700000000005",
                    account_name: "Shared DNS",
                    email_address: "dns@example.com",
                    roles: [DiscoveryRole(role_name: "DNSAdministrator", suggested_profile: "shared-dns")]
                ),
            ]
        )

        ConfigManager.shared.quickRenewProfileName = "sandbox"
        ConfigManager.shared.autoRenewEnabled = true
        KeyfobBackend.shared.applySyntheticStateForTesting(status: status, discoveryReport: discovery)

        do {
            // 1. Menu-bar Popover
            let popVM = PopoverViewModel()
            let popActions = PopoverActions(
                onClose: {}, onOpenSetupWizard: {}, onOpenProfiles: {},
                onOpenAddProfile: {}, onOpenPreferences: {}, onOpenLogs: {},
                onOpenDoctor: {}, onChooseCLI: {}, onStopLockHolder: { _ in }, onQuit: {}
            )
            let popoverFramed = WindowChromeFrame(title: nil, cornerRadius: 12) {
                PopoverView(vm: popVM, actions: popActions)
            }
            try renderToRetinaPNG(popoverFramed, to: outDir.appendingPathComponent("popover.png"))

            // 2. Manage Profiles Window
            let manageVM = ManageProfilesViewModel()
            let manageFramed = WindowChromeFrame(title: "Manage AWS Profiles", cornerRadius: 11) {
                ManageProfilesView(
                    vm: manageVM,
                    onAddProfile: {},
                    onDiscoverAccounts: {},
                    onCleanupAWSFiles: {},
                    onConfirmRemove: { _ in }
                )
                .frame(width: 960, height: 500)
            }
            try renderToRetinaPNG(manageFramed, to: outDir.appendingPathComponent("manage-profiles.png"))

            // 3. Add AWS Profile (From Cached AWS SSO)
            let addVM = AddProfileViewModel(hasSSOConfigured: true)
            var candidates = AddProfileViewModel.buildCandidates(from: discovery, existingProfiles: status.profiles)
            if let idx = candidates.firstIndex(where: { $0.profileName == "network-hub-admin" }) {
                candidates[idx].selected = true
            }
            addVM.candidates = candidates
            addVM.cacheInfoText = "Cached 14m ago"
            let addFramed = WindowChromeFrame(title: "Add AWS Profile", cornerRadius: 11) {
                AddProfileView(vm: addVM, onDismiss: {})
            }
            try renderToRetinaPNG(addFramed, to: outDir.appendingPathComponent("add-profile.png"))

            print("Captured screenshots to \(outDir.path)")
        } catch {
            fputs("Screenshot capture failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
