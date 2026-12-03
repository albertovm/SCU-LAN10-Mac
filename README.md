# SCU-LAN10 Mac

Native SwiftUI macOS ARM64 implementation for SCU-LAN10 Remote and integrated Settings.

## Sources

- `Remote.swift` — remote radio UI, CAT/session protocol, spectrum and audio handling.
- `SettingEmbedded.swift` — Settings window embedded in Remote.
- `Setting.swift` — standalone Settings app source, kept separate from the integrated copy.
- `Info.plist` — bundle metadata for the Remote app.
- `build-app.sh` — local ARM64 build and bundle instructions.

The Windows `.exe` files and original manuals are not included in this repository. The code in this project was reconstructed for macOS from the user-provided original application and interface references.

## Build on Apple silicon

Requires Xcode Command Line Tools and macOS 13 or newer. From this directory, run:

```sh
bash build-app.sh
```

The resulting app is written to `build/SCU-LAN10 Remote.app`. The program uses the radio's local-network CAT and SCU-LAN10 services. It does not include credentials.

## Current status

This is an ongoing compatibility implementation. The controls have been matched to the original CAT command definitions where available, but not every function has been validated on the physical radio. Review the radio state before operating it.