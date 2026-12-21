import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import CoreGraphics
import QuartzCore
import ServiceManagement
import SwiftUI

struct LauncherDisplayOption: Identifiable, Hashable {
    let id: Int
    let name: String
}

@MainActor
final class LauncherController: ObservableObject {
    static let shared = LauncherController()

    @Published private(set) var isPresented = false
    @Published private(set) var inputLockMode: InputLockMode = .unlocked
    var isKeyboardLocked: Bool { inputLockMode != .unlocked }
    private var capsLockGuard: CapsLockGuard?
    private var inputLockCursor: InputLockCursor?
    private var inputLockTimer: Timer?
    private let inputLockHUD = InputLockHUD()
    @Published private(set) var accessibilityPermissionGranted = false
    @Published private(set) var loginItemEnabled = false
    /// Raw ServiceManagement status so the settings view can branch on
    /// `.requiresApproval` (registration exists but the user must approve it
    /// in 系统设置 → 通用 → 登录项与扩展 before it actually launches at login).
    @Published private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    @Published private(set) var displayOptions: [LauncherDisplayOption] = []

    /// The search capsule's on-screen rect (top-down, main-window-local),
    /// measured and published by `ContentView`. The standalone search window
    /// pins its capsule to this slot.
    @Published var searchBarSlot: CGRect = .zero
    @Published private(set) var renamingFolderID: UUID?
    @Published var folderNameDraft = ""

    let store = LauncherStore()
    let backgroundImage = LauncherBackgroundImage()

    /// Display-link-driven progress engine for all open/close/gesture
    /// animation. Never publishes state, so gestures don't re-render SwiftUI.
    private let animator = LauncherGestureAnimator()

    private var panels: [LauncherPanel] = []
    /// The above-the-menu-bar window that hosts the search capsule (zooms with
    /// the grid). Kept separate so show/hide can make IT key instead of the main
    /// launcher panel.
    private var searchPanel: LauncherSearchPanel?
    private weak var settingsWindow: NSWindow?
    private var folderRenameDialog: LauncherDialogPanel?
    private var folderRenameDimmingPanel: LauncherDimmingPanel?
    private var uninstallDimmingPanel: NSPanel?
    private var uninstallDialogPanel: NSPanel?
    private var globalSystemKeyMonitor: Any?
    private var globalModifierMonitor: Any?
    private var localMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var activeSpaceObserver: NSObjectProtocol?
    private var permissionPollTimer: Timer?
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var spaceSwitchingHotKeys: [EventHotKeyRef] = []
    private var systemEventTap: CFMachPort?
    private var systemEventTapSource: CFRunLoopSource?
    private var systemEventTapThread: Thread?
    private var scrollAccumulator: CGFloat = 0
    private var scrollGestureDidTurnPage = false
    private var scrollGestureEndTimer: Timer?
    private var lastPageTurn = Date.distantPast
    private var lastShortcutTrigger = Date.distantPast
    private var panelDisplayID: Int?
    /// The on-screen point every panel scales around (this screen's center),
    /// captured when the panels were built.
    private var presentationScreenCenter: CGPoint = .zero

    private var isPinching = false
    /// Visible progress where the current gesture caught the launcher.
    private var baseProgressForGesture: CGFloat = 0
    /// Cumulative NSEvent magnification for the magnify fallback gesture.
    private var magnifyOffset: CGFloat = 0
    private var magnifyTimestamp: TimeInterval = 0
    private var rawGestureGeneration: UInt64?
    /// Whether the user's last intent was to show (true) or hide (false).
    /// Set immediately on user action, before animation completes.
    private var showIntent = false
    /// Identifies the latest presentation attempt so delayed visibility probes
    /// never report stale state after a later show/hide operation.
    private var presentationAttemptID = UUID()
    private var lastDiagnosticsProgressBucket = -1

    // Thread-safe flag for the CGEvent tap (runs on a background thread).
    private nonisolated static let presentationFlag = AtomicBool()
    nonisolated static var isPresentedOnScreen: Bool { presentationFlag.value }

    /// 拖拽指针约束（见 DragConstraintBox）：拖拽期间指针不允许
    /// 离开启动台所在显示器。
    nonisolated static let dragConstraint = DragConstraintBox()

    /// 启动台窗口的 AppKit frame（左下原点屏幕坐标），供文件夹面板
    /// 区域换算使用。
    var presentedWindowFrame: NSRect? { panels.first?.frame }

    private func setPresented(_ value: Bool) {
        isPresented = value
        Self.presentationFlag.set(value)
    }

    private init() {
        UserDefaults.standard.register(defaults: [
            "show-dock-icon": true,
            "show-menu-bar-icon": true,
            "background-blur-radius": 34.0,
            "display-mode": "active",
            "keyboard-shortcut-key-code": kVK_F4,
            "keyboard-shortcut-modifiers": 0,
            "keyboard-shortcut-label": "F4"
        ])
        accessibilityPermissionGranted = AXIsProcessTrusted()
        let loginStatus = SMAppService.mainApp.status
        loginItemStatus = loginStatus
        loginItemEnabled = Self.loginItemIsOn(loginStatus)
    }

    // MARK: - Lifecycle

