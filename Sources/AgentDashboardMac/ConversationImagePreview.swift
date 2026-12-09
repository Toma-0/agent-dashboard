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
    @State private var sendingTo: AgentKind?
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
                ForEach([AgentKind.claude, .codex], id: \.self) { kind in
                    Button("この画像を \(kindName(kind)) に渡す") { send(to: kind) }
                        .buttonStyle(DashboardButtonStyle(primary: true))
                        .disabled(!canSend(to: kind))
                }
            }
            if let sendingTo {
                Text("\(kindName(sendingTo)) に送信中…").font(.caption)
            } else if let feedback {
                Label(feedback, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                    .font(.caption).foregroundStyle(failed ? DashboardTheme.warning : DashboardTheme.mint)
            }
        }
        .padding(16)
        .frame(minWidth: 420, idealWidth: 760, minHeight: 360, idealHeight: 520)
        .background(DashboardTheme.paper)
    }

    private func canSend(to kind: AgentKind) -> Bool {
        guard model.selectedPairID == selection.pairID, let member = model.member(kind) else { return false }
        return sendingTo == nil && !model.sending && member.connection == .connected && member.pending.isEmpty
    }

    private func send(to kind: AgentKind) {
        guard canSend(to: kind) else { return }
        sendingTo = kind
        Task { @MainActor in
            defer { sendingTo = nil }
            guard model.selectedPairID == selection.pairID else {
                failed = true
                feedback = "選択中のワークスペースが変わりました"
                return
            }
            let sent = await model.sendImages([selection.image.path], text: message, to: kind)
            failed = !sent
            if sent {
                feedback = "\(kindName(kind)) に画像を渡しました"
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
            let image = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: limit
                ] as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            bitmap = image
            loadedPath = path
        }
    }
}
