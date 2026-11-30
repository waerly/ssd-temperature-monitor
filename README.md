# SSD Temperature Monitor

[简体中文](README.zh-CN.md) | [English](README.md)

![SSD Temperature Monitor menu bar app screenshot](screenshots/app-menu.png)

A lightweight macOS menu bar app that monitors an external SSD's temperature and sends alerts when configured thresholds are reached.

## Features

- Select a connected external disk from the menu bar.
- Configure checks every 15 seconds, 30 seconds, 1, 2, or 5 minutes.
- Configure warning and critical temperature thresholds.
- Receive macOS notifications for high temperature, disk disconnection, and SMART warnings.
- Optionally launch at login.
- Runs as a small menu bar app without a Dock icon.

## Requirements

- macOS 12 or later
- Xcode Command Line Tools (`xcode-select --install`)
- [Homebrew](https://brew.sh/) and `smartmontools` (`brew install smartmontools`)

The app looks for `smartctl` in the standard Homebrew locations. SMART temperature support depends on the SSD, enclosure, connection, and macOS permissions. Some USB enclosures do not expose SMART data.

## Build

```sh
./build.sh
open "SSD 温度监测.app"
```

On first launch, allow notifications in System Settings, connect the SSD, then choose it from the menu bar item's **选择磁盘** menu. The generated app is ad-hoc signed for local use; distributing it to other people may require notarization and Developer ID signing to avoid Gatekeeper warnings.

## Privacy

The app reads disk names, identifiers, and SMART temperature locally to monitor the selected drive. It does not send telemetry. Disk selection and thresholds are stored in the current macOS user account's preferences. The repository does not include a prebuilt app or any disk-specific identifiers.

## License

MIT. See [LICENSE](LICENSE).