    func start(silently: Bool = false) {
        LauncherDiagnostics.shared.startSession(silently: silently)
        accessibilityPermissionGranted = AXIsProcessTrusted()
        diagnosticRecord("lifecycle", "controller-start accessibility=\(accessibilityPermissionGranted) screens=\(NSScreen.screens.count)")
        if !accessibilityPermissionGranted { watchForAccessibilityGrant(interval: 5) }
        applyDockIconPreference()
        installHotKey()
        installEventMonitors()
        installRawTrackpadMonitorIfAllowed()
        DockHoverObserver.shared.start()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                let controller = LauncherController.shared
                if controller.inputLockMode == .keyboardAndTrackpad {
                    controller.unlockKeyboard(showConfirmation: false)
                }
                controller.rebuildPanels()
                controller.inputLockHUD.updatePosition()
            }
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                let c = LauncherController.shared
                // Don't hide during a gesture — the gesture owns the lifecycle.
                guard !c.isPinching, c.isPresented,
                      c.store.draggedEntryID == nil else { return }
                c.hide()
            }
        }
        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                let c = LauncherController.shared
                c.diagnosticRecord("space", "active-space-changed presented=\(c.isPresented) panels=\(c.panels.count)")
                if c.isPresented { c.hide(animated: false) }
            }
        }
        store.scanApplications()
        store.startObservingApplicationChanges()
        store.startObservingSystemLaunches()
        store.startObservingAppStoreDownloads()
        rebuildPanels()
        setupAnimator()
        if silently {
            animator.snap(to: 0)
            setPresented(false)
            panels.forEach { $0.orderOut(nil) }
            setSpaceSwitchingHotKeysEnabled(false)
        } else {
            show(animated: false)
        }
    }

    func terminateImmediately() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        unlockKeyboard(showConfirmation: false)
        diagnosticRecord("lifecycle", "controller-terminate presented=\(isPresented) panels=\(panels.count)")
        store.stopObservingApplicationChanges()
        store.stopObservingAppStoreDownloads()
        animator.stop()
        Self.presentationFlag.set(false)
        isPresented = false
        isPinching = false
        closeFolderRenameDialog()
        if let tap = systemEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            systemEventTap = nil
        }
        if let source = systemEventTapSource {
            CFRunLoopSourceInvalidate(source)
            systemEventTapSource = nil
        }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        if let m = globalSystemKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = globalModifierMonitor { NSEvent.removeMonitor(m) }
        DockHoverObserver.shared.stop()
        DockPreviewPanel.shared.hideWindow()
        Self.dragConstraint.setActive(false)
        panels.forEach { $0.contentView = nil; $0.orderOut(nil); $0.close() }
        panels.removeAll()
        uninstallDialogPanel?.contentView = nil; uninstallDialogPanel?.close()
        uninstallDimmingPanel?.contentView = nil; uninstallDimmingPanel?.close()
    }

    // MARK: - Show / Hide

    func show(animated: Bool = true) {
        let attemptID = UUID()
        presentationAttemptID = attemptID
        lastDiagnosticsProgressBucket = -1
        diagnosticRecord("presentation", "show-request id=\(attemptID.uuidString) animated=\(animated) presented=\(isPresented) intent=\(showIntent) progress=\(diagnosticNumber(animator.visualProgress)) panels=\(panels.count) frontmost=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil")")
        // The launcher and the Dock-hover preview never coexist.
        DockHoverObserver.shared.prepareForLauncherPresentation()
        showIntent = true
        isPinching = false
        rawGestureGeneration = nil
        // Defensive: if a drag was interrupted without ever reaching a drop,
        // make sure the launcher never reappears with a stuck dragged icon.
        store.endDrag()
        guard !isPresented || animator.visualProgress < 0.99 || animator.isActive || panelsOutsideActiveSpace else {
            diagnosticRecord("presentation", "show-skipped id=\(attemptID.uuidString) reason=already-presented \(diagnosticPanelsSummary())")
            schedulePresentationProbes(for: attemptID)
            return
        }
        preparePresentationPanelsIfNeeded()
        guard !panels.isEmpty else {
            diagnosticRecord("error", "show-no-panels id=\(attemptID.uuidString) mode=\(displayMode) screens=\(NSScreen.screens.count)")
            showIntent = false
            setPresented(false)
            return
        }
        showIntent = true
        setPresented(true)
        setSpaceSwitchingHotKeysEnabled(true)
        store.optionIsPressed = !isKeyboardLocked && NSEvent.modifierFlags.contains(.option)
        NSApp.activate(ignoringOtherApps: true)
        if animated && animator.visualProgress < 0.99 {
            // Apply the current (scaled-down) state before ordering front so
            // there is no one-frame full-opacity flash, then spring open.
            applyVisualChange(animator.visualProgress)
            for panel in panels { panel.orderFront(nil) }
            // Re-assert after display: ordering front can make AppKit re-sync
            // the content layer's anchor/position, which would otherwise move
            // the scale origin off-center for the first frame.
            applyVisualChange(animator.visualProgress)
            animator.beginSettling(to: 1)
        } else {
            animator.snap(to: 1)
            for panel in panels { panel.orderFront(nil) }
            applyVisualChange(1)
        }
        // The panel is a nonactivating panel, so ordering it front never makes
        // it key — and a non-key window consumes the first click just to become
        // key, so blank clicks would need two after a re-invoke. Make it key so
        // the first click always reaches the content view.
        makeSearchPanelKey()
        diagnosticRecord("presentation", "show-ordered id=\(attemptID.uuidString) \(diagnosticPanelsSummary())")
        schedulePresentationProbes(for: attemptID)
    }

    func hide(animated: Bool = true) {
        presentationAttemptID = UUID()
        diagnosticRecord("presentation", "hide-request animated=\(animated) presented=\(isPresented) progress=\(diagnosticNumber(animator.visualProgress)) panels=\(panels.count)")
        showIntent = false
        isPinching = false
        rawGestureGeneration = nil
        closeFolderRenameDialog()
        guard isPresented else {
            animator.snap(to: 0)
            return
        }
        if animated {
            animator.beginSettling(to: 0)
        } else {
            animator.snap(to: 0)
            resetAndFinishHide()
        }
    }

    private func resetAndFinishHide() {
        closeFolderRenameDialog()
        finishFolderRename()
        store.cancelUninstall()
        closeUninstallPresentation()
        store.folderOverlayIsDimmed = false
        store.openFolderID = nil
        store.searchText = ""
        store.optionIsPressed = false
        // 关闭界面时清掉错误提示，避免上次打开失败的信息残留到下次打开。
        store.errorMessage = nil
        // A drag can be interrupted when the launcher closes mid-drag (the
        // window is hidden before the drop completes, so `performDrop` never
        // runs). End it so the dragged icon isn't left in the dragged state
        // when the launcher is shown again.
        store.endDrag()
        finishHide()
    }

    private func finishHide() {
        setPresented(false)
        for panel in panels {
            panel.orderOut(nil)
        }
        setSpaceSwitchingHotKeysEnabled(false)
        diagnosticRecord("presentation", "hide-finished \(diagnosticPanelsSummary())")
    }

    func toggle() {
        diagnosticRecord("presentation", "toggle intent=\(showIntent) presented=\(isPresented) progress=\(diagnosticNumber(animator.visualProgress))")
        if showIntent && !panelsOutsideActiveSpace {
            hide()
        } else {
            show()
        }
    }

    // MARK: - Presentation helpers

    private var reduceMotion: Bool {
        UserDefaults.standard.bool(forKey: "reduceMotion")
    }

    /// The search capsule's window takes key so typing goes straight into the
    /// field (the main launcher panel can stay non-key — clicks on it still
    /// reach its tiles/catcher). Falls back to the main panel pre-build.
    private func makeSearchPanelKey() {
        (searchPanel ?? panels.first)?.makeKey()
    }

    // MARK: - Diagnostics

    var diagnosticLogPath: String { LauncherDiagnostics.shared.logURL.path }

    func revealDiagnosticLog() {
        LauncherDiagnostics.shared.record("diagnostics", "reveal-log")
        NSWorkspace.shared.activateFileViewerSelecting([LauncherDiagnostics.shared.logURL])
    }

    func copyDiagnosticLog() {
        let text = LauncherDiagnostics.shared.readRecentText()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text.isEmpty ? "暂无诊断日志" : text, forType: .string)
        LauncherDiagnostics.shared.record("diagnostics", "copy-log bytes=\(text.utf8.count)")
    }

    func clearDiagnosticLog() {
        LauncherDiagnostics.shared.clear()
        LauncherDiagnostics.shared.record("diagnostics", "log-cleared")
    }

    private func diagnosticRecord(_ category: String, _ message: String) {
        LauncherDiagnostics.shared.record(category, message)
    }

    private func diagnosticNumber(_ value: CGFloat) -> String {
        String(format: "%.3f", Double(value))
    }

    private func diagnosticPanelsSummary() -> String {
        guard !panels.isEmpty else { return "panels=[]" }
        let summaries = panels.enumerated().map { index, panel in
            let opacity = panel.contentView?.layer?.opacity ?? -1
            return "#\(index){visible=\(panel.isVisible),key=\(panel.isKeyWindow),activeSpace=\(panel.isOnActiveSpace),occlusion=\(panel.occlusionState.rawValue),window=\(panel.windowNumber),level=\(panel.level.rawValue),alpha=\(diagnosticNumber(panel.alphaValue)),layerOpacity=\(diagnosticNumber(CGFloat(opacity))),frame=\(NSStringFromRect(panel.frame))}"
        }
        return "panels=[\(summaries.joined(separator: ","))]"
    }

    private func schedulePresentationProbes(for attemptID: UUID) {
        for delay in [0.08, 0.35, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.presentationAttemptID == attemptID else { return }
                let visiblePanelCount = self.panels.filter(\.isVisible).count
                let activeSpacePanelCount = self.panels.filter(\.isOnActiveSpace).count
                let layerVisibleCount = self.panels.filter {
                    ($0.contentView?.layer?.opacity ?? 0) > 0.02
                }.count
                let anomalous = self.isPresented && (visiblePanelCount == 0 || layerVisibleCount == 0
                    || (delay >= 0.35 && activeSpacePanelCount < self.panels.count))
                self.diagnosticRecord(
                    anomalous ? "error" : "probe",
                    "show-probe id=\(attemptID.uuidString) delay=\(String(format: "%.2f", delay)) presented=\(self.isPresented) intent=\(self.showIntent) progress=\(self.diagnosticNumber(self.animator.visualProgress)) visiblePanels=\(visiblePanelCount) visibleLayers=\(layerVisibleCount) activeSpacePanels=\(activeSpacePanelCount) appActive=\(NSApp.isActive) \(self.diagnosticPanelsSummary())"
                )
            }
        }
    }

    // MARK: - Gesture (animator-driven, no SwiftUI re-render)

    /// How far past its resting size the launcher GRID (and its search capsule,
    /// in the above-the-menu-bar search panel) is at the very start of an
    /// opening (progress 0): scale runs `1 + arriveOvershoot → 1` while opening
    /// and `1 → 1 + arriveOvershoot` while closing — everything arrives
    /// oversized and settles to 1.0, and grows back out as it dismisses
    /// (native Launchpad).
    ///
    /// A large value is fine for the grid; the search capsule is rendered in a
    /// window above the menu bar so it is not clipped by the menu strip. At the
    /// most extreme overshoot the capsule may briefly rise past the physical
    /// top of the screen while still mostly transparent — lower this if that
    /// reads as too much.
    private static let arriveOvershoot: CGFloat = 0.25

    /// Animate panel layers directly. The launcher fades as ONE surface: every
    /// window's own layer carries the shared opacity, so wallpaper, grid and
    /// search capsule all fade together (the menu-bar cover uses a slightly
    /// faster `a^0.6` curve so it perceptually keeps pace over the dark menu
    /// bar). The launcher GRID — and, in its own window above the menu bar, the
    /// search capsule — zoom together around the screen centre on the shared
    /// `大→1 / 1→大` curve. No @Published change, so the SwiftUI view tree is
    /// never re-evaluated per frame.
    private func applyVisualChange(_ progress: CGFloat) {
        let scale: CGFloat
        let opacity: CGFloat
        if reduceMotion {
            scale = 1
            opacity = min(1, max(0, progress))
        } else {
            // One curve for both directions: opening travels progress 0→1,
            // closing travels 1→0, so closing is exactly the reverse of opening.
            // The grid/search arrive oversized (1 + arriveOvershoot) and settle
            // to 1.0 while fading in; closing grows back out while fading. Clamp
            // progress to [0, 1] so a spring overshoot can never push the scale
            // below its final size. Opacity uses the full gesture range, so
            // closing responds immediately and visible completion matches
            // the position used by the release decision.
            let p = min(1, max(0, progress))
            scale = 1 + Self.arriveOvershoot * (1 - p)
            opacity = p
        }
        // The menu-bar cover sits over the (dark, busy) system menu bar rather
        // than the desktop wallpaper, so the same numeric alpha reads as LESS
        // opaque there. Compensate with a faster-to-opaque curve (`a^0.6 >= a`)
        // so the strip perceptually fades in lock-step with the main window.
        let coverOpacity = min(1, max(0, pow(opacity, 0.6)))
        let center = presentationScreenCenter
        // The display link supplies every animation frame. Do not let Core
        // Animation add independent interpolation to the menu-bar cover.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for panel in panels {
            guard let contentView = panel.contentView, let layer = contentView.layer else { continue }
            let f = panel.targetFullFrame
            // Every surface's own window layer carries the shared opacity.
            layer.opacity = Float(panel is LauncherMenuBarCoverPanel ? coverOpacity : opacity)
            layer.transform = CATransform3DIdentity
            if panel is LauncherMenuBarCoverPanel {
                // The menu-bar cover is a static crop of the same wallpaper; its
                // geometry never moves.
                continue
            }
            if let root = contentView as? LauncherRootView {
                // Main wrapper fades the whole surface; only the grid content
                // child zooms — the wallpaper sibling stays static (scale 1).
                root.wallpaperHostingView.layer?.opacity = 1
                if let contentLayer = root.contentHostingView.layer {
                    contentLayer.opacity = 1
                    applyZoom(contentLayer, scale: scale, fullFrame: f, center: center)
                }
            } else if let passthrough = contentView as? SearchPassthroughView {
                // Search capsule surface: fades with the shared opacity and
                // scales with the grid; keep the (scaled) pill rect up to date
                // for click pass-through.
                applyZoom(layer, scale: scale, fullFrame: f, center: center)
                passthrough.pillRect = scaledPillRect(
                    slot: searchBarSlot,
                    scale: scale,
                    frameSize: f.size
                )
            }
        }
        let bucket = min(4, max(0, Int((min(1, max(0, progress)) * 4).rounded(.down))))
        if bucket != lastDiagnosticsProgressBucket {
            lastDiagnosticsProgressBucket = bucket
            diagnosticRecord("animation", "progress=\(diagnosticNumber(progress)) scale=\(diagnosticNumber(scale)) opacity=\(diagnosticNumber(opacity)) panels=\(panels.count)")
        }
    }

    /// Pin `layer`'s anchor to the shared screen centre and scale it there.
    /// Re-asserted every frame because AppKit sets a window content layer's
    /// anchor to (0,0) — with that default a plain scale would grow from the
    /// panel's corner instead of the centre. With
    ///   anchorPoint = pivot / size  and  position = pivot,
    /// the frame stays (0,0,size) (no shift) and the scale expands toward the
    /// on-screen centre shared by every panel (no seams).
    private func applyZoom(_ layer: CALayer, scale: CGFloat, fullFrame: NSRect, center: CGPoint) {
        let pivot = CGPoint(x: center.x - fullFrame.origin.x,
                            y: center.y - fullFrame.origin.y)
        layer.anchorPoint = CGPoint(x: pivot.x / fullFrame.width,
                                    y: pivot.y / fullFrame.height)
        layer.position = pivot
        layer.bounds = CGRect(origin: .zero, size: fullFrame.size)
        layer.transform = CATransform3DMakeScale(scale, scale, 1)
    }

    /// Where the search capsule sits once the whole surface is scaled by
    /// `scale` about the screen centre — the hit-testing region for the
    /// pass-through view, in the same TOP-DOWN coordinates the capsule is drawn
    /// in (screen centre top-down == height/2, width/2 of the full frame).
    private func scaledPillRect(slot: CGRect, scale: CGFloat, frameSize: CGSize) -> CGRect {
        let cx = frameSize.width / 2
        let cy = frameSize.height / 2
        let scaledCenter = CGPoint(x: cx + scale * (slot.midX - cx),
                                   y: cy + scale * (slot.midY - cy))
        let size = CGSize(width: slot.width * scale, height: slot.height * scale)
        // A little outward padding so the capsule's controls stay comfortably
        // inside the clickable region (glass highlight, shadows, etc.).
        return CGRect(x: scaledCenter.x - size.width / 2 - 6,
                      y: scaledCenter.y - size.height / 2 - 6,
                      width: size.width + 12,
                      height: size.height + 12)
    }

    /// Called once per gesture when the fingers have moved meaningfully.
    /// Presents the panels if the gesture is opening the launcher.
    private func prepareGesturePresentation() {
        guard !isPresented else {
            diagnosticRecord("gesture", "prepare-skipped reason=already-presented progress=\(diagnosticNumber(animator.visualProgress))")
            return
        }
        let attemptID = UUID()
        presentationAttemptID = attemptID
        lastDiagnosticsProgressBucket = -1
        diagnosticRecord("gesture", "prepare-presentation id=\(attemptID.uuidString) progress=\(diagnosticNumber(animator.visualProgress))")
        DockHoverObserver.shared.prepareForLauncherPresentation()
        // Panels are prepared before tracking starts. Rebuilding here would
        // snap the animator from inside its own onGestureBegin callback.
        guard !panels.isEmpty else {
            diagnosticRecord("error", "gesture-no-panels id=\(attemptID.uuidString) mode=\(displayMode)")
            isPinching = false
            animator.snap(to: 0)
            return
        }
        setPresented(true)
        setSpaceSwitchingHotKeysEnabled(true)
        store.optionIsPressed = !isKeyboardLocked && NSEvent.modifierFlags.contains(.option)
        NSApp.activate(ignoringOtherApps: true)
        applyVisualChange(animator.visualProgress)
        for panel in panels { panel.orderFront(nil) }
        // Re-assert after display (AppKit re-syncs layer geometry on order).
        applyVisualChange(animator.visualProgress)
        makeSearchPanelKey()
        diagnosticRecord("gesture", "panels-ordered id=\(attemptID.uuidString) \(diagnosticPanelsSummary())")
        schedulePresentationProbes(for: attemptID)
    }

    /// Main-thread entry point for a new four-finger contact (one hop per
    /// gesture from the raw-trackpad callback thread).
    func rawTrackpadGestureBegan(generation: UInt64) {
        // Queued wakeups can outlive their contact if the main thread was
        // busy. Never bind an old begin to a newer sequence's radius.
        guard inputLockMode != .keyboardAndTrackpad,
              let initial = TrackpadContactState.shared.snapshot(),
              initial.generation == generation,
              rawGestureGeneration != generation else { return }
        if animator.isTracking { animator.endTracking() }
        if !isPresented || panelsOutsideActiveSpace { preparePresentationPanelsIfNeeded() }
        guard !panels.isEmpty else { return }
        diagnosticRecord("gesture", "raw-begin generation=\(generation) presented=\(isPresented) progress=\(diagnosticNumber(animator.visualProgress))")
        isPinching = true
        rawGestureGeneration = generation
        baseProgressForGesture = min(1, max(0, animator.visualProgress))
        let base = baseProgressForGesture
        animator.beginTracking(base: base) {
            let sample = TrackpadContactState.shared.snapshot(for: generation)
            return LauncherGestureAnimator.TrackingSample(
                target: base + (sample?.motion ?? initial.motion) / LauncherGestureAnimator.rawSensitivity,
                timestamp: sample?.timestamp ?? initial.timestamp,
                contactActive: sample?.contactActive ?? false,
                cancelled: sample?.cancelled ?? true
            )
        }
    }

    func cancelTrackpadGesture() {
        guard animator.isTracking else { return }
        hide(animated: false)
    }

    private func setupAnimator() {
        animator.onVisualChange = { [weak self] progress in
            self?.applyVisualChange(progress)
        }
        animator.onGestureBegin = { [weak self] in
            self?.prepareGesturePresentation()
        }
        animator.onGestureRelease = { [weak self] progress, velocity, target in
            guard let self else { return }
            self.showIntent = target > 0.5
            self.diagnosticRecord("gesture", "release progress=\(self.diagnosticNumber(progress)) velocity=\(self.diagnosticNumber(velocity)) target=\(Int(target))")
        }
        animator.onSettleComplete = { [weak self] didOpen in
            self?.handleSettleComplete(didOpen)
        }
        animator.start(on: presentationScreen())
    }

    private func handleSettleComplete(_ didOpen: Bool) {
        diagnosticRecord("animation", "settle-complete opened=\(didOpen) progress=\(diagnosticNumber(animator.visualProgress)) \(diagnosticPanelsSummary())")
        isPinching = false
        rawGestureGeneration = nil
        showIntent = didOpen
        if !didOpen {
            resetAndFinishHide()
        }
    }

    // MARK: - NSEvent magnify (fallback when raw trackpad is unavailable)

    private func handleMagnify(_ event: NSEvent) {
        let ended = event.phase.contains(.ended)
        let cancelled = event.phase.contains(.cancelled)
        // A stray end event must not start a second gesture.
        guard animator.isTracking || (!ended && !cancelled) else { return }
        if event.phase.contains(.began) || !animator.isTracking {
            if animator.isTracking { animator.endTracking(cancelled: true) }
            if !isPresented || panelsOutsideActiveSpace { preparePresentationPanelsIfNeeded() }
            guard !panels.isEmpty else { return }
            isPinching = true
            magnifyOffset = 0
            magnifyTimestamp = event.timestamp
            baseProgressForGesture = min(1, max(0, animator.visualProgress))
            let base = baseProgressForGesture
            animator.beginTracking(base: base) { [weak self] in
                guard let self else {
                    return LauncherGestureAnimator.TrackingSample(target: base, timestamp: 0, contactActive: false)
                }
                return LauncherGestureAnimator.TrackingSample(
                    target: base - self.magnifyOffset / LauncherGestureAnimator.magnifySensitivity,
                    timestamp: self.magnifyTimestamp
                )
            }
        }
        // NSEvent supplies a delta for each event, not cumulative travel.
        magnifyOffset += CGFloat(event.magnification)
        magnifyTimestamp = event.timestamp
        if ended || cancelled {
            animator.endTracking(cancelled: cancelled)
        }
    }

    // MARK: - Event monitors

    private func installEventMonitors() {
        installGlobalEventMonitors()
        installSystemEventTap()
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.magnify, .swipe, .flagsChanged, .keyDown, .systemDefined, .scrollWheel, .otherMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .magnify:
                guard !RawTrackpadGestureMonitor.shared.isRunning else { return event }
                self.handleMagnify(event)
                return nil
            case .flagsChanged:
                self.store.optionIsPressed = !self.isKeyboardLocked && event.modifierFlags.contains(.option)
            case .keyDown:
                if self.isKeyboardLocked { return nil }
                return self.handleKeyDown(event)
            case .systemDefined:
                if self.isKeyboardLocked && InputLockFilter.isMediaKey(Int64(event.subtype.rawValue)) { return nil }
                if DockPreviewPanel.shared.isVisible {
                    if self.isMissionControlKeyDown(event) { DockPreviewPanel.shared.hideWindow(); return event }
                }
                if self.isPresented && self.isMissionControlKeyDown(event) {
                    self.hide(animated: false); return event
                }
                if self.isLaunchPanelKeyDown(event) { self.toggle(); return nil }
            case .scrollWheel:
                // Paging works during search too — search results are paginated
                // like the full grid, so scroll/swipe must turn pages there as
                // well (the old ScrollView list scrolled on its own instead).
                if self.isPresented, event.window is LauncherPanel,
                   self.store.uninstallRequest == nil, self.store.openFolderID == nil {
                    self.handleScroll(event); return nil
                }
            case .swipe:
                if DockPreviewPanel.shared.isVisible { DockPreviewPanel.shared.hideWindow(); return event }
                if self.isPresented { self.hide(animated: false); return event }
            case .otherMouseDown:
                if event.buttonNumber == 3 { self.store.pageBackward(); return nil }
                if event.buttonNumber == 4 { self.store.pageForward(); return nil }
            default: break
            }
            return event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        // Let Settings handle keyboard navigation, shortcuts and file panels.
        if event.window is NSSavePanel || event.window?.styleMask.contains(.titled) == true {
            return event
        }
        // While the Dock-hover preview is up it owns the keyboard:
        // Esc dismisses it and everything else is consumed so shortcuts
        // (⌘Q, ⌘W…) can't reach the backgrounded app through our key panel.
        if DockPreviewPanel.shared.isVisible {
            if event.keyCode == UInt16(kVK_Escape) {
                DockPreviewPanel.shared.hideWindow()
            } else {
                _ = DockPreviewPanel.shared.handleNavigationKey(Int(event.keyCode))
            }
            return nil
        }
        if isPresented {
            let arrows = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow]
            if event.keyCode == UInt16(kVK_F3)
                || (event.modifierFlags.contains(.control) && arrows.contains(Int(event.keyCode))) {
                hide(animated: false); return event
            }
        }
        if let dialog = folderRenameDialog, event.window === dialog {
            if event.keyCode == UInt16(kVK_Escape),
               (dialog.firstResponder as? NSTextView)?.hasMarkedText() != true {
                closeFolderRenameDialog()
                return nil
            }
            return event
        }
        if renamingFolderID != nil, let mainPanel = panels.first, event.window === mainPanel {
            // Escape first goes to the input method when it has marked text.
            if event.keyCode == UInt16(kVK_Escape),
               (mainPanel.firstResponder as? NSTextView)?.hasMarkedText() != true {
                finishFolderRename(save: false)
                return nil
            }
            return event
        }
        if event.keyCode == UInt16(kVK_Escape) {
            if store.uninstallRequest != nil { store.cancelUninstall() }
            else if !store.searchText.isEmpty { store.searchText = "" }
            else if store.openFolderID != nil { store.openFolderID = nil }
            else { hide() }
            return nil
        }
        if isPresented, let folderID = store.openFolderID {
            guard event.window is LauncherPanel, !event.modifierFlags.contains(.command),
                  store.uninstallRequest == nil,
                  store.aliasRequest == nil, store.errorMessage == nil, !store.reorderToCustomPrompt,
                  let folder = store.folder(id: folderID), let frame = presentedWindowFrame
            else { return event }

            let direction: ArrowDirection
            switch Int(event.keyCode) {
            case kVK_LeftArrow: direction = .left
            case kVK_RightArrow: direction = .right
            case kVK_UpArrow: direction = .up
            case kVK_DownArrow: direction = .down
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if let application = folder.applications.first(where: { $0.id == store.selectedFolderApplicationID }) {
                    // Holding Return to enter the folder must not immediately
                    // launch its first application on the key repeat.
                    if !event.isARepeat { launch(application) }
                }
                return nil
            default: return event
            }
            store.moveFolderSelection(in: folder, direction: direction,
                                      columns: FolderGridLayout(containerWidth: frame.width).columns)
            return nil
        }
        if event.modifierFlags.contains(.command), event.keyCode == UInt16(kVK_LeftArrow) {
            store.pageBackward(); return nil
        }
        if event.modifierFlags.contains(.command), event.keyCode == UInt16(kVK_RightArrow) {
            store.pageForward(); return nil
        }
        if store.searchText.isEmpty, store.openFolderID == nil {
            switch Int(event.keyCode) {
            case kVK_LeftArrow: store.moveSelection(by: -1); return nil
            case kVK_RightArrow: store.moveSelection(by: 1); return nil
            case kVK_UpArrow: store.moveSelection(by: -store.gridColumns); return nil
            case kVK_DownArrow: store.moveSelection(by: store.gridColumns); return nil
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if let entry = store.selectedEntry {
                    switch entry {
                    case .application(let app): launch(app)
                    case .folder(let folder): store.openFolder(folder, selectFirstApplication: true)
                    }
                    return nil
                }
            default: break
            }
        }
        return event
    }

    private func installGlobalEventMonitors() {
        if let m = globalSystemKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = globalModifierMonitor { NSEvent.removeMonitor(m) }
        globalSystemKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .systemDefined) { event in
            Task { @MainActor in
                let c = LauncherController.shared
                if !c.isKeyboardLocked && c.isLaunchPanelKeyDown(event) { c.toggle() }
            }
        }
        globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { event in
            Task { @MainActor in
                let c = LauncherController.shared
                c.store.optionIsPressed = !c.isKeyboardLocked && event.modifierFlags.contains(.option)
            }
        }
    }

    // MARK: - Temporary keyboard lock

    func lockKeyboard(includingTrackpad: Bool = false) {
        guard !isKeyboardLocked else { return }
        refreshAccessibilityPermission()
        guard accessibilityPermissionGranted else {
            requestAccessibilityPermission()
            return
        }
        installSystemEventTap()
        guard let tap = systemEventTap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) else {
            let alert = NSAlert()
            alert.messageText = "暂时无法锁定键盘"
            alert.informativeText = "LunchPad 未能启用键盘事件拦截。请确认已授予辅助功能权限，然后重新打开 LunchPad 再试。"
            alert.runModal()
            return
        }
        if includingTrackpad {
            guard let cursor = InputLockCursor(duration: InputLockMode.duration) else {
                let alert = NSAlert()
                alert.messageText = "暂时无法锁定触控板"
                alert.informativeText = "LunchPad 无法读取当前光标位置。请重试，也可以在菜单中单独锁定键盘。"
                alert.runModal()
                return
            }
            inputLockCursor = cursor
            diagnosticRecord("input-lock", "cursor-disconnect result=\(cursor.disconnectResult.rawValue)")
        }
        let mode: InputLockMode = includingTrackpad ? .keyboardAndTrackpad : .keyboard
        capsLockGuard = CapsLockGuard()
        store.optionIsPressed = false
        InputLockFilter.shared.setMode(mode, cursorAnchor: inputLockCursor?.anchor)
        inputLockMode = mode
        if includingTrackpad {
            inputLockHUD.show()
            TrackpadContactState.shared.cancelContact()
            cancelTrackpadGesture()
            DockPreviewPanel.shared.hideWindow()
        }
        diagnosticRecord("input-lock", "start mode=\(mode.rawValue) capsGuard=\(capsLockGuard != nil)")
        // Some keyboards change the HID state without a matching flagsChanged.
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.capsLockGuard?.restore()
                if InputLockFilter.shared.progress?.shouldUnlock == true {
                    self.unlockKeyboard()
                }
            }
        }
        inputLockTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func unlockKeyboard(showConfirmation: Bool = true) {
        if !showConfirmation { inputLockHUD.dismiss(showConfirmation: false) }
        guard isKeyboardLocked else { return }
        inputLockTimer?.invalidate()
        inputLockTimer = nil
        capsLockGuard?.restore()
        capsLockGuard = nil
        InputLockFilter.shared.setMode(.unlocked)
        inputLockCursor?.restore()
        inputLockCursor = nil
        inputLockMode = .unlocked
        if showConfirmation { inputLockHUD.dismiss(showConfirmation: true) }
        diagnosticRecord("input-lock", "end")
    }

    // MARK: - CGEvent Tap (system gesture blocking)

    private func installSystemEventTap() {
        guard AXIsProcessTrusted(), systemEventTap == nil else { return }
        let inputEvents: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged
        ]
        // NX_SYSDEFINED and trackpad gestures, including pressure and smart zoom.
        let eventTypes = inputEvents.map(\.rawValue) + [14, 18, 19, 20, 29, 30, 31, 32, 33, 34, 37, 38]
        let eventMask = eventTypes.reduce(CGEventMask(0)) { $0 | (1 << $1) }
        let pointer = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: eventMask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let c = Unmanaged<LauncherController>.fromOpaque(userInfo).takeUnretainedValue()
                // Re-enable on a tap timeout. This callback must never block:
                // a slow callback is exactly what gets the tap disabled by
                // timeout, which is what lets the system's own gestures
                // through. All state read below is thread-safe (AtomicBool /
                // NSLock / UserDefaults / event fields) — no main-thread hop.
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            c.unlockKeyboard()
                            if let t = c.systemEventTap { CGEvent.tapEnable(tap: t, enable: true) }
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }
                switch InputLockFilter.shared.action(for: type, event: event) {
                case .pinCursor(let anchor):
                    _ = CGWarpMouseCursorPosition(anchor)
                    return nil
                case .block:
                    if type == .flagsChanged, event.getIntegerValueField(.keyboardEventKeycode) == kVK_CapsLock {
                        DispatchQueue.main.async { c.capsLockGuard?.restore() }
                    }
                    return nil
                case .pass:
                    break
                }
                // System gesture events (rotate/begin/end/gesture/magnify/swipe).
                // A candidate doesn't own events. Suppress them once a contact
                // is claimed or while the launcher is already on screen, with
                // a short grace for trailing events. Show Desktop takes priority.
                if [18, 19, 20, 29, 30, 31].contains(type.rawValue) {
                    let presented = LauncherController.isPresentedOnScreen
                    let claimed = RawTrackpadGestureMonitor.hasClaimedGesture
                    let suppressed = RawTrackpadGestureMonitor.isSystemGestureSuppressed
                    let yieldsToDesktop = RawTrackpadGestureMonitor.yieldsToDesktop
                    let swallow = !yieldsToDesktop && (presented || claimed || suppressed)
                    let eventName: String
                    switch type.rawValue {
                    case 18: eventName = "rotate"
                    case 19: eventName = "begin"
                    case 20: eventName = "end"
                    case 29: eventName = "gesture"
                    case 30: eventName = "magnify"
                    default: eventName = "swipe"
                    }
                    GestureTouchDiagnostics.shared.noteSystemGesture(
                        eventName,
                        "decision=\(swallow ? "swallow" : "pass")"
                            + " presented=\(presented ? 1 : 0)"
                            + " claimed=\(claimed ? 1 : 0)"
                            + " suppress=\(suppressed ? 1 : 0)"
                            + " yield=\(yieldsToDesktop ? 1 : 0)"
                    )
                    if swallow {
                        if type.rawValue == 19 {
                            RawTrackpadGestureMonitor.pendingBeginGesture = true
                            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.06) {
                                if RawTrackpadGestureMonitor.pendingBeginGesture {
                                    RawTrackpadGestureMonitor.pendingBeginGesture = false
                                }
                            }
                        }
                        if type.rawValue == 20 {
                            RawTrackpadGestureMonitor.pendingBeginGesture = false
                        }
                        return nil
                    }
                    // This gesture belongs to the system; never leave a stale
                    // pending flag from our own swallowed begins behind.
                    if type.rawValue == 19 || type.rawValue == 20 {
                        RawTrackpadGestureMonitor.pendingBeginGesture = false
                    }
                }
                // 拖拽期间把指针拉回启动台所在显示器：图标无法被拖到其他显示器。
                // 拖拽时鼠标移动以 leftMouseDragged 形式上报，因此一并处理。
                if (type == .mouseMoved || type == .leftMouseDragged
                    || type == .rightMouseDragged || type == .otherMouseDragged),
                   let clamped = c.clampDragPointer(event.location)
                {
                    CGWarpMouseCursorPosition(clamped)
                }
                // A drop outside every SwiftUI destination has no
                // `performDrop` callback. Observe the session's real mouse-up
                // and clear any surviving drag state after AppKit has had a
                // chance to deliver a valid destination drop on the main run
                // loop. This prevents the launcher remaining stuck in drag UI.
                if type == .leftMouseUp {
                    RawTrackpadGestureMonitor.checkDesktopExitClick(
                        at: event.location, clickCount: event.getIntegerValueField(.mouseEventClickState)
                    )
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        MainActor.assumeIsolated {
                            c.store.finishAbandonedDragIfNeeded()
                        }
                    }
                }
                let desktopEscape = type == .keyDown
                    && event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Escape)
                    && RawTrackpadGestureMonitor.noteDesktopEscape()
                // The dock-hover preview panel keeps the background application
                // inactive, so navigation keys are handled at the session tap.
                if type == .keyDown, DockPreviewPanel.isPresentedOnScreen {
                    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                    let handledKeys: Set<Int64> = [36, 53, 76, 123, 124, 125, 126]
                    if handledKeys.contains(keyCode) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                if keyCode == 53 {
                                    DockPreviewPanel.shared.hideWindow()
                                } else {
                                    _ = DockPreviewPanel.shared.handleNavigationKey(Int(keyCode))
                                }
                            }
                        }
                        return desktopEscape ? Unmanaged.passUnretained(event) : nil
                    }
                }
                if desktopEscape { return Unmanaged.passUnretained(event) }
                // keyDown: trigger the configured shortcut even when the app is
                // backgrounded. The trigger is dispatched async — never sync.
                if type == .keyDown, c.matchesConfiguredShortcut(event) {
                    if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { c.triggerConfiguredShortcut() }
                        }
                    }
                    return nil
                }
                // Everything else is handled by the local event monitor when
                // the launcher is presented — pass through untouched.
                return Unmanaged.passUnretained(event)
            }, userInfo: pointer
        ) else { return }
        systemEventTap = tap
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap); systemEventTap = nil; return
        }
        systemEventTapSource = source
        let ctx = EventTapThreadContext(tap: tap, source: source)
        let t = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), ctx.source, .commonModes)
            CGEvent.tapEnable(tap: ctx.tap, enable: true)
            CFRunLoopRun()
        }
        t.name = "com.king.LunchPad.event-tap"
        t.qualityOfService = .userInteractive
        systemEventTapThread = t
        t.start()
    }

    // Presented-state key/scroll handling moved entirely to the local event
    // monitor (installEventMonitors): the launcher is key and full-screen while
    // presented, so it receives those events directly. Keeping them out of the
    // tap removes the main-thread hop that could stall and disable the tap.

    // MARK: - Scroll pagination

    private func handleScroll(_ event: NSEvent) {
        guard store.uninstallRequest == nil, store.openFolderID == nil else { return }
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) { resetScrollGesture() }
        if !event.momentumPhase.isEmpty {
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { resetScrollGesture() }
            return
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { resetScrollGesture(); return }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            scrollGestureEndTimer?.invalidate()
            scrollGestureEndTimer = Timer.scheduledTimer(withTimeInterval: 0.24, repeats: false) { _ in
                Task { @MainActor in LauncherController.shared.resetScrollGesture() }
            }
            guard !scrollGestureDidTurnPage else { return }
            scrollAccumulator += delta
            guard abs(scrollAccumulator) >= 42 else { return }
            if scrollAccumulator < 0 { store.pageForward() } else { store.pageBackward() }
            scrollGestureDidTurnPage = true; scrollAccumulator = 0; lastPageTurn = Date()
        } else {
            guard abs(delta) >= 1, Date().timeIntervalSince(lastPageTurn) > 0.32 else { return }
            if delta < 0 { store.pageForward() } else { store.pageBackward() }
            lastPageTurn = Date()
        }
    }

    private func resetScrollGesture() {
        scrollGestureEndTimer?.invalidate(); scrollGestureEndTimer = nil
        scrollAccumulator = 0; scrollGestureDidTurnPage = false
    }

    // MARK: - Raw trackpad monitor

    private func installRawTrackpadMonitorIfAllowed() {
        guard AXIsProcessTrusted() else { return }
        RawTrackpadGestureMonitor.shared.start()
    }

    // MARK: - Hot key

    private func installHotKey() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return noErr }
            var id = EventHotKeyID()
            let s = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard s == noErr else { return noErr }
            let c = Unmanaged<LauncherController>.fromOpaque(userData).takeUnretainedValue()
            if id.id == 1 { Task { @MainActor in c.triggerConfiguredShortcut() } }
            return noErr
        }, 1, &type, pointer, &eventHandler)
        registerLauncherHotKey(
            keyCode: UInt32(UserDefaults.standard.integer(forKey: "keyboard-shortcut-key-code")),
            modifiers: UInt32(UserDefaults.standard.integer(forKey: "keyboard-shortcut-modifiers")),
            label: UserDefaults.standard.string(forKey: "keyboard-shortcut-label") ?? "F4"
        )
    }

    private func registerLauncherHotKey(keyCode: UInt32, modifiers: UInt32, label: String) {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        let id = EventHotKeyID(signature: 0x4C4E5044, id: 1)
        let s = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &hotKey)
        if s != noErr && !AXIsProcessTrusted() {
            store.errorMessage = "快捷键 \(label) 已被其他应用占用，请录制其他组合。"
        }
    }

    private func triggerConfiguredShortcut() {
        guard !isKeyboardLocked, Date().timeIntervalSince(lastShortcutTrigger) > 0.28 else { return }
        lastShortcutTrigger = Date(); toggle()
    }

    private func setSpaceSwitchingHotKeysEnabled(_ enabled: Bool) {
        spaceSwitchingHotKeys.forEach { UnregisterEventHotKey($0) }
        spaceSwitchingHotKeys.removeAll()
    }

    // MARK: - Helpers

    /// 拖拽约束：指针越出启动台所在显示器时返回应拉回的位置。
    nonisolated private func clampDragPointer(_ location: CGPoint) -> CGPoint? {
        let (frame, active) = Self.dragConstraint.get()
        guard active, !frame.isEmpty, !frame.contains(location) else { return nil }
        return CGPoint(
            x: min(max(location.x, frame.minX), frame.maxX),
            y: min(max(location.y, frame.minY), frame.maxY)
        )
    }

    /// Reads only thread-safe state (UserDefaults + CGEvent fields), so the
    /// CGEvent tap can call it on its own thread without a main-thread hop.
    nonisolated private func matchesConfiguredShortcut(_ event: CGEvent) -> Bool {
        let d = UserDefaults.standard
        guard Int(event.getIntegerValueField(.keyboardEventKeycode)) == d.integer(forKey: "keyboard-shortcut-key-code") else { return false }
        let cfg = UInt32(d.integer(forKey: "keyboard-shortcut-modifiers"))
        var got: UInt32 = 0
        if event.flags.contains(.maskCommand) { got |= UInt32(cmdKey) }
        if event.flags.contains(.maskAlternate) { got |= UInt32(optionKey) }
        if event.flags.contains(.maskControl) { got |= UInt32(controlKey) }
        if event.flags.contains(.maskShift) { got |= UInt32(shiftKey) }
        return got == cfg
    }

    private func isLaunchPanelKeyDown(_ event: NSEvent) -> Bool {
        (event.data1 & 0xFFFF0000) >> 16 == 13 && (event.data1 & 0x0000FF00) >> 8 == 0x0A
    }

    private func isMissionControlKeyDown(_ event: NSEvent) -> Bool {
        (event.data1 & 0xFFFF0000) >> 16 == 32 && (event.data1 & 0x0000FF00) >> 8 == 0x0A
    }

    // MARK: - Display / Panels

    private func rebuildPanels() {
        diagnosticRecord("panel", "rebuild-start existing=\(panels.count) mode=\(displayMode) screens=\(NSScreen.screens.count)")
        closeFolderRenameDialog()
        finishFolderRename()
        panels.forEach { $0.close() }
        searchPanel = nil
        searchBarSlot = .zero
        // Reset presented state so the next show()/toggle() starts clean.
        // Without this, unplugging the display that held the launcher leaves
        // isPresented = true with an empty panels array, which jams the
        // show/hide state machine (show() returns early, toggle() calls
        // hide() on an already-hidden controller, menu bar stays stuck on
        // "关闭 LunchPad").
        animator.snap(to: 0)
        setPresented(false)
        showIntent = false
        isPinching = false
        rawGestureGeneration = nil
        store.resetAdaptiveGrid()
        refreshDisplayOptions()
        backgroundImage.refreshWallpapers()
        guard let screen = presentationScreen() else {
            panels = []; panelDisplayID = nil
            diagnosticRecord("error", "rebuild-no-screen")
            return
        }
        panelDisplayID = displayID(for: screen)
        let displayLinkRetargeted = animator.retarget(on: screen)
        if displayLinkRetargeted {
            diagnosticRecord("animation", "display-link-retargeted display=\(panelDisplayID ?? -1) screen=\(screen.localizedName)")
        }
        // 拖拽指针约束到该显示器（CG 坐标：左上原点）。
        Self.dragConstraint.setFrame(screen.cgFrame)
        let dockL = max(0, screen.visibleFrame.minX - screen.frame.minX)
        let dockR = max(0, screen.frame.maxX - screen.visibleFrame.maxX)
        let dockB = max(0, screen.visibleFrame.minY - screen.frame.minY)
        let safe = screen.safeAreaInsets
        let menuBarH = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        // On displays without a notch (external monitors, non-notched built-ins)
        // `safe.top` is 0, so the search box would hug the top edge under the
        // short menu bar. Give those displays a baseline drop similar to what
        // the notch provides, so the search box sits at a consistent height.
        let topObstruction = max(menuBarH, safe.top > 0 ? safe.top : 34)
        let systemWallpaperURL = { [backgroundImage] in backgroundImage.systemWallpaperURL(for: screen) }
        let screenCenter = CGPoint(x: screen.frame.midX, y: screen.frame.midY)
        presentationScreenCenter = screenCenter
        // One full-screen window. It spans the whole display including the
        // Dock area, so the blurred wallpaper is a single continuous surface —
        // no separate Dock backdrop strip (which showed a seam/blank bar).
        // The panel's window level sits below the Dock, so the Dock still
        // renders on top of the wallpaper.
        let fullFrame = screen.frame
        let contentRect = NSRect(x: dockL, y: dockB,
                                 width: screen.frame.width - dockL - dockR,
                                 height: screen.frame.height - dockB)
        // Two surfaces stack inside one wrapper view (LauncherRootView):
        //   1. wallpaperHostingView — the static blurred wallpaper, full-bleed.
        //   2. contentHostingView   — grid / search field / folder overlay;
        //      the ONLY layer that scales (see applyVisualChange).
        // The menu-bar strip above `menuCoverHeight` is painted by a separate
        // cover panel at a higher window level; a constant mask on the wrapper
        // crops the wallpaper out of that strip so the two wallpaper surfaces
        // never double-fade over the menu bar.
        let contentRoot = ContentView(
            screenSize: fullFrame.size,
            contentRect: contentRect,
            searchTopObstruction: topObstruction,
            screenSafeInsets: EdgeInsets(top: safe.top, leading: safe.left, bottom: safe.bottom, trailing: safe.right))
            .environmentObject(store).environmentObject(self)
            .frame(width: fullFrame.width, height: fullFrame.height)
        let contentHostingView = NSHostingView(rootView: contentRoot)
        contentHostingView.frame = NSRect(origin: .zero, size: fullFrame.size)
        contentHostingView.autoresizingMask = [.width, .height]
        contentHostingView.wantsLayer = true
        contentHostingView.layer?.opacity = 1

        let wallpaperRoot = LauncherWallpaperRoot(
            systemWallpaperURL: systemWallpaperURL,
            screenSize: fullFrame.size)
            .environmentObject(backgroundImage)
            .frame(width: fullFrame.width, height: fullFrame.height)
        let wallpaperHostingView = NSHostingView(rootView: wallpaperRoot)
        wallpaperHostingView.frame = NSRect(origin: .zero, size: fullFrame.size)
        wallpaperHostingView.autoresizingMask = [.width, .height]
        wallpaperHostingView.wantsLayer = true
        wallpaperHostingView.layer?.opacity = 1

        let root = LauncherRootView(
            frame: fullFrame,
            wallpaperHostingView: wallpaperHostingView,
            contentHostingView: contentHostingView)

        let menuCoverHeight = max(menuBarH, safe.top)
        // The wrapper is never scaled (opacity + constant mask only), so its
        // own anchor/position/bounds are left to AppKit. The main launcher
        // remains below the Dock; a tightly bounded second panel covers only
        // the menu-bar rectangle at a higher level, using the same backdrop
        // source and opacity curve.
        let panel = LauncherPanel(contentRect: fullFrame)
        panel.acceptsKey = false // see LauncherPanel.acceptsKey
        panel.contentView = root
        panel.setFrame(fullFrame, display: false)
        panel.targetFullFrame = fullFrame
        if menuCoverHeight > 0 { root.installTopMask(hidingTopHeight: menuCoverHeight) }
        var builtPanels: [LauncherPanel] = [panel]
        if menuCoverHeight > 0 {
            let coverFrame = NSRect(
                x: fullFrame.minX,
                y: fullFrame.maxY - menuCoverHeight,
                width: fullFrame.width,
                height: menuCoverHeight
            )
            let coverRoot = LauncherMenuBarCoverView(
                systemWallpaperURL: systemWallpaperURL,
                screenSize: fullFrame.size,
                coverHeight: fullFrame.height
            )
            .environmentObject(self)
            .environmentObject(backgroundImage)
            .frame(width: fullFrame.width, height: fullFrame.height)
            let coverHostingView = NSHostingView(rootView: coverRoot)
            coverHostingView.frame = NSRect(origin: .zero, size: fullFrame.size)
            coverHostingView.wantsLayer = true
            let viewport = LauncherMenuBarViewport(
                frame: NSRect(origin: .zero, size: coverFrame.size),
                wallpaperView: coverHostingView
            )
            let coverPanel = LauncherMenuBarCoverPanel(contentRect: coverFrame)
            coverPanel.contentView = viewport
            coverPanel.setFrame(coverFrame, display: false)
            coverPanel.targetFullFrame = coverFrame
            builtPanels.append(coverPanel)
        }
        // The search capsule's rest position, derived from the SAME vertical
        // layout math ContentView uses to centre its content: the launcher box
        // is centred in the Dock-excluded content area, and the capsule sits
        // just under the menu bar / notch inset (topObstruction + 2), matching
        // the transparent placeholder that reserves that row in the grid.
        let contentAreaHeight = contentRect.height
        let bottomMargin: CGFloat = 14 + safe.bottom
        let launcherBoxHeight = max(320, contentAreaHeight - safe.top - bottomMargin)
        let contentTop = (contentAreaHeight - launcherBoxHeight) / 2
            + (safe.top - bottomMargin) / 2
        let pillTop = contentTop + topObstruction + 2
        let pillWidth: CGFloat = 250
        let pillHeight: CGFloat = 42
        let centerX = contentRect.midX - contentRect.origin.x
        searchBarSlot = CGRect(
            x: centerX - pillWidth / 2,
            y: pillTop,
            width: pillWidth,
            height: pillHeight)
        // The search capsule window: full-screen and transparent, at a level
        // ABOVE the menu bar (and above the menu-bar cover), so the capsule can
        // zoom together with the grid and never be clipped by the menu strip.
        // Only the capsule rect is interactive; everything else is click-through
        // (SearchPassthroughView). It is animated by applyVisualChange exactly
        // like the main grid layer (same scale + screen-centre pivot).
        let searchRoot = LauncherSearchFieldHost()
            .environmentObject(store)
            .environmentObject(self)
            .frame(width: fullFrame.width, height: fullFrame.height)
        let searchHosting = NSHostingView(rootView: searchRoot)
        searchHosting.frame = NSRect(origin: .zero, size: fullFrame.size)
        searchHosting.autoresizingMask = [.width, .height]
        searchHosting.wantsLayer = true
        searchHosting.layer?.opacity = 1
        let passthrough = SearchPassthroughView(
            frame: NSRect(origin: .zero, size: fullFrame.size),
            hostingView: searchHosting
        )
        // Rest position hit area is known up front; applyVisualChange refines it
        // as the capsule zooms.
        passthrough.pillRect = searchBarSlot
        let searchPanel = LauncherSearchPanel(contentRect: fullFrame)
        searchPanel.contentView = passthrough
        searchPanel.setFrame(fullFrame, display: false)
        searchPanel.targetFullFrame = fullFrame
        self.searchPanel = searchPanel
        builtPanels.append(searchPanel)
        panels = builtPanels
        diagnosticRecord("panel", "rebuild-finished display=\(panelDisplayID ?? -1) screen=\(screen.localizedName) frame=\(NSStringFromRect(fullFrame)) visible=\(NSStringFromRect(screen.visibleFrame)) safe=\(screen.safeAreaInsets) panelLevel=\(panel.level.rawValue)")
        if isPresented { panels.forEach { $0.orderFront(nil) } }
    }

    private var panelsOutsideActiveSpace: Bool {
        panels.contains { !$0.isOnActiveSpace }
    }

    private func preparePresentationPanelsIfNeeded() {
        guard let screen = presentationScreen() else {
            diagnosticRecord("error", "prepare-panels-no-screen mode=\(displayMode)")
            return
        }
        let requestedDisplayID = displayID(for: screen)
        let outsideActiveSpace = panelsOutsideActiveSpace
        let needsRebuild = panels.isEmpty || panelDisplayID != requestedDisplayID || outsideActiveSpace
        diagnosticRecord("panel", "prepare mode=\(displayMode) requested=\(requestedDisplayID) current=\(panelDisplayID ?? -1) panels=\(panels.count) outsideActiveSpace=\(outsideActiveSpace) rebuild=\(needsRebuild)")
        if needsRebuild {
            rebuildPanels()
        } else if backgroundImage.url == nil {
            backgroundImage.refreshWallpapers()
        }
    }

    private var displayMode: String { UserDefaults.standard.string(forKey: "display-mode") ?? "active" }

    private func presentationScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        if displayMode == "fixed" {
            let id = UserDefaults.standard.integer(forKey: "fixed-display-id")
            if let f = screens.first(where: { displayID(for: $0) == id }) { return f }
        }
        let mouse = NSEvent.mouseLocation
        return screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? screens[0]
    }

    private func displayID(for screen: NSScreen) -> Int {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? screen.hashValue
    }

    // MARK: - Settings helpers

    var backgroundPreviewURL: URL? {
        guard let screen = presentationScreen() else { return nil }
        return backgroundImage.systemWallpaperURL(for: screen)
    }

    func refreshAccessibilityPermission() {
        let granted = AXIsProcessTrusted()
        guard granted != accessibilityPermissionGranted else { return }
        accessibilityPermissionGranted = granted
        diagnosticRecord("permissions", "accessibility=\(granted)")
        guard granted else {
            unlockKeyboard()
            watchForAccessibilityGrant(interval: 5)
            return
        }
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        installGlobalEventMonitors()
        installSystemEventTap()
        installRawTrackpadMonitorIfAllowed()
        DockHoverObserver.shared.stop()
        DockHoverObserver.shared.start()
    }

    func setDockIconVisible(_ visible: Bool) {
        UserDefaults.standard.set(visible, forKey: "show-dock-icon"); applyDockIconPreference()
    }

    func setKeyboardShortcut(keyCode: Int, modifiers: UInt32, label: String) {
        UserDefaults.standard.set(keyCode, forKey: "keyboard-shortcut-key-code")
        UserDefaults.standard.set(Int(modifiers), forKey: "keyboard-shortcut-modifiers")
        UserDefaults.standard.set(label, forKey: "keyboard-shortcut-label")
        registerLauncherHotKey(keyCode: UInt32(keyCode), modifiers: modifiers, label: label)
    }

    func showSettings() {
        // A menu can restore focus to its source panel when tracking ends.
        // Hand focus to Settings after AppKit returns to the normal run loop.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.openSettingsWindow() }
        }
    }

    private func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let settingsWindow, settingsWindow.isVisible || settingsWindow.isMiniaturized {
            bringSettingsToFront(settingsWindow)
            return
        }

        // Both launcher menus are hosted by AppKit, outside the Settings
        // scene. Invoke SwiftUI's native Command-comma item with its sender.
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu,
              let item = appMenu.items.first(where: { $0.keyEquivalent == "," }),
              let action = item.action,
              NSApp.sendAction(action, to: item.target, from: item) else {
            diagnosticRecord("settings", "open-command-unavailable")
            if let settingsWindow { bringSettingsToFront(settingsWindow) }
            return
        }
        if let settingsWindow { bringSettingsToFront(settingsWindow) }
    }

    func registerSettingsWindow(_ window: NSWindow) {
        settingsWindow = window
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.hidesOnDeactivate = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        // A new scene attaches its content before AppKit finishes ordering it.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.settingsWindow === window, window.isVisible else { return }
            self.bringSettingsToFront(window)
        }
    }

    private func bringSettingsToFront(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func presentFolderRenameDialog(id: UUID) {
        guard isPresented, showIntent, folderRenameDialog == nil,
              let folder = store.folder(id: id),
              let screen = panels.first?.screen ?? presentationScreen() else { return }
        finishFolderRename()

        let view = FolderRenameDialog(name: folder.name, onCancel: { [weak self] in
            self?.closeFolderRenameDialog()
        }, onSave: { [weak self] name in
            guard let self, self.folderRenameDialog != nil else { return }
            self.store.renameFolder(id: id, name: name)
            self.closeFolderRenameDialog()
        })
        let hostingView = NSHostingView(rootView: view)
        let size = hostingView.fittingSize
        let frame = NSRect(x: screen.frame.midX - size.width / 2,
                           y: screen.frame.midY - size.height / 2,
                           width: size.width, height: size.height)
        let dialog = LauncherDialogPanel(contentRect: frame)
        dialog.title = "重命名文件夹"
        dialog.contentView = hostingView

        let dimmingPanel = LauncherDimmingPanel(contentRect: screen.frame)
        dimmingPanel.contentView = NSHostingView(rootView: Color.black.opacity(0.32).ignoresSafeArea())
        folderRenameDialog = dialog
        folderRenameDimmingPanel = dimmingPanel
        dimmingPanel.orderFront(nil)
        dialog.makeKeyAndOrderFront(nil)
    }

    private func closeFolderRenameDialog() {
        guard let dialog = folderRenameDialog else { return }
        let restoreSearchFocus = dialog.isKeyWindow && isPresented && showIntent
        folderRenameDialog = nil
        dialog.close()
        folderRenameDimmingPanel?.close()
        folderRenameDimmingPanel = nil
        if restoreSearchFocus { makeSearchPanelKey() }
    }

    func beginFolderRename(id: UUID) {
        guard isPresented, renamingFolderID != id,
              let folder = store.folder(id: id) else { return }
        finishFolderRename()
        if store.openFolderID != id { store.openFolder(folder) }
        folderNameDraft = folder.name
        renamingFolderID = id
    }

    func focusFolderTitleEditor(id: UUID) -> Bool {
        guard isPresented, store.openFolderID == id, renamingFolderID == id,
              let mainPanel = panels.first else { return false }
        mainPanel.acceptsKey = true
        mainPanel.makeKey()
        return true
    }

    func finishFolderRename(save: Bool = true) {
        guard let id = renamingFolderID else { return }
        renamingFolderID = nil
        if save { store.renameFolder(id: id, name: folderNameDraft) }
        if let mainPanel = panels.first {
            mainPanel.acceptsKey = false
            if mainPanel.isKeyWindow, showIntent { makeSearchPanelKey() }
        }
    }

    func synchronizeUninstallPresentation() {
        guard isPresented, let r = store.uninstallRequest else { closeUninstallPresentation(); return }
        presentUninstallDialog(r)
    }

    private func presentUninstallDialog(_ request: UninstallRequest) {
        closeUninstallPresentation()
        guard let screen = panels.first?.screen ?? presentationScreen() else { return }
        let dp = LauncherDimmingPanel(contentRect: screen.frame)
        dp.contentView = NSHostingView(rootView: Color.black.opacity(0.32).ignoresSafeArea())
        dp.setFrame(screen.frame, display: false)
        let sz = NSSize(width: 700, height: 520)
        let fr = NSRect(x: screen.frame.midX - 350, y: screen.frame.midY - 260, width: 700, height: 520)
        let rp = LauncherDialogPanel(contentRect: fr)
        let rv = UninstallConfirmationView(request: request).environmentObject(store).frame(width: 700, height: 520)
        let rhv = NSHostingView(rootView: rv)
        rhv.frame = NSRect(origin: .zero, size: sz); rhv.autoresizingMask = [.width, .height]
        rp.contentView = rhv; rp.setFrame(fr, display: false)
        uninstallDimmingPanel = dp; uninstallDialogPanel = rp
        dp.orderFront(nil); rp.orderFront(nil); rp.makeKey()
    }

    private func closeUninstallPresentation() {
        uninstallDialogPanel?.orderOut(nil); uninstallDialogPanel?.close(); uninstallDialogPanel = nil
        uninstallDimmingPanel?.orderOut(nil); uninstallDimmingPanel?.close(); uninstallDimmingPanel = nil
    }

    func setDisplayMode(_ mode: String) {
        UserDefaults.standard.set(mode == "fixed" ? "fixed" : "active", forKey: "display-mode"); rebuildPanels()
    }

    func setFixedDisplayID(_ id: Int) {
        UserDefaults.standard.set(id, forKey: "fixed-display-id")
        if displayMode == "fixed" { rebuildPanels() }
    }

    func refreshDisplayOptions() {
        displayOptions = NSScreen.screens.map { s in
            LauncherDisplayOption(id: displayID(for: s), name: "\(s.localizedName)（\(Int(s.frame.width)) × \(Int(s.frame.height))）")
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            switch SMAppService.mainApp.status {
            case .enabled, .requiresApproval:
                if !enabled { try SMAppService.mainApp.unregister() }
            default:
                if enabled { try SMAppService.mainApp.register() }
            }
            refreshLoginItemStatus()
            if enabled, SMAppService.mainApp.status == .requiresApproval {
                store.errorMessage = "开机自启已设置，但还需在\u{201C}系统设置 → 通用 → 登录项与扩展\u{201D}中批准 LunchPad。"
            }
        } catch { refreshLoginItemStatus(); store.errorMessage = "无法修改开机启动：\(error.localizedDescription)" }
    }

    func refreshLoginItemStatus() {
        let status = SMAppService.mainApp.status
        loginItemStatus = status
        loginItemEnabled = Self.loginItemIsOn(status)
    }

    /// A successful `register()` on macOS 13+ lands the login item in
    /// `.requiresApproval` until the user approves it in System Settings —
    /// from the user's perspective launch-at-login is already turned on, so
    /// both `.enabled` and `.requiresApproval` count as on.
    private static func loginItemIsOn(_ status: SMAppService.Status) -> Bool {
        switch status {
        case .enabled, .requiresApproval: return true
        default: return false
        }
    }

    func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        // Let refresh handle the transition even if the prompt returns true immediately.
        _ = AXIsProcessTrustedWithOptions(opts)
        refreshAccessibilityPermission()
        if !accessibilityPermissionGranted { watchForAccessibilityGrant(interval: 1) }
    }

    private func watchForAccessibilityGrant(interval: TimeInterval) {
        permissionPollTimer?.invalidate()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { LauncherController.shared.refreshAccessibilityPermission() }
        }
        permissionPollTimer?.tolerance = interval * 0.2
    }

    private func applyDockIconPreference() {
        let visible = UserDefaults.standard.object(forKey: "show-dock-icon") as? Bool ?? true
        let wins = NSApp.windows.filter { $0.isVisible && $0.canBecomeKey && !($0 is LauncherPanel) }
        let keyWin = wins.first(where: \.isKeyWindow)
        NSApp.setActivationPolicy(visible ? .regular : .accessory)
        DispatchQueue.main.async {
            if visible, let icon = NSImage(named: "LaunchpadIcon") { NSApp.applicationIconImage = Self.resizedDockIcon(from: icon) }
            guard let w = keyWin ?? wins.first else { return }
            NSApp.activate(ignoringOtherApps: true); w.orderFront(nil); w.makeKeyAndOrderFront(nil)
        }
    }

    private static func resizedDockIcon(from src: NSImage) -> NSImage {
        let sz = NSSize(width: 128, height: 128)
        let img = NSImage(size: sz); img.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        src.draw(in: NSRect(origin: .zero, size: sz), from: .zero, operation: .sourceOver, fraction: 1)
        img.unlockFocus(); return img
    }

    func launch(_ application: LauncherApplication) {
        // Frequency is counted system-wide via the workspace launch observer,
        // so launching here needs no separate recording.
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        let name = application.name
        // Hide FIRST so the launcher closes while the app launches — previously
        // hide() ran in openApplication's completion, which only fires after the
        // target app has launched AND activated, adding a visible beat before
        // the close animation even started.
        hide()
        NSWorkspace.shared.openApplication(at: application.url, configuration: cfg) { _, error in
            guard let err = error?.localizedDescription else { return }
            Task { @MainActor in
                let c = LauncherController.shared
                c.store.errorMessage = "无法打开\u{201C}\(name)\u{201D}：\(err)"
                // 界面已在启动时关闭，提示不可见且会残留到下次打开；
                // 把启动台带回来显示错误，用户关闭界面后提示即被清除。
                if !c.isPresented { c.show() }
            }
        }
    }
}

