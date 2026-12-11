import SwiftUI
import SwiftData

struct BookLoomWrapView: View {
    let club: BookClub
    @Environment(\.modelContext) private var context
    @Environment(MemberIdentity.self) private var identity
    @State private var selection: Edition?
    @State private var pending: BookLoomWrap?
    @State private var sending = false
    @State private var status: String?
    @State private var poster: (wrap: BookLoomWrap, image: Image)?

    private enum Edition: Hashable {
        case shared
        case year(Int)
    }

    var body: some View {
        let history = BookLoomWrap.history(for: club)
        let shared = club.publishedWrap
        let initialYear = history.first(where: \.hasActivity) ?? history[0]
        let selected = selection ?? (!club.isOwner && shared != nil ? .shared : .year(initialYear.year))
        let wrap = selected == .shared ? shared?.wrap : history.first { .year($0.year) == selected }

        ScrollView {
            VStack(spacing: 18) {
                Picker("Edition", selection: Binding(get: { selected }, set: { selection = $0 })) {
                    if let shared {
                        Text("From the club · \(String(shared.wrap.year))").tag(Edition.shared)
                    }
                    ForEach(history, id: \.year) { recap in
                        Text(String(recap.year)).tag(Edition.year(recap.year))
                    }
                }
                .pickerStyle(.menu)
                .disabled(sending)
                .accessibilityIdentifier("wrap.edition")

                if let wrap, wrap.hasActivity {
                    WrapPoster(wrap: wrap)
                        .task(id: wrap) {
                            poster = nil
                            let renderer = ImageRenderer(content: WrapPoster(wrap: wrap)
                                .environment(\.dynamicTypeSize, .large).frame(width: 390))
                            renderer.scale = 3
                            if let image = renderer.cgImage {
                                poster = (wrap, Image(decorative: image, scale: 3))
                            }
                        }
                    if selected == .shared, let shared {
                        Text("Shared by the club on \(shared.publishedAt.formatted(date: .abbreviated, time: .omitted))")
                            .font(.footnote)
                    }
                    if club.isShareOwner && Features.cloudKitSharing && selected != .shared {
                        Button {
                            pending = wrap
                        } label: {
                            Label(sending ? "Sending…" : "Send to Club", systemImage: "paperplane.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(BookLoomProminentButtonStyle())
                        .disabled(sending)
                        if let status {
                            Text(status).font(.callout).multilineTextAlignment(.center)
                        } else if shared?.wrap == wrap {
                            Text("This is the current club edition. Sending it again won’t repeat alerts.")
                                .font(.footnote)
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 22) { shareLinks(wrap) }.fixedSize()
                        VStack(spacing: 16) { shareLinks(wrap) }
                    }
                    .font(.headline)
                    .tint(BookLoomStyle.indigo)
                    Text("Books count when added and when marked read. Meetings include past dates and meetings marked done. Top read uses ratings from the same year as completion.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ContentUnavailableView("No activity yet", systemImage: "books.vertical",
                        description: Text("Add a book, open a poll, or meet with your club to start this year’s Wrap."))
                }
            }
            .padding(18)
            .frame(maxWidth: 540)
            .frame(maxWidth: .infinity)
        }
        .bookLoomScreenBackground()
        .navigationTitle("BookLoom Wrap")
        .bookLoomNavigationBar()
        .onChange(of: selected) { status = nil }
        .confirmationDialog("Send this Wrap to everyone in the club?", isPresented: .presence(of: $pending),
                            titleVisibility: .visible, presenting: pending) { preview in
            Button("Send to Club") {
                sending = true
                status = nil
                Task { await send(preview) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { preview in
            Text("The \(String(preview.year)) recap will replace the last shared Wrap for \(preview.clubName). Members can see it on their next sync and may receive an alert.")
        }
    }

    @ViewBuilder private func shareLinks(_ wrap: BookLoomWrap) -> some View {
        if let poster, poster.wrap == wrap {
            ShareLink(item: poster.image, preview: SharePreview("BookLoom Wrap · \(String(wrap.year))", image: poster.image)) {
                Label("Share Card", systemImage: "square.and.arrow.up")
            }
        }
        ShareLink(item: wrap.shareText) {
            Label("Share Text", systemImage: "text.quote")
        }
    }

    private func send(_ preview: BookLoomWrap) async {
        defer { sending = false }
        do {
            switch try await SharedClubSync.sendWrap(preview, to: club, context: context,
                                                     localMemberID: identity.memberID, localMemberName: identity.name) {
            case .published: status = "Sent to iCloud. Members will see your Wrap on their next sync."
            case .queued: status = "Saved locally. BookLoom will retry when the club syncs."
            case .unavailable: status = "Couldn’t confirm delivery. Check club sharing and try again."
            }
        } catch {
            status = "Couldn’t save the Wrap. \(error.localizedDescription)"
        }
    }
}

private struct WrapPoster: View {
    let wrap: BookLoomWrap
    @Environment(\.dynamicTypeSize) private var typeSize
    private let gold = Color(red: 1, green: 0.81, blue: 0.49)
    private let mint = Color(red: 0.67, green: 0.90, blue: 0.81)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("BOOKLOOM WRAP")
                        .font(.caption.bold()).tracking(2).foregroundStyle(gold)
                    Text(String(wrap.year))
                        .font(.system(size: 62, weight: .bold, design: .serif))
                        .minimumScaleFactor(0.65).lineLimit(1)
                }
                Spacer(minLength: 0)
                if !typeSize.prefersExpandedControlLayout {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 60))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(mint, gold, Color.white)
                        .rotationEffect(.degrees(-9))
                        .overlay(alignment: .topTrailing) {
                            Image(systemName: "sparkles").foregroundStyle(gold).offset(x: 5, y: -14)
                        }
                        .padding(.trailing, 8)
                        .accessibilityHidden(true)
                }
            }
            Text(wrap.clubName)
                .font(.system(.title2, design: .serif, weight: .bold))
                .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(.white.opacity(0.28)).frame(height: 1)
            let metrics = typeSize.adaptiveLayout(expanded: VStackLayout(alignment: .leading, spacing: 10),
                                                  compact: HStackLayout(alignment: .top, spacing: 4))
            metrics {
                metric(wrap.added, "Books added", gold)
                metric(wrap.read, "Books read", mint)
                metric(wrap.meetings, "Meetings", gold)
            }
            if wrap.read > 0 { timeline }
            if let favorite = wrap.favorite {
                VStack(alignment: .leading, spacing: 5) {
                    Label("TOP READ", systemImage: "star.fill")
                        .font(.caption.bold()).tracking(1).foregroundStyle(gold)
                    Text(favorite.title).font(.system(.title3, design: .serif, weight: .bold))
                    if !favorite.author.isEmpty { Text(favorite.author).font(.subheadline) }
                    Text("\(favorite.score) / 5 · \(favorite.votes) \(favorite.votes == 1 ? "rating" : "ratings")")
                        .foregroundStyle(mint).font(.footnote.bold())
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement(children: .combine)
            }
            let activity = typeSize.adaptiveLayout(expanded: VStackLayout(alignment: .leading, spacing: 8),
                                                   compact: HStackLayout(spacing: 20))
            activity {
                Label("\(wrap.ratings) \(wrap.ratings == 1 ? "rating" : "ratings")", systemImage: "star")
                Label("\(wrap.polls) \(wrap.polls == 1 ? "poll" : "polls")", systemImage: "checklist")
            }
            .font(.subheadline.weight(.medium))
        }
        .foregroundStyle(.white)
        .padding(22)
        .background(LinearGradient(colors: [Color(red: 0.12, green: 0.18, blue: 0.37),
                                             Color(red: 0.32, green: 0.17, blue: 0.41)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func metric(_ value: Int, _ name: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value.formatted()).font(.system(.largeTitle, design: .serif, weight: .bold)).foregroundStyle(color)
            Text(name).font(.footnote.weight(.medium)).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var timeline: some View {
        let peak = max(1, wrap.monthlyReads.max() ?? 0)
        let calendar = Calendar(identifier: .gregorian)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Books read by month").font(.footnote.weight(.semibold))
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(wrap.monthlyReads.indices, id: \.self) { index in
                    let count = wrap.monthlyReads[index]
                    VStack(spacing: 4) {
                        if count > 0 { Text(String(count)).minimumScaleFactor(0.5).lineLimit(1) }
                        RoundedRectangle(cornerRadius: 3)
                            .fill(count > 0 ? mint : .white.opacity(0.25))
                            .frame(height: max(3, 34 * CGFloat(count) / CGFloat(peak)))
                        Text(calendar.veryShortMonthSymbols[index])
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(calendar.monthSymbols[index]), \(count) books read")
                }
            }
            .font(.caption2.bold())
            .dynamicTypeSize(...DynamicTypeSize.large)
        }
    }
}
