import SwiftUI

extension BookLoomWrap {
    func readingLabel(for index: Int, calendar: Calendar) -> String {
        let count = monthlyReads[index]
        return "\(calendar.monthSymbols[index]), \(count) \(count == 1 ? "book" : "books") read"
    }
}

struct WrapScene: View {
    let wrap: BookLoomWrap
    let chapter: WrapChapter
    let active: Bool
    let height: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale
    @State private var revealed = false
    private var visible: Bool { revealed || reduceMotion }

    var body: some View {
        VStack(spacing: height < 500 ? 10 : 18) {
            Text(heading)
                .font(.system(.subheadline, design: .rounded, weight: .heavy))
                .tracking(3).foregroundStyle(chapter.accent)
            if chapter == .reading {
                chart
            } else {
                WrapIllustration(chapter: chapter, active: active)
                    .frame(height: min(350, max(110, height * (typeSize.isAccessibilitySize ? 0.22 : 0.42))))
            }
            VStack(spacing: 10) {
                copy
            }
            .offset(y: visible ? 0 : 16)
            .opacity(visible ? 1 : 0)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 540)
        .onChange(of: active, initial: true) {
            withAnimation(active && !reduceMotion ? .easeOut(duration: 0.6).delay(0.15) : nil) {
                revealed = active
            }
        }
    }

    private var heading: String {
        switch chapter {
        case .cover: "BOOKLOOM WRAP"
        case .additions: "ON THE SHELF"
        case .reading: "THE LAST PAGE"
        case .gathering: "CLUB LIFE"
        case .favorite: "YOUR TOP READ"
        case .summary: ""
        }
    }

    @ViewBuilder private var copy: some View {
        switch chapter {
        case .cover:
            Text(String(wrap.year))
                .font(.system(size: min(126, max(66, height * 0.18)), weight: .bold, design: .serif))
                .tracking(-4).lineLimit(1).minimumScaleFactor(0.5)
            headline(wrap.clubName)
            Text("Your year in books").font(.title3.italic()).foregroundStyle(chapter.accent)
        case .additions:
            total(wrap.added, wrap.added == 1 ? "book added" : "books added")
            Text("Every pick started with a suggestion.")
        case .reading:
            total(wrap.read, wrap.read == 1 ? "book finished" : "books finished")
            let months = wrap.monthlyReads.filter { $0 > 0 }.count
            Text(months == 1 ? "All in one month." : "Across \(months) months of reading.")
        case .gathering:
            if wrap.meetings > 0 {
                total(wrap.meetings, wrap.meetings == 1 ? "club meeting" : "club meetings")
            } else if wrap.polls > 0 {
                total(wrap.polls, wrap.polls == 1 ? "poll opened" : "polls opened")
            } else {
                total(wrap.ratings, wrap.ratings == 1 ? "rating" : "ratings")
            }
            let polls = wrap.meetings > 0 && wrap.polls > 0
            let ratings = (wrap.meetings > 0 || wrap.polls > 0) && wrap.ratings > 0
            if polls || ratings {
                let pollCount = "\(wrap.polls) \(wrap.polls == 1 ? "poll" : "polls")"
                let ratingCount = "\(wrap.ratings) \(wrap.ratings == 1 ? "rating" : "ratings")"
                Text([polls ? pollCount : nil, ratings ? ratingCount : nil].compactMap { $0 }.joined(separator: "  ·  "))
            }
        case .favorite:
            if let pick = wrap.favorite {
                headline(pick.title)
                if !pick.author.isEmpty { Text(pick.author).font(.title3.italic()) }
                Label("\(pick.score) / 5  ·  \(pick.votes) \(pick.votes == 1 ? "rating" : "ratings")", systemImage: "star.fill")
                    .font(.headline).foregroundStyle(chapter.accent).padding(.top, 8)
            }
        case .summary: EmptyView()
        }
    }

    private func headline(_ text: String) -> some View {
        Text(text)
            .font(.system(.largeTitle, design: .serif, weight: .bold))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func total(_ count: Int, _ caption: String) -> some View {
        VStack(spacing: 0) {
            Text((visible ? count : 0).formatted())
                .font(.system(size: min(112, max(68, height * 0.16)), weight: .bold, design: .serif))
                .foregroundStyle(chapter.accent)
                .contentTransition(.numericText())
                .lineLimit(1).minimumScaleFactor(0.35)
            headline(caption)
        }
        .accessibilityElement(children: .combine)
    }

    private var chart: some View {
        let peak = max(1, wrap.monthlyReads.max() ?? 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return HStack(alignment: .bottom, spacing: 4) {
            ForEach(wrap.monthlyReads.indices, id: \.self) { i in
                let count = wrap.monthlyReads[i]
                VStack(spacing: 7) {
                    if count > 0 {
                        Text(count.formatted(.number.notation(.compactName)))
                            .font(.subheadline.bold())
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity, minHeight: 20)
                    }
                    RoundedRectangle(cornerRadius: 4)
                        .fill(count == 0 ? .white.opacity(0.28) : chapter.accent)
                        .frame(height: visible ? max(4, min(230, height * 0.29) * CGFloat(count) / CGFloat(peak)) : 4)
                        .overlay {
                            if count > 0 {
                                VStack {
                                    Capsule().frame(height: 2).padding(.top, 7)
                                    Capsule().frame(height: 2)
                                    Spacer()
                                    Capsule().frame(height: 2).padding(.bottom, 7)
                                }
                                .padding(.horizontal, 3).foregroundStyle(chapter.glow)
                            }
                        }
                        .clipped()
                    Text(calendar.veryShortStandaloneMonthSymbols[i])
                }
                .frame(maxWidth: .infinity)
                .animation(active && !reduceMotion ? .spring(duration: 0.65).delay(Double(i) * 0.055) : nil, value: visible)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(wrap.readingLabel(for: i, calendar: calendar))
            }
        }
        .font(.caption.bold())
        .dynamicTypeSize(...DynamicTypeSize.large)
        .padding(.vertical, 18)
    }
}
