import AppKit
import Foundation
import UserNotifications
import ServiceManagement

struct DiskVolume: Equatable {
    let name: String
    let uuid: String
    let mountPath: String
    let physicalDevice: String
}

struct Reading {
    let temperature: Int
    let criticalWarning: Int?
}

enum MonitorError: LocalizedError {
    case noSelection, disconnected, deviceUnavailable, toolMissing, temperatureUnavailable, timedOut
    var errorDescription: String? {
        switch self {
        case .noSelection: return "请先在“选择磁盘”中选择 SSD"
        case .disconnected: return "所选磁盘未连接，重新连接后自动恢复"
        case .deviceUnavailable: return "无法识别 SSD 的物理设备"
        case .toolMissing: return "找不到 smartctl，请先安装 smartmontools"
        case .temperatureUnavailable: return "无法读取温度，检查连接或设备兼容性"
        case .timedOut: return "读取超时，请检查连接"
        }
    }
}

func runCommand(_ path: String, _ args: [String], timeout: TimeInterval = 12) throws -> (Int32, Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    try process.run()
    // These commands emit small JSON/plist responses. Drain asynchronously to avoid a full pipe blocking exit.
    let dataBox = DataBox()
    let drained = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        dataBox.value = pipe.fileHandleForReading.readDataToEndOfFile()
        drained.signal()
    }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        throw MonitorError.timedOut
    }
    guard drained.wait(timeout: .now() + 2) == .success else { throw MonitorError.timedOut }
    return (process.terminationStatus, dataBox.value)
}

final class DataBox: @unchecked Sendable {
    var value = Data()
}

func parseSmart(_ data: Data) throws -> Reading {
    guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let device = value["device"] as? [String: Any],
          ["NVMe", "ATA", "SCSI"].contains(device["protocol"] as? String ?? "") else {
        throw MonitorError.temperatureUnavailable
    }
    let health = value["nvme_smart_health_information_log"] as? [String: Any] ?? [:]
    let temperature = (value["temperature"] as? [String: Any])?["current"] as? Int
        ?? health["temperature"] as? Int
    guard let temperature, (-20...150).contains(temperature) else {
        throw MonitorError.temperatureUnavailable
    }
    return Reading(temperature: temperature, criticalWarning: health["critical_warning"] as? Int)
}