// MARK: - Thread-safe atomic helpers

/// 拖拽期间把指针约束在启动台所在显示器内的线程安全状态：
/// tap 线程读取，主线程写入。
final class DragConstraintBox: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var frame = CGRect.zero
    nonisolated(unsafe) private var active = false
    nonisolated init() {}
    nonisolated func setFrame(_ frame: CGRect) { lock.lock(); self.frame = frame; lock.unlock() }
    nonisolated func setActive(_ active: Bool) { lock.lock(); self.active = active; lock.unlock() }
    nonisolated func get() -> (frame: CGRect, active: Bool) { lock.lock(); defer { lock.unlock() }; return (frame, active) }
}

private final class AtomicBool: @unchecked Sendable {
    nonisolated private let lock = NSLock()
    /// `unsafe` is fine: every access is guarded by `lock` above.
    nonisolated(unsafe) private var _value = false
    nonisolated init() {}
    nonisolated var value: Bool { lock.lock(); defer { lock.unlock() }; return _value }
    nonisolated func set(_ v: Bool) { lock.lock(); _value = v; lock.unlock() }
}

// MARK: - Drag icon compositor

/// Owns the visible drag icon independently from SwiftUI's NSDraggingSession.
/// The native dragging image is deliberately transparent, which lets this
/// panel switch from pointer-following to the return animation in the same
/// frame instead of waiting for AppKit's dragging-image fade to finish.
@MainActor
final class DragIconWindowController {
    static let shared = DragIconWindowController()

