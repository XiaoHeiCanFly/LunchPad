import AppKit
import Combine
import SwiftUI

/// Shows the combined input lock above app windows, including full-screen Spaces.
@MainActor
final class InputLockHUD {
    private let state = InputLockHUDState()
    private var dismissal: Task<Void, Never>?

    private lazy var panel: NSPanel = {
        let size = NSSize(width: 344, height: 344)
        let panel = InputLockHUDPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true
        panel.contentView = NSHostingView(rootView: InputLockHUDView(state: state, size: size))
        return panel
    }()

    func show() {
        dismissal?.cancel()
        dismissal = nil
        state.phase = .locked
        center(on: NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)
        panel.orderFrontRegardless()
    }

    func updatePosition() {
        guard state.phase != .hidden else { return }
        center(on: panel.screen ?? NSScreen.main)
    }

    func dismiss(showConfirmation: Bool) {
        guard state.phase != .hidden else { return }
        dismissal?.cancel()
        if !showConfirmation {
            state.phase = .hidden
            panel.orderOut(nil)
            dismissal = nil
            return
        }

        state.phase = .unlocked
        dismissal = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(680))
                self?.state.phase = .fading
                try await Task.sleep(for: .milliseconds(180))
                self?.panel.orderOut(nil)
                self?.state.phase = .hidden
                self?.dismissal = nil
            } catch {
                // A new lock or a session change superseded this dismissal.
            }
        }
    }

    private func center(on screen: NSScreen?) {
        guard let screen else { return }
        let frame = screen.frame
        panel.setFrameOrigin(NSPoint(
            x: (frame.midX - panel.frame.width / 2).rounded(),
            y: (frame.midY - panel.frame.height / 2).rounded()
        ))
    }
}

private final class InputLockHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class InputLockHUDState: ObservableObject {
    enum Phase {
        case hidden, locked, unlocked, fading

        var showsUnlocked: Bool { self == .unlocked || self == .fading }
        var isVisible: Bool { self == .locked || self == .unlocked }
    }
    @Published var phase: Phase = .hidden
}

private struct InputLockHUDView: View {
    @ObservedObject var state: InputLockHUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let size: NSSize
    private let ringSize: CGFloat = 250
    private let lockSize: CGFloat = 178
    private let ringLineWidth: CGFloat = 9
    private let progressGreen = Color(red: 0.27, green: 0.85, blue: 0.49)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: state.phase != .locked)) { _ in
            let unlocked = state.phase.showsUnlocked
            let progress = InputLockFilter.shared.progress
            let fraction = progress?.escape ?? 0
            let automaticSeconds = progress?.automaticUnlockSeconds ?? Int(InputLockMode.duration)

            ZStack {
                if !unlocked && fraction > 0 {
                    Circle()
                        .stroke(.white.opacity(0.38), lineWidth: ringLineWidth)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(progressGreen, style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                lockSymbol(unlocked: unlocked)
                if !unlocked {
                    countdown(automaticSeconds: automaticSeconds, fraction: fraction)
                        .foregroundStyle(Color(white: 0.13))
                        .offset(y: lockSize * 0.22)
                }
            }
            .frame(width: ringSize, height: ringSize)
            .overlay(alignment: .bottom) {
                if !unlocked {
                    Text("长按 Esc \(Int(InputLockMode.escapeHold)) 秒解锁")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.95), radius: 2, x: 0, y: 1)
                        .shadow(color: .black.opacity(0.65), radius: 6, x: 0, y: 2)
                        .offset(y: 28)
                }
            }
            .frame(width: size.width, height: size.height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(unlocked ? "已解锁" : "键盘和触控板已锁定")
            .accessibilityHint(unlocked ? "" : "长按 Esc \(Int(InputLockMode.escapeHold)) 秒解锁")
        }
        .opacity(state.phase.isVisible ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: state.phase.isVisible)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: state.phase.showsUnlocked)
    }

    private func lockSymbol(unlocked: Bool) -> some View {
        let top = Color(white: 0.93)
        let bottom = Color(white: 0.81)
        return Rectangle()
            .fill(.regularMaterial)
            .overlay {
                LinearGradient(
                    colors: [top, bottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .opacity(reduceTransparency ? 1 : 0.76)
            }
            .mask {
                Image(systemName: unlocked ? "lock.open.fill" : "lock.fill")
                    .font(.system(size: lockSize, weight: .semibold))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
            .compositingGroup()
            .opacity(reduceTransparency ? 1 : 0.72)
            .shadow(color: .black.opacity(0.26), radius: 1, y: 1)
            .shadow(color: .black.opacity(0.30), radius: 8, y: 4)
    }

    private func countdown(automaticSeconds: Int, fraction: Double) -> some View {
        let holdSeconds = ceil(InputLockMode.escapeHold * (1 - fraction) * 10) / 10
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            if fraction > 0 {
                Text(holdSeconds, format: .number.precision(.fractionLength(1)))
            } else {
                Text(automaticSeconds, format: .number)
            }
            Text("秒")
                .font(.system(size: 13, weight: .semibold))
        }
        .font(.system(size: 30, weight: .semibold, design: .rounded))
        .monospacedDigit()
    }
}
