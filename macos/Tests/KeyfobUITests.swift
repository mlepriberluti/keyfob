import Foundation
import AppKit
import SwiftUI

private var failures = 0
private var checks = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    checks += 1
    if !condition() {
        failures += 1
        fputs("FAIL [line \(line)]: \(message)\n", stderr)
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", line: Int = #line) {
    checks += 1
    if actual != expected {
        failures += 1
        let suffix = message.isEmpty ? "" : " (\(message))"
        fputs("FAIL [line \(line)]: expected \(expected), got \(actual)\(suffix)\n", stderr)
    }
}

private func measureView<V: View>(_ view: V, proposedWidth: CGFloat? = nil) -> NSSize {
    let hosting = NSHostingView(rootView: view)
    if let w = proposedWidth {
        hosting.frame = NSRect(x: 0, y: 0, width: w, height: 1000)
    }
    hosting.layoutSubtreeIfNeeded()
    let size = hosting.fittingSize
    return size
}

private func noopPopoverActions() -> PopoverActions {
    PopoverActions(
        onClose: {},
        onOpenSetupWizard: {},
        onOpenProfiles: {},
        onOpenAddProfile: {},
        onOpenPreferences: {},
        onOpenLogs: {},
        onOpenDoctor: {},
        onChooseCLI: {},
        onStopLockHolder: { _ in },
        onQuit: {}
    )
}

private func makeSyntheticStatus(
    profileCount: Int,
    longNames: Bool = false,
    defaultIndex: Int? = 0,
    now: Date = Date()
) -> StatusData {
    var status = StatusData()
    status.isKnown = true
    status.lastCheckedAt = now
    status.ssoStartUrl = "https://acme.awsapps.com/start"
    status.ssoRegion = "eu-west-1"
    status.ssoSessionName = "keyfob"
    status.ssoStatus = .active
    status.ssoRefreshable = true
    status.ssoExpiresAt = now.addingTimeInterval(3 * 3600 + 25 * 60)
    status.ssoRemainingStr = "3h 25m"
    status.overallStatus = .active

    var list: [ProfileInfo] = []
    for idx in 0..<profileCount {
        let name: String
        let role: String
        if longNames {
            name = String(format: "org-production-extremely-long-workload-account-name-%04d-admin", idx)
            role = "AWSReservedSSO_CloudPlatformAdministratorExtendedRoleName"
        } else {
            name = String(format: "workload-%03d", idx)
            role = idx % 2 == 0 ? "PowerUserAccess" : "ReadOnlyAccess"
        }
        let enabled = (idx % 12 != 11)
        list.append(
            ProfileInfo(
                name: name,
                accountId: String(format: "%012d", 100_000_000_000 + idx),
                roleName: role,
                enabled: enabled,
                expirationDate: enabled ? now.addingTimeInterval(7 * 3600 + 45 * 60) : nil,
                expirationStr: enabled ? "7h 45m" : "Disabled",
                status: enabled ? .active : .disabled
            )
        )
    }
    status.profiles = list
    if let dIdx = defaultIndex, dIdx < list.count {
        status.defaultProfile = list[dIdx].name
    }
    return status
}

private func makeSyntheticDiscoveryReport(accountCount: Int) -> DiscoveryReport {
    let accounts: [DiscoveryAccount] = (0..<accountCount).map { idx in
        let id = String(format: "%012d", 100_000_000_000 + idx)
        return DiscoveryAccount(
            account_id: id,
            account_name: String(format: "Workload %03d", idx),
            email_address: "aws-\(idx)@example.com",
            roles: [
                DiscoveryRole(
                    role_name: "PowerUserAccess",
                    suggested_profile: String(format: "workload-%03d-poweruser", idx)
                ),
                DiscoveryRole(
                    role_name: "ReadOnlyAccess",
                    suggested_profile: String(format: "workload-%03d-readonly", idx)
                ),
            ]
        )
    }
    return DiscoveryReport(
        sso_start_url: "https://acme.awsapps.com/start",
        sso_region: "eu-west-1",
        sso_session_name: "keyfob",
        cached: true,
        cached_at: "2026-12-30T11:45:00Z",
        accounts: accounts
    )
}

