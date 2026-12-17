import Foundation

/// 「ルール」で見せるファイル。持ち主がもう書いているルールのファイルを読むだけで、書き換えない。
/// - 言語のルール: ~/.claude/rules/ の .md（名前の順）
/// - AI の使い方のルール: ~/.claude/CLAUDE.md、~/.codex/AGENTS.md、ワークスペースのフォルダの AGENTS.md・CLAUDE.md
public struct RuleFile: Identifiable, Equatable, Sendable {
    public enum Group: Equatable, Sendable { case language, ai }

    public let group: Group
    /// 画面に出す名前（家のフォルダは ~ にする）
    public let title: String
    public let path: String
    public var id: String { path }

    public init(group: Group, title: String, path: String) {
        self.group = group
        self.title = title
        self.path = path
    }
}

public enum RuleFiles {
    /// あるファイルだけを並べる。同じファイルは1回だけ。folders はワークスペースのフォルダ（並べたい順）
    public static func list(home: URL, folders: [String]) -> [RuleFile] {
        let fm = FileManager.default
        var seen = Set<String>()
        var files: [RuleFile] = []
        func add(_ url: URL, _ group: RuleFile.Group) {
            let path = url.standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard !seen.contains(path), fm.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
            seen.insert(path)
            files.append(RuleFile(group: group, title: display(path, home: home), path: path))
        }
        let rules = home.appendingPathComponent(".claude/rules")
        let names = ((try? fm.contentsOfDirectory(atPath: rules.path)) ?? []).filter { $0.hasSuffix(".md") }.sorted()
        for name in names { add(rules.appendingPathComponent(name), .language) }
        add(home.appendingPathComponent(".claude/CLAUDE.md"), .ai)
        add(home.appendingPathComponent(".codex/AGENTS.md"), .ai)
        for folder in folders {
            let url = URL(fileURLWithPath: folder)
            add(url.appendingPathComponent("AGENTS.md"), .ai)
            add(url.appendingPathComponent("CLAUDE.md"), .ai)
        }
        return files
    }

    /// 中身を読む。大きすぎる・読めない・文字にならないときは nil
    public static func read(_ path: String, limit: Int = 200_000) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int, size <= limit,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func display(_ path: String, home: URL) -> String {
        let base = home.standardizedFileURL.path
        guard path == base || path.hasPrefix(base + "/") else { return path }
        return "~" + path.dropFirst(base.count)
    }
}