    private let panel: NSPanel
    private let imageView = NSImageView()
    private var trackingTimer: Timer?
    private var iconSize: CGFloat = 0

    private init() {
        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.draggingWindow)))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        imageView.imageAlignment = .alignCenter
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.masksToBounds = false
        panel.contentView = imageView
    }

    func begin(path: String, size: CGFloat) {
        stopTracking()
        panel.orderOut(nil)
        iconSize = size
        imageView.image = NSWorkspace.shared.icon(forFile: path)
        imageView.alphaValue = 1
        panel.alphaValue = 1
        positionAtPointer()
        panel.orderFrontRegardless()

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.positionAtPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        trackingTimer = timer
    }

    /// `destination` uses the launcher's top-left CG coordinate system.
    func returnTo(destination: CGRect, targetSize: CGFloat) {
        guard panel.isVisible else { return }
        stopTracking()
        guard let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height else {
            hide()
            return
        }
        let size = max(1, targetSize)
        let targetFrame = NSRect(
            x: destination.midX - size / 2,
            y: primaryHeight - destination.midY - size / 2,
            width: size,
            height: size
        )
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.78, 0.22, 1)
            panel.animator().setFrame(targetFrame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in self?.hide() }
        }
    }

    func hide() {
        stopTracking()
        panel.orderOut(nil)
        imageView.image = nil
    }

    private func positionAtPointer() {
        guard panel.isVisible || imageView.image != nil else { return }
        let mouse = NSEvent.mouseLocation
        panel.setFrame(
            NSRect(
                x: mouse.x - iconSize / 2,
                y: mouse.y - iconSize / 2,
                width: iconSize,
                height: iconSize
            ),
            display: true
        )
    }

    private func stopTracking() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }
}

