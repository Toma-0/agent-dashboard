import AppKit
import SwiftUI

/// アプリの delegate として使う。編集中の全画面を終了確認の対象にする。
@MainActor
final class DashboardQuitDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        DraftCloseGuard.hasDraft(in: sender.windows) && !DraftCloseGuard.confirmDiscard()
            ? .terminateCancel : .terminateNow
    }

    /// 本当に終わるときだけ、アップデートの入れ替えを動かす（閉じるのを取りやめたときは動かさない）
    func applicationWillTerminate(_ notification: Notification) {
        AppUpdateModel.runPendingSwap()
    }
}

struct DraftCloseGuard: NSViewRepresentable {
    let hasDraft: Bool

    @MainActor static func confirmDiscard() -> Bool {
        let alert = NSAlert()
        alert.messageText = "入力中の内容を破棄して閉じますか？"
        alert.addButton(withTitle: "編集を続ける")
        alert.addButton(withTitle: "破棄して閉じる")
        return alert.runModal() == .alertSecondButtonReturn
    }

    @MainActor static func hasDraft(in windows: [NSWindow]) -> Bool {
        windows.contains { ($0.delegate as? Coordinator)?.needsConfirmation == true }
    }

    final class Host: NSView {
        var install: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { install?(window) }
        }
    }

    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        weak var window: NSWindow?
        weak var original: NSWindowDelegate?
        var hasDraft = false
        var needsConfirmation: Bool {
            hasDraft || (window?.firstResponder as? NSTextView)?.hasMarkedText() == true
        }

        func attach(_ window: NSWindow) {
            guard window.delegate !== self else { return }
            detach()
            self.window = window
            original = window.delegate
            window.delegate = self
        }

        func detach() {
            if window?.delegate === self { window?.delegate = original }
            window = nil
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if needsConfirmation && !DraftCloseGuard.confirmDiscard() { return false }
            return original?.windowShouldClose?(sender) ?? true
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> Host {
        let view = Host()
        view.install = { [weak coordinator = context.coordinator] in coordinator?.attach($0) }
        return view
    }
    func updateNSView(_ view: Host, context: Context) {
        context.coordinator.hasDraft = hasDraft
        if let window = view.window { context.coordinator.attach(window) }
    }
    static func dismantleNSView(_ view: Host, coordinator: Coordinator) { coordinator.detach() }
}
