import SwiftUI

/// Original chapter illustrations in a 340 × 270 drawing space. Only the
/// visible illustration runs a clock, independent of the data and pager.
struct WrapIllustration: View {
    let chapter: WrapChapter
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var start = Date.now

    private let paper = Color(red: 1, green: 0.95, blue: 0.79)
    private let ink = Color(red: 0.12, green: 0.08, blue: 0.25)
    private let coral = Color(red: 1, green: 0.43, blue: 0.39)
    private let gold = Color(red: 1, green: 0.76, blue: 0.32)
    private let teal = Color(red: 0.25, green: 0.78, blue: 0.70)

    var body: some View {
        let animate = active && !reduceMotion && phase == .active
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !animate)) { tick in
            let t = animate ? max(0, tick.date.timeIntervalSince(start)) : 2
            Canvas { context, size in
                let scale = min(size.width / 340, size.height / 270)
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.scaleBy(x: scale, y: scale)
                context.translateBy(x: -170, y: -135)
                sky(&context, time: t)
                context.translateBy(x: 0, y: 4 * sin(t * 1.7))
                switch chapter {
                case .cover: openingBook(&context, time: t)
                case .additions: stack(&context, time: t)
                case .gathering: coffee(&context, time: t)
                case .favorite: award(&context, time: t)
                default: break
                }
            }
        }
        .onChange(of: active, initial: true) { if active { start = .now } }
        .accessibilityHidden(true)
    }

    private func arrive(_ t: Double) -> Double {
        1 - pow(1 - min(1, max(0, t)), 3)
    }

    private func sky(_ c: inout GraphicsContext, time: Double) {
        for i in 0..<3 {
            var orbit = c
            orbit.translateBy(x: 170, y: 134)
            orbit.rotate(by: .degrees(Double(i * 32 - 36) + 6 * sin(time * 0.5)))
            orbit.stroke(Path(ellipseIn: CGRect(x: -155, y: -79, width: 310, height: 158)),
                         with: .color(.white.opacity(0.16)), lineWidth: 0.8)
        }
        for i in 0..<40 {
            let a = Double(i) * 2.4
            let r = Double(70 + (i * 47) % 55)
            let x = 170 + cos(a) * r * 1.34
            let y = 134 + sin(a) * r
            let radius = (i % 4 == 0 ? 11.0 : 2.5) * (0.75 + 0.25 * sin(time * 2.6 + a))
            c.fill(star(x, y, radius, points: 4), with: .color(i % 3 == 1 ? paper : chapter.accent))
        }
    }

    private func star(_ x: Double, _ y: Double, _ radius: Double, points: Int) -> Path {
        Path { p in
            for i in 0..<(points * 2) {
                let angle = Double(i) * .pi / Double(points) - .pi / 2
                let r = i.isMultiple(of: 2) ? radius : radius * (points == 4 ? 0.23 : 0.49)
                let next = CGPoint(x: x + r * cos(angle), y: y + r * sin(angle))
                if i == 0 { p.move(to: next) } else { p.addLine(to: next) }
            }
            p.closeSubpath()
        }
    }

    private func openingBook(_ c: inout GraphicsContext, time: Double) {
        var light = c
        light.translateBy(x: 170, y: 170 - 95 * arrive(time - 0.18))
        light.rotate(by: .degrees(8 * sin(time)))
        for i in 0..<20 {
            light.rotate(by: .degrees(18))
            var ray = Path()
            ray.move(to: CGPoint(x: 0, y: 34))
            ray.addLine(to: CGPoint(x: 0, y: i.isMultiple(of: 2) ? 54 : 43))
            light.stroke(ray, with: .color(gold), lineWidth: 1.5)
        }
        light.fill(Path(ellipseIn: CGRect(x: -26, y: -26, width: 52, height: 52)), with: .color(gold))
        light.fill(star(0, 0, 21, points: 4), with: .color(paper))

        for side in [-1.0, 1.0] {
            var book = c
            book.translateBy(x: 170, y: 220)
            book.scaleBy(x: side, y: 1)
            for leaf in 0..<5 {
                var page = book
                let open = arrive(time * 1.15 - Double(leaf) * 0.06)
                let turn = -72 * (1 - open) - Double(leaf) * 4
                page.rotate(by: .degrees(turn + (leaf == 4 ? 2 * sin(time * 2) : 0)))
                let edge = leaf == 0 ? 132.0 : 122.0
                let path = Path { p in
                    p.move(to: .zero)
                    p.addQuadCurve(to: CGPoint(x: edge, y: -20), control: CGPoint(x: 60, y: -36))
                    p.addLine(to: CGPoint(x: edge - 16, y: -100))
                    p.addQuadCurve(to: CGPoint(x: 0, y: -75), control: CGPoint(x: 43, y: -117))
                    p.closeSubpath()
                }
                page.fill(path, with: .color(leaf == 0 ? coral : paper))
                page.stroke(path, with: .color(leaf == 0 ? ink : gold), lineWidth: leaf == 0 ? 4 : 1.6)
                if leaf == 4 {
                    for row in 0..<6 {
                        let y = Double(row * 9 - 68)
                        var line = Path()
                        line.move(to: CGPoint(x: 18, y: y))
                        line.addQuadCurve(to: CGPoint(x: 91, y: y - 13), control: CGPoint(x: 50, y: y - 19))
                        page.stroke(line, with: .color(ink.opacity(0.28)), lineWidth: 2)
                    }
                }
            }
        }
        c.fill(Path { p in
            p.move(to: CGPoint(x: 203, y: 174))
            p.addQuadCurve(to: CGPoint(x: 222, y: 234), control: CGPoint(x: 222, y: 182))
            p.addLine(to: CGPoint(x: 229, y: 222))
            p.addLine(to: CGPoint(x: 239, y: 229))
            p.addQuadCurve(to: CGPoint(x: 220, y: 167), control: CGPoint(x: 239, y: 185))
        }, with: .color(coral.opacity(arrive(time - 0.6))))
    }

    private func stack(_ c: inout GraphicsContext, time: Double) {
        for (i, color) in [coral, teal, gold, paper, coral].enumerated() {
            var book = c
            let landed = arrive((time - Double(i) * 0.14) * 1.7)
            book.opacity = landed
            book.translateBy(x: 170 + (i % 2 == 0 ? -8 : 8), y: 215 - Double(i) * 39 - 94 * (1 - landed))
            book.rotate(by: .degrees(20 * (1 - landed) + (i == 4 ? -5 : 0)))
            let width = 106.0 - Double(i) * 6
            let cover = Path(roundedRect: CGRect(x: -width, y: -20, width: 2 * width, height: 40), cornerRadius: 8)
            book.fill(cover, with: .color(color))
            book.stroke(cover, with: .color(ink), lineWidth: 3)
            for side in [-1.0, 1.0] {
                for inset in [12.0, 18.0] {
                    book.fill(Path(CGRect(x: side * (width - inset), y: -18, width: 2, height: 36)),
                              with: .color(ink.opacity(0.6)))
                }
            }
            book.fill(star(0, 0, 13, points: 4), with: .color(ink))
        }
    }

    private func coffee(_ c: inout GraphicsContext, time: Double) {
        for side in [-1.0, 1.0] {
            var cup = c
            let distance = 126 - 62 * arrive(time * 1.4)
            let color = side < 0 ? gold : teal
            cup.translateBy(x: 170 + side * distance, y: 165)
            cup.scaleBy(x: side, y: 1)
            cup.rotate(by: .degrees(-10 * arrive(time * 1.4)))
            for i in -1...1 {
                var steam = Path()
                let x = Double(i * 22)
                let drift = 12 * sin(time * 2 + x)
                steam.move(to: CGPoint(x: x, y: -68))
                steam.addCurve(to: CGPoint(x: x, y: -124), control1: CGPoint(x: x + drift, y: -87),
                               control2: CGPoint(x: x - drift, y: -103))
                cup.stroke(steam, with: .color(paper.opacity(0.65)), style: StrokeStyle(lineWidth: 4, lineCap: .round))
            }
            cup.stroke(Path(ellipseIn: CGRect(x: 26, y: -30, width: 54, height: 54)),
                       with: .color(color), lineWidth: 11)
            cup.fill(Path(roundedRect: CGRect(x: -51, y: -44, width: 102, height: 98), cornerRadius: 26),
                     with: .color(color))
            cup.fill(Path(ellipseIn: CGRect(x: -51, y: -56, width: 102, height: 32)), with: .color(paper))
            cup.fill(Path(ellipseIn: CGRect(x: -42, y: -49, width: 84, height: 20)), with: .color(ink))
            cup.fill(star(0, 10, 23, points: 4), with: .color(ink))
        }
    }

    private func award(_ c: inout GraphicsContext, time: Double) {
        c.translateBy(x: 170, y: 136)
        let reveal = arrive(time * 1.3)
        c.rotate(by: .degrees(-32 * (1 - reveal) - 8))
        c.scaleBy(x: reveal, y: reveal)
        let cover = CGRect(x: -78, y: -104, width: 156, height: 208)
        c.fill(Path(roundedRect: cover.offsetBy(dx: 7, dy: 8), cornerRadius: 9), with: .color(gold))
        c.fill(Path(roundedRect: cover.offsetBy(dx: 5, dy: 5), cornerRadius: 9), with: .color(paper))
        c.fill(Path(roundedRect: cover, cornerRadius: 9), with: .color(ink))
        c.stroke(Path(roundedRect: cover.insetBy(dx: 12, dy: 12), cornerRadius: 3), with: .color(gold), lineWidth: 2)
        c.fill(Path(CGRect(x: -55, y: -104, width: 3, height: 208)), with: .color(gold))
        c.translateBy(x: 5, y: 0)
        c.stroke(Path(ellipseIn: CGRect(x: -48, y: -48, width: 96, height: 96)), with: .color(gold), lineWidth: 2)
        c.rotate(by: .degrees(8 + 10 * sin(time * 2)))
        c.fill(star(0, 0, 42, points: 5), with: .color(gold))
        c.fill(star(0, 0, 18, points: 4), with: .color(paper))
    }
}