func availableVolumes() -> [DiskVolume] {
    let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsInternalKey],
                                                     options: [.skipHiddenVolumes]) ?? []
    return urls.compactMap { url -> DiskVolume? in
        guard let (code, plist) = try? runCommand("/usr/sbin/diskutil", ["info", "-plist", url.path], timeout: 5),
              code == 0, let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              info["Internal"] as? Bool == false,
              let uuid = info["VolumeUUID"] as? String,
              let name = info["VolumeName"] as? String, !name.isEmpty else { return nil }
        var physical = info["ParentWholeDisk"] as? String ?? ""
        if let stores = info["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
           let store = stores[0]["APFSPhysicalStore"] as? String,
           let range = store.range(of: #"^disk[0-9]+(?=s[0-9]+$)"#, options: .regularExpression) {
            physical = String(store[range])
        } else if info["APFSPhysicalStores"] != nil {
            return nil
        }
        guard physical.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return DiskVolume(name: name, uuid: uuid.uppercased(), mountPath: url.path, physicalDevice: physical)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

func readSSD(_ volume: DiskVolume) throws -> Reading {
    let candidates = [Bundle.main.path(forResource: "smartctl", ofType: nil),
                      "/opt/homebrew/bin/smartctl", "/usr/local/bin/smartctl"].compactMap { $0 }
    guard let smartctl = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
        throw MonitorError.toolMissing
    }
    let (exitCode, output) = try runCommand(smartctl, ["-j", "-H", "-A", "/dev/" + volume.physicalDevice])
    // smartctl bit 2 can indicate an unsupported optional log even when NVMe SMART data is valid.
    guard exitCode & 0b11 == 0 else { throw MonitorError.temperatureUnavailable }
    return try parseSmart(output)
}

enum Level: Int {
    case normal = 0, warm, hot
    static func evaluate(_ value: Int, _ warn: Int, _ hot: Int) -> Level {
        value >= hot ? .hot : value >= warn ? .warm : .normal
    }
}

final class SSDMonitor: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let heading = NSMenuItem(title: "SSD  ·  正在读取", action: nil, keyEquivalent: "")
    private let detail = NSMenuItem(title: "等待首次检测", action: nil, keyEquivalent: "")
    private let health = NSMenuItem(title: "SMART 状态：等待检测", action: nil, keyEquivalent: "")
    private let lastChecked = NSMenuItem(title: "上次检测：—", action: nil, keyEquivalent: "")
    private let notificationState = NSMenuItem(title: "通知权限：正在检查", action: nil, keyEquivalent: "")
    private let warnMenu = NSMenu()
    private let hotMenu = NSMenu()
    private let volumeMenu = NSMenu()
    private let intervalMenu = NSMenu()
    private let loginItem = NSMenuItem(title: "登录时启动", action: #selector(toggleLogin), keyEquivalent: "")
    private var busy = false
    private var level: Level = .normal
    private var connectionWarning = false
    private var smartWarning = false
    private var timer: Timer?
    private var volumes: [DiskVolume] = []
    private var selectedName = UserDefaults.standard.string(forKey: "selectedVolumeName") ?? "SSD"
    private var selectedUUID: String? { UserDefaults.standard.string(forKey: "selectedVolumeUUID") }
    private var interval: Int { UserDefaults.standard.object(forKey: "intervalSeconds") as? Int ?? 30 }
    private var warningThreshold: Int { UserDefaults.standard.object(forKey: "warningThreshold") as? Int ?? 60 }
    private var criticalThreshold: Int { UserDefaults.standard.object(forKey: "criticalThreshold") as? Int ?? 70 }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        migratePreferences()
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        setupMenu()
        refresh(nil)
        restartTimer()
    }

    private func migratePreferences() {
        let current = UserDefaults.standard
        let migrationKey = "migratedFromOriginalBundle"
        guard !current.bool(forKey: migrationKey),
              let old = UserDefaults(suiteName: "local.waerly.ssd-temperature-monitor") else { return }
        for key in ["intervalSeconds", "selectedVolumeName", "selectedVolumeUUID", "warningThreshold", "criticalThreshold"] {
            if current.object(forKey: key) == nil, let value = old.object(forKey: key) {
                current.set(value, forKey: key)
            }
        }
        selectedName = current.string(forKey: "selectedVolumeName") ?? "SSD"
        current.set(true, forKey: migrationKey)
    }

    private func setupMenu() {
        status.button?.title = " --"
        if let image = NSImage(systemSymbolName: "externaldrive.fill", accessibilityDescription: "SSD 温度监测") {
            image.isTemplate = true
            status.button?.image = image
            status.button?.imagePosition = .imageLeading
        }
        status.button?.toolTip = "SSD 温度监测"
        heading.isEnabled = false
        detail.isEnabled = false
        health.isEnabled = false
        lastChecked.isEnabled = false
        notificationState.isEnabled = false
        for item in [heading, detail, health, lastChecked, notificationState] { menu.addItem(item) }
        menu.addItem(.separator())
        let select = NSMenuItem(title: "选择磁盘", action: nil, keyEquivalent: "")
        select.submenu = volumeMenu
        menu.addItem(select)
        let frequency = NSMenuItem(title: "检测间隔", action: nil, keyEquivalent: "")
        frequency.submenu = intervalMenu
        menu.addItem(frequency)
        rebuildIntervals()
        let warn = NSMenuItem(title: "高温提醒", action: nil, keyEquivalent: "")
        warn.submenu = warnMenu
        menu.addItem(warn)
        let hot = NSMenuItem(title: "严重高温提醒", action: nil, keyEquivalent: "")
        hot.submenu = hotMenu
        menu.addItem(hot)
        rebuildThresholds()
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "立即检测", action: #selector(refresh(_:)), keyEquivalent: "r"))
        updateLoginState()
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: "发送测试通知", action: #selector(testNotification), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "打开通知设置", action: #selector(openNotifications), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        status.menu = menu
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(interval), repeats: true) { [weak self] _ in
            self?.refresh(nil)
        }
    }

    private func rebuildIntervals() {
        intervalMenu.removeAllItems()
        for seconds in [15, 30, 60, 120, 300] {
            let title = seconds < 60 ? "\(seconds) 秒" : "\(seconds / 60) 分钟"
            let item = NSMenuItem(title: title, action: #selector(changeInterval(_:)), keyEquivalent: "")
            item.tag = seconds
            item.state = seconds == interval ? .on : .off
            intervalMenu.addItem(item)
        }
    }

    @objc private func changeInterval(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "intervalSeconds")
        rebuildIntervals()
        restartTimer()
        refresh(nil)
    }

    private func rebuildVolumes() {
        volumeMenu.removeAllItems()
        if let uuid = selectedUUID, !volumes.contains(where: { $0.uuid == uuid }) {
            let missing = NSMenuItem(title: "\(selectedName)（未连接）", action: nil, keyEquivalent: "")
            missing.state = .on
            missing.isEnabled = false
            volumeMenu.addItem(missing)
        }
        for volume in volumes {
            let item = NSMenuItem(title: volume.name, action: #selector(selectVolume(_:)), keyEquivalent: "")
            item.representedObject = volume.uuid
            item.state = volume.uuid == selectedUUID ? .on : .off
            volumeMenu.addItem(item)
        }
        if volumeMenu.items.isEmpty {
            let empty = NSMenuItem(title: "未发现可选择的外接磁盘", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            volumeMenu.addItem(empty)
        }
    }

    @objc private func selectVolume(_ sender: NSMenuItem) {
        guard let uuid = sender.representedObject as? String,
              let volume = volumes.first(where: { $0.uuid == uuid }) else { return }
        UserDefaults.standard.set(uuid, forKey: "selectedVolumeUUID")
        UserDefaults.standard.set(volume.name, forKey: "selectedVolumeName")
        selectedName = volume.name
        connectionWarning = false
        smartWarning = false
        level = .normal
        rebuildVolumes()
        refresh(nil)
    }

    private func updateLoginState() {
        if #available(macOS 13.0, *) {
            switch SMAppService.mainApp.status {
            case .enabled: loginItem.state = .on
            case .requiresApproval: loginItem.state = .mixed
            default: loginItem.state = .off
            }
        } else {
            loginItem.isEnabled = false
            loginItem.title = "登录时启动（需要 macOS 13 或更新）"
        }
    }

    @objc private func toggleLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            let service = SMAppService.mainApp
            if service.status == .enabled { try service.unregister() }
            else if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            else { try service.register() }
            updateLoginState()
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法更改登录启动设置"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    private func rebuildThresholds() {
        warnMenu.removeAllItems()
        hotMenu.removeAllItems()
        for threshold in [55, 60, 65] {
            let item = NSMenuItem(title: "\(threshold)℃", action: #selector(changeWarning(_:)), keyEquivalent: "")
            item.tag = threshold
            item.state = threshold == warningThreshold ? .on : .off
            warnMenu.addItem(item)
        }
        for threshold in [70, 75, 80] {
            let item = NSMenuItem(title: "\(threshold)℃", action: #selector(changeCritical(_:)), keyEquivalent: "")
            item.tag = threshold
            item.state = threshold == criticalThreshold ? .on : .off
            hotMenu.addItem(item)
        }
    }

    @objc private func changeWarning(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "warningThreshold")
        rebuildThresholds()
        level = .normal
        refresh(nil)
    }
    @objc private func changeCritical(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "criticalThreshold")
        rebuildThresholds()
        level = .normal
        refresh(nil)
    }
    @objc private func openNotifications() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func testNotification() {
        notify(title: "SSD 温度监测", body: "测试通知。收到这条消息表示通知功能可用。")
    }

    @objc private func refresh(_ sender: Any?) {
        guard !busy else { return }
        busy = true
        let requestedUUID = selectedUUID
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    self.notificationState.title = "通知权限：已允许"
                case .denied:
                    self.notificationState.title = "通知权限：已关闭，请在系统设置中允许"
                default:
                    self.notificationState.title = "通知权限：等待授权"
                }
            }
        }
        DispatchQueue.global(qos: .utility).async {
            let found = availableVolumes()
            let initial = requestedUUID
            let selected = found.first(where: { $0.uuid == initial })
            let result: Result<Reading, Error> = Result {
                guard initial != nil else { throw MonitorError.noSelection }
                guard let volume = selected else { throw MonitorError.disconnected }
                return try readSSD(volume)
            }
            DispatchQueue.main.async {
                self.busy = false
                if self.selectedUUID != requestedUUID {
                    self.refresh(nil)
                    return
                }
                self.volumes = found
                if requestedUUID == nil, let volume = selected {
                    UserDefaults.standard.set(volume.uuid, forKey: "selectedVolumeUUID")
                    UserDefaults.standard.set(volume.name, forKey: "selectedVolumeName")
                }
                if let volume = selected { self.selectedName = volume.name }
                self.rebuildVolumes()
                self.display(result)
            }
        }
    }

    private func display(_ result: Result<Reading, Error>) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        lastChecked.title = "上次检测：" + formatter.string(from: Date())
        switch result {
        case .success(let reading):
            connectionWarning = false
            let next = Level.evaluate(reading.temperature, warningThreshold, criticalThreshold)
            status.button?.title = " \(reading.temperature)℃"
            status.button?.contentTintColor = next == .hot ? .systemRed : next == .warm ? .systemOrange : nil
            heading.title = "\(selectedName)  ·  \(reading.temperature)℃"
            detail.title = next == .hot ? "温度过高，请暂停高负载并检查散热" : next == .warm ? "温度偏高，请留意散热" : "温度正常"
            if let warning = reading.criticalWarning {
                health.title = warning == 0 ? "SMART 状态：无关键警告" : "SMART 状态：存在关键警告"
            } else {
                health.title = "SMART 状态：未知"
            }
            if next.rawValue > level.rawValue {
                notify(title: next == .hot ? "SSD 温度过高" : "SSD 温度偏高",
                       body: "\(selectedName) 当前 \(reading.temperature)℃。请检查散热，必要时暂停大量读写。")
            }
            if let warning = reading.criticalWarning, warning != 0 && !smartWarning {
                notify(title: "SSD SMART 关键警告", body: "\(selectedName) 报告关键警告，请检查磁盘健康状况。")
            }
            smartWarning = reading.criticalWarning.map { $0 != 0 } ?? false
            level = next
        case .failure(let error):
            status.button?.title = " --"
            status.button?.contentTintColor = .systemOrange
            heading.title = "\(selectedName)  ·  无读数"
            detail.title = error.localizedDescription
            health.title = "SMART 状态：未知"
            if selectedUUID != nil && !connectionWarning {
                notify(title: "SSD 温度监测中断", body: error.localizedDescription + "。请检查 SSD 与连接线。")
                connectionWarning = true
            }
        }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

