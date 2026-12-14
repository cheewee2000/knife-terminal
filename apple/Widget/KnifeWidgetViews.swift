import SwiftUI
import KnifeKit

// The widget's faces, plain SwiftUI. CW&T: Space Mono regular only, ink on paper, square
// corners, hairline rules. Everything is drawn in .primary: black on the Home Screen's white
// (KnifeWidget pins the light scheme there), and whatever the Lock Screen tints it.

func wmono(_ size: CGFloat) -> Font { .custom("Space Mono", size: size) }

/// waiting for you: solid square · working: hollow square · neither: nothing
struct TabMark: View {
    let tab: WidgetSnapshot.Tab
    var body: some View {
        Rectangle().fill(tab.attention ? Color.primary : .clear)
            .overlay { if tab.working || tab.attention { Rectangle().strokeBorder(Color.primary, lineWidth: 1) } }
            .frame(width: 6, height: 6)
    }
}

/// Up to `max` lines: tabs, the last line "+n more" when they don't all fit.
struct TabLines: View {
    let snap: WidgetSnapshot
    let max: Int
    var body: some View {
        let over = snap.tabs.count > max
        VStack(alignment: .leading, spacing: 2) {
            ForEach(snap.tabs.prefix(over ? max - 1 : max)) { t in
                HStack(spacing: 6) {
                    TabMark(tab: t)
                    Text(t.title).font(wmono(11)).lineLimit(1)
                }
            }
            if over { Text("+\(snap.tabs.count - (max - 1)) more").font(wmono(9)).padding(.leading, 12) }
        }
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.primary).frame(height: 0.5) }
}

/// "2 waiting" and when the phone last heard from the Mac.
struct Header: View {
    let snap: WidgetSnapshot
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(snap.summary).font(wmono(11)).lineLimit(1)
            Spacer(minLength: 4)
            Text(snap.at, style: .time).font(wmono(9)).lineLimit(1)
        }
    }
}

struct BarRow: View {
    let bar: UsageBar
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(bar.label)
                Spacer(minLength: 4)
                Text("\(bar.pct)%" + (bar.reset.map { " · \($0)" } ?? ""))
            }
            .font(wmono(9)).lineLimit(1)
            Rectangle().strokeBorder(Color.primary, lineWidth: 0.5).frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { g in Rectangle().fill(Color.primary).frame(width: g.size.width * CGFloat(bar.pct) / 100) }
                }
        }
    }
}

private func barLine(_ snap: WidgetSnapshot) -> String {
    snap.bars.map { "\($0.label) \($0.pct)%" }.joined(separator: "  ")
}

struct SmallFace: View {
    let snap: WidgetSnapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Header(snap: snap)
            Hairline()
            TabLines(snap: snap, max: snap.bars.isEmpty ? 5 : 4)
            Spacer(minLength: 0)
            if !snap.bars.isEmpty {
                Hairline()
                Text(barLine(snap)).font(wmono(9)).lineLimit(1)
            }
        }
    }
}

struct MediumFace: View {
    let snap: WidgetSnapshot
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Header(snap: snap)
                Hairline()
                TabLines(snap: snap, max: 5)
                Spacer(minLength: 0)
            }
            if !snap.bars.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(snap.bars.prefix(4)) { BarRow(bar: $0) }
                    Spacer(minLength: 0)
                }
                .frame(width: 118)
            }
        }
    }
}

/// Lock Screen, rectangular: the count, the first tab that matters, the limits.
struct RectFace: View {
    let snap: WidgetSnapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("knife · " + snap.summary).font(wmono(11)).lineLimit(1)
            if let t = snap.tabs.first(where: { $0.attention || $0.working }) {
                HStack(spacing: 5) {
                    TabMark(tab: t)
                    Text(t.title).font(wmono(11)).lineLimit(1)
                }
            }
            if !snap.bars.isEmpty { Text(barLine(snap)).font(wmono(9)).lineLimit(1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Lock Screen, circular: how many tabs are waiting for you.
struct CircleFace: View {
    let snap: WidgetSnapshot
    var body: some View {
        VStack(spacing: -2) {
            Text("\(snap.waiting)").font(wmono(20))
            Text("waiting").font(wmono(7))
        }
    }
}
