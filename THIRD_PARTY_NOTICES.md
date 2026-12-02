# Third-party notices

LLMessenger is licensed under the [Apache License 2.0](LICENSE). It uses the software below.

## Included in the app

| Component | Version | License | Source |
|---|---|---|---|
| GRDB.swift | 6.29.3 (pinned in `Package.resolved`) | MIT | https://github.com/groue/GRDB.swift |

## Optional Telegram adapter

The Telegram adapter in `adapters/telegram` is a separate helper program. It is not part of the release download; you build it yourself with `adapters/telegram/build.sh`, which installs the packages below from PyPI and bundles them with PyInstaller.

| Component | Version | License | Source |
|---|---|---|---|
| Telethon | 1.46.0 | MIT | https://codeberg.org/Lonami/Telethon |
| pyaes, rsa (Telethon dependencies) | latest | MIT, Apache-2.0 | https://pypi.org/project/pyaes/, https://pypi.org/project/rsa/ |
| PyInstaller (build tool) | latest | GPL-2.0-or-later with bootloader exception | https://github.com/pyinstaller/pyinstaller |

## Used at runtime, not included

Ollama, signal-mcp and the messaging apps themselves are installed separately by the user and are not distributed with LLMessenger.