// MARK: - Panel classes

private final class EventTapThreadContext: @unchecked Sendable {
    let tap: CFMachPort; let source: CFRunLoopSource
    init(tap: CFMachPort, source: CFRunLoopSource) { self.tap = tap; self.source = source }
}

private class LauncherPanel: NSPanel {
    var targetFullFrame: NSRect = .zero
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Below the Dock (kCGDockWindowLevel = 20) and menu bar (24) so the
        // window can extend under the Dock without covering it — the Dock
        // renders on top of the launcher's wallpaper, keeping the backdrop
        // continuous. Still above normal app windows (level 0).
        level = NSWindow.Level(rawValue: 18)
        isOpaque = false; backgroundColor = .clear; hasShadow = false
        hidesOnDeactivate = false; isReleasedWhenClosed = false
        // `.canJoinAllSpaces` lets the launcher appear on whichever Space is
        // active — without it the window is bound to the Space it was created
        // on (the app's launch Space) and can't be invoked anywhere else.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none; acceptsMouseMovedEvents = true
    }
    /// The search window has keyboard focus during normal launcher use.
    /// The main window can take focus while editing a folder title.
    var acceptsKey = true
    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { acceptsKey }
    /// Returns a frame scaled to `factor` around the center of targetFullFrame.
    func scaledFrame(_ factor: CGFloat) -> NSRect {
        let w = targetFullFrame.width * factor
        let h = targetFullFrame.height * factor
        return NSRect(
            x: targetFullFrame.midX - w / 2,
            y: targetFullFrame.midY - h / 2,
            width: w, height: h
        )
    }
}

