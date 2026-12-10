import Foundation

/// 問題報告・要望を、このアプリのリポジトリの Issue にする（gh を使う。使う人は gh を入れてログインしている前提）。
/// 件名・本文・札は JSON にまとめて gh の標準入力で渡す（引数はほかのプロセスから見えるため）。
/// エラーの文には、件名・本文・gh の出力を入れない
public enum Feedback {
    /// 報告先。公開リポジトリにする前提（公開の前に、機密が無いかを全員で確かめる）
    public static let repository = "Toma-0/agent-dashboard-mac"
    /// GitHub の件名・本文の上限（256・65536）より少し小さく
    public static let maxTitleCharacters = 200
    public static let maxBodyCharacters = 60_000
    /// 添付する画像。gh の --attach（gh 2.99 から）が受ける形と大きさ（画像は 10MB まで）に合わせる
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    public static let maxImageBytes = 10_000_000
    public static let maxImages = 10
    static let knownPaths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]

    public enum Kind: String, Sendable, CaseIterable {
        case problem, request

        /// 書き込みの権限が無い人が付けた札は、GitHub が黙って外す。種類は件名の頭でもわかるようにする
        var label: String { self == .problem ? "bug" : "enhancement" }
        var titlePrefix: String { self == .problem ? "[問題]" : "[要望]" }

        /// フォームの欄。.github/ISSUE_TEMPLATE の bug_report.md・feature_request.md の見出しと同じ順・同じ名前にする
        public var fields: [Field] {
            switch self {
            case .problem:
                return [
                    Field(id: "what", heading: "何が起きるか", hint: "見えたこと。エラーの文やログは、そのまま貼る", required: true),
                    Field(id: "steps", heading: "手順", hint: "1行に1つ（番号は自動で付きます）", format: .numbered),
                    Field(id: "expected", heading: "期待する動き"),
                    Field(id: "actual", heading: "実際の動き"),
                    Field(id: "frequency", heading: "起きる頻度", choices: ["毎回", "ときどき", "一度だけ", "わからない"]),
                    Field(id: "pairKind", heading: "環境", label: "直接の組 / cmux の組", choices: ["直接の組", "cmux の組", "わからない"]),
                    Field(id: "commit", heading: "環境", label: "アプリのコミット（わかれば）", multiline: false),
                    Field(id: "done", heading: "直ったと言える条件", hint: "1行に1つ（チェックの形になります）", format: .checklist),
                    Field(id: "related", heading: "親・関係", hint: "子の issue なら「親: #N」。関係する issue・PR", multiline: false),
                ]
            case .request:
                return [
                    Field(id: "want", heading: "したいこと", hint: "何に困っていて、何ができるようになればよいか", required: true),
                    Field(id: "now", heading: "今の動き"),
                    Field(id: "wanted", heading: "ほしい動き"),
                    Field(id: "done", heading: "できたと言える条件", hint: "1行に1つ（チェックの形になります）", format: .checklist),
                    Field(id: "notDoing", heading: "しないこと", hint: "今回は入れないこと", emptyText: "なし"),
                    Field(id: "undecided", heading: "決まっていないこと", hint: "作る前に聞いてほしいこと", emptyText: "なし"),
                    Field(id: "related", heading: "親・関係", hint: "子の issue なら「親: #N」。担当が決まっていれば「担当: 〜」", multiline: false),
                ]
            }
        }
    }

    /// フォームの1欄。同じ見出しの欄が続くときは、見出しの下に「- 名前: 中身」の形で並べる
    public struct Field: Sendable, Equatable, Identifiable {
        public enum Format: Sendable, Equatable { case plain, numbered, checklist }
        public let id: String
        public let heading: String
        public let label: String?
        public let hint: String
        public let required: Bool
        public let choices: [String]
        public let format: Format
        public let multiline: Bool
        /// 書かなかったときに入れる文（テンプレートの「わからない欄は『わからない』でよい」「無ければ『なし』」に合わせる）
        public let emptyText: String

        init(id: String, heading: String, label: String? = nil, hint: String = "", required: Bool = false,
             choices: [String] = [], format: Format = .plain, multiline: Bool = true, emptyText: String = "わからない") {
            self.id = id; self.heading = heading; self.label = label; self.hint = hint; self.required = required
            self.choices = choices; self.format = format; self.multiline = multiline; self.emptyText = emptyText
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case ghNotFound
        case notLoggedIn
        case emptyTitle
        case emptyBody
        case titleTooLong
        case bodyTooLong
        case timedOut
        case failed(exitCode: Int32)
        /// 作れたはずだが、返事から票の場所を読めなかった
        case noURL
        case tooManyImages
        case imageUnsupported
        case imageTooLarge
        case imageUnreadable
        /// 入っている gh が --attach を知らない（gh 2.99 より古い）。Issue は作らない
        case attachNotSupported
        /// Issue は作れたが、画像を付けられなかった（書き込みの権限が無い・gh の失敗など）
        case attachFailed(issue: URL)

        public var description: String {
            switch self {
            case .ghNotFound: return "gh が見つかりません。gh を入れてください（例: brew install gh）"
            case .notLoggedIn: return "gh が GitHub にログインしていません。ターミナルで gh auth login を実行してください"
            case .emptyTitle: return "件名を書いてください"
            case .emptyBody: return "内容を書いてください"
            case .titleTooLong: return "件名が長すぎます（\(Feedback.maxTitleCharacters)文字まで）"
            case .bodyTooLong: return "内容が長すぎます（\(Feedback.maxBodyCharacters)文字まで）"
            case .timedOut: return "GitHub からの返事が時間内に来ませんでした"
            case .failed(let code): return "Issue を作れませんでした（gh の終了コード \(code)）"
            case .noURL: return "Issue は作れた可能性がありますが、場所を読めませんでした。リポジトリの Issues を確かめてください"
            case .tooManyImages: return "画像は\(Feedback.maxImages)枚までです"
            case .imageUnsupported: return "付けられる画像は PNG・JPEG・GIF・WebP です"
            case .imageTooLarge: return "画像が大きすぎます（1枚 10MB まで）"
            case .imageUnreadable: return "画像を読めませんでした。付け直してください"
            case .attachNotSupported: return "画像を付けるには gh 2.99 以上が要ります（例: brew upgrade gh）。画像を外せば今のまま送れます"
            case .attachFailed: return "Issue は作れましたが、画像を付けられませんでした（このリポジトリへの書き込みの権限が要ります）。Issue を開いて画像を貼ってください"
            }
        }
    }

    public static func findGh() -> String? { LineProcess.find("gh", knownPaths: knownPaths) }

    /// 送る前の確かめ: gh があり、github.com にログインしているか。gh の場所を返す。時間がかかるので画面の外から呼ぶ
    public static func check(gh: String? = findGh()) throws -> String {
        guard let gh else { throw Failure.ghNotFound }
        do { _ = try runProcess(gh, ["auth", "status", "--hostname", "github.com"], timeout: 15) }
        catch CmuxError.timedOut { throw Failure.timedOut }
        catch { throw Failure.notLoggedIn }
        return gh
    }

    /// フォームの答えから、テンプレートと同じ見出しの本文を作る。書かなかった欄は「わからない」（または「なし」）にする。
    /// 必須の欄が空なら、本文は空（送るときに emptyBody になる）
    public static func formBody(_ kind: Kind, answers: [String: String]) -> String {
        let fields = kind.fields
        for field in fields where field.required {
            if (answers[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        }
        var sections: [String] = []
        var index = 0
        while index < fields.count {
            let heading = fields[index].heading
            var group: [Field] = []
            while index < fields.count, fields[index].heading == heading { group.append(fields[index]); index += 1 }
            let lines = group.map { field -> String in
                let text = format(answers[field.id] ?? "", field)
                guard let label = field.label else { return text }
                return "- \(label): " + (text.contains("\n") ? "\n" + text : text)
            }
            sections.append("## \(heading)\n\n" + lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    static func format(_ answer: String, _ field: Field) -> String {
        let lines = answer.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let filled = lines.filter { !$0.isEmpty }
        guard !filled.isEmpty else { return field.emptyText }
        switch field.format {
        case .plain:
            return answer.trimmingCharacters(in: .whitespacesAndNewlines)
        case .numbered:
            return filled.enumerated().map { offset, line in
                line.range(of: #"^\d+[.)]\s"#, options: .regularExpression) != nil ? line : "\(offset + 1). \(line)"
            }.joined(separator: "\n")
        case .checklist:
            return filled.map { line in
                line.hasPrefix("- [") ? line : "- [ ] " + (line.hasPrefix("- ") ? String(line.dropFirst(2)) : line)
            }.joined(separator: "\n")
        }
    }

    /// 付ける画像を確かめる（数・形・大きさ・読めるか）。gh を呼ぶ前に止める
    static func checkImages(_ images: [URL]) throws {
        guard images.count <= maxImages else { throw Failure.tooManyImages }
        for image in images {
            guard image.isFileURL, imageExtensions.contains(image.pathExtension.lowercased()) else { throw Failure.imageUnsupported }
            guard let size = (try? FileManager.default.attributesOfItem(atPath: image.path))?[.size] as? NSNumber,
                  FileManager.default.isReadableFile(atPath: image.path) else { throw Failure.imageUnreadable }
            guard size.intValue <= maxImageBytes else { throw Failure.imageTooLarge }
        }
    }

    /// 送る中身（件名の頭に種類、本文の末尾に送り元の一行）。gh に渡す JSON の元
    static func payload(_ kind: Kind, title: String, body: String) throws -> [String: Any] {
        let cleanTitle = title.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { throw Failure.emptyTitle }
        guard !cleanBody.isEmpty else { throw Failure.emptyBody }
        guard cleanTitle.count <= maxTitleCharacters else { throw Failure.titleTooLong }
        guard cleanBody.count <= maxBodyCharacters else { throw Failure.bodyTooLong }
        let footer = "\n\n---\nAgent Dashboard から送信（\(ProcessInfo.processInfo.operatingSystemVersionString)）"
        return ["title": "\(kind.titlePrefix) \(cleanTitle)", "body": cleanBody + footer, "labels": [kind.label]]
    }

    /// Issue を作り、その場所（https://github.com/<repository>/issues/<番号>）を返す。時間がかかるので画面の外から呼ぶ。
    /// 画像があるときは、作ったあとに gh issue edit --attach で本文の末尾に付ける（gh が画像を GitHub に上げて、本文に足す）。
    /// 画像の元の場所（名前やフォルダ）は引数に載せないよう、一時フォルダに image-<番号> の名前で写してから渡す
    public static func submit(_ kind: Kind, title: String, body: String, images: [URL] = [], gh: String? = findGh(),
                              repository: String = repository) throws -> URL {
        let content = try payload(kind, title: title, body: body)
        let input = try JSONSerialization.data(withJSONObject: content)
        try checkImages(images)
        let path = try check(gh: gh)
        if !images.isEmpty { try checkAttachSupported(gh: path) }
        let out: String
        do {
            out = try runProcess(path, ["api", "--hostname", "github.com", "--method", "POST", "repos/\(repository)/issues", "--input", "-"],
                                 timeout: 30, input: input)
        } catch CmuxError.timedOut {
            throw Failure.timedOut
        } catch CmuxError.failed(let code) {
            throw Failure.failed(exitCode: code)
        } catch {
            throw Failure.failed(exitCode: -1)
        }
        guard let dict = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any],
              let text = dict["html_url"] as? String, let url = URL(string: text),
              url.scheme == "https", url.host == "github.com", url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/\(repository)/issues/"),
              let number = Int(url.path.dropFirst("/\(repository)/issues/".count)), number > 0 else {
            throw Failure.noURL
        }
        if !images.isEmpty {
            try attach(images, issue: number, url: url, body: content["body"] as? String ?? "", gh: path, repository: repository)
        }
        return url
    }

    /// gh issue edit が --attach を知っているか（gh 2.99 から）
    static func checkAttachSupported(gh: String) throws {
        let help: String
        do { help = try runProcess(gh, ["issue", "edit", "--help"], timeout: 15) }
        catch CmuxError.timedOut { throw Failure.timedOut }
        catch { throw Failure.attachNotSupported }
        guard help.contains("--attach") else { throw Failure.attachNotSupported }
    }

    static func attach(_ images: [URL], issue number: Int, url: URL, body: String, gh: String, repository: String) throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agent-dashboard-feedback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        // GH_HOST が別のホストでも github.com の Issue を直すよう、ホストを付ける（IssueBoard と同じ）
        var args = ["issue", "edit", String(number), "--repo", "github.com/\(repository)", "--body-file", "-"]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            for (offset, image) in images.enumerated() {
                let copy = folder.appendingPathComponent("image-\(offset + 1).\(image.pathExtension.lowercased())")
                try FileManager.default.copyItem(at: image, to: copy)
                args += ["--attach", copy.path]
            }
            _ = try runProcess(gh, args, timeout: 120, input: Data(body.utf8))
        } catch {
            throw Failure.attachFailed(issue: url)
        }
    }
}
