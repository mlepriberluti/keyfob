# Changelog

All notable changes to `keyfob` will be documented here.

## [0.2.0] - 2026-12-30

### Added
- Multi-tenant AWS IAM Identity Center support (`tenants:` in `accounts.yaml`, 100% backwards-compatible with single-tenant configs) with `keyfob add-tenant`, `keyfob remove-tenant`, `keyfob set-ca-bundle`, `--tenant` filtering on `renew`/`login`/`discover`/`add-profile`, per-tenant discovery caching, and global or per-tenant `ca_bundle` scoping (inherit global, custom PEM per tenant, or `ca_bundle: false` opt-out).
- Multi-tenant macOS UI in `Keyfob.app`: per-tenant SSO rows with individual Sign-In actions and tenant filter chips in the popover (zero extra chrome for single-tenant users), tenant picker in Add Profile and Manage Profiles, `Add Another AWS SSO Tenant` wizard mode, and a **Settings → Tenants & TLS** tab.
- `keyfob cleanup` (`--list`, `--duplicates`, `--unmanaged`, `--remove`, `--prune-sso-sessions`, `--dry-run`, `--json`) to inspect and safely clean unmanaged profiles, duplicate account+role profiles, repeated INI sections, empty legacy managed blocks, and orphaned `[sso-session]` sections across `~/.aws/config` and `~/.aws/credentials`, with automatic `0600` backups in `~/.keyfob/backups/`.
- **Clean Up AWS CLI Files** window in `Keyfob.app` (accessible from Manage Profiles, Settings → Advanced, and the menu-bar right-click menu).
- `keyfob remove-profile` now also cleans the removed profile's sections from `~/.aws/config` and `~/.aws/credentials`.

### Fixed
- Eliminated horizontal toolbar clipping in `Manage AWS Profiles` (switched to a two-row action + filter header and flexible Profile column) and `Clean Up AWS CLI Files`, enforced by headless SwiftUI width assertions in CI.

## [0.1.0] - 2026-12-30

### Added
- Standalone Python CLI (`keyfob`) supporting AWS IAM Identity Center OIDC device-authorization login, silent refresh-token renewal, concurrent per-thread STS credential fetching, atomic `0600` credential/config writes, and cross-platform file locking.
- `keyfob discover` (with 24-hour local cache and `--refresh`), `keyfob init`, `keyfob set-default <profile> | --clear` (mirroring credentials into AWS `[default]` safely), `keyfob remove-profile`, and `keyfob doctor --json`.
- Custom/corporate CA bundle merging with standard roots and fail-closed TLS verification.
- Native macOS 13+ SwiftUI menu-bar app (`Keyfob.app`) with SF Symbol status icons, compact timer display, one-click AWS `[default]` profile switching, quick single-account adding from cached SSO discovery, first-run Setup & Account Discovery wizard, Manage Profiles window, Doctor diagnostics viewer, sticky-scroll Log viewer, 3-tab Settings, and sleep/wake + network reconnection observers.
- Universal (`arm64` + `x86_64`) build script (`macos/build.sh`), drag-to-Applications DMG packager (`macos/package_dmg.sh`), `Package.swift`, headless SwiftUI layout/scale tests (including 250-profile stress checks), and GitHub Actions CI & Release workflows.