/// Full-screen container for the launcher's two surfaces: the static blurred
/// wallpaper (back) and the zooming content (front, see applyVisualChange).
///
/// Opacity lives on THIS wrapper's layer so every surface fades together, and
/// a one-time constant mask crops the wallpaper out of the menu-bar strip
/// (painted by `LauncherMenuBarCoverPanel` above). Because the wrapper itself
/// is never scaled, the mask stays fixed in screen space no matter how far the
/// content child is zoomed — no per-frame scale math is needed.
private final class LauncherRootView: NSView {
    let wallpaperHostingView: NSView
    let contentHostingView: NSView

    init(frame: NSRect, wallpaperHostingView: NSView, contentHostingView: NSView) {
        self.wallpaperHostingView = wallpaperHostingView
        self.contentHostingView = contentHostingView
        super.init(frame: frame)
        wantsLayer = true
        for view in [wallpaperHostingView, contentHostingView] {
            view.frame = NSRect(origin: .zero, size: frame.size)
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Hides the top `hidingTopHeight` points of the wrapper once — that strip
    /// is drawn by the separate menu-bar cover window, so the two wallpaper
    /// surfaces never double-fade over the menu bar. The mask frame is in the
    /// (unscaled) wrapper layer coordinates, so it crops a fixed band of the
    /// screen regardless of the content child's per-frame zoom.
    func installTopMask(hidingTopHeight: CGFloat) {
        guard let layer else { return }
        let hidden = min(max(0, hidingTopHeight), frame.height)
        let mask = CALayer()
        mask.backgroundColor = NSColor.black.cgColor
        // Coordinate space follows the view's flip. A window content view is
        // bottom-up by default: keep rows [0, H-hidden], crop rows above.
        mask.frame = isFlipped
            ? CGRect(x: 0, y: hidden, width: frame.width, height: frame.height - hidden)
            : CGRect(x: 0, y: 0, width: frame.width, height: frame.height - hidden)
        layer.mask = mask
    }
}

/// Covers only the menu-bar rectangle. Its frame never intersects the Dock,
/// so it can sit above the menu bar without hiding or blocking the Dock.
private final class LauncherMenuBarViewport: NSView {
    let wallpaperView: NSView
    override var isFlipped: Bool { true }

    init(frame: NSRect, wallpaperView: NSView) {
        self.wallpaperView = wallpaperView
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        // Top-align the full-screen wallpaper in this menu-height viewport and
        // clip the remainder. Both this strip and the main launcher's wallpaper
        // are now STATIC (scale 1), so the top `menuCoverHeight` rows they show
        // line up exactly at the boundary — nothing is scaled per frame.
        addSubview(wallpaperView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class LauncherMenuBarCoverPanel: LauncherPanel {
    override init(contentRect: NSRect) {
        super.init(contentRect: contentRect)
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        acceptsMouseMovedEvents = false
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The window that hosts the search capsule. Full-screen, transparent, at a
/// level ABOVE the menu bar and the menu-bar cover strip (mainMenu + 2), so the
/// capsule can zoom together with the launcher grid and is never clipped by the
/// menu strip. It is made key so typing goes straight into the field.
private final class LauncherSearchPanel: LauncherPanel {
    override init(contentRect: NSRect) {
        super.init(contentRect: contentRect)
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        acceptsMouseMovedEvents = false
    }
}

/// Full-screen transparent content view for `LauncherSearchPanel`. Everything
/// is click-through (hitTest returns nil) EXCEPT the search capsule's current
/// scaled rect, so mouse events reach the launcher/cover windows below while
/// the capsule itself stays interactive (text field, clear / menu buttons).
private final class SearchPassthroughView: NSView {
    /// The capsule's current hit area, in TOP-DOWN local coordinates (matching
    /// how the capsule is drawn in SwiftUI). Updated every animation frame by
    /// `applyVisualChange`, and pre-set at build time.
    var pillRect: CGRect = .zero

    init(frame: NSRect, hostingView: NSView) {
        super.init(frame: frame)
        wantsLayer = true
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // The point arrives in this (non-flipped, bottom-up) view's coordinate
        // system; flip Y to compare against the top-down capsule rect. Outside
        // the capsule the window ignores the click and it passes to the windows
        // below (blank dismiss, grid tiles, menu-bar cover tap-to-hide).
        let topDownPoint = NSPoint(x: point.x, y: bounds.height - point.y)
        guard pillRect.contains(topDownPoint) else { return nil }
        return super.hitTest(point)
    }
}

private final class LauncherDimmingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        isOpaque = false; backgroundColor = .clear; hasShadow = false
        hidesOnDeactivate = false; isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]; animationBehavior = .none
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class LauncherDialogPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        isOpaque = false; backgroundColor = .clear; hasShadow = false
        hidesOnDeactivate = false; isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]; animationBehavior = .none
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
