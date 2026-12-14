import SwiftUI
import DashboardCore

struct VirtualDeviceSheet: View {
    let pair: PairState
    @Environment(\.dismiss) private var dismiss
    @State private var devices = [VirtualDevice]()
    @State private var selection: String?
    @State private var screenshot: NSImage?
    @State private var problem = ""
    @State private var unavailable = ""
    @State private var busy = false
    @State private var refreshing = false
    @State private var loaded = false
    @State private var starting = [String: Date]()

    private var selected: VirtualDevice? { devices.first { $0.ready && $0.skill == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("仮想端末", systemImage: "iphone").font(.title2.bold())
                Text(pair.name).foregroundStyle(.secondary)
                Spacer()
                if busy || refreshing { ProgressView().controlSize(.small) }
                Button("更新") { Task { await refresh() } }.disabled(busy || refreshing)
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            Text("選択すると、この組の Claude と Codex が端末の操作手順を参照できます。")
            HStack(spacing: 14) {
                List {
                    ForEach([true, false], id: \.self) { android in
                        Section(android ? "Android Emulator" : "iOS Simulator") {
                            let rows = devices.filter { $0.android == android }
                            if rows.isEmpty { Text(loaded ? "端末なし" : "確認中…").foregroundStyle(.secondary) }
                            ForEach(rows) { device in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(device.name).font(.headline)
                                        Text(starting[device.id] != nil && device.stopped ? "起動中…" : device.detail)
                                            .foregroundStyle(device.ready ? Color.green : Color.secondary)
                                        if !device.identifier.isEmpty {
                                            Text(device.identifier).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if device.stopped {
                                        Button("起動") { run(starting: device) { try VirtualDevices.start(device) } }
                                            .disabled(starting[device.id] != nil)
                                    } else if selected == device {
                                        Label("選択中", systemImage: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                                    } else if device.ready {
                                        Button("選択") {
                                            let id = pair.id
                                            run { try VirtualDevices.select(device, for: id) }
                                        }
                                    }
                                }.padding(.vertical, 5)
                            }
                        }
                    }
                }.disabled(busy).frame(minWidth: 370)
                VStack {
                    if let screenshot {
                        Image(nsImage: screenshot).resizable().scaledToFit()
                    } else {
                        ContentUnavailableView(selected == nil ? "端末を選択" : "画面を取得できます", systemImage: "iphone")
                    }
                    Text(selected?.name ?? (selection == nil ? "未選択" : "選択した端末は未接続")).lineLimit(1)
                    HStack {
                        Button("画面を取得") { if let selected { capture(selected) } }.disabled(selected == nil || busy)
                        Button("選択を解除") {
                            let id = pair.id
                            run { try VirtualDevices.select(nil, for: id) }
                        }.disabled(selection == nil || busy)
                    }
                }.frame(width: 255)
            }
            if !unavailable.isEmpty { Text(unavailable).font(.caption).foregroundStyle(.secondary) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        }.padding(20).frame(width: 730, height: 560)
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func refresh() async {
        guard !busy, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let id = pair.id
        let (android, ios, current) = await Task.detached {
            (try? VirtualDevices.list(android: true), try? VirtualDevices.list(android: false), VirtualDevices.selection(id))
        }.value
        guard !Task.isCancelled, !busy else { return }
        let previous = selected
        devices = (android ?? []) + (ios ?? [])
        starting = starting.filter { key, date in
            devices.contains(where: { $0.id == key && $0.stopped }) && Date().timeIntervalSince(date) < 60
        }
        selection = current
        if previous != selected { screenshot = nil }
        loaded = true
        unavailable = [android == nil ? "Android SDK を確認してください。" : "", ios == nil ? "Xcode を確認してください。" : ""].joined()
    }

    private func run(starting device: VirtualDevice? = nil, _ action: @escaping @Sendable () throws -> Void) {
        busy = true
        problem = ""
        Task {
            do {
                try await Task.detached { try action() }.value
                if let device { starting[device.id] = Date() }
            } catch { problem = "端末を操作できません。接続状態と開発環境を確認してください。" }
            busy = false
            await refresh()
        }
    }

    private func capture(_ device: VirtualDevice) {
        busy = true
        problem = ""
        screenshot = nil
        Task {
            let data = try? await Task.detached { try VirtualDevices.capture(device) }.value
            if let data, selected == device { screenshot = NSImage(data: data) }
            if screenshot == nil { problem = "画面を取得できません。選択した端末を確認してください。" }
            busy = false
        }
    }
}
