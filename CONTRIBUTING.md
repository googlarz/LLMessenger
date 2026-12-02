# Contributing

Bug reports and small fixes are welcome. For anything bigger, open an issue first so we can agree on the approach before you spend time on it.

## Build and test

You need macOS 14+, Xcode 16 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
xcodegen generate
make build
make test
```

The app starts with sample messages, so you can work on most of the UI without granting any access to your own chats.

## Before you open a pull request

- `make test` passes.
- New test files are registered: `scripts/check-test-registration.sh`.
- `scripts/security-audit.sh` passes.
- CI builds with Xcode 16 and treats actor-isolation warnings as errors. A newer local Xcode may let through code that CI rejects.
- Never commit real message data, databases, tokens or screenshots of real conversations. Use the demo data.

## Ground rules

- Nothing is sent without the user's approval. Changes to the send path (`LLMessenger/Core/Agent/AgentDelegation.swift`, `LLMessenger/UI/AppState+Delegation.swift`) need an issue and a discussion first.
- No telemetry and no LLMessenger server.
- Keep changes small and focused; one topic per pull request.

## Security issues

Do not file them as public issues. See [SECURITY.md](SECURITY.md).

## License

By contributing you agree that your work is licensed under the [Apache License 2.0](LICENSE).
