import SwiftUI

enum WrapChapter: String, Hashable {
    case cover, additions, reading, gathering, favorite, summary

    static func chapters(for wrap: BookLoomWrap) -> [Self] {
        guard wrap.hasActivity else { return [] }
        var pages: [Self] = [.cover]
        if wrap.added > 0 { pages.append(.additions) }
        if wrap.read > 0 { pages.append(.reading) }
        if wrap.meetings > 0 || wrap.polls > 0 || wrap.ratings > 0 { pages.append(.gathering) }
        if wrap.favorite != nil { pages.append(.favorite) }
        return pages + [.summary]
    }

    var glow: Color {
        switch self {
        case .cover, .summary: Color(red: 0.41, green: 0.25, blue: 0.65)
        case .additions: Color(red: 0.07, green: 0.48, blue: 0.46)
        case .reading: Color(red: 0.21, green: 0.37, blue: 0.74)
        case .gathering: Color(red: 0.72, green: 0.26, blue: 0.28)
        case .favorite: Color(red: 0.61, green: 0.23, blue: 0.54)
        }
    }

    var accent: Color {
        switch self {
        case .additions, .reading: Color(red: 0.68, green: 1, blue: 0.88)
        default: Color(red: 1, green: 0.85, blue: 0.54)
        }
    }
}

struct WrapStory<Edition: View, Summary: View>: View {
    let wrap: BookLoomWrap?
    let close: () -> Void
    @ViewBuilder let edition: () -> Edition
    @ViewBuilder let summary: () -> Summary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var position: WrapChapter? = .cover
    @State private var playing = false
    @State private var progress: CGFloat = 0

    private var chapters: [WrapChapter] { wrap.map(WrapChapter.chapters) ?? [] }
    private var page: WrapChapter { position ?? .cover }
    private var index: Int { chapters.firstIndex(of: page) ?? 0 }
    private var canPlay: Bool { !reduceMotion && !voiceOver && !typeSize.isAccessibilitySize && page != .summary }
    private var playback: WrapChapter? { playing && canPlay && scenePhase == .active ? position : nil }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let wrap, wrap.hasActivity {
                pager(wrap)
                footer
            } else {
                ContentUnavailableView("No activity yet", systemImage: "books.vertical",
                    description: Text("Add a book, open a poll, or meet with your club to start this year’s Wrap."))
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .environment(\.colorScheme, .dark)
        .background {
            GeometryReader { proxy in
                RadialGradient(colors: [page.glow, page.glow.opacity(0.35), .clear],
                               center: UnitPoint(x: 0.5, y: 0.42), startRadius: 0,
                               endRadius: max(proxy.size.height * 0.68, proxy.size.width * 0.56))
                    .background(Color(red: 0.055, green: 0.049, blue: 0.15))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.55), value: page)
            }
            .ignoresSafeArea()
        }
        .onChange(of: chapters) {
            if !chapters.contains(page) { position = .cover }
        }
        .onChange(of: canPlay) { if !canPlay { playing = false } }
        .task(id: playback) {
            progress = 0
            guard let current = playback else { return }
            withAnimation(.linear(duration: 7)) { progress = 1 }
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            guard current == playback else { return }
            move(to: index + 1)
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                ForEach(chapters.indices, id: \.self) { i in
                    Capsule().fill(.white.opacity(0.27))
                        .overlay {
                            Capsule().fill(.white)
                                .scaleEffect(x: i == index && playback != nil ? progress : (i <= index ? 1 : 0),
                                             anchor: .leading)
                        }
                }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
            HStack(spacing: 2) {
                edition()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                Spacer(minLength: 0)
                if !chapters.isEmpty && page != .summary {
                    if canPlay {
                        control(playing ? "Pause" : "Play story", icon: playing ? "pause.fill" : "play.fill",
                                id: "play") { playing.toggle() }
                    }
                    control("Skip to share card", icon: "square.and.arrow.up", id: "summary") {
                        move(to: chapters.count - 1)
                    }
                }
                control("Close Wrap", icon: "xmark", id: "close", action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.top, 10)
        .padding(.horizontal, 16)
        .frame(maxWidth: 840)
    }

    private func pager(_ wrap: BookLoomWrap) -> some View {
        GeometryReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(chapters, id: \.self) { chapter in
                        ScrollView {
                            Group {
                                if chapter == .summary {
                                    summary()
                                } else {
                                    WrapScene(wrap: wrap, chapter: chapter, active: page == chapter,
                                              height: proxy.size.height)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                        }
                        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .accessibilityHidden(page != chapter)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
        }
    }

    private var footer: some View {
        HStack {
            control("Previous chapter", icon: "chevron.left", id: "back") { move(to: index - 1) }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(index == 0)
                .opacity(index == 0 ? 0.3 : 1)
                .background(.white.opacity(0.11), in: Circle())
            Spacer()
            if page == .summary {
                Button { move(to: 0) } label: {
                    Label("Replay", systemImage: "arrow.counterclockwise")
                        .font(.headline).frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("wrap.replay")
            } else {
                #if os(macOS)
                let coverPrompt = "Press → or click Next"
                #else
                let coverPrompt = "Swipe to begin"
                #endif
                Text(page == .cover && !typeSize.isAccessibilitySize ? coverPrompt : "\(index + 1) of \(chapters.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.82))
                    .accessibilityIdentifier("wrap.page.\(page.rawValue)")
            }
            Spacer()
            control("Next chapter", icon: "chevron.right", id: "next") { move(to: index + 1) }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .background(.white.opacity(0.16), in: Circle())
                .disabled(page == .summary)
                .opacity(page == .summary ? 0 : 1)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: 640)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private func control(_ label: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("wrap.\(id)")
        .help(label)
    }

    private func move(to target: Int) {
        guard chapters.indices.contains(target) else { return }
        let adjacent = abs(index - target) == 1
        withAnimation(reduceMotion || !adjacent ? nil : .easeInOut(duration: 0.38)) {
            position = chapters[target]
        }
    }
}
