import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@main
struct LunchPadApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            LauncherSettingsView()
                .environmentObject(LauncherController.shared.store)
                .environmentObject(LauncherController.shared)
                .environmentObject(LauncherController.shared.backgroundImage)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var defaultsObserver: NSObjectProtocol?
    private var keyboardLockObserver: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // macOS 26 (Tahoe) 会自动给菜单项加上图标（如状态栏菜单里
        // “设置…” 前面的图标）。该偏好按应用域生效，只影响 LunchPad
        // 自己的菜单，不影响用户全局设置或其他应用。
        UserDefaults.standard.set(false, forKey: "NSMenuEnableActionImages")
        if let icon = NSImage(named: "LaunchpadIcon") {
            NSApp.applicationIconImage = resizedDockIcon(from: icon)
        }
        keyboardLockObserver = LauncherController.shared.$inputLockMode.sink { [weak self] mode in
            self?.configureStatusItem(mode: mode)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(unlockForSessionChange(_:)), name: name, object: nil)
        }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.configureStatusItem(mode: LauncherController.shared.inputLockMode)
            }
        }
        // Always launch silently. The launcher appears on demand (hotkey,
        // Dock icon, or menu bar) — never as a surprise window at startup,
        // whether the app was started at login or opened by hand.
        LauncherController.shared.start(silently: true)
    }

    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        LauncherController.shared.toggle()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        keyboardLockObserver?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        LauncherController.shared.terminateImmediately()
    }

    private func resizedDockIcon(from image: NSImage) -> NSImage {
        let targetSize = NSSize(width: 128, height: 128)
        let resized = NSImage(size: targetSize)
        resized.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .sourceOver, fraction: 1.0)
        resized.unlockFocus()
        return resized
    }

    private func configureStatusItem(mode: InputLockMode) {
        let locked = mode != .unlocked
        let shouldShow = UserDefaults.standard.object(forKey: "show-menu-bar-icon") as? Bool ?? true
        // Keep a mouse-accessible way out even if the preference changes.
        guard shouldShow || locked else {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            statusItem = item
        }
        let title = mode == .keyboard ? "LunchPad · 键盘已锁定，点击菜单解锁" : "LunchPad"
        guard let button = statusItem?.button, button.toolTip != title else { return }
        let symbol = mode == .keyboard ? "lock.fill" : "square.grid.3x3.fill"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            image.isTemplate = true
            button.image = image
        }
        button.toolTip = title
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let mode = LauncherController.shared.inputLockMode
        if mode != .unlocked {
            let title = mode == .keyboard ? "解锁键盘" : "解锁键盘和触控板"
            addMenuItem(title, action: #selector(unlockKeyboard(_:)), to: menu)
            menu.addItem(.separator())
        }
        addMenuItem(
            LauncherController.shared.isPresented ? "关闭 LunchPad" : "打开 LunchPad",
            action: #selector(toggleLauncher),
            to: menu
        )
        addMenuItem("重新扫描应用", action: #selector(rescanApplications), to: menu)
        if mode == .unlocked {
            addMenuItem("锁定键盘", action: #selector(lockKeyboard), to: menu)
            addMenuItem("锁定键盘和触控板（\(Int(InputLockMode.duration)) 秒）", action: #selector(lockKeyboardAndTrackpad), to: menu)
        }
        menu.addItem(.separator())
        addMenuItem("设置…", action: #selector(showPreferences), to: menu)
        addMenuItem("退出 LunchPad", action: #selector(terminateApplication), to: menu)
    }

    private func addMenuItem(_ title: String, action: Selector, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc private func toggleLauncher() {
        LauncherController.shared.toggle()
    }

    @objc private func rescanApplications() {
        LauncherController.shared.store.scanApplications()
    }

    @objc private func lockKeyboard() {
        LauncherController.shared.lockKeyboard()
    }

    @objc private func lockKeyboardAndTrackpad() {
        LauncherController.shared.lockKeyboard(includingTrackpad: true)
    }

    @objc private func unlockKeyboard(_ sender: Any) {
        LauncherController.shared.unlockKeyboard()
    }

    @objc private func unlockForSessionChange(_ notification: Notification) {
        LauncherController.shared.unlockKeyboard(showConfirmation: false)
    }

    // Selector 故意不叫 openSettings:/showSettingsWindow: —— macOS 26 会按
    // selector 名给“设置”类菜单项自动加齿轮图标，且不受
    // NSMenuEnableActionImages 控制（已实测确认）。
    @objc private func showPreferences() {
        LauncherController.shared.showSettings()
    }

    @objc private func terminateApplication() {
        NSApp.terminate(nil)
    }

    private static func resizedDockIcon(from source: NSImage) -> NSImage {
        let size = NSSize(width: 128, height: 128)
        let image = NSImage(size: size)
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        source.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        image.unlockFocus()
        return image
    }
}

/// The Settings scene owns this window. Each tab can change its title, so
/// capture the host directly when SwiftUI attaches the settings content.
private struct SettingsWindowReader: NSViewRepresentable {
    final class Reader: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            LauncherController.shared.registerSettingsWindow(window)
        }
    }

    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ view: Reader, context: Context) {}
}

struct LauncherSettingsView: View {
    @EnvironmentObject private var controller: LauncherController
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView {
            Tab("通用", systemImage: "gearshape") {
                GeneralSettings()
            }
            Tab("布局与外观", systemImage: "square.grid.3x3") {
                AppearanceSettings()
            }
            Tab("Dock 预览", systemImage: "macwindow.on.rectangle") {
                DockPreviewSettings()
            }
            Tab("数据与诊断", systemImage: "externaldrive") {
                DataSettings()
            }
        }
        .frame(width: 560, height: 520)
        .background { SettingsWindowReader() }
        .formStyle(.grouped)
        .onAppear(perform: refreshStatus)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshStatus() }
        }
    }

    private func refreshStatus() {
        controller.refreshAccessibilityPermission()
        controller.refreshLoginItemStatus()
        controller.refreshDisplayOptions()
        controller.backgroundImage.refreshWallpapers()
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject private var controller: LauncherController
    @AppStorage("show-dock-icon") private var showDockIcon = true
    @AppStorage("show-menu-bar-icon") private var showMenuBarIcon = true
    @AppStorage("keyboard-shortcut-key-code") private var shortcutKeyCode = kVK_F4
    @AppStorage("keyboard-shortcut-modifiers") private var shortcutModifiers = 0
    @AppStorage("keyboard-shortcut-label") private var shortcutLabel = "F4"
    @AppStorage("display-mode") private var displayMode = "active"
    @AppStorage("fixed-display-id") private var fixedDisplayID = 0

    var body: some View {
        Form {
            Section("打开启动台") {
                HStack {
                    Text("全局快捷键")
                    Spacer()
                    ShortcutRecorder(
                        keyCode: $shortcutKeyCode,
                        modifiers: $shortcutModifiers,
                        label: $shortcutLabel
                    ) { keyCode, modifiers, label in
                        controller.setKeyboardShortcut(keyCode: keyCode, modifiers: UInt32(modifiers), label: label)
                    }
                    .fixedSize()
                    .accessibilityLabel("全局快捷键")
                    .help("点击后按下新的快捷键，按 Esc 取消")
                }
                LabeledContent("触控板四指捏合") {
                    if controller.accessibilityPermissionGranted {
                        Label("已启用", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("允许辅助功能…") { controller.requestAccessibilityPermission() }
                    }
                }
                Toggle("登录时自动启动", isOn: Binding(
                    get: { controller.loginItemEnabled },
                    set: { controller.setLaunchAtLogin($0) }
                ))
                if controller.loginItemStatus == .requiresApproval {
                    LabeledContent("请在系统设置中批准登录项") {
                        Button("打开系统设置") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
                        }
                    }
                }
            }

            Section("应用图标") {
                Toggle("在 Dock 中显示", isOn: $showDockIcon)
                    .onChange(of: showDockIcon) { _, visible in
                        controller.setDockIconVisible(visible)
                    }
                Toggle("在菜单栏中显示", isOn: $showMenuBarIcon)
                if !showDockIcon && !showMenuBarIcon {
                    Text("仍可使用 \(shortcutLabel) 打开 LunchPad。")
                        .foregroundStyle(.secondary)
                }
            }

            Section("显示器") {
                Picker("启动台显示位置", selection: $displayMode) {
                    Text("跟随鼠标指针").tag("active")
                    Text("固定显示器").tag("fixed")
                }
                .onChange(of: displayMode) { _, mode in
                    if mode == "fixed", fixedDisplayID == 0, let first = controller.displayOptions.first {
                        fixedDisplayID = first.id
                    }
                    controller.setDisplayMode(mode)
                }
                if displayMode == "fixed" {
                    Picker("固定显示器", selection: Binding(
                        get: { fixedDisplayID },
                        set: { controller.setFixedDisplayID($0) }
                    )) {
                        if !controller.displayOptions.contains(where: { $0.id == fixedDisplayID }) {
                            Text("未连接，暂时跟随鼠标指针").tag(fixedDisplayID)
                        }
                        ForEach(controller.displayOptions) { display in
                            Text(display.name).tag(display.id)
                        }
                    }
                }
            }
        }
    }
}

