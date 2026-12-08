import SwiftUI

enum AgentColumn: CaseIterable {
    case mark, kind, status, workspace, task, surface, context

    var title: String {
        switch self {
        case .mark: "印"
        case .kind: "種類"
        case .status: "推定状態"
        case .workspace: "ワークスペース"
        case .task: "作業"
        case .surface: "表示領域"
        case .context: "ctx"
        }
    }

    func width(in available: CGFloat) -> CGFloat {
        let flexible = max(0, available - 262)
        return switch self {
        case .mark: 26
        case .kind: 64
        case .status: 82
        case .workspace: flexible * 0.30
        case .task: flexible * 0.39
        case .surface: flexible * 0.31
        case .context: 54
        }
    }
}

struct AgentColumns<Content: View>: View {
    var labels = false
    var count: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder let content: (AgentColumn) -> Content

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 6) {
                ForEach(AgentColumn.allCases, id: \.self) { column in
                    content(column)
                        .frame(width: column.width(in: geometry.size.width - 54), alignment: .leading)
                }
                Text(count.map { "\($0) 件" } ?? "")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(DashboardTheme.muted)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: count)
                    .frame(width: 48, alignment: .trailing)
                    .accessibilityHidden(count == nil)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(labels ? .isHeader : [])
    }
}
