import AppKit
import SwiftUI
import DashboardCore

struct PaneTerminal: NSViewRepresentable {
    let lines: [String]
    let kind: AgentKind
    let muted: Bool
    var followsBottom = true
    var wrapsLines = false
    /// 人が送った文に色を付ける（#99）
    var marksHuman = false
    let select: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(followsBottom: followsBottom, wrapsLines: wrapsLines, marksHuman: marksHuman)
    }

    func makeNSView(context: Context) -> NSScrollView {
        Self.makeScroll(coordinator: context.coordinator)
    }

    static func makeScroll(coordinator: Coordinator) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = !coordinator.wrapsLines
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .legacy
        scroll.scrollerKnobStyle = .light
        scroll.contentView.postsBoundsChangedNotifications = true

        let text = PaneTextView(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = coordinator.followsBottom
            ? PreviewTypography.inset
            : NSSize(width: PreviewTypography.inset.width, height: 2)
        text.isHorizontallyResizable = !coordinator.wrapsLines
        if coordinator.wrapsLines { text.autoresizingMask = [.width] }
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = coordinator.wrapsLines
        text.textContainer?.containerSize = NSSize(width: coordinator.wrapsLines ? scroll.contentSize.width : CGFloat.greatestFiniteMagnitude,
                                                   height: CGFloat.greatestFiniteMagnitude)
        // コードの「コピー」（#126）は、色を文の側で決め、下線と指の形だけ足す
        text.linkTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        text.delegate = coordinator
        text.setAccessibilityLabel("画面の末尾")
        scroll.documentView = text
        coordinator.attach(scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? PaneTextView)?.select = select
        context.coordinator.receive(lines, kind: kind, muted: muted)
    }

    final class PaneTextView: NSTextView {
        var select: (() -> Void)?
        var finishedSelecting: (() -> Void)?
        private(set) var trackingSelection = false

        override func mouseDown(with event: NSEvent) {
            trackingSelection = true
            super.mouseDown(with: event)
            trackingSelection = false
            if selectedRange().length == 0 { select?() }
            finishedSelecting?()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        private struct Snapshot: Equatable {
            let lines: [String]
            let kind: AgentKind
            let muted: Bool
        }

        private weak var scroll: NSScrollView?
        private var shown: Snapshot?
        private var latest: Snapshot?
        private var applying = false
        /// 今見せている行の中の、``` で囲まれたコード（「コピー」で写す中身。#126）
        private var shownCode: [ScreenCode.Block] = []
        let followsBottom: Bool

        let wrapsLines: Bool
        let marksHuman: Bool

        init(followsBottom: Bool = true, wrapsLines: Bool = false, marksHuman: Bool = false) {
            self.wrapsLines = wrapsLines
            self.marksHuman = marksHuman
            self.followsBottom = followsBottom
        }

        func attach(_ scroll: NSScrollView) {
            self.scroll = scroll
            if let text = scroll.documentView as? PaneTextView {
                text.finishedSelecting = { [weak self] in self?.applyLatest() }
                NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                                                       name: NSTextView.didChangeSelectionNotification, object: text)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                                                   name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        func receive(_ lines: [String], kind: AgentKind, muted: Bool) {
            latest = Snapshot(lines: lines, kind: kind, muted: muted)
            applyLatest()
        }

        /// コードの「コピー」を押したら、そのコードの中身を写す（#126）。ほかの行き先は NSTextView に任せる
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let block = PreviewTypography.copyBlock(link) else { return false }
            if shownCode.indices.contains(block) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(shownCode[block].text, forType: .string)
            }
            return true
        }

        @objc private func boundsChanged(_ note: Notification) {
            applyLatest()
        }

        private func applyLatest() {
            guard !applying, let scroll, let text = scroll.documentView as? PaneTextView,
                  !text.trackingSelection, text.selectedRange().length == 0,
                  let latest, latest != shown else { return }
            let visible = scroll.documentVisibleRect
            // An old snapshot remains readable while newer output is arriving.
            guard !followsBottom || shown == nil || text.bounds.maxY - visible.maxY <= 2 else { return }
            applying = true
            defer { applying = false }
            text.textStorage?.setAttributedString(PreviewTypography.text(latest.lines, kind: latest.kind, muted: latest.muted,
                                                                         wrapsLines: wrapsLines, marksHuman: marksHuman))
            if let layout = text.layoutManager, let container = text.textContainer {
                layout.ensureLayout(for: container)
                let used = layout.usedRect(for: container)
                text.setFrameSize(NSSize(
                    width: wrapsLines ? scroll.contentSize.width : max(scroll.contentSize.width, ceil(used.maxX) + 2 * text.textContainerInset.width),
                    height: max(scroll.contentSize.height, ceil(used.maxY) + 2 * text.textContainerInset.height)
                ))
            }
            shown = latest
            shownCode = ScreenCode.parse(latest.lines).blocks
            let clip = scroll.contentView
            let bottom = max(0, text.frame.height - clip.bounds.height)
            clip.scroll(to: NSPoint(x: visible.minX, y: followsBottom ? bottom : min(visible.minY, bottom)))
            scroll.reflectScrolledClipView(clip)
        }
    }
}
