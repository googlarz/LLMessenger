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
| Pyrogram | 2.0.106 | LGPL-3.0-or-later | https://github.com/pyrogram/pyrogram |
| TgCrypto | 1.2.5 | LGPL-3.0-or-later | https://github.com/pyrogram/tgcrypto |
| PyInstaller (build tool) | latest | GPL-2.0-or-later with bootloader exception | https://github.com/pyinstaller/pyinstaller |

If you redistribute a built Telegram adapter, the LGPL applies to those two libraries: include their license texts and let recipients replace them.

## Used at runtime, not included

Ollama, signal-mcp and the messaging apps themselves are installed separately by the user and are not distributed with LLMessenger.
