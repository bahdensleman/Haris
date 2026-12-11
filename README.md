# Haris

Haris is a native macOS menu bar system monitor. It is free software under the GPL-3.0.

## What it shows

- **Menu bar items:** CPU, GPU, memory, disk, network, temperature and battery. Each item opens a small window with details and the apps that use the most.
- **Main window:**
  - **Overview:** every reading on one page.
  - **Battery:** charge, health, cycle count and power.
  - **Disk:** what takes up space, sorted by category. You can move items to the Trash after you review them.
  - **Apps:** your installed apps, and leftovers from apps you removed.
  - **Reports:** charts of past readings, with CSV export.
  - **Alerts:** warnings for:
    - heat;
    - the battery and the charger;
    - free disk space;
    - memory;
    - busy apps.

    Alerts can also show an optional glow around the screen edge.
  - **Settings**
- **Extensions:** extra tools, grouped by topic:
  - Downloads, Smart Power, Drive Health, External Disks, Disk Speed;
  - Network Speed, Connection History, Open Ports;
  - Mac Report, Screen Tools, Quit Apps Safely, Crash History, Intel Apps.

## Requirements

- macOS 13 Ventura or later.
- Apple silicon or Intel. Haris is a universal app, tested on Apple silicon.
- Some temperature sensors are available only on Apple silicon. Fan speeds appear only on Macs that have fans.

## Install

Download the signed and notarized app from https://haris.bysamra.com. Open the DMG and drag Haris to Applications. Haris checks for updates through Sparkle, and you can turn that off in Settings.

## Build from source

You need Xcode, or the Xcode command line tools, with Swift 5.9 or later.

```sh
swift build                  # build the package
./scripts/check.sh           # build, then run every test
./build.sh                   # build a universal Haris.app next to the script
./build.sh --install         # the same, then copy it to /Applications
```

`./build.sh` signs the app ad hoc for your own Mac. A copy you build yourself uses the same update address. It installs an update only if that update is signed with the maintainer's key. You can turn update checks off in Settings.

`release.sh` makes the signed and notarized releases. It needs the maintainer's Developer ID certificate, notarization profile and update-signing key, so it isn't meant for other builds.

## Privacy

Haris keeps its readings, settings and history on your Mac. It has no account, analytics or telemetry. It connects to the internet only:
- to check for updates;
- for the files you download with Downloads;
- for Apple's network test when you run Network Speed.

The full notes are in [EULA.txt](EULA.txt) and at https://haris.bysamra.com/privacy/.

## Third-party code

Haris uses [Sparkle](https://sparkle-project.org) for updates. Its license and the other notices are in [Third-Party Notices.txt](Third-Party%20Notices.txt).

## License

Copyright (C) 2026 Bahden.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, version 3. It is distributed WITHOUT ANY WARRANTY. See [LICENSE](LICENSE) for the full text.

Questions and bug reports: support@bysamra.com
