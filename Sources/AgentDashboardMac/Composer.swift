import AppKit
import SwiftUI
import DashboardCore
import UniformTypeIdentifiers

/// 空欄で押したキー（今は送る先が無く、打ち込みに入らないよう受け止めるだけ）
enum DashboardKey: String, CaseIterable, Sendable {
    case up, down, left, right, enter, escape, tab

    var label: String {
        switch self {
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .enter: "Enter"
        case .escape: "Esc"
        case .tab: "Tab"
        }
    }

    var title: String {
        switch self {
        case .up: "上矢印"
        case .down: "下矢印"
        case .left: "左矢印"
        case .right: "右矢印"
        default: label
        }
    }

    var requiresConfirmation: Bool { self == .enter || self == .escape }
}

class ComposerTextView: NSTextView {
    var submit: (() -> Void)?
    var sendKey: ((DashboardKey) -> Void)?
    var compositionChanged: (() -> Void)?

    var incomingPasteboard: NSPasteboard { .general }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        let existing = super.readablePasteboardTypes
        return existing + [NSPasteboard.PasteboardType.png, .tiff, .fileURL].filter { !existing.contains($0) }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), canPasteImage { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.shift, .option, .command, .control])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v",
           window?.firstResponder === self, canPasteImage {
            paste(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private var canPasteImage: Bool {
        guard isEditable, !hasMarkedText() else { return false }
        let board = incomingPasteboard
        return board.availableType(from: [.png, .tiff]) != nil || !Self.imagePaths(from: board).isEmpty
    }

    override func paste(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.paste(sender)
            return
        }
        let board = incomingPasteboard
        let paths = Self.imagePaths(from: board)
        if !paths.isEmpty {
            insertPaths(paths)
        } else if let png = Self.pngData(from: board) {
            do {
                insertPaths([try Attachments.savePNG(png)])
            } catch {
                NSSound.beep()
            }
        } else {
            super.paste(sender)
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if isEditable, !hasMarkedText(), !Self.imagePaths(from: sender.draggingPasteboard).isEmpty { return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if isEditable, !hasMarkedText(), !Self.imagePaths(from: sender.draggingPasteboard).isEmpty { return .copy }
        return super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if isEditable, !hasMarkedText(), !Self.imagePaths(from: sender.draggingPasteboard).isEmpty { return true }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = Self.imagePaths(from: sender.draggingPasteboard)
        guard isEditable, !hasMarkedText(), !paths.isEmpty else {
            return super.performDragOperation(sender)
        }
        let point = convert(sender.draggingLocation, from: nil)
        let index = characterIndexForInsertion(at: point)
        setSelectedRange(NSRange(location: index, length: 0))
        insertPaths(paths)
        return true
    }

    static func imagePaths(from board: NSPasteboard) -> [String] {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]) as? [URL] ?? []
        return urls.map(\.path).filter { $0.rangeOfCharacter(from: .newlines) == nil }
    }

    static func pngData(from board: NSPasteboard) -> Data? {
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = board.data(forType: type), let image = NSBitmapImageRep(data: data),
               let png = image.representation(using: .png, properties: [:]) { return png }
        }
        return nil
    }

    func insertPaths(_ paths: [String]) {
        let text = string as NSString
        let range = selectedRange()
        let end = NSMaxRange(range)
        let prefix = range.location > 0 && text.character(at: range.location - 1) != 10 ? "\n" : ""
        let suffix = end < text.length && text.character(at: end) != 10 ? "\n" : ""
        insertText(prefix + paths.joined(separator: "\n") + suffix, replacementRange: range)
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let modifiers = event.modifierFlags.intersection([.shift, .option, .command, .control])
        if isEditable, !hasMarkedText(), string.isEmpty, modifiers.isEmpty,
           let key = Self.emptyInputKey(for: event.keyCode) {
            if !event.isARepeat || !key.requiresConfirmation { sendKey?(key) }
            return
        }
        // The same Return that commits marked text always belongs to the input method.
        guard isEditable, isReturn, !hasMarkedText() else {
            super.keyDown(with: event)
            compositionChanged?()
            return
        }
        if modifiers.isEmpty {
            if !event.isARepeat { submit?() }
        } else if modifiers == .shift || modifiers == .option {
            insertNewline(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    private static func emptyInputKey(for keyCode: UInt16) -> DashboardKey? {
        switch keyCode {
        case 123: .left
        case 124: .right
        case 125: .down
        case 126: .up
        case 48: .tab
        case 53: .escape
        case 36, 76: .enter
        default: nil
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        compositionChanged?()
    }

    override func unmarkText() {
        super.unmarkText()
        compositionChanged?()
    }
}

struct Composer: NSViewRepresentable {
    @Binding var text: String
    @Binding var composing: Bool
    let enabled: Bool
    let focusRequest: Int
    let onSubmit: () -> Void
    let onKey: (DashboardKey) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.autohidesScrollers = true
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        let editor = ComposerTextView(frame: .zero)
        editor.isRichText = false
        editor.registerForDraggedTypes([.fileURL])
        editor.allowsUndo = true
        editor.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.drawsBackground = false
        editor.textColor = NSColor(DashboardTheme.ink)
        editor.insertionPointColor = NSColor(DashboardTheme.blue)
        editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 7, height: 8)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel("送信する文章")
        editor.delegate = context.coordinator
        editor.submit = { [weak editor, weak coordinator = context.coordinator] in
            guard let editor, !editor.hasMarkedText(), let coordinator else { return }
            coordinator.publish(editor)
            coordinator.parent.onSubmit()
        }
        editor.sendKey = { [weak editor, weak coordinator = context.coordinator] key in
            guard let editor, let coordinator else { return }
            coordinator.publish(editor)
            coordinator.parent.onKey(key)
        }
        editor.compositionChanged = { [weak editor, weak coordinator = context.coordinator] in
            if let editor { coordinator?.publish(editor) }
        }
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = scroll.documentView as? ComposerTextView else { return }
        editor.isEditable = enabled
        if !editor.hasMarkedText(), editor.string != text {
            editor.string = text
        }
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { [weak editor] in
                guard let editor, editor.isEditable, editor.window?.isKeyWindow == true else { return }
                editor.window?.makeFirstResponder(editor)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: Composer
        var lastFocusRequest = 0

        init(_ parent: Composer) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            publish(editor)
        }

        func publish(_ editor: NSTextView) {
            let marked = editor.hasMarkedText()
            if parent.composing != marked { parent.composing = marked }
            if !marked, parent.text != editor.string { parent.text = editor.string }
        }
    }
}