private struct AppearanceSettings: View {
    @EnvironmentObject private var store: LauncherStore
    @EnvironmentObject private var controller: LauncherController
    @EnvironmentObject private var backgroundImage: LauncherBackgroundImage
    @AppStorage("grid-columns") private var columns = 7
    @AppStorage("grid-rows") private var rows = 5
    @AppStorage("icon-size") private var iconSize = 104.0
    @AppStorage("background-blur-radius") private var blurRadius = 34.0
    @State private var choosingBackground = false
    @State private var showsImportError = false
    @State private var importError = ""

    var body: some View {
        Form {
            Section("应用网格") {
                Stepper("每行 \(columns) 个应用", value: $columns, in: 5...10)
                Stepper("每页 \(rows) 行", value: $rows, in: 3...7)
                SettingsSlider("图标大小", value: $iconSize, range: 64...112, step: 4)
            }

            Section("排序") {
                Picker("排序方式", selection: $store.sortMode) {
                    Text("自定义").tag(SortMode.custom)
                    Text("名称").tag(SortMode.name)
                    Text("安装时间").tag(SortMode.installDate)
                    Text("使用频率").tag(SortMode.frequency)
                }
                if store.sortMode == .installDate {
                    Picker("安装顺序", selection: $store.installSortAscending) {
                        Text("最早安装的在前").tag(true)
                        Text("最近安装的在前").tag(false)
                    }
                }
            }

            Section("启动台背景") {
                HStack(spacing: 16) {
                    LauncherBackdrop(
                        systemWallpaperURL: { controller.backgroundPreviewURL },
                        screenSize: CGSize(width: 128, height: 80)
                    )
                    .frame(width: 128, height: 80)
                    .environment(\.colorScheme, .dark)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.12)) }
                    .accessibilityLabel("背景预览")

                    VStack(alignment: .leading, spacing: 10) {
                        Text(backgroundImage.name ?? "跟随系统壁纸")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(backgroundImage.name ?? "跟随系统壁纸")
                        HStack {
                            Button("选择图片…") { choosingBackground = true }
                            if backgroundImage.url != nil {
                                Button("恢复系统壁纸") { backgroundImage.useSystemWallpaper() }
                            }
                            if backgroundImage.isImporting {
                                ProgressView()
                                    .controlSize(.small)
                                    .accessibilityLabel("正在导入图片")
                            }
                        }
                        .disabled(backgroundImage.isImporting)
                    }
                }
                SettingsSlider("背景模糊度", value: $blurRadius, range: 0...64, step: 2)
            }
        }
        .fileImporter(isPresented: $choosingBackground, allowedContentTypes: [.image]) { result in
            Task {
                do {
                    try await backgroundImage.importImage(from: result.get())
                } catch {
                    importError = error.localizedDescription
                    showsImportError = true
                }
            }
        }
        .alert("无法更换背景图片", isPresented: $showsImportError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(importError)
        }
    }
}

