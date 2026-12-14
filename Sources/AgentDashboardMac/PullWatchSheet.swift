import SwiftUI
import DashboardCore

@MainActor
final class PullWatches: ObservableObject {
    private static let key = "dashboard.pullWatches"
    @Published private(set) var items: [PullWatch] {
        didSet {
            openPairIDs = PullWatch.openPairIDs(items)
            if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: Self.key) }
        }
    }
    @Published private(set) var errors = Set<UUID>()
    @Published private(set) var busy = Set<UUID>()
    private var attempts = [UUID: Date]()

    private(set) var openPairIDs = Set<String>()

    init() {
        items = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([PullWatch].self, from: $0) } ?? []
        openPairIDs = PullWatch.openPairIDs(items)
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        attempts[id] = nil
        errors.remove(id)
    }

    func removePair(_ pairID: String) {
        for item in items where item.pairID == pairID { remove(item.id) }
    }

    func register(_ pair: PairState, number: Int, direct: DirectModel) async throws {
        let watch = try await Task.detached {
            let repo = try IssueBoard.repository(forFolder: pair.folder)
            let baseline = try PullWatch.read(repo: repo, number: number)
            return PullWatch(pairID: pair.id, repo: repo, number: number, baseline: baseline)
        }.value
        guard direct.pairs.contains(where: { $0.id == pair.id && $0.preset == "fix" && $0.folder == pair.folder }),
              !items.contains(where: { $0.pairID == pair.id && $0.number == number }) else { throw PairHubError.notFound }
        attempts[watch.id] = watch.checked
        items.append(watch)
    }

    func poll(_ direct: DirectModel) async {
        while !Task.isCancelled {
            for item in items {
                guard !Task.isCancelled else { return }
                let due = attempts[item.id].map { Date().timeIntervalSince($0) >= 300 } ?? true
                if due || (!item.pending.isEmpty && !item.uncertain && !errors.contains(item.id)) {
                    await check(item.id, direct: direct, fetch: due)
                }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func check(_ id: UUID, direct: DirectModel, fetch: Bool = true) async {
        guard let watch = items.first(where: { $0.id == id }),
              let pair = direct.pairs.first(where: { $0.id == watch.pairID && $0.preset == "fix" }),
              !busy.contains(id) else { return }
        if !fetch && !pair.members.contains(where: { $0.target.role == pair.monitorRole && $0.connection == .connected && $0.status == .idle && $0.pending.isEmpty }) { return }
        busy.insert(id)
        defer { busy.remove(id) }
        if fetch { attempts[id] = Date() }
        do {
            let entries = try await Task.detached { () throws -> (entries: [String: String], isOpen: Bool)? in
                guard try IssueBoard.repository(forFolder: pair.folder) == watch.repo else { throw PairHubError.notFound }
                return fetch ? try PullWatch.read(repo: watch.repo, number: watch.number) : nil
            }.value
            guard !Task.isCancelled, let index = items.firstIndex(where: { $0.id == id }),
                  let current = direct.pairs.first(where: { $0.id == pair.id && $0.folder == pair.folder && $0.preset == "fix" }) else { return }
            if let entries { items[index].update(entries) }
            errors.remove(id)
            guard let role = current.monitorRole, let member = current.members.first(where: { $0.target.role == role }),
                  member.connection == .connected, member.status == .idle, member.pending.isEmpty else { return }
            let before = items[index]
            guard let message = items[index].takeMessage() else { return }
            do {
                try await direct.hub.send(message, to: member.target, check: SendCheck(status: .idle, waitingReason: nil, screenTail: nil))
                if let i = items.firstIndex(where: { $0.id == id }) { items[i].uncertain = false }
            } catch {
                if let i = items.firstIndex(where: { $0.id == id }),
                   let failure = error as? PairHubError, failure == .staleTarget || failure == .changedStatus {
                    items[i] = before
                }
            }
        } catch {
            if items.contains(where: { $0.id == id }) { errors.insert(id) }
        }
    }

    func acknowledge(_ id: UUID) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].uncertain = false }
    }
}

struct PullWatchSheet: View {
    let pair: PairState
    let direct: DirectModel
    @ObservedObject var watches: PullWatches
    @Environment(\.dismiss) private var dismiss
    @State private var number = ""
    @State private var adding = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("PR 監視", systemImage: "eye").font(.title2.bold())
                Text(pair.name).foregroundStyle(.secondary)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("この組の origin を5分ごとに確認します。開いている PR がある間は、この組を自動停止しません。登録後の新着を、接続中の監視担当が待機に戻った時に渡します。GitHub への書き込みは人が判断します。")
            HStack {
                TextField("PR 番号", text: $number).textFieldStyle(.roundedBorder)
                Button("登録") {
                    guard let value = Int(number), value > 0 else { return }
                    adding = true
                    failed = false
                    Task {
                        do { try await watches.register(pair, number: value, direct: direct); number = "" }
                        catch { failed = true }
                        adding = false
                    }
                }.disabled(adding || (Int(number) ?? 0) < 1 || pair.monitorRole == nil)
                if adding { ProgressView().controlSize(.small) }
            }
            if pair.monitorRole == nil { Text("監視PRの管理の担当が必要です。").foregroundStyle(.orange) }
            if failed { Text("登録できません。番号、登録済みの PR、origin、gh の認証を確認してください。").foregroundStyle(.orange) }
            List(watches.items.filter { $0.pairID == pair.id }) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(item.repo) #\(item.number)").font(.headline)
                        Text("最終確認 \(item.checked.formatted())　引き渡し待ち \(item.pending.count) 件").font(.caption)
                        if let open = item.isOpen {
                            Text(open ? "オープン・自動停止の対象外" : "終了").font(.caption)
                        }
                        if watches.errors.contains(item.id) { Text("取得失敗。次の確認時に再試行します。").foregroundStyle(.orange) }
                        if item.uncertain {
                            Text("前回の送達は不明です。再送しません。").foregroundStyle(.orange)
                            Button("会話を確認済み・次の通知を再開") { watches.acknowledge(item.id) }
                        }
                    }
                    Spacer()
                    Button("今すぐ確認") { Task { await watches.check(item.id, direct: direct) } }
                    Button("解除") { watches.remove(item.id) }
                }.padding(.vertical, 6).disabled(watches.busy.contains(item.id))
            }
        }.padding(20).frame(width: 570, height: 400)
    }
}
