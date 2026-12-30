# Security Policy

## Reporting a Vulnerability

If you discover a security issue in `keyfob`, please report it privately using GitHub's **Private Vulnerability Reporting** ("Report a vulnerability" under the repository's **Security** tab) rather than opening a public issue.

## What `keyfob` writes to disk

| Path | Contents | Permissions |
|---|---|---|
| `~/.aws/credentials` | Temporary AWS access keys + `x_credentials_expiration` | `0600` |
| `~/.aws/config` | Managed `[sso-session]` and `[profile ...]` block | `0600` |
| `~/.aws/sso/cache/*.json` | OIDC access & refresh token cache (botocore-compatible) | `0600` |
| `~/.keyfob/backups/credentials.*.bak` | Up to 3 rotating snapshots of `~/.aws/credentials` | `0600` |
| `~/.keyfob/logs/keyfob.log` | Redacted JSON diagnostic log | `0600` |
| `~/.config/keyfob/accounts.yaml` | SSO start URL, region, account IDs, role names | `0600` (new files) |

Containing directories (`~/.aws`, `~/.keyfob`, `~/.keyfob/backups`, `~/.keyfob/logs`) are created and tightened to `0700`. Credential-bearing files are written via atomic temp-file replacement (`0600` applied before rename), so there is no world-readable window during updates.

Run `keyfob doctor` to verify file permissions and TLS posture locally.

## `reset` clears local state only

`keyfob reset` truncates `~/.aws/credentials`, removes credential backups, calls `sso:Logout` (best effort), and clears local SSO/CLI caches. It does **not** revoke already-issued STS credentials server-side; if credentials may be compromised, revoke the session in IAM Identity Center directly.

## Log redaction

Both the Python logger and the macOS app's Log viewer apply best-effort redaction before writing or displaying text:

- `access_key` / `secret_key` / `session_token` key-value pairs
- `AKIA…` and `ASIA…` AWS access key IDs
- Bare base64-like blobs of 64+ characters

Treat logs as sensitive regardless before sharing them in bug reports.

## TLS verification

`keyfob` fails closed on TLS verification:

- `urllib3`'s `InsecureRequestWarning` is promoted to an exception (`keyfob/tls.py`).
- Concurrent credential fetches create one `boto3` client per worker thread (`keyfob/credentials.py`) to avoid thread-safety bugs when `truststore` / `pip-system-certs` is active.
- Custom corporate CA bundles are merged with standard roots (`certifi`) rather than disabling verification.
