# Changelog

All notable changes to `keyfob` will be documented here.

## [0.1.0] - 2026-12-30

### Added
- Standalone Python CLI (`keyfob`) supporting AWS IAM Identity Center OIDC device-authorization login, silent refresh-token renewal, concurrent per-thread STS credential fetching, atomic `0600` credential/config writes, and cross-platform file locking.
- `keyfob discover` (with 24-hour local cache and `--refresh`), `keyfob init`, `keyfob set-default <profile> | --clear` (mirroring credentials into AWS `[default]` safely), `keyfob remove-profile`, and `keyfob doctor --json`.
- Custom/corporate CA bundle merging with standard roots and fail-closed TLS verification.
- Native macOS 13+ SwiftUI menu-bar app (`Keyfob.app`) with SF Symbol status icons, compact timer display, one-click AWS `[default]` profile switching, quick single-account adding from cached SSO discovery, first-run Setup & Account Discovery wizard, Manage Profiles window, Doctor diagnostics viewer, sticky-scroll Log viewer, 3-tab Settings, and sleep/wake + network reconnection observers.
- Universal (`arm64` + `x86_64`) build script (`macos/build.sh`), drag-to-Applications DMG packager (`macos/package_dmg.sh`), `Package.swift`, headless SwiftUI layout/scale tests (including 250-profile stress checks), and GitHub Actions CI & Release workflows.