private struct DockPreviewSettings: View {
    @EnvironmentObject private var controller: LauncherController
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("dock-hover-expose") private var dockHoverExpose = true
    @AppStorage("hover-open-delay") private var hoverOpenDelay = 0.2
    @AppStorage("buffer-from-dock") private var bufferFromDock = -20.0
    @AppStorage("show-app-name") private var showAppName = true
    @AppStorage("show-animations") private var showAnimations = true
    @AppStorage("include-hidden-windows") private var includeHiddenWindows = true
    @AppStorage("show-current-space-only") private var showCurrentSpaceOnly = false
    @AppStorage("show-current-monitor-only") private var showCurrentMonitorOnly = false
    @AppStorage("ignore-single-window-apps") private var ignoreSingleWindowApps = false
    @State private var screenRecordingGranted = CGPreflightScreenCaptureAccess()
    @State private var checkingScreenRecording = false

    var body: some View {
        Form {
            Section {
                Toggle("悬停在 Dock 图标上时预览窗口", isOn: $dockHoverExpose)
                if dockHoverExpose && !controller.accessibilityPermissionGranted {
                    LabeledContent("识别 Dock 悬停") {
                        Button("允许辅助功能…") { controller.requestAccessibilityPermission() }
                    }
                }
                if dockHoverExpose && !screenRecordingGranted {
                    LabeledContent("显示窗口内容") {
                        Button("允许屏幕录制…") {
                            _ = CGRequestScreenCaptureAccess()
                            checkingScreenRecording = true
                        }
                    }
                }
            }

            Section("预览面板") {
                SettingsSlider("悬停延迟", value: $hoverOpenDelay, range: 0.1...1.5, step: 0.1,
                               displayValue: Text("\(hoverOpenDelay, specifier: "%.1f") 秒"))
                SettingsSlider("与 Dock 的间距", value: Binding(
                    get: { bufferFromDock + 20 },
                    set: { bufferFromDock = $0 - 20 }
                ), range: -40...40, step: 1)
                .onChange(of: bufferFromDock) { _, _ in
                    DockPreviewPanel.shared.refreshDockSpacing()
                }
                Toggle("显示应用名称", isOn: $showAppName)
                Toggle("显示动画", isOn: $showAnimations)
            }
            .disabled(!dockHoverExpose)

            Section("窗口筛选") {
                Toggle("包含最小化和隐藏的窗口", isOn: $includeHiddenWindows)
                Toggle("仅显示当前桌面的窗口", isOn: $showCurrentSpaceOnly)
                Toggle("仅显示当前显示器的窗口", isOn: $showCurrentMonitorOnly)
                Toggle("跳过只有一个窗口的应用", isOn: $ignoreSingleWindowApps)
            }
            .disabled(!dockHoverExpose)
        }
        .onAppear { screenRecordingGranted = CGPreflightScreenCaptureAccess() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { screenRecordingGranted = CGPreflightScreenCaptureAccess() }
        }
        .task(id: checkingScreenRecording) {
            guard checkingScreenRecording else { return }
            defer { checkingScreenRecording = false }
            // System Settings can grant access after the request has returned false.
            for _ in 0..<60 {
                screenRecordingGranted = CGPreflightScreenCaptureAccess()
                if screenRecordingGranted { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}

private struct SettingsSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let displayValue: Text?

    init(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, displayValue: Text? = nil) {
        self.label = label
        _value = value
        self.range = range
        self.step = step
        self.displayValue = displayValue
    }

    var body: some View {
        LabeledContent(label) {
            Slider(value: $value, in: range, step: step)
                .frame(width: 180)
                .accessibilityLabel(label)
            (displayValue ?? Text("\(Int(value))"))
                .monospacedDigit()
                .frame(width: 52, alignment: .trailing)
        }
    }
}

private struct DataSettings: View {
    @EnvironmentObject private var store: LauncherStore
    @EnvironmentObject private var controller: LauncherController

    var body: some View {
        Form {
            Section("应用管理") {
                LabeledContent("已安装的应用") {
                    Button(store.isScanning ? "正在扫描…" : "重新扫描") { store.scanApplications() }
                        .disabled(store.isScanning)
                }
                LabeledContent("已隐藏的应用") {
                    Button("全部重新显示") { store.restoreHiddenApplications() }
                }
            }

            Section("布局备份") {
                HStack {
                    Button("备份布局…") { store.exportLayout() }
                    Button("恢复布局…") { store.importLayout() }
                }
                Text("备份包含应用排列、文件夹、自定义名称和隐藏列表。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("诊断日志") {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("launcher.log") {
                        Button("在访达中显示") { controller.revealDiagnosticLog() }
                    }
                    Text(controller.diagnosticLogPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("复制最近日志") { controller.copyDiagnosticLog() }
                    Spacer()
                    Button("清除日志", role: .destructive) { controller.clearDiagnosticLog() }
                }
            }
        }
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    @Binding var keyCode: Int
    @Binding var modifiers: Int
    @Binding var label: String
    let onRecord: (Int, Int, String) -> Void

    func makeNSView(context: Context) -> ShortcutRecorderControl {
        let control = ShortcutRecorderControl()
        control.onRecord = { newKeyCode, newModifiers, newLabel in
            keyCode = newKeyCode
            modifiers = newModifiers
            label = newLabel
            onRecord(newKeyCode, newModifiers, newLabel)
        }
        return control
    }

    func updateNSView(_ control: ShortcutRecorderControl, context: Context) {
        control.shortcutLabel = label
    }
}

private final class ShortcutRecorderControl: NSControl {
    var onRecord: ((Int, Int, String) -> Void)?
    var shortcutLabel = "F4" { didSet { needsDisplay = true } }
    private var isRecording = false
    private var recordingMonitor: Any?

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 156, height: 30) }

    override func mouseDown(with event: NSEvent) {
        beginRecording()
        window?.makeFirstResponder(self)
    }

    override func resignFirstResponder() -> Bool {
        endRecording()
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        capture(event)
    }

    private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecording else { return event }
            self.capture(event)
            return nil
        }
        needsDisplay = true
    }

