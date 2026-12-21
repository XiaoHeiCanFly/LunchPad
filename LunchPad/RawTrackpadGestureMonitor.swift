import AppKit
import ApplicationServices
import Darwin

private typealias MTDeviceRef = UnsafeMutableRawPointer
private typealias MTContactCallback = @convention(c) (
    MTDeviceRef?, UnsafeRawPointer?, Int32, Double, Int32
) -> Void
private typealias MTDeviceCreateDefaultFunction = @convention(c) () -> MTDeviceRef?
private typealias MTDeviceCreateListFunction = @convention(c) () -> CFArray?
private typealias MTRegisterContactFrameCallbackFunction = @convention(c) (MTDeviceRef?, MTContactCallback) -> Void
private typealias MTDeviceStartFunction = @convention(c) (MTDeviceRef?, Int32) -> Void
private typealias MTDeviceStopFunction = @convention(c) (MTDeviceRef?) -> Void

/// Tracks system-gesture suppression and four-finger contact so the CGEvent
/// tap can block Mission Control / spaces while a pinch is in progress.
private nonisolated final class TrackpadSystemGestureGate: @unchecked Sendable {
    static let shared = TrackpadSystemGestureGate()

    private let lock = NSLock()
    private var suppressUntil = Date.distantPast
    private var _pendingBeginGesture = false

    var pendingBeginGesture: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _pendingBeginGesture }
        set { lock.lock(); _pendingBeginGesture = newValue; lock.unlock() }
    }

    func suppress(for duration: TimeInterval) {
        lock.lock()
        suppressUntil = max(suppressUntil, Date().addingTimeInterval(duration))
        lock.unlock()
    }

    func clearSuppression() {
        lock.lock(); defer { lock.unlock() }
        suppressUntil = .distantPast
    }

    /// True while a four-finger attempt was seen recently — including the
    /// window after a failed attempt where fingers are still on the pad. The
    /// CGEvent tap must keep swallowing system gestures there, or the system
    /// fires its own action for the same contact.
    var isSuppressing: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date() < suppressUntil
    }

    var hasFourFingerContact: Bool {
        TrackpadContactState.shared.contactActive
    }
}

/// Shares desktop handoff state between the touch callback and event tap.
private nonisolated final class DesktopYieldGate: @unchecked Sendable {
    static let shared = DesktopYieldGate()

    private let lock = NSLock()
    private var handoff = DesktopGestureHandoff()
    private let probeQueue = DispatchQueue(label: "com.king.LunchPad.desktop-probe", qos: .userInitiated)
    // Accessed only on probeQueue. An absent layer is meaningful once this
    // Dock process has exposed the marker at least once.
    private var dockPIDWithDesktopMarker: pid_t?

    func noteSpread(_ motion: CGFloat) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let wasYielding = handoff.yields
        handoff.noteMotion(motion)
        return !wasYielding && handoff.yields
    }

    func beginSequence(launcherPresented: Bool, at now: TimeInterval) {
        // The system setting defaults to enabled when Dock has no override.
        let dockPreferences = UserDefaults.standard.persistentDomain(forName: "com.apple.dock")
        let enabled = dockPreferences?["showDesktopGestureEnabled"] as? Bool ?? true
        lock.lock()
        if launcherPresented {
            handoff.begin(launcherPresented: true, desktopGestureEnabled: enabled)
            lock.unlock()
            return
        }
        let ticket = handoff.beginWindowProbe(desktopGestureEnabled: enabled, at: now)
        lock.unlock()

        probeQueue.async { [self] in
            lock.lock()
            let stillNeeded = handoff.acceptsWindowState(for: ticket, at: ProcessInfo.processInfo.systemUptime)
            lock.unlock()
            guard stillNeeded else { return }
            let state = readDockWindowState()
            let sampledAt = ProcessInfo.processInfo.systemUptime
            lock.lock(); defer { lock.unlock() }
            handoff.recordWindowState(state, for: ticket, at: sampledAt)
        }
    }

    private func readDockWindowState() -> DesktopGestureHandoff.WindowState {
        guard let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
              !windows.isEmpty else { return .unknown }
        // Dock PID is part of the signature. LunchPad's own main panel also
        // uses layer 18.
        let hasMarker = windows.contains {
            ($0[kCGWindowOwnerPID as String] as? Int) == Int(dockPID)
                && ($0[kCGWindowLayer as String] as? Int) == 18
        }
        if hasMarker {
            dockPIDWithDesktopMarker = dockPID
            return .active
        }
        return dockPIDWithDesktopMarker == dockPID ? .inactive : .unknown
    }

    func allowsLauncherClaim(at now: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let state = handoff.resolveWindowProbe(at: now) {
            if handoff.yields { TrackpadSystemGestureGate.shared.clearSuppression() }
            LauncherDiagnostics.shared.record(
                "gesture-touch",
                "desktop-probe state=\(state.rawValue) yields=\(handoff.yields ? 1 : 0)"
            )
        }
        return !handoff.passesSystemEvents
    }

    var yields: Bool {
        lock.lock(); defer { lock.unlock() }
        return handoff.passesSystemEvents
    }

    var pendingRestoreGeneration: UInt64? {
        lock.lock(); defer { lock.unlock() }
        return handoff.pendingRestoreGeneration
    }

    @discardableResult
    func noteExternalExit(_ reason: String, for generation: UInt64? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard handoff.noteExternalExit(for: generation) else { return false }
        LauncherDiagnostics.shared.record("gesture-touch", "desktop-handoff external-exit reason=\(reason)")
        return true
    }

    func endSequence(_ event: TrackpadContactState.TerminalEvent) {
        lock.lock(); defer { lock.unlock() }
        let wasYielding = handoff.yields
        handoff.end(event)
        if wasYielding {
            LauncherDiagnostics.shared.record(
                "gesture-touch",
                "desktop-handoff end=\(event.outcome.rawValue) gen=\(event.generation) awaits-restore=\(handoff.awaitsRestore ? 1 : 0)"
            )
        }
    }
}

