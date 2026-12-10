import DashboardCore
import SwiftUI

/// 許可・拒否を押した瞬間に、粒がパッと弾けて、真ん中から紙飛行機が飛んでいく（#131。文と数は出さない: ユーザーさん 2026-12-10）。
/// 判断のあとに作業が進んだときは、真ん中に文を出す（title を渡したとき）。
/// 許可と拒否は同じ演出（許可をあおらない）。約1.2秒で消え、押す操作のじゃまをしない（呼ぶ側で allowsHitTesting(false)）。
/// 動きを減らす設定のときは、粒を出さず、紙飛行機は動かさずに出して消す
struct DecisionBurstOverlay: View {
    /// 真ん中の文。nil なら紙飛行機
    var title: String? = nil
    var subtitle: String? = nil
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
                    center(0.5, moving: false)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60)) { frame in
                        let t = min(1, frame.date.timeIntervalSince(start) / duration)
                        ZStack {
                            ring(t)
                            particles(t)
                            center(t, moving: true)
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

    /// 真ん中: 文があれば文、無ければ紙飛行機
    @ViewBuilder private func center(_ t: Double, moving: Bool) -> some View {
        if let title {
            label(title: title, subtitle: subtitle ?? "", progress: t)
        } else {
            paperPlane(moving ? t : 0.1)
        }
    }

    /// 紙飛行機の場所（真ん中からの、右上へ弧を描く道）。u は飛び始めからの 0〜1
    private static func planeOffset(_ u: Double) -> CGSize {
        CGSize(width: 300 * pow(u, 1.5) + 8 * sin(u * .pi * 3), height: -50 * u - 200 * u * u)
    }

    /// ポンと出てから、右上へ飛んでいって小さく消える紙飛行機。後ろに点の跡を残す
    private func paperPlane(_ t: Double) -> some View {
        // はじめの 2 割で弾んで出て、残りで飛ぶ
        let pop = t < 0.2 ? 0.5 + 0.7 * (t / 0.2) : 1.2 - 0.2 * min(1, (t - 0.2) / 0.1)
        let u = max(0, (t - 0.2) / 0.8)
        let here = Self.planeOffset(u)
        let ahead = Self.planeOffset(u + 0.02)
        // 進む向き（画面の座標）。記号の紙飛行機は右上（-45°）を向いているので、その分を足す
        let heading = atan2(ahead.height - here.height, ahead.width - here.width) * 180 / .pi + 45
        let size = (big ? 44.0 : 34.0) * (1 - 0.55 * u)
        return ZStack {
            ForEach(1..<6, id: \.self) { k in
                let back = Self.planeOffset(max(0, u - Double(k) * 0.05))
                Circle()
                    .fill(DashboardTheme.sky.opacity(u > 0 ? 0.5 * (1 - Double(k) / 6) * (1 - u) : 0))
                    .frame(width: 5, height: 5)
                    .offset(back)
            }
            Image(systemName: "paperplane.fill")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [DashboardTheme.ink, DashboardTheme.sky],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: DashboardTheme.sky.opacity(0.6), radius: 6)
                .rotationEffect(.degrees(u > 0 ? heading : 0))
                .scaleEffect(pop)
                .offset(here)
                .opacity(u < 0.7 ? 1 : max(0, 1 - (u - 0.7) / 0.3))
        }
        .accessibilityLabel("判断を送りました")
    }

    /// 弾んで出て、ふわっと消える文
    private func label(title: String, subtitle: String, progress t: Double) -> some View {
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