    private func endRecording() {
        isRecording = false
        if let recordingMonitor {
            NSEvent.removeMonitor(recordingMonitor)
            self.recordingMonitor = nil
        }
        needsDisplay = true
    }

    private func capture(_ event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            endRecording()
            window?.makeFirstResponder(nil)
            return
        }

        let carbonModifiers = Self.carbonModifiers(from: event.modifierFlags)
        let functionKeys: Set<Int> = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
            kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
            kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
        ]
        guard carbonModifiers != 0 || functionKeys.contains(Int(event.keyCode)) else {
            NSSound.beep()
            return
        }

        let newLabel = Self.displayLabel(
            keyCode: Int(event.keyCode),
            modifiers: carbonModifiers,
            characters: event.charactersIgnoringModifiers
        )
        shortcutLabel = newLabel
        endRecording()
        window?.makeFirstResponder(nil)
        onRecord?(Int(event.keyCode), Int(carbonModifiers), newLabel)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let bounds = self.bounds.insetBy(dx: 0.5, dy: 0.5)
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7)
        (isRecording ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.22) : NSColor.controlBackgroundColor)
            .setFill()
        shape.fill()
        (isRecording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        shape.lineWidth = isRecording ? 1.5 : 1
        shape.stroke()

        let text = isRecording ? "请按下快捷键…" : shortcutLabel
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: isRecording ? NSColor.controlAccentColor : NSColor.labelColor
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
            withAttributes: attributes
        )
    }

    private static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }

    private static func displayLabel(keyCode: Int, modifiers: UInt32, characters: String?) -> String {
        var result = ""
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }

        let specialKeys: [Int: String] = [
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
            kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
            kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
            kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16",
            kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
            kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥",
            kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓"
        ]
        result += specialKeys[keyCode] ?? characters?.uppercased() ?? "Key \(keyCode)"
        return result
    }
}
