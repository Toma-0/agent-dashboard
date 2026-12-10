import AppKit
import DashboardCore
import SwiftUI
import WebKit

// 成果物のファイル（deliver.sh で AI が渡した HTML のモック・SwiftUI のコード）を見せる（役の作り替えの段階4の2）。
// HTML は、JavaScript を動かさず、file: のほかは何も読み込まず、ワークスペースのフォルダの外のファイルも読まずに見せる（ユーザーさんが選んだ形）

/// 成果物の一覧の1行。HTML は「見る」でアプリの中に開き、Swift は既定のアプリ（Xcode など）で開く。どちらも Finder で場所を見せられる
struct DeliverableFileRow: View {
    let file: PairFile
    let maker: String?
    let open: () -> Void

    var body: some View {
        let url = URL(fileURLWithPath: file.path)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: file.kind == .html ? "doc.richtext" : "swift").accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: url.lastPathComponent).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                let detail = [maker, file.note].compactMap { $0 }.joined(separator: " · ")
                if !detail.isEmpty {
                    Text(verbatim: detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            switch file.kind {
            case .html:
                Button("見る", action: open).help("アプリの中で見る（JavaScript なし・外への読み込みなし）")
            case .swift:
                Button("開く") { NSWorkspace.shared.open(url) }.help("既定のアプリ（Xcode など）で開く")
            }
            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
                .help("Finder で場所を見る")
                .accessibilityLabel("\(url.lastPathComponent) を Finder で見る")
        }
    }
}

struct DeliverableFileSelection: Identifiable {
    let id = UUID()
    let file: PairFile
    /// ワークスペースのフォルダ。HTML が読んでよいのは、この中のファイルだけ
    let folder: String?
}

struct DeliverableHTMLSheet: View {
    let selection: DeliverableFileSelection
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let url = URL(fileURLWithPath: selection.file.path)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Label("Finder で見る", systemImage: "folder") }
                Button("閉じる") { dismiss() }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .keyboardShortcut(.cancelAction)
            }
            if let note = selection.file.note {
                Text(verbatim: note).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("JavaScript は動かさず、ネットやワークスペースの外からは何も読み込まずに見せています")
                .font(.caption2).foregroundStyle(.secondary)
            if let folder = selection.folder {
                SafeHTMLView(file: url, folder: URL(fileURLWithPath: folder))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay { RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)) }
            } else {
                Text("ワークスペースのフォルダが分からないので、見せられません").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 720, idealWidth: 960, minHeight: 520, idealHeight: 720)
    }
}

/// JavaScript なし・file: 以外の読み込みなし・フォルダの外のファイルなしで HTML を見せる。
/// - JavaScript: WKWebpagePreferences.allowsContentJavaScript を false にする
/// - 読み込み: 決まり（WKContentRuleList）で file: のほかをすべて止める。決まりを入れ終わるまで、ページを読まない（入れられなければ見せない）
/// - ファイル: loadFileURL の allowingReadAccessTo をワークスペースのフォルダにする
/// - 移動: リンクなどで、ほかのページに移らない（最初に開いたファイルだけ）
/// - 記録: クッキーなどは残さない（nonPersistent）
struct SafeHTMLView: NSViewRepresentable {
    let file: URL
    let folder: URL

    /// file: のほか（http・https・data・blob など）を、すべて止める
    static let rules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}}]
    """

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        let file = file, folder = folder
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "AgentDashboardDeliverable",
                                                               encodedContentRuleList: Self.rules) { [weak view] list, _ in
            guard let view else { return }
            guard let list else {
                view.loadHTMLString("<p>読み込みを止める決まりを用意できなかったので、見せません。</p>", baseURL: nil)
                return
            }
            view.configuration.userContentController.add(list)
            view.loadFileURL(file, allowingReadAccessTo: folder)
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let file: URL
        init(file: URL) { self.file = file }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            // 開いたファイルそのもの（と、その中の #見出し）だけ。止めた文は出さない
            guard let url = action.request.url else { return .cancel }
            if url.absoluteString == "about:blank" && action.navigationType == .other { return .allow }
            return url.isFileURL && url.standardizedFileURL.path == file.standardizedFileURL.path ? .allow : .cancel
        }
    }
}
