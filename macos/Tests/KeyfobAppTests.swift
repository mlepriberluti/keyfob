import Foundation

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

@main
enum KeyfobAppTests {
    static func main() {
        let baseNow = AWSParser.shared.parseISO8601Date("2026-12-30T12:00:00Z")!

        // Formatting
        expectEqual(
            AWSParser.shared.formatTimeRemaining(expiry: baseNow.addingTimeInterval(45), now: baseNow),
            "<1m"
        )
        expectEqual(
            AWSParser.shared.formatTimeRemaining(expiry: baseNow.addingTimeInterval(135 * 60), now: baseNow),
            "2h 15m"
        )
        expectEqual(
            AWSParser.shared.formatTimeRemaining(expiry: baseNow.addingTimeInterval(-5), now: baseNow),
            "EXPIRED"
        )
        expectEqual(
            AWSParser.shared.formatCompactTimeRemaining(expiry: baseNow.addingTimeInterval(45), now: baseNow),
            "<1m"
        )
        expectEqual(
            AWSParser.shared.formatCompactTimeRemaining(expiry: baseNow.addingTimeInterval(45 * 60), now: baseNow),
            "45m"
        )
        expectEqual(
            AWSParser.shared.formatCompactTimeRemaining(expiry: baseNow.addingTimeInterval(135 * 60), now: baseNow),
            "2h"
        )
        expectEqual(
            AWSParser.shared.formatCompactTimeRemaining(expiry: baseNow.addingTimeInterval(26 * 3600), now: baseNow),
            "1d"
        )
        expectEqual(
            AWSParser.shared.formatCompactTimeRemaining(expiry: baseNow.addingTimeInterval(-10), now: baseNow),
            "Expired"
        )

        // Status JSON parsing & overall health
        do {
            let json = """
            {
              "sso": {
                "start_url": "https://example.awsapps.com/start",
                "region": "eu-west-1",
                "valid": true,
                "expires_at": "2026-12-30T18:00:00Z",
                "session_name": "keyfob",
                "refreshable": true
              },
              "default_profile": "dev",
              "profiles": [
                {
                  "name": "dev",
                  "account_id": "111111111111",
                  "role_name": "PowerUserAccess",
                  "enabled": true,
                  "credentials_expiration": "2026-12-30T20:00:00Z"
                },
                {
                  "name": "prod",
                  "account_id": "222222222222",
                  "role_name": "ReadOnlyAccess",
                  "enabled": false,
                  "credentials_expiration": null
                }
              ]
            }
            """.data(using: .utf8)!
            let parsed = AWSParser.shared.parsePythonStatusJSON(json, now: baseNow, warningThresholdSeconds: 1800)
            expect(parsed != nil, "valid status JSON should decode")
            expectEqual(parsed?.overallStatus, .active)
            expectEqual(parsed?.defaultProfile, "dev")
            expectEqual(parsed?.nextExpiration(now: baseNow)?.label, "SSO session")
        }

        do {
            let json = """
            {
              "sso": {
                "start_url": "https://example.awsapps.com/start",
                "region": "eu-west-1",
                "valid": true,
                "expires_at": "2026-12-30T18:00:00Z",
                "refreshable": true
              },
              "profiles": [
                {
                  "name": "missing-creds",
                  "account_id": "111111111111",
                  "role_name": "Role",
                  "enabled": true,
                  "credentials_expiration": null
                }
              ]
            }
            """.data(using: .utf8)!
            let parsed = AWSParser.shared.parsePythonStatusJSON(json, now: baseNow, warningThresholdSeconds: 1800)
            expectEqual(parsed?.overallStatus, .warning)
        }

        do {
            let json = """
            {
              "sso": {
                "start_url": "https://example.awsapps.com/start",
                "region": "eu-west-1",
                "valid": true,
                "expires_at": "2026-12-30T18:00:00Z",
                "refreshable": true
              },
              "profiles": [
                {
                  "name": "bad-ts",
                  "account_id": "111111111111",
                  "role_name": "Role",
                  "enabled": true,
                  "credentials_expiration": "not-a-timestamp"
                }
              ]
            }
            """.data(using: .utf8)!
            let parsed = AWSParser.shared.parsePythonStatusJSON(json, now: baseNow, warningThresholdSeconds: 1800)
            expectEqual(parsed?.overallStatus, .unknownExpiry)
        }

        // Doctor & Discovery JSON decoding
        do {
            let doctorJSON = """
            {
              "ok": false,
              "checks": [
                {"name": "Python", "ok": true, "fatal": true, "detail": "3.13.0"},
                {"name": "accounts.yaml", "ok": false, "fatal": true, "detail": "missing"}
              ]
            }
            """.data(using: .utf8)!
            let report = AWSParser.shared.parseDoctorJSON(doctorJSON)
            expectEqual(report?.ok, false)
            expectEqual(report?.checks.count, 2)
        }

        do {
            let discoveryJSON = """
            {
              "sso_start_url": "https://example.awsapps.com/start",
              "sso_region": "eu-west-1",
              "sso_session_name": "keyfob",
              "cached": true,
              "cached_at": "2026-12-30T11:30:00Z",
              "accounts": [
                {
                  "account_id": "111111111111",
                  "account_name": "Dev Sandbox",
                  "email_address": "dev@example.com",
                  "roles": [
                    {"role_name": "PowerUserAccess", "suggested_profile": "dev-sandbox"}
                  ]
                }
              ]
            }
            """.data(using: .utf8)!
            let report = AWSParser.shared.parseDiscoveryJSON(discoveryJSON)
            expectEqual(report?.accounts.count, 1)
            expectEqual(report?.cached, true)
            expectEqual(report?.cached_at, "2026-12-30T11:30:00Z")
            expectEqual(report?.accounts.first?.roles.first?.suggested_profile, "dev-sandbox")
        }

        // AWS Files Cleanup JSON decoding
        do {
            let auditJSON = """
            {
              "config_path": "~/.aws/config",
              "credentials_path": "~/.aws/credentials",
              "profiles": [
                {
                  "name": "legacy-dev",
                  "managed": false,
                  "in_config": true,
                  "in_credentials": true,
                  "config_occurrences": 1,
                  "credentials_occurrences": 1,
                  "account_id": "111111111111",
                  "role_name": "PowerUserAccess",
                  "sso_session": "old",
                  "has_static_keys": true,
                  "duplicate_of": "dev",
                  "duplicate_section": false,
                  "is_default": false,
                  "managed_default_source": null
                }
              ],
              "orphaned_sso_sessions": ["old"]
            }
            """.data(using: .utf8)!
            let audit = AWSParser.shared.parseAWSFilesAuditJSON(auditJSON)
            expectEqual(audit?.profiles.count, 1)
            expectEqual(audit?.profiles.first?.duplicate_of, "dev")
            expectEqual(audit?.profiles.first?.filesSummary, "config + credentials")
            expectEqual(audit?.orphaned_sso_sessions, ["old"])

            let cleanupJSON = """
            {
              "removed_from_config": ["legacy-dev"],
              "removed_from_credentials": ["legacy-dev"],
              "deduplicated_config": [],
              "deduplicated_credentials": [],
              "pruned_sso_sessions": ["old"],
              "removed_from_accounts": [],
              "config_backup": "/tmp/config.bak",
              "credentials_backup": "/tmp/creds.bak",
              "changed": true,
              "dry_run": false
            }
            """.data(using: .utf8)!
            let cleaned = AWSParser.shared.parseAWSFilesCleanupJSON(cleanupJSON)
            expectEqual(cleaned?.changed, true)
            expectEqual(cleaned?.pruned_sso_sessions, ["old"])
        }

        // Multi-tenant status JSON decoding & nextExpiration
        do {
            let multiJSON = """
            {
              "sso": {
                "start_url": "https://work.awsapps.com/start",
                "region": "eu-west-1",
                "valid": true,
                "expires_at": "2026-12-30T18:00:00Z",
                "session_name": "keyfob-work",
                "refreshable": true
              },
              "tenants": [
                {
                  "name": "work",
                  "start_url": "https://work.awsapps.com/start",
                  "region": "eu-west-1",
                  "session_name": "keyfob-work",
                  "valid": true,
                  "expires_at": "2026-12-30T18:00:00Z",
                  "refreshable": true,
                  "ca_bundle": null,
                  "ca_bundle_mode": "inherit"
                },
                {
                  "name": "personal",
                  "start_url": "https://personal.awsapps.com/start",
                  "region": "us-east-1",
                  "session_name": "keyfob-personal",
                  "valid": false,
                  "expires_at": null,
                  "refreshable": false,
                  "ca_bundle": null,
                  "ca_bundle_mode": "none"
                }
              ],
              "global_ca_bundle": "/etc/ssl/corp.pem",
              "default_profile": "work-dev",
              "profiles": [
                {
                  "name": "work-dev",
                  "tenant": "work",
                  "account_id": "111111111111",
                  "role_name": "PowerUserAccess",
                  "enabled": true,
                  "credentials_expiration": "2026-12-30T20:00:00Z"
                },
                {
                  "name": "personal-lab",
                  "tenant": "personal",
                  "account_id": "222222222222",
                  "role_name": "AdministratorAccess",
                  "enabled": true,
                  "credentials_expiration": null
                }
              ]
            }
            """.data(using: .utf8)!
            let parsed = AWSParser.shared.parsePythonStatusJSON(multiJSON, now: baseNow, warningThresholdSeconds: 1800)
            expectEqual(parsed?.isMultiTenant, true)
            expectEqual(parsed?.tenants.count, 2)
            expectEqual(parsed?.globalCABundle, "/etc/ssl/corp.pem")
            expectEqual(parsed?.tenantsNeedingLogin.map(\.name), ["personal"])
            expectEqual(parsed?.hasAnyValidOrRefreshableTenant, true)
            expectEqual(parsed?.profiles.first(where: { $0.name == "personal-lab" })?.tenant, "personal")
            expectEqual(parsed?.nextExpiration(now: baseNow)?.label, "SSO (work)")
        }

        // Log trimming & redaction
        do {
            let longLog = (1...20).map { "line-\($0)-payload" }.joined(separator: "\n") + "\n"
            let trimmed = ProcessRunner.trimLogPreservingLines(longLog, highWater: 100, keep: 80)
            expect(trimmed.hasPrefix("line-"), "trimmed log must start on line boundary")
            expect(trimmed.hasSuffix("line-20-payload\n"), "trimmed log must keep tail")

            let redacted = LogRedactor.redact("aws_access_key_id=AKIAIOSFODNN7EXAMPLE secret_key: mysecret123")
            expect(!redacted.contains("AKIAIOSFODNN7EXAMPLE"), "AKIA key redacted")
            expect(!redacted.contains("mysecret123"), "secret key redacted")
        }

        // Exit codes & Menu bar renderer
        expectEqual(KeyfobExit.from(5), .dependencyMissing)
        expectEqual(KeyfobExit.from(130)?.isCancelled, true)
        expectEqual(KeyfobExit.from(7)?.isTransient, true)

        do {
            var status = StatusData()
            status.isKnown = true
            status.ssoStatus = .active
            status.overallStatus = .active
            status.ssoExpiresAt = baseNow.addingTimeInterval(135 * 60)

            let compact = MenuBarIconRenderer.presentation(
                status: status, activeOperation: nil, signInRequired: false,
                lockContendedSince: nil, displayStyle: .compactTimer, now: baseNow
            )
            expectEqual(compact.title, "2h")
            expect(compact.tooltip.contains("SSO session"), "tooltip names next expiry")

            let full = MenuBarIconRenderer.presentation(
                status: status, activeOperation: nil, signInRequired: false,
                lockContendedSince: nil, displayStyle: .fullTimer, now: baseNow
            )
            expectEqual(full.title, "2h 15m")

            let iconOnly = MenuBarIconRenderer.presentation(
                status: status, activeOperation: nil, signInRequired: false,
                lockContendedSince: nil, displayStyle: .iconOnly, now: baseNow
            )
            expectEqual(iconOnly.title, "")

            let setup = MenuBarIconRenderer.presentation(
                status: StatusData.unavailable(reason: "missing", configMissing: true),
                activeOperation: nil, signInRequired: false,
                lockContendedSince: nil, displayStyle: .compactTimer, now: baseNow
            )
            expectEqual(setup.title, "Setup")
        }

        if failures > 0 {
            fputs("\n\(failures) of \(checks) KeyfobApp Swift checks FAILED.\n", stderr)
            exit(1)
        }
        print("All \(checks) KeyfobApp Swift checks passed.")
    }
}
