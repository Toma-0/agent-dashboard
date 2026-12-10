import DashboardCore
import ImageIO
import SwiftUI

struct ConversationImages: View {
    let images: [PairImage]
    let open: (PairImage) -> Void

    var body: some View {
        ForEach(images.indices, id: \.self) { index in
            let attachment = images[index]
            VStack(alignment: .leading, spacing: 5) {
                LocalImagePreview(path: attachment.path, maxPixels: 560) { image in
                    Button { open(attachment) } label: {
                        Image(decorative: image, scale: 1)
                            .resizable().scaledToFit()
                            .frame(maxWidth: 280, maxHeight: 180, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(alignment: .bottomTrailing) {
                                Label("拡大・送信", systemImage: "arrow.up.left.and.arrow.down.right")
                                    .font(.caption.weight(.medium)).foregroundStyle(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(.black.opacity(0.75), in: Capsule())
                                    .padding(5).accessibilityHidden(true)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("画像を拡大")
                    .accessibilityValue(attachment.caption ?? URL(fileURLWithPath: attachment.path).lastPathComponent)
                    .help("クリックして拡大・送信")
                }
                if let caption = attachment.caption, !caption.isEmpty {
                    Text(verbatim: caption).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).textSelection(.enabled)
                }
            }
        }
    }
}

/// ワークスペースの成果物: AI が作った会話の画像と、deliver.sh で渡した HTML・SwiftUI のファイルを、新しい順に一覧にする
/// （役の作り替えの段階4。だれが作ったかも出す）。画像は、会話の画像と同じ拡大・送信の画面を開く。HTML は openFile で見る
struct DeliverablesButton: View {
    let pair: PairState
    let messages: [PairMessage]
    let open: (PairImage) -> Void
    let openFile: (PairFile) -> Void
    @State private var shown = false

    private func makerName(_ message: PairMessage, _ kind: AgentKind) -> String? {
        message.fromRole.flatMap { role in pair.members.first { $0.target.role == role } }
            .map { pair.displayName($0.target) } ?? kindName(kind)
    }

    /// AI が deliver.sh で渡したファイル（同じファイルは、新しい1つだけ）
    private var files: [(file: PairFile, maker: String?)] {
        var seen = Set<String>()
        var list: [(file: PairFile, maker: String?)] = []
        for message in messages.reversed() {
            guard case .agent(let kind) = message.from else { continue }
            for file in message.files.reversed() where seen.insert(file.path).inserted {
                list.append((file: file, maker: makerName(message, kind)))
            }
        }
        return list
    }

    /// AI の発言の画像だけ（人が送った画像・相方に渡した画像は、同じファイルを2回出さない）
    private var items: [(image: PairImage, maker: String?)] {
        var seen = Set<String>()
        var list: [(image: PairImage, maker: String?)] = []
        for message in messages.reversed() {
            guard case .agent(let kind) = message.from else { continue }
            let maker = makerName(message, kind)
            for image in message.images.reversed() where seen.insert(image.path).inserted {
                list.append((image: image, maker: maker))
            }
        }
        return list
    }

    var body: some View {
        let list = items
        let fileList = files
        Button { shown = true } label: { Label("成果物 \(list.count + fileList.count)", systemImage: "photo.on.rectangle") }
            .disabled(list.isEmpty && fileList.isEmpty)
            .help("AI が作った画像・HTML のモック・SwiftUI のファイルを、新しい順に見る")
            .popover(isPresented: $shown) {
                ScrollView {
                    if !fileList.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(fileList.indices, id: \.self) { index in
                                let item = fileList[index]
                                DeliverableFileRow(file: item.file, maker: item.maker) { shown = false; openFile(item.file) }
                            }
                        }
                        .padding([.horizontal, .top], 12)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], alignment: .leading, spacing: 12) {
                        ForEach(list.indices, id: \.self) { index in
                            let item = list[index]
                            VStack(alignment: .leading, spacing: 4) {
                                LocalImagePreview(path: item.image.path, maxPixels: 360) { image in
                                    Button { shown = false; open(item.image) } label: {
                                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                                            .frame(width: 150, height: 110).clipShape(RoundedRectangle(cornerRadius: 6))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("画像を拡大・送信")
                                    .accessibilityValue(item.image.caption ?? URL(fileURLWithPath: item.image.path).lastPathComponent)
                                }
                                if let maker = item.maker {
                                    Text(verbatim: maker).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(width: 520, height: 380)
            }
    }
}

struct ConversationImageSelection: Identifiable {
    let id = UUID()
    let image: PairImage
    let pairID: String
}

struct ConversationImageSheet: View {
    let selection: ConversationImageSelection
    @ObservedObject var model: DirectModel
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    /// 送っている相手の名前（役で送る。#27）
    @State private var sendingTo: String?
    @State private var feedback: String?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: URL(fileURLWithPath: selection.image.path).lastPathComponent)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("閉じる") { dismiss() }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .keyboardShortcut(.cancelAction)
            }
            LocalImagePreview(path: selection.image.path, maxPixels: 2400) { image in
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let caption = selection.image.caption, !caption.isEmpty {
                ScrollView { Text(verbatim: caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 60)
            }
            Divider()
            TextField("添えるメッセージ（任意）", text: $message)
                .textFieldStyle(.roundedBorder)
                .disabled(sendingTo != nil)
            HStack {
                // 組の人ごと（役 a・b の順）。同じ種類が2人なら「Claude（a）」のように出す
                if let pair = model.selectedPair, pair.id == selection.pairID {
                    ForEach(pair.members, id: \.target) { member in
                        let role = member.target.role ?? ""
                        let name = pair.displayName(member.target)
                        Button("この画像を \(name) に渡す") { send(to: role, name: name) }
                            .buttonStyle(DashboardButtonStyle(primary: true))
                            .disabled(!canSend(to: role))
                    }
                }
            }
            if let sendingTo {
                Text("\(sendingTo) に送信中…").font(.caption)
            } else if let feedback {
                Label(feedback, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                    .font(.caption).foregroundStyle(failed ? DashboardTheme.warning : DashboardTheme.mint)
            }
        }
        .padding(16)
        .frame(minWidth: 420, idealWidth: 760, minHeight: 360, idealHeight: 520)
        .background(DashboardTheme.paper)
    }

    private func canSend(to role: String) -> Bool {
        guard model.selectedPairID == selection.pairID, !role.isEmpty, let member = model.member(role) else { return false }
        return sendingTo == nil && !model.sending && member.connection == .connected && member.pending.isEmpty
    }

    private func send(to role: String, name: String) {
        guard canSend(to: role) else { return }
        sendingTo = name
        Task { @MainActor in
            defer { sendingTo = nil }
            guard model.selectedPairID == selection.pairID else {
                failed = true
                feedback = "選択中のワークスペースが変わりました"
                return
            }
            let sent = await model.sendImages([selection.image.path], text: message, to: role)
            failed = !sent
            if sent {
                feedback = "\(name) に画像を渡しました"
            } else if model.failed, let reason = model.feedback {
                feedback = reason
            } else {
                feedback = "画像を送信できませんでした"
            }
        }
    }
}

private struct LocalImagePreview<Content: View>: View {
    let path: String
    let maxPixels: Int
    @ViewBuilder let content: (CGImage) -> Content
    @State private var loadedPath: String?
    @State private var bitmap: CGImage?

    var body: some View {
        Group {
            if loadedPath != path {
                ProgressView().controlSize(.small).accessibilityLabel("画像を読み込み中")
            } else if let bitmap {
                content(bitmap)
            } else {
                Label("画像を読み込めません", systemImage: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: path) {
            let url = URL(fileURLWithPath: path)
            let limit = maxPixels
            let image = await Task.detached(priority: .utility) { thumbnail(at: url, limit: limit) }.value
            guard !Task.isCancelled else { return }
            bitmap = image
            loadedPath = path
        }
    }
}

private func thumbnail(at url: URL, limit: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: limit
    ] as CFDictionary)
}

struct ConversationTranscript: NSViewRepresentable {
    let messages: [PairMessage]
    let participant: (PairMessage.Participant) -> String
    let openImage: ((PairImage) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.delegate = context.coordinator
        text.setAccessibilityLabel("会話の本文")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        context.coordinator.receive(self, in: text)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        private var transcript: ConversationTranscript?
        private var needsDisplay = false
        private var thumbnails: [String: NSImage] = [:]
        private var imagePaths: Set<String> = []
        private var loading: Task<Void, Never>?
        private var links: [URL: PairImage] = [:]

        func receive(_ next: ConversationTranscript, in text: NSTextView) {
            let changed = transcript?.messages != next.messages
            transcript = next
            guard changed else { return }
            needsDisplay = true
            display(in: text)
            let paths = Set(next.messages.flatMap(\.images).map(\.path))
            guard paths != imagePaths else { return }
            imagePaths = paths
            loading?.cancel()
            thumbnails = thumbnails.filter { paths.contains($0.key) }
            let missing = paths.subtracting(thumbnails.keys)
            loading = Task { [weak self, weak text] in
                for path in missing {
                    let bitmap = await Task.detached(priority: .utility) {
                        thumbnail(at: URL(fileURLWithPath: path), limit: 560)
                    }.value
                    guard !Task.isCancelled, let self, let text else { return }
                    guard let bitmap else { continue }
                    let scale = min(1, 280 / CGFloat(bitmap.width), 180 / CGFloat(bitmap.height))
                    thumbnails[path] = NSImage(cgImage: bitmap, size: NSSize(width: CGFloat(bitmap.width) * scale,
                                                                            height: CGFloat(bitmap.height) * scale))
                    needsDisplay = true
                    display(in: text)
                }
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            if let text = notification.object as? NSTextView { display(in: text) }
        }

        private func display(in text: NSTextView) {
            guard needsDisplay, text.selectedRange().length == 0, let transcript else { return }
            needsDisplay = false
            let atBottom = text.visibleRect.maxY >= text.bounds.maxY - 2
            let output = NSMutableAttributedString()
            let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                                                       .foregroundColor: NSColor(DashboardTheme.ink)]
            let metadata: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                                                           .foregroundColor: NSColor(DashboardTheme.sky)]
            links.removeAll()
            for (index, message) in transcript.messages.enumerated() {
                if index > 0 { output.append(NSAttributedString(string: "\n\n", attributes: body)) }
                let time = message.date?.formatted(date: .omitted, time: .shortened) ?? "時刻不明"
                let sender = transcript.participant(message.from), recipient = transcript.participant(message.to)
                output.append(NSAttributedString(string: "\(time)  \(sender) → \(recipient)\n", attributes: metadata))
                output.append(NSAttributedString(string: message.text, attributes: body))
                for image in message.images {
                    guard transcript.openImage != nil, let url = URL(string: "dashboard-image://preview/\(links.count)") else { continue }
                    links[url] = image
                    output.append(NSAttributedString(string: "\n", attributes: body))
                    if let bitmap = thumbnails[image.path] {
                        let attachment = NSTextAttachment()
                        attachment.attachmentCell = NSTextAttachmentCell(imageCell: bitmap)
                        let preview = NSMutableAttributedString(attachment: attachment)
                        preview.addAttribute(.link, value: url, range: NSRange(location: 0, length: preview.length))
                        output.append(preview)
                        output.append(NSAttributedString(string: "\n", attributes: body))
                    }
                    var linkStyle = metadata
                    linkStyle[.link] = url
                    output.append(NSAttributedString(string: "画像を拡大・送信", attributes: linkStyle))
                    if let caption = image.caption, !caption.isEmpty {
                        output.append(NSAttributedString(string: "  " + caption, attributes: body))
                    }
                }
            }
            text.textStorage?.setAttributedString(output)
            if atBottom { text.scrollRangeToVisible(NSRange(location: output.length, length: 0)) }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, let image = links[url] else { return false }
            transcript?.openImage?(image)
            return true
        }
    }
}
