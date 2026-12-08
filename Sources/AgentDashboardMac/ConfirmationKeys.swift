import AppKit
import SwiftUI

struct ConfirmationKeys: NSViewRepresentable {
    let confirm: (() -> Void)?
    let cancel: () -> Void
    var canCancel: () -> Bool = { true }
    var move: ((Int) -> Void)? = nil

    func makeNSView(context: Context) -> KeyView {
        KeyView()
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.confirm = confirm
        view.cancel = cancel
        view.canCancel = canCancel
        view.move = move
    }

    final class KeyView: NSView {
        var confirm: (() -> Void)?
        var cancel: (() -> Void)?
        var canCancel: () -> Bool = { true }
        var move: ((Int) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            guard window != nil else { return }
            let shownAt = ProcessInfo.processInfo.systemUptime

            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                      event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty else {
                    return event
                }
                switch event.keyCode {
                case 36, 76:
                    guard let confirm = self.confirm else { return event }
                    if Self.shouldConfirm(isRepeat: event.isARepeat, eventTime: event.timestamp, shownAt: shownAt) {
                        confirm()
                    }
                    return nil
                case 53:
                    guard self.canCancel() else { return event }
                    if !event.isARepeat { self.cancel?() }
                    return nil
                case 125, 126:
                    guard let move = self.move else { return event }
                    move(event.keyCode == 125 ? 1 : -1)
                    return nil
                default:
                    return event
                }
            }
        }

        static func shouldConfirm(isRepeat: Bool, eventTime: TimeInterval, shownAt: TimeInterval) -> Bool {
            !isRepeat && eventTime >= shownAt
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