if CommandLine.arguments.contains("--self-test") {
    let valid = Data(#"{"device":{"protocol":"NVMe"},"temperature":{"current":43},"nvme_smart_health_information_log":{"critical_warning":0}}"#.utf8)
    let missing = Data(#"{"device":{"protocol":"NVMe"}}"#.utf8)
    let validReading = try parseSmart(valid)
    guard validReading.temperature == 43,
          (try? parseSmart(missing)) == nil,
          Level.evaluate(59, 60, 70) == .normal,
          Level.evaluate(60, 60, 70) == .warm,
          Level.evaluate(70, 60, 70) == .hot else {
        fatalError("SMART 解析或温度报警边界检查失败")
    }
    print("SMART 解析和温度报警边界检查通过")
} else if CommandLine.arguments.contains("--probe-volume") {
    guard let index = CommandLine.arguments.firstIndex(of: "--probe-volume"),
          CommandLine.arguments.indices.contains(index + 1),
          let volume = availableVolumes().first(where: { $0.uuid == CommandLine.arguments[index + 1].uppercased() }) else {
        fputs("未找到指定的外接磁盘\n", stderr)
        exit(2)
    }
    do {
        let reading = try readSSD(volume)
        print("\(volume.name)：\(reading.temperature)℃；SMART 关键警告：\(reading.criticalWarning.map(String.init) ?? "未知")")
    } catch {
        fputs("读取失败：\(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else {
    let app = NSApplication.shared
    let delegate = SSDMonitor()
    app.delegate = delegate
    app.run()
}
