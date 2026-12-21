import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit.hidsystem
import os

nonisolated enum InputLockMode: String {
    case unlocked, keyboard, keyboardAndTrackpad

    static let duration: TimeInterval = 60
    static let escapeHold: TimeInterval = 2
}

/// Shared by the event tap, the raw touch callback and the main thread.
/// Never construct an NSEvent here. Caps Lock can enter main-thread-only
/// input source handling during that conversion.
nonisolated final class InputLockFilter: Sendable {
    static let shared = InputLockFilter()

    private struct State {
        var mode: InputLockMode = .unlocked
        var deadline: TimeInterval = 0
        var escapeDown: TimeInterval?
        var cursorAnchor: CGPoint?

        mutating func updateEscape(down: Bool, now: TimeInterval) {
            if down {
                escapeDown = now
            } else {
                // A full hold may end between two timer ticks.
                if let start = escapeDown, now - start >= InputLockMode.escapeHold {
                    deadline = now
                    return
                }
                escapeDown = nil
            }
        }
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func setMode(_ mode: InputLockMode, cursorAnchor: CGPoint? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        state.withLock { $0 = State(mode: mode, deadline: now + InputLockMode.duration, cursorAnchor: cursorAnchor) }
    }

    struct Progress {
        let escape: Double
        let automaticUnlockSeconds: Int
        let shouldUnlock: Bool
    }

    var progress: Progress? {
        let now = ProcessInfo.processInfo.systemUptime
        return state.withLock { current in
            guard current.mode == .keyboardAndTrackpad else { return nil }
            let escape = current.escapeDown.map { min(1, (now - $0) / InputLockMode.escapeHold) } ?? 0
            let remaining = max(0, current.deadline - now)
            return Progress(
                escape: max(0, escape),
                automaticUnlockSeconds: Int(ceil(remaining)),
                shouldUnlock: escape >= 1 || remaining == 0
            )
        }
    }

    func blocksTrackpadTouches(at now: TimeInterval) -> Bool {
        state.withLock { $0.mode == .keyboardAndTrackpad && now < $0.deadline }
    }

    static func isMediaKey(_ subtype: Int64) -> Bool {
        subtype == 8 || subtype == 10 // NX_SUBTYPE_AUX_CONTROL_BUTTONS, NX_SUBTYPE_EJECT_KEY
    }

    enum EventAction: Equatable {
        case pass, block, pinCursor(CGPoint)
    }

    func action(for type: CGEventType, event: CGEvent) -> EventAction {
        state.withLock { current in
            guard current.mode != .unlocked else { return .pass }
            let combined = current.mode == .keyboardAndTrackpad
            // Bound the lock even if the UI run loop is temporarily busy.
            if combined && ProcessInfo.processInfo.systemUptime >= current.deadline { return .pass }
            switch type {
            case .keyDown, .keyUp:
                if combined, event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape,
                   event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    current.updateEscape(down: type == .keyDown, now: ProcessInfo.processInfo.systemUptime)
                }
                return .block
            case .flagsChanged:
                return .block
            default:
                break
            }

            if type.rawValue == 14 {
                // Quartz's NX_SYSDEFINED subtype field. Power and sleep events pass through.
                let subtype = event.getIntegerValueField(CGEventField(rawValue: 0x53)!)
                if Self.isMediaKey(subtype) { return .block }
                return combined && subtype == 7 ? .block : .pass // NX_SUBTYPE_AUX_MOUSE_BUTTONS
            }
            guard combined else { return .pass }
            switch type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                // Some WindowServer input paths update the cursor before the tap.
                if let anchor = current.cursorAnchor, event.location != anchor { return .pinCursor(anchor) }
                return .block
            default:
                // The remaining events in the mask are clicks, scrolls and gestures.
                return .block
            }
        }
    }
}

/// The WindowServer can move the cursor before the session tap sees the event.
/// Disconnect hardware motion for this lock, with a release independent of the
/// AppKit run loop so a stalled UI can't leave the cursor disconnected.
nonisolated final class InputLockCursor: Sendable {
    let anchor: CGPoint
    let disconnectResult: CGError
    private let disconnected: OSAllocatedUnfairLock<Bool>

    init?(duration: TimeInterval) {
        guard let location = CGEvent(source: nil)?.location else { return nil }
        // A warp lands on an integral screen point. Use that same point when
        // testing later movement so a fractional starting point can't loop.
        let anchor = CGPoint(x: floor(location.x), y: floor(location.y))
        self.anchor = anchor
        let result = CGAssociateMouseAndMouseCursorPosition(0)
        self.disconnectResult = result
        self.disconnected = OSAllocatedUnfairLock(initialState: result == .success)

        if result == .success {
            _ = CGWarpMouseCursorPosition(anchor)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + duration) { [weak self] in
                self?.restore()
            }
        }
    }

    func restore() {
        disconnected.withLock { active in
            if active {
                active = CGAssociateMouseAndMouseCursorPosition(1) != .success
            }
        }
    }

    deinit { restore() }
}

/// The HID driver toggles Caps Lock before a session event tap sees the key.
/// Keep the original state for the duration of the lock, including unlock.
@MainActor
final class CapsLockGuard {
    private let connection: io_connect_t
    private let original: Bool
    private static let selector = Int32(kIOHIDCapsLockState)

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        var handle: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &handle) == KERN_SUCCESS else {
            return nil
        }
        var value = false
        guard IOHIDGetModifierLockState(handle, Self.selector, &value) == KERN_SUCCESS else {
            IOServiceClose(handle)
            return nil
        }
        connection = handle
        original = value
    }

    func restore() {
        var value = false
        guard IOHIDGetModifierLockState(connection, Self.selector, &value) == KERN_SUCCESS,
              value != original else { return }
        IOHIDSetModifierLockState(connection, Self.selector, original)
    }

    deinit { IOServiceClose(connection) }
}