/// Pins the contact state machine to the trackpad that produced the
/// qualifying frames. A second device's empty frames must never interleave:
/// they would end the first device's gesture through the grace path.
private nonisolated final class ContactDeviceOwnership: @unchecked Sendable {
    static let shared = ContactDeviceOwnership()

    private let lock = NSLock()
    private var owner: MTDeviceRef?

    func isEligible(_ device: MTDeviceRef) -> Bool {
        // Ownership only matters while a contact or candidate is live. A stale
        // owner (expiry observed by a display frame instead of a touch frame)
        // must never lock out the other trackpad permanently.
        guard TrackpadContactState.shared.hasPendingState else {
            lock.lock(); owner = nil; lock.unlock()
            return true
        }
        lock.lock(); defer { lock.unlock() }
        return owner == nil || owner == device
    }

    func claim(_ device: MTDeviceRef) {
        lock.lock(); defer { lock.unlock() }
        if owner == nil { owner = device }
    }

    func releaseIfIdle() {
        guard !TrackpadContactState.shared.hasPendingState else { return }
        lock.lock(); owner = nil; lock.unlock()
    }
}

/// Aggregated per-sequence telemetry for the raw contact callback. Lines are
/// written only at sequence boundaries — never per frame — so the callback
/// stays allocation- and I/O-light. Everything here is lock-protected; the
/// terminal path runs under the contact state's lock, so keep the handler a
/// single line.
nonisolated final class GestureTouchDiagnostics: @unchecked Sendable {
    static let shared = GestureTouchDiagnostics()

    private let lock = NSLock()
    private var armedSince: TimeInterval?
    private var frames = 0
    private var qualifiedFrames = 0
    private var otherDeviceDrops = 0
    private var rawHistogram: [Int: Int] = [:]
    private var clusterHistogram: [Int: Int] = [:]
    private var lastCoordLogAt: TimeInterval = 0
    private var lastTapLogAt: TimeInterval = 0
    // Calibration context for palm-vs-finger discrimination (see armLag/paird).
    private var episodeStart: TimeInterval?
    private var lastContactAt: TimeInterval?
    private var armLag: TimeInterval?
    private var initialPairs: [CGFloat] = []
    private var latestCenters: [CGPoint] = []
    private var latestRecords: [[Float]] = []
    private var firstDipFrame: Int?
    private var rawDumpBudget = 10

    enum FrameAction {
        case ignore
        case arm
    }

    /// Records one processed frame. Counters only arm once a qualifying
    /// (four-cluster) frame appears, so ordinary one-finger use never accumulates.
    @discardableResult
    func noteFrame(
        raw: Int,
        clusters: Int,
        qualified: Bool,
        centers: [CGPoint],
        records: [[Float]] = []
    ) -> FrameAction {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if armedSince == nil {
            // Track the touch episode while cold: armLag measures how long
            // contacts were already present before the four-count arrived
            // (palm-first patterns arm with a large lag).
            if clusters > 0 {
                if let last = lastContactAt, now - last <= 0.1 {
                    // Continuation of the current touch episode.
                } else {
                    episodeStart = now
                }
                lastContactAt = now
            }
            guard qualified else { return .ignore }
            armedSince = now
            armLag = episodeStart.map { now - $0 } ?? -1
            initialPairs = FourFingerGeometry.sortedPairDistances(centers)
            latestCenters = centers
            latestRecords = records
            frames += 1
            qualifiedFrames += 1
            rawHistogram[raw, default: 0] += 1
            clusterHistogram[clusters, default: 0] += 1
            if rawDumpBudget > 0 {
                rawDumpBudget -= 1
                emitRawDumpLocked(records, tag: "arm")
            }
            return .arm
        }
        frames += 1
        if qualified {
            qualifiedFrames += 1
            if centers.count == 4 { latestCenters = centers }
            if !records.isEmpty { latestRecords = records }
        } else if firstDipFrame == nil {
            firstDipFrame = frames
        }
        rawHistogram[raw, default: 0] += 1
        clusterHistogram[clusters, default: 0] += 1
        return .ignore
    }

    private func emitRawDumpLocked(_ records: [[Float]], tag: String) {
        guard !records.isEmpty else { return }
        let body = records.enumerated().map { index, floats in
            let values = floats.map { String(format: "%.4f", $0) }.joined(separator: ",")
            return "c\(index)=[\(values)]"
        }.joined(separator: " ")
        LauncherDiagnostics.shared.record("gesture-touch", "raw-record \(tag) n=\(records.count) \(body)")
    }

    func noteOtherDeviceDrop() {
        lock.lock(); defer { lock.unlock() }
        guard armedSince != nil else { return }
        otherDeviceDrops += 1
    }

    func noteTerminal(_ event: TrackpadContactState.TerminalEvent) {
        lock.lock(); defer { lock.unlock() }
        guard let since = armedSince else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let qualifiedRatio = Double(qualifiedFrames) / Double(max(frames, 1))
        var line = "end=\(event.outcome.rawValue)"
            + " gen=\(event.generation)"
            + " dur=\(fixed(now - since))"
            + " motion=\(fixed(event.motion))"
            + " candidate-motion=\(fixed(event.candidateMotion))"
            + " peak-motion=\(fixed(event.peakMotion))"
            + " claimed=\(event.claimed ? 1 : 0)"
            + " frames=\(frames) qualified=\(qualifiedFrames)"
            + String(format: " qr=%.2f", qualifiedRatio)
            + " dip@=\(firstDipFrame.map(String.init) ?? "-")"
            + " raw=\(histogramText(rawHistogram))"
            + " clusters=\(histogramText(clusterHistogram))"
            + " other-drops=\(otherDeviceDrops)"
        line += String(format: " armLag=%.3f", armLag ?? -1)
        if initialPairs.count == 6, latestCenters.count == 4 {
            let latest = FourFingerGeometry.sortedPairDistances(latestCenters)
            if latest.count == 6 {
                let deltas = zip(latest, initialPairs)
                    .map { String(format: "%.3f", $0 - $1) }
                    .joined(separator: ",")
                line += " paird={\(deltas)}"
            }
        }
        // Sequences worth a raw-record dump without any user cooperation:
        // real motion, non-pinch topology churn, or a slow palm-style arm.
        if rawDumpBudget > 0,
           event.motion >= 0.03 || qualifiedRatio < 0.95 || (armLag ?? 0) > 0.15 {
            rawDumpBudget -= 1
            emitRawDumpLocked(latestRecords, tag: "end")
        }
        armedSince = nil
        frames = 0
        qualifiedFrames = 0
        otherDeviceDrops = 0
        rawHistogram = [:]
        clusterHistogram = [:]
        armLag = nil
        initialPairs = []
        latestCenters = []
        latestRecords = []
        firstDipFrame = nil
        LauncherDiagnostics.shared.record("gesture-touch", line)
    }

    /// Rate-limited: a broken contact layout would otherwise log every frame.
    func noteCoordViolation(x: CGFloat, y: CGFloat, index: Int) {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastCoordLogAt >= 60 else { return }
        lastCoordLogAt = now
        LauncherDiagnostics.shared.record(
            "gesture-touch",
            "coords-out-of-range index=\(index) x=\(x) y=\(y) — private contact layout may have changed"
        )
    }

    /// Audit line for system begin/end gesture events (rate-limited to 1/s).
    func noteSystemGesture(_ kind: String, _ flags: String) {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastTapLogAt >= 1 else { return }
        lastTapLogAt = now
        LauncherDiagnostics.shared.record("gesture-tap", "sys-gesture \(kind) \(flags)")
    }

    private func fixed(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    private func histogramText(_ histogram: [Int: Int]) -> String {
        let parts = histogram.keys.sorted().map { "\($0):\(histogram[$0] ?? 0)" }
        return "{\(parts.joined(separator: ","))}"
    }
}

/// Contacts are read as raw points and clustered first: a rolling finger
/// split into two reports, or a fifth contact at the pad edge, must not flip
/// the effective finger count.
private nonisolated let maximumTrackedContacts = 10

nonisolated private func lunchPadTrackpadContactCallback(
    _ device: MTDeviceRef?,
    _ contacts: UnsafeRawPointer?,
    _ contactCount: Int32,
    _ timestamp: Double,
    _ frame: Int32
) {
    let now = ProcessInfo.processInfo.systemUptime
    if InputLockFilter.shared.blocksTrackpadTouches(at: now) { return }
    let gate = TrackpadSystemGestureGate.shared
    let desktopGate = DesktopYieldGate.shared
    let presented = LauncherController.isPresentedOnScreen
    let contact = TrackpadContactState.shared

    // A second trackpad's frames must not interleave with the device that
    // owns the in-flight contact or candidate.
    if let device, !ContactDeviceOwnership.shared.isEligible(device) {
        GestureTouchDiagnostics.shared.noteOtherDeviceDrop()
        return
    }

    let rawCount = Int(contactCount)
    guard let contacts, rawCount > 0 else {
        GestureTouchDiagnostics.shared.noteFrame(
            raw: rawCount, clusters: 0, qualified: false, centers: []
        )
        contact.endContact(contactCount: 0, at: now)
        ContactDeviceOwnership.shared.releaseIfIdle()
        return
    }

    var points: [CGPoint] = []
    points.reserveCapacity(min(rawCount, maximumTrackedContacts))
    for index in 0..<min(rawCount, maximumTrackedContacts) {
        let record = contacts.advanced(by: index * 96)
        let x = CGFloat(record.load(fromByteOffset: 32, as: Float.self))
        let y = CGFloat(record.load(fromByteOffset: 36, as: Float.self))
        // Out-of-range coordinates usually mean the private contact layout
        // changed with an OS update; skip the frame and say so (rate-limited).
        guard x.isFinite, y.isFinite,
              x >= -0.15, x <= 1.15, y >= -0.15, y <= 1.15 else {
            GestureTouchDiagnostics.shared.noteCoordViolation(x: x, y: y, index: index)
            contact.endContact(contactCount: rawCount, at: now)
            ContactDeviceOwnership.shared.releaseIfIdle()
            return
        }
        points.append(CGPoint(x: x, y: y))
    }

    let centers = TrackpadContactClustering.centers(of: points)
    let qualified = centers.count == 4
    var records: [[Float]] = []
    if qualified {
        // Buffered for the interesting-sequence dump: full records of the
        // four-contact frames, used to locate a size/area field offline.
        records.reserveCapacity(min(rawCount, maximumTrackedContacts))
        for index in 0..<min(rawCount, maximumTrackedContacts) {
            let record = contacts.advanced(by: index * 96)
            var floats: [Float] = []
            floats.reserveCapacity(24)
            for offset in stride(from: 0, to: 96, by: 4) {
                floats.append(record.load(fromByteOffset: offset, as: Float.self))
            }
            records.append(floats)
        }
    }
    switch GestureTouchDiagnostics.shared.noteFrame(
        raw: rawCount, clusters: centers.count, qualified: qualified,
        centers: centers, records: records
    ) {
    case .ignore:
        break
    case .arm:
        desktopGate.beginSequence(launcherPresented: presented, at: now)
    }

    guard qualified else {
        contact.endContact(contactCount: centers.count, at: now)
        ContactDeviceOwnership.shared.releaseIfIdle()
        return
    }

    if let device { ContactDeviceOwnership.shared.claim(device) }
    gate.pendingBeginGesture = false

    let generation = contact.noteQualifiedFrame(
        FourFingerGeometry(centers: centers),
        allowsSpread: presented,
        allowsClaim: desktopGate.allowsLauncherClaim(at: now),
        at: now
    )
    if !presented, !contact.hasClaimedGesture,
       let sample = contact.snapshot(at: now), sample.contactActive,
       sample.motion <= -DesktopGestureHandoff.deliberateMotion,
       desktopGate.noteSpread(sample.motion) {
        gate.clearSuppression()
    }
    // One hop when this contact claims the gesture, including any motion
    // measured while the four contacts were still being confirmed.
    if let generation {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                LauncherController.shared.rawTrackpadGestureBegan(generation: generation)
            }
        }
    }
    // Hold system gestures back only once this contact's motion is
    // unambiguously a pinch — evaluated after the frame that may have
    // crossed the threshold. While yielding, the system keeps everything.
    if contact.hasClaimedGesture, !desktopGate.yields {
        gate.suppress(for: 0.6)
    }
    ContactDeviceOwnership.shared.releaseIfIdle()
}

