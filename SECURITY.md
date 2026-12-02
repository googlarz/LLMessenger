# Security

LLMessenger reads your messages, so security reports get priority over everything else.

## Reporting a vulnerability

Please do not open a public issue. Use the private form instead:

https://github.com/googlarz/LLMessenger/security/advisories/new

Include the app version (Settings → About), your macOS version, and steps to reproduce. Do not include real message content; the sample data from first launch is enough for most reports.

You should get a reply within 7 days. This is a one-person project, so a fix may take longer than that, but you will be told what is happening.

## Supported versions

Only the latest release gets security fixes.

## What counts

- Message content leaving the Mac when Local-only mode is on, or going anywhere the app did not say it would.
- A message being sent without the user pressing Send (outside the opt-in per-conversation auto-send).
- An MCP client reading conversations marked Local-only, or sending without approval.
- API keys or tokens stored outside the Keychain, or written to logs.
- Anything in the release build or the release workflow that could be tampered with.

## Good to know

- Release builds are not signed or notarized yet. Check the download against `SHA256SUMS` on the release page.
- How data is handled is described in [PRIVACY.md](PRIVACY.md).
