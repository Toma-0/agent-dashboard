import DashboardCore
import SwiftUI

/// 許可・拒否を押した瞬間に、粒がパッと弾けて「今日 N 回目」を出す（#131）。判断のあとに作業が進んだときも、同じ形で出す。
/// 許可と拒否は同じ演出（許可をあおらない）。約1.2秒で消え、押す操作のじゃまをしない（呼ぶ側で allowsHitTesting(false)）。
/// 動きを減らす設定のときは、粒を出さずに文だけを出す
struct DecisionBurstOverlay: View {
    let title: String
    let subtitle: String
    /// ゴールに着いたときは、粒を多く・遠くまで飛ばし、長めに出す
    var big = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    @State private var finished = false

    private var duration: TimeInterval { big ? 2.0 : 1.2 }
    private static let colors = [DashboardTheme.sky, DashboardTheme.pink, DashboardTheme.mint,
                                 DashboardTheme.violet, DashboardTheme.blue]
    private var count: Int { big ? 36 : 22 }

    var body: some View {
        Group {
            if !finished {
                if reduceMotion {
                    label(progress: 0.5)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60)) { frame in
                        let t = min(1, frame.date.timeIntervalSince(start) / duration)
                        ZStack {
                            ring(t)
                            particles(t)
                            label(progress: t)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .task {
            try? await Task.sleep(for: .seconds(duration))
            finished = true
        }
    }

    /// 中心から広がって消える輪
    private func ring(_ t: Double) -> some View {
        let e = 1 - pow(1 - t, 3)
        return Circle()
            .strokeBorder(DashboardTheme.sky.opacity(0.8 * (1 - t)), lineWidth: 3 * (1 - t) + 0.5)
            .frame(width: 40 + (big ? 360 : 220) * e, height: 40 + (big ? 360 : 220) * e)
    }

    /// 四方に飛んで小さくなる粒
    private func particles(_ t: Double) -> some View {
        let e = 1 - pow(1 - t, 3)
        return ZStack {
            ForEach(0..<count, id: \.self) { i in
                let angle = Double(i) / Double(count) * 2 * .pi + (i.isMultiple(of: 2) ? 0.12 : -0.08)
                let reach = (i.isMultiple(of: 3) ? 150.0 : 115.0) * (big ? 1.6 : 1) * e
                let size = (i.isMultiple(of: 2) ? 9.0 : 6.0) * (1 - 0.7 * t)
                Group {
                    if i.isMultiple(of: 4) {
                        Image(systemName: "sparkle").font(.system(size: size * 1.8, weight: .bold))
                    } else {
                        Circle().frame(width: size, height: size)
                    }
                }
                .foregroundStyle(Self.colors[i % Self.colors.count])
                .offset(x: cos(angle) * reach, y: sin(angle) * reach + 30 * t * t)
                .opacity(1 - t)
            }
        }
    }

    /// 弾んで出て、ふわっと消える文
    private func label(progress t: Double) -> some View {
        let pop = t < 0.25 ? 0.6 + 0.6 * (t / 0.25) : max(1, 1.2 - 0.8 * (t - 0.25))
        let fade = t < 0.7 ? 1 : max(0, 1 - (t - 0.7) / 0.3)
        return VStack(spacing: 2) {
            Text(verbatim: title).font(.system(size: big ? 22 : 18, weight: .bold))
            Text(verbatim: subtitle).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DashboardTheme.muted)
        }
        .foregroundStyle(DashboardTheme.ink)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(DashboardTheme.paper.opacity(0.92), in: Capsule())
        .overlay(Capsule().strokeBorder(DashboardTheme.sky.opacity(0.7)))
        .scaleEffect(pop)
        .opacity(fade)
    }
}

/// 今日の貢献カード（#131）。今日の判断の数と、判断のあとに進んだ段階の数を出す。
/// 判断の数は許可・拒否・予定の承認を同じ1回に数える（許可をあおらない）
struct TodayContributionCard: View {
    let tally: DecisionTally

    var body: some View {
        // 日をまたいだあとに古い数を出さないよう、1分ごとに今の日で読み直す（判断が無くても日が変われば 0 に戻す）
        TimelineView(.everyMinute) { context in
            card(now: context.date)
        }
    }

    private func card(now: Date) -> some View {
        let decisions = tally.count(on: now), steps = tally.steps(on: now)
        return HStack(spacing: 8) {
            Image(systemName: "sparkles").foregroundStyle(DashboardTheme.sky)
            VStack(alignment: .leading, spacing: 0) {
                Text("今日の判断 \(decisions)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
                Text("進んだ段階 \(steps)").font(.system(size: 11)).foregroundStyle(DashboardTheme.muted).monospacedDigit()
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .dashboardSurface(radius: 8)
        .help("今日あなたが判断した数（許可・拒否・予定の承認はどれも同じ1回）と、判断したワークスペースで AI の作業が進んだ段階の数")
        .accessibilityElement(children: .combine)
    }
}