@MainActor
final class RawTrackpadGestureMonitor {
    static let shared = RawTrackpadGestureMonitor()

    private(set) var isRunning = false

    private var frameworkHandle: UnsafeMutableRawPointer?
    private var createDefaultFunction: MTDeviceCreateDefaultFunction?
    private var createListFunction: MTDeviceCreateListFunction?
    private var registerFunction: MTRegisterContactFrameCallbackFunction?
    private var startFunction: MTDeviceStartFunction?
    private var stopFunction: MTDeviceStopFunction?
    private var registeredDevices: Set<MTDeviceRef> = []
    private var trackedDevices: [MTDeviceRef] = []
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?

    private init() {}

    func start() {
        guard !isRunning else { return }
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let frameworkHandle = dlopen(path, RTLD_NOW | RTLD_LOCAL),
              let registerSymbol = dlsym(frameworkHandle, "MTRegisterContactFrameCallback"),
              let startSymbol = dlsym(frameworkHandle, "MTDeviceStart") else {
            return
        }
        let createDefaultSymbol = dlsym(frameworkHandle, "MTDeviceCreateDefault")
        let createListSymbol = dlsym(frameworkHandle, "MTDeviceCreateList")
        guard createDefaultSymbol != nil || createListSymbol != nil else { return }

        self.frameworkHandle = frameworkHandle
        registerFunction = unsafeBitCast(registerSymbol, to: MTRegisterContactFrameCallbackFunction.self)
        startFunction = unsafeBitCast(startSymbol, to: MTDeviceStartFunction.self)
        if let stopSymbol = dlsym(frameworkHandle, "MTDeviceStop") {
            stopFunction = unsafeBitCast(stopSymbol, to: MTDeviceStopFunction.self)
        }
        if let createListSymbol {
            createListFunction = unsafeBitCast(createListSymbol, to: MTDeviceCreateListFunction.self)
        }
        if let createDefaultSymbol {
            createDefaultFunction = unsafeBitCast(createDefaultSymbol, to: MTDeviceCreateDefaultFunction.self)
        }

        TrackpadContactState.shared.setTerminalEventHandler { event in
            GestureTouchDiagnostics.shared.noteTerminal(event)
            DesktopYieldGate.shared.endSequence(event)
        }
        refreshDevices(reason: "start", restart: false)
        isRunning = true
        let center = NSWorkspace.shared.notificationCenter
        sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                RawTrackpadGestureMonitor.shared.handleSleep()
            }
        }
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                RawTrackpadGestureMonitor.shared.handleWake()
            }
        }
        activationObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { notification in
            MainActor.assumeIsolated {
                guard !LauncherController.isPresentedOnScreen,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.activationPolicy == .regular,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      app.bundleIdentifier != "com.apple.finder" else { return }
                DesktopYieldGate.shared.noteExternalExit("application-activated")
            }
        }
    }

    /// Sleep stops every known device (the framework drops delivery across
    /// sleep), and wake re-registers hot-plugged trackpads before restarting —
    /// gestures must survive both without an app relaunch.
    private func handleSleep() {
        for device in trackedDevices { stopFunction?(device) }
        TrackpadContactState.shared.cancelContact()
        LauncherController.shared.cancelTrackpadGesture()
    }

    private func handleWake() {
        refreshDevices(reason: "wake", restart: true)
    }

    private func refreshDevices(reason: String, restart: Bool) {
        var devices: [MTDeviceRef] = []
        if let createList = createListFunction, let list = createList() {
            // Deliberately not released: device pointers extracted from the
            // array must outlive it, and one small array per wake is nothing.
            let count = CFArrayGetCount(list)
            for index in 0..<count {
                guard let element = CFArrayGetValueAtIndex(list, index) else { continue }
                devices.append(UnsafeMutableRawPointer(mutating: element))
            }
        } else if let createDefault = createDefaultFunction, let device = createDefault() {
            devices.append(device)
        }

        var newCount = 0
        if let register = registerFunction {
            for device in devices where !registeredDevices.contains(device) {
                register(device, lunchPadTrackpadContactCallback)
                registeredDevices.insert(device)
                newCount += 1
            }
        }
        if restart { for device in devices { stopFunction?(device) } }
        for device in devices { startFunction?(device, 0) }
        trackedDevices = devices
        LauncherDiagnostics.shared.record(
            "gesture-touch",
            "devices reason=\(reason) count=\(devices.count) new=\(newCount) restart=\(restart)"
        )
    }

    nonisolated static var hasFourFingerContact: Bool {
        TrackpadSystemGestureGate.shared.hasFourFingerContact
    }

    /// This contact belongs to LunchPad until it ends, including reversals.
    nonisolated static var hasClaimedGesture: Bool {
        TrackpadContactState.shared.hasClaimedGesture && !DesktopYieldGate.shared.yields
    }

    /// Keep system gesture events flowing while a lookup is pending or the
    /// current contact has been handed to Show Desktop.
    nonisolated static var yieldsToDesktop: Bool {
        DesktopYieldGate.shared.yields
    }

    @discardableResult
    nonisolated static func noteDesktopEscape() -> Bool {
        guard !LauncherController.isPresentedOnScreen else { return false }
        return DesktopYieldGate.shared.noteExternalExit("escape")
    }

    nonisolated static func checkDesktopExitClick(at point: CGPoint, clickCount: Int64) {
        guard !LauncherController.isPresentedOnScreen,
              let generation = DesktopYieldGate.shared.pendingRestoreGeneration else { return }
        // AX takes a cross-process round trip. Keep it off the UI and event-tap threads.
        DispatchQueue.global(qos: .userInitiated).async {
            let gate = DesktopYieldGate.shared
            guard gate.pendingRestoreGeneration == generation,
                  !LauncherController.isPresentedOnScreen else { return }

            let system = AXUIElementCreateSystemWide()
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
                  let hit else { return }

            AXUIElementSetMessagingTimeout(hit, 0.10)
            if (try? hit.subrole()) == "AXApplicationDockItem" {
                gate.noteExternalExit("dock-application", for: generation)
            } else if clickCount >= 2 {
                // Finder may already be the foreground app when opening a
                // desktop folder, so it won't always issue an activation event.
                var pid: pid_t = 0
                guard AXUIElementGetPid(hit, &pid) == .success,
                      NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder"
                else { return }
                gate.noteExternalExit("finder-double-click", for: generation)
            }
        }
    }

    /// Recent four-finger activity (including failed attempts) still owns the
    /// system's gesture events for the suppression window.
    nonisolated static var isSystemGestureSuppressed: Bool {
        TrackpadSystemGestureGate.shared.isSuppressing
    }

    nonisolated static var pendingBeginGesture: Bool {
        get { TrackpadSystemGestureGate.shared.pendingBeginGesture }
        set { TrackpadSystemGestureGate.shared.pendingBeginGesture = newValue }
    }
}
