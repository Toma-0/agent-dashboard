import Foundation

/// 組の会話の1つ
public struct PairMessage: Equatable, Sendable {
    public enum Participant: Equatable, Sendable {
        case user
        case agent(AgentKind)
        /// 記録からは誰か分からない（人が打った文と、相方からの知らせが同じ形で残るため）
        case unknown
    }

    /// どのエージェントの記録から読んだか
    public let source: AgentKind
    public let from: Participant
    public let to: Participant
    public let text: String
    public let date: Date?
    /// 画像（195番）
    public var images: [PairImage] = []
    /// AI が deliver.sh で渡した成果物のファイル（役の作り替えの段階4の2。直接の組だけ）
    public var files: [PairFile] = []
    /// 直接の組の役の名前 a・b（#27。同じ種類が2人いても見分けるため）。送り主が分からないときは nil
    public var fromRole: String? = nil
    public var toRole: String? = nil

    /// この人（宛先）にかかわる会話か。役の名前があれば役で、無ければ種類で見る（#27）
    public func involves(_ target: TargetKey) -> Bool {
        if let role = target.role, fromRole != nil || toRole != nil { return fromRole == role || toRole == role }
        return source == target.agent || from == .agent(target.agent) || to == .agent(target.agent)
    }
}

/// 会話の中の画像
public struct PairImage: Equatable, Sendable {
    public let path: String
    /// 生成のときの指示文など。無ければ nil
    public let caption: String?

    public init(path: String, caption: String?) {
        self.path = path
        self.caption = caption
    }
}

/// AI が deliver.sh で渡した成果物のファイル（ワークスペースのフォルダの中にあると確かめたもの）
public struct PairFile: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        /// HTML のモック（アプリの中で、JavaScript なし・外への読み込みなしで見せる）
        case html
        /// SwiftUI のコード（一覧に出し、Finder や Xcode で開く）
        case swift
    }

    /// 確かめたときの場所（リンクをたどった先）
    public let path: String
    public let kind: Kind
    /// AI が添えたひとこと。無ければ nil
    public let note: String?

    public init(path: String, kind: Kind, note: String?) {
        self.path = path
        self.kind = kind
        self.note = note
    }
}

/// 答えを待っている質問
public struct InputRequest: Identifiable, Equatable, Sendable {
    public struct Question: Equatable, Sendable {
        public let header: String?
        public let text: String
        /// 選択肢。空のときは文章で答える質問
        public let options: [String]
        public let multiSelect: Bool
        /// 選択肢のほかに、自分で書いた答えを返してよいか（Claude の AskUserQuestion・Codex の isOther）
        public var allowsOther = false
    }

    public enum Origin: Equatable, Sendable {
        /// Claude の記録にある、選択肢の質問（AskUserQuestion）
        case claudeRecord
        /// 画面から読んだ、選択肢の画面
        case screenDialog
        /// 最後の発言が質問やお願いで終わっている（推測）
        case textQuestion
    }

    /// 質問の ID。記録の質問は記録の ID、それ以外は質問の文から作る（同じ文なら同じ ID）
    public let id: String
    public let pairId: String
    public let agent: AgentKind
    public let origin: Origin
    public let questions: [Question]
    public let date: Date?
    /// 質問している端末（Agent.id と同じ surfaceRef）。同じ種類が複数いるとき、どの端末の質問かを見分ける
    public var surfaceRef: String? = nil

    /// 選んで答える質問か（そうでなければ文章で答える）
    public var isChoice: Bool { questions.contains { !$0.options.isEmpty } }
}

public enum Pairs {
    static func parseDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }
}
