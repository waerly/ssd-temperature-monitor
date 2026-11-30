# SSD 温度监测

一个轻量的 macOS 菜单栏应用，用于监测外接 SSD 温度，并在温度过高或磁盘状态异常时发送系统通知。

[简体中文](README.zh-CN.md) | [English](README.md)

![SSD 温度监测菜单栏应用截图](screenshots/app-menu.png)

## 功能

- 从菜单栏选择已连接的外接磁盘。
- 设置检测间隔：15 秒、30 秒、1 分钟、2 分钟或 5 分钟。
- 自定义高温提醒和严重高温提醒阈值。
- 温度过高、磁盘断开或 SMART 关键状态异常时发送 macOS 通知。
- 可选登录时自动启动。
- 以菜单栏应用运行，不在 Dock 中显示图标。

## 系统要求

- macOS 12 或更高版本
- Xcode Command Line Tools：`xcode-select --install`
- [Homebrew](https://brew.sh/) 和 `smartmontools`：`brew install smartmontools`

应用会在 Homebrew 常见路径查找 `smartctl`。能否读取温度取决于 SSD、硬盘盒、连接方式和 macOS 权限；部分 USB 硬盘盒不会向系统透传 SMART 数据。

## 构建和启动

```sh
./build.sh
open "SSD 温度监测.app"
```

首次启动后，请在系统设置中允许通知，连接 SSD，再从菜单栏图标的“选择磁盘”菜单中选中它。应用生成的是本机使用的 ad-hoc 签名版本；若要分发给其他人并避免 Gatekeeper 提示，通常还需要 Developer ID 签名和 Apple 公证。

## 隐私

应用在本机读取磁盘名称、标识和 SMART 温度，不会发送遥测数据。磁盘选择和温度阈值保存在当前 macOS 用户的偏好设置中。仓库不包含预编译应用或特定磁盘的标识。

## 许可证

本项目使用 MIT 许可证，详见 [LICENSE](LICENSE)。
