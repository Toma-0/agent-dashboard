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
    static let knownPaths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]

    public enum Kind: String, Sendable, CaseIterable {
        case problem, request

        /// 書き込みの権限が無い人が付けた札は、GitHub が黙って外す。種類は件名の頭でもわかるようにする
        var label: String { self == .problem ? "bug" : "enhancement" }
        var titlePrefix: String { self == .problem ? "[問題]" : "[要望]" }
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

    /// Issue を作り、その場所（https://github.com/<repository>/issues/<番号>）を返す。時間がかかるので画面の外から呼ぶ
    public static func submit(_ kind: Kind, title: String, body: String, gh: String? = findGh(),
                              repository: String = repository) throws -> URL {
        let input = try JSONSerialization.data(withJSONObject: payload(kind, title: title, body: body))
        let path = try check(gh: gh)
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
        return url
    }
}
