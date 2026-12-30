# keyfob

A small AWS IAM Identity Center (SSO) credential helper and macOS menu-bar app.

> **A quick note up front:** There are many mature, widely used tools in this space — [aws-vault](https://github.com/99designs/aws-vault), [Granted](https://github.com/common-fate/granted), [Leapp](https://github.com/Noovolari/leapp), [aws-sso-cli](https://github.com/synfinatic/aws-sso-cli), and the AWS CLI v2 itself. `keyfob` is not trying to replace them or claim to be the best option. It is a lightweight, opinionated tool I built for my own workflow and decided to share in case it happens to fit yours too.

## What it does

`keyfob` signs in to AWS IAM Identity Center using the OIDC device-authorization flow (with refresh tokens, no `aws` CLI binary required), mints temporary role credentials for your configured accounts, and writes them as static keys into `~/.aws/credentials`.

That is mainly useful when you work across several AWS accounts and still use older SDKs, Terraform providers, JDBC drivers, or scripts that only read `aws_access_key_id` / `aws_secret_access_key` / `aws_session_token`.

It comes in two parts:

- **`keyfob` (Python CLI — macOS, Linux, Windows):** Holds all the logic, locking, TLS handling, and file writes.
- **`Keyfob.app` (macOS 13+ menu-bar app):** A thin Swift/SwiftUI wrapper around the CLI with a menu-bar popover, automatic background renewal, one-click AWS `[default]` switching, cached SSO account picker, profile manager, diagnostics view, and log viewer.

## Screenshots

*(Rendered with synthetic example accounts.)*

<p align="center">
  <img src="docs/screenshots/popover.png" alt="Keyfob menu-bar popover" width="380" />
</p>

<details>
<summary>More screenshots (Manage Profiles &amp; Cached SSO Account Picker)</summary>
<br />
<p align="center">
  <img src="docs/screenshots/manage-profiles.png" alt="Manage AWS Profiles window" width="760" />
</p>
<p align="center">
  <img src="docs/screenshots/add-profile.png" alt="Add AWS Profile from cached SSO accounts" width="560" />
</p>
</details>

## Install the CLI

Requires Python 3.10+.

```bash
# With uv
uv tool install git+https://github.com/mlepriberluti/keyfob

# Or with pipx
pipx install git+https://github.com/mlepriberluti/keyfob

# Or from a local clone in a virtualenv
git clone https://github.com/mlepriberluti/keyfob.git
cd keyfob
python3 -m venv .venv
.venv/bin/pip install -e ".[dev]"
```

## Quick start (CLI)

### Option 1: Auto-discover your accounts and roles

```bash
# Sign in via browser and list all accessible AWS accounts & roles
keyfob discover --start-url https://d-0000000000.awsapps.com/start --region eu-west-1
```

### Option 2: Write `accounts.yaml` manually

Copy [accounts.yaml.example](accounts.yaml.example) to `~/.config/keyfob/accounts.yaml` (or point `KEYFOB_CONFIG` anywhere you prefer):

```yaml
sso_start_url: https://d-0000000000.awsapps.com/start
sso_region: eu-west-1
profiles:
  - profile: dev
    account_id: "111111111111"   # keep quoted so YAML treats it as a string
    role_name: PowerUserAccess
    enabled: true
```

Then mint credentials:

```bash
keyfob renew
keyfob status
```

## CLI commands

| Command | Description |
|---|---|
| `keyfob discover [--tenant T] [--start-url URL --region REGION] [--refresh] [--json]` | Sign in (if needed) and list accessible AWS accounts and roles (cached per tenant for 24h; pass `--refresh` to re-fetch live) |
| `keyfob init --start-url URL --region REGION [--profiles-json FILE] [--force]` | Create or overwrite `accounts.yaml` |
| `keyfob add-tenant --name T --start-url URL --region REGION [--ca-bundle-config PEM \| --disable-ca-bundle]` | Add another IAM Identity Center tenant (preserving existing tenants and profiles) |
| `keyfob remove-tenant T` | Remove an SSO tenant and its profiles from `accounts.yaml` and AWS CLI files |
| `keyfob set-ca-bundle [--tenant T] (--path PEM \| --disable \| --inherit)` | Configure global or per-tenant custom CA bundle verification |
| `keyfob status [--json]` | Show SSO session state across all tenants, active `[default]` profile, and per-profile expiration |
| `keyfob renew [--tenant T] [--profile A B] [--dry-run]` | Refresh SSO tokens and write temporary credentials to `~/.aws/credentials` (mirroring `default_profile` to `[default]` if set) |
| `keyfob set-default <profile>` / `keyfob set-default --clear` | Mirror a profile's credentials into AWS `[default]` (or stop managing `[default]`) |
| `keyfob login [--tenant T]` | Force an interactive browser SSO login (for one tenant or all expired tenants) |
| `keyfob enable A B` / `keyfob disable A B` | Enable or disable profiles in `accounts.yaml` |
| `keyfob add-profile --name N --account-id ID --role R [--tenant T]` | Add a profile (or batch-append with `--profiles-json FILE`) to `accounts.yaml` |
| `keyfob remove-profile A [B ...]` | Remove profile(s) from `accounts.yaml`, `~/.aws/config`, and `~/.aws/credentials` |
| `keyfob cleanup --list \| --duplicates \| --unmanaged \| --remove A [...]` | Inspect and safely remove unmanaged/duplicate profiles, repeated sections, and orphaned `[sso-session]` blocks across `~/.aws/config` and `~/.aws/credentials` (auto-backs up to `~/.keyfob/backups/`; supports `--dry-run`) |
| `keyfob get-credentials --profile A` | Emit JSON for AWS `credential_process` |
| `keyfob reset [--yes]` | Clear local credentials, backups, discovery cache, and SSO token caches |
| `keyfob doctor [--json]` | Check Python, config, permissions, SSO refresh token, and TLS posture |

### Multiple SSO tenants & corporate TLS proxies

`keyfob` supports both single-tenant and multi-tenant `accounts.yaml` layouts (add a second tenant via `keyfob add-tenant` or **Settings → Tenants & TLS → Add SSO Tenant…**):

```yaml
ca_bundle: /path/to/corp-root.pem   # optional global default CA bundle
tenants:
  work:
    sso_start_url: https://org-a.awsapps.com/start
    sso_region: eu-west-1           # inherits global ca_bundle
  personal:
    sso_start_url: https://org-b.awsapps.com/start
    sso_region: us-east-1
    ca_bundle: false                # opt out of global ca_bundle (use standard public roots)
profiles:
  - profile: work-dev
    tenant: work
    account_id: "111111111111"
    role_name: PowerUserAccess
    enabled: true
  - profile: personal-lab
    tenant: personal
    account_id: "222222222222"
    role_name: AdministratorAccess
    enabled: true
```

Each tenant maintains its own `[sso-session ...]` block in `~/.aws/config`, its own refresh token cache, and its own 24h discovery cache. Custom CA bundles can be scoped globally (`ca_bundle:` at top level), per-tenant (`ca_bundle: /path/to/tenant.pem`), or disabled per-tenant (`ca_bundle: false`). `keyfob` merges custom PEMs with standard public roots and refuses to fall back to unverified TLS. Pass `--ca-bundle PATH` or `--no-ca-bundle` to override for a single run.

## macOS Menu-Bar App (`Keyfob.app`)

`Keyfob.app` requires macOS 13.0+ and the `keyfob` CLI installed (e.g. via `uv tool` or `pipx` in `~/.local/bin/keyfob`, Homebrew, or a custom path in Settings).

### Build from source (Command Line Tools only — no full Xcode needed)

```bash
./macos/build.sh
open macos/Keyfob.app
```

To package a drag-to-Applications `.dmg`:

```bash
./macos/package_dmg.sh
```

To start Keyfob at login (also toggleable inside **Settings → General**):

```bash
./macos/install_launch_agent.sh
# Remove with:
./macos/install_launch_agent.sh --uninstall
```

On first launch without an `accounts.yaml`, click the menu-bar icon and choose **Set Up & Discover Accounts…** to sign in and pick your accounts visually.

### Honest caveats about macOS signing

Builds default to ad-hoc signing (`codesign -s -`), since this personal project does not ship with an Apple Developer ID:

- **Gatekeeper:** Opening a downloaded `.dmg` on another Mac may require clearing quarantine (`xattr -dr com.apple.quarantine /Applications/Keyfob.app`).
- **Notification Center:** macOS often suppresses notifications for ad-hoc bundles. Keyfob checks delivery rather than failing silently and escalates blocking sign-in prompts to a small alert window. If you have a local Keychain certificate or Developer ID, build with `CODESIGN_IDENTITY="Your Identity" ./macos/build.sh`.
- **Launch at Login:** Uses a standard user `LaunchAgent` plist rather than `SMAppService` (which requires a Developer ID).

## Unattended renewal

`keyfob` writes a shared `[sso-session keyfob]` block with `sso_registration_scopes = sso:account:access` and requests the `refresh_token` grant during OIDC client registration. While your IAM Identity Center session window is active, `keyfob renew` (and the macOS app's optional background auto-renew) exchanges the refresh token silently without opening a browser. Once the centrally configured Identity Center session boundary is reached, a normal browser sign-in is required again.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Usage or configuration error |
| `2` | Partial success (some profiles renewed, some failed) |
| `3` | Failure |
| `4` | SSO login required |
| `5` | Missing CLI or Python dependency |
| `6` | Filesystem error (e.g. missing `accounts.yaml`) |
| `7` | Lock held by another running `keyfob` process |
| `130` | Interrupted / cancelled |

## Development & tests

```bash
# Python tests & lint
.venv/bin/python -m pytest --cov=keyfob
.venv/bin/ruff check .

# macOS universal build, unit tests, and headless SwiftUI layout & scale tests
./macos/build.sh
./macos/Tests/run_tests.sh
```

The Python test suite is hermetic (isolating `HOME`, `~/.aws`, `~/.config/keyfob`, and `~/.keyfob`) and includes scale tests for 250–300+ profiles. `./macos/Tests/run_tests.sh` runs both unit checks and headless AppKit/SwiftUI layout tests (including 250-profile bounds and 64-character name truncation checks) without requiring full Xcode.

## License

[MIT](LICENSE)