@main
enum KeyfobUITests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let backend = KeyfobBackend.shared

        // 1. First-run welcome / missing config state
        do {
            backend.applySyntheticStateForTesting(
                status: StatusData.unavailable(reason: "accounts.yaml missing", configMissing: true)
            )
            let vm = PopoverViewModel()
            let size = measureView(PopoverView(vm: vm, actions: noopPopoverActions()))
            expectEqual(Int(round(size.width)), 416, "Welcome popover width must stay 416pt")
            expect(size.height >= 160 && size.height <= 360, "Welcome popover height reasonable (got \(size.height))")
        }

        // 2. Typical 6-profile state (un-scrolled)
        do {
            backend.applySyntheticStateForTesting(status: makeSyntheticStatus(profileCount: 6))
            let vm = PopoverViewModel()
            let size = measureView(PopoverView(vm: vm, actions: noopPopoverActions()))
            expectEqual(Int(round(size.width)), 416, "6-profile popover width must stay 416pt")
            expect(size.height >= 400 && size.height <= 640, "6-profile popover height reasonable (got \(size.height))")
        }

        // 3. Un-scrolled boundary: 10 profiles must still fit on a 13" MacBook Air
        do {
            backend.applySyntheticStateForTesting(status: makeSyntheticStatus(profileCount: 10))
            let vm = PopoverViewModel()
            let size = measureView(PopoverView(vm: vm, actions: noopPopoverActions()))
            expectEqual(Int(round(size.width)), 416, "10-profile popover width must stay 416pt")
            expect(size.height <= 740, "10-profile un-scrolled popover must fit 13-inch display (got \(size.height))")
        }

        // 4. Scale stress test: 250 profiles in JSON parser + PopoverView + inline search
        do {
            let now = AWSParser.shared.parseISO8601Date("2026-12-30T12:00:00Z")!
            var jsonProfiles: [[String: Any]] = []
            for idx in 0..<250 {
                jsonProfiles.append([
                    "name": String(format: "workload-%03d", idx),
                    "account_id": String(format: "%012d", 100_000_000_000 + idx),
                    "role_name": "ReadOnlyAccess",
                    "enabled": true,
                    "credentials_expiration": "2026-12-30T20:00:00Z",
                ])
            }
            let payload: [String: Any] = [
                "sso": [
                    "start_url": "https://acme.awsapps.com/start",
                    "region": "eu-west-1",
                    "valid": true,
                    "expires_at": "2026-12-30T18:00:00Z",
                    "session_name": "keyfob",
                    "refreshable": true,
                ],
                "default_profile": "workload-000",
                "profiles": jsonProfiles,
            ]
            let data = try! JSONSerialization.data(withJSONObject: payload)
            let start = CFAbsoluteTimeGetCurrent()
            let parsed = AWSParser.shared.parsePythonStatusJSON(data, now: now, warningThresholdSeconds: 1800)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            expect(parsed != nil, "250-profile status JSON decodes")
            expectEqual(parsed?.profiles.count, 250, "all 250 profiles decoded")
            expect(elapsed < 1.0, "250-profile JSON parse should finish < 1s (took \(elapsed)s)")

            backend.applySyntheticStateForTesting(status: parsed!)
            let vm = PopoverViewModel()
            let size = measureView(PopoverView(vm: vm, actions: noopPopoverActions()))
            expectEqual(Int(round(size.width)), 416, "250-profile popover width must stay 416pt")
            expect(size.height <= 700, "250-profile popover must stay bounded (got \(size.height))")

            // Inline search narrowing 250 profiles down to 1 match shrinks cleanly.
            vm.searchText = "workload-042"
            let filteredSize = measureView(PopoverView(vm: vm, actions: noopPopoverActions()))
            expectEqual(Int(round(filteredSize.width)), 416, "Filtered popover width stays 416pt")
            expect(filteredSize.height < size.height, "Filtered 1-match popover is shorter than full 250-profile scroll view")
        }

        // 5. Extreme 64-char profile names + long role names must never widen PopoverView
        do {
            backend.applySyntheticStateForTesting(
                status: makeSyntheticStatus(profileCount: 8, longNames: true, defaultIndex: 0)
            )
            let vm = PopoverViewModel()
            let size = measureView(PopoverView(vm: vm, actions: noopPopoverActions()))
            expectEqual(Int(round(size.width)), 416, "64-char profile names must not widen popover beyond 416pt")
        }

        // 6. Expired SSO + lock contention banners stay bounded
        do {
            var expired = makeSyntheticStatus(profileCount: 4)
            expired.ssoStatus = .expired
            expired.ssoRefreshable = false
            expired.overallStatus = .expired
            backend.applySyntheticStateForTesting(
                status: expired,
                signInRequired: true,
                lockContendedSince: Date().addingTimeInterval(-180),
                lockHolders: [LockHolder(pid: 99999, command: "keyfob renew", ownedByUs: true)]
            )
            let vm = PopoverViewModel()
            let size = measureView(PopoverView(vm: vm, actions: noopPopoverActions()))
            expectEqual(Int(round(size.width)), 416, "Banner state popover width must stay 416pt")
            expect(size.height <= 760, "Banner state popover height stays reasonable (got \(size.height))")
        }

        // 7. ManageProfilesView lays out 250 profiles cleanly
        do {
            backend.applySyntheticStateForTesting(status: makeSyntheticStatus(profileCount: 250))
            let vm = ManageProfilesViewModel()
            let view = ManageProfilesView(
                vm: vm,
                onAddProfile: {},
                onDiscoverAccounts: {},
                onConfirmRemove: { _ in }
            )
            let size = measureView(view, proposedWidth: 920)
            expect(size.width >= 880, "ManageProfilesView respects minWidth 880 (got \(size.width))")
            expect(size.height >= 460, "ManageProfilesView respects minHeight 460 (got \(size.height))")
        }

        // 8. AddProfileView + candidate builder with 250 roles (10 already added)
        do {
            let existing = makeSyntheticStatus(profileCount: 10).profiles
            let report = makeSyntheticDiscoveryReport(accountCount: 125) // 250 roles
            let rows = AddProfileViewModel.buildCandidates(from: report, existingProfiles: existing)
            expectEqual(rows.count, 250, "buildCandidates produces all 250 roles")
            expectEqual(rows.filter(\.alreadyAdded).count, 10, "10 matching (accountId, roleName) pairs flagged alreadyAdded")
            expectEqual(rows.filter(\.selected).count, 0, "no candidates pre-selected by default")

            let vm = AddProfileViewModel(hasSSOConfigured: true)
            vm.candidates = rows
            vm.cacheInfoText = "Cached 12m ago"
            let size = measureView(AddProfileView(vm: vm, onDismiss: {}))
            expectEqual(Int(round(size.width)), 600, "AddProfileView width is 600pt")
            expectEqual(Int(round(size.height)), 470, "AddProfileView height is 470pt")
        }

        // 9. SetupWizardViewModel smart selection defaults for small vs 250-role orgs
        do {
            let bigReport = makeSyntheticDiscoveryReport(accountCount: 125) // 250 roles
            let freshBig = SetupWizardViewModel.buildItems(
                from: bigReport, existingProfiles: [], hasExistingConfig: false
            )
            expectEqual(freshBig.count, 250, "250 roles built")
            expectEqual(freshBig.filter(\.selected).count, 0, "large fresh org (>10 roles) starts with 0 selected")

            let smallReport = makeSyntheticDiscoveryReport(accountCount: 3) // 6 roles
            let freshSmall = SetupWizardViewModel.buildItems(
                from: smallReport, existingProfiles: [], hasExistingConfig: false
            )
            expectEqual(freshSmall.filter(\.selected).count, 6, "small fresh org (<=10 roles) pre-selects all")

            let existing = makeSyntheticStatus(profileCount: 12).profiles // 11 enabled, 1 disabled
            let updateItems = SetupWizardViewModel.buildItems(
                from: bigReport, existingProfiles: existing, hasExistingConfig: true
            )
            expectEqual(updateItems.filter(\.isExisting).count, 12, "12 existing profiles matched")
            expectEqual(
                updateItems.filter(\.selected).count,
                11,
                "updating existing config pre-selects ONLY existing enabled profiles, never 238 new ones"
            )
        }

        // 10. PreferencesView tabs & home path abbreviation
        do {
            let fakeHomePath = (NSHomeDirectory() as NSString).appendingPathComponent(".config/keyfob/accounts.yaml")
            expectEqual(
                ConfigManager.abbreviateHomePath(fakeHomePath),
                "~/.config/keyfob/accounts.yaml",
                "abbreviateHomePath hides local username"
            )
            expectEqual(
                ConfigManager.abbreviateHomePath("/opt/homebrew/bin/keyfob"),
                "/opt/homebrew/bin/keyfob",
                "abbreviateHomePath preserves non-home paths"
            )

            let vm = PreferencesViewModel()
            for tab in SettingsTab.allCases {
                vm.selectedTab = tab
                let size = measureView(PreferencesView(vm: vm, onChooseCLI: {}, onResetCredentials: {}))
                expectEqual(Int(round(size.width)), 550, "Settings \(tab.rawValue) width is 550pt")
                expectEqual(Int(round(size.height)), 505, "Settings \(tab.rawValue) height is 505pt")
            }
        }

        if failures > 0 {
            fputs("\n\(failures) of \(checks) KeyfobApp UI & scale checks FAILED.\n", stderr)
            exit(1)
        }
        print("All \(checks) KeyfobApp UI & scale checks passed.")
    }
}
