import Combine
import SwiftUI
import SwiftData
import CloudKit
#if os(iOS)
import UIKit
#endif

struct RootView: View {
    @Environment(MemberIdentity.self) private var memberIdentity
    @Environment(ShareAcceptanceQueue<CKShare.Metadata>.self) private var shareAcceptance
    @Environment(DataResetNotice.self) private var dataResetNotice
    @AppStorage(WelcomeReplay.storageKey) private var replayWelcome = false

    var body: some View {
        Group {
            if !AppLaunchOptions.isSampleDataEnabled && (replayWelcome || !memberIdentity.isConfigured) {
                MemberOnboardingView(isReplay: replayWelcome && memberIdentity.isConfigured)
            } else {
                MainTabs()
            }
        }
        .tint(BookLoomStyle.plum)
        .overlay {
            if shareAcceptance.state == .accepting {
                ZStack {
                    Color.black.opacity(0.2)
                        .ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Joining book club…")
                            .font(.headline)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityElement(children: .combine)
                }
                .allowsHitTesting(false)
            }
        }
        .alert(shareAcceptance.alertTitle, isPresented: shareAcceptance.alertPresented) {
            if case .failed(_, let retryable) = shareAcceptance.state {
                if retryable {
                    Button("Try Again") {
                        shareAcceptance.retry()
                    }
                }
                Button("Dismiss", role: .cancel) {
                    shareAcceptance.dismiss()
                }
            } else {
                Button("OK") {
                    shareAcceptance.dismiss()
                }
            }
        } message: {
            Text(shareAcceptance.alertMessage)
        }
        .alert(dataResetNotice.title, isPresented: Binding(
            get: { dataResetNotice.isPresented },
            set: { if !$0 { dataResetNotice.dismiss() } }
        )) {
            Button("OK", role: .cancel) { dataResetNotice.dismiss() }
        } message: {
            Text(dataResetNotice.message ?? "")
        }
    }
}

private extension ShareAcceptanceQueue where Payload == CKShare.Metadata {
    var alertTitle: String { state.alertTitle }
    var alertMessage: String { state.alertMessage }

    var alertPresented: Binding<Bool> {
        Binding(
            get: {
                switch self.state {
                case .succeeded, .failed: true
                case .idle, .accepting: false
                }
            },
            set: { isPresented in
                guard !isPresented else { return }
                let presentedState = self.state
                Task { @MainActor in
                    self.dismissAlert(ifUnchangedFrom: presentedState)
                }
            }
        )
    }
}

private struct MainTabs: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(MemberIdentity.self) private var memberIdentity
    @Environment(ActiveClubStore.self) private var activeClubStore
    @Environment(GoodreadsImportInbox.self) private var goodreadsInbox
    @Environment(SharingStartupState.self) private var sharingStartupState
    @Query(sort: \BookClub.createdAt, order: .reverse) private var clubs: [BookClub]
    @State private var coordinator = NavigationCoordinator()
    @State private var unsentDrafts = UnsentDrafts()
    // Passive background sync; real-time updates arrive via the CloudKit push path
    // (CloudKitChangeInbox), so this only needs to be an occasional safety net.
    private let sharedSyncTimer = Timer.publish(every: 90, on: .main, in: .common).autoconnect()

    var body: some View {
        @Bindable var goodreadsInbox = goodreadsInbox
        @Bindable var coordinator = coordinator
        return Group {
            #if os(macOS)
            DesktopMainView(
                selectedTab: $coordinator.selectedTab,
                booksPath: $coordinator.booksPath,
                pollsPath: $coordinator.pollsPath,
                discussionsPath: $coordinator.discussionsPath,
                schedulePath: $coordinator.schedulePath
            )
            #else
            // Sidebar layout is iPad-only. iPhone Plus/Max report regular width in landscape,
            // and swapping the TabView out there discards open sheets and unsaved text.
            if UIDevice.current.userInterfaceIdiom == .pad, horizontalSizeClass == .regular {
                RegularWidthMainView(
                    selectedTab: $coordinator.selectedTab,
                    booksPath: $coordinator.booksPath,
                    discussionsPath: $coordinator.discussionsPath,
                    schedulePath: $coordinator.schedulePath
                )
            } else {
            TabView(selection: $coordinator.selectedTab) {
                NavigationStack {
                    LibraryTabView()
                }
                .tabItem {
                    Label(MainTab.library.tabTitle(for: dynamicTypeSize), systemImage: "books.vertical.fill")
                }
                .tag(MainTab.library)

                NavigationStack(path: $coordinator.booksPath) {
                    BooksTabView(path: $coordinator.booksPath)
                }
                .tabItem {
                    Label(MainTab.books.tabTitle(for: dynamicTypeSize), systemImage: "person.2.fill")
                }
                .tag(MainTab.books)

                NavigationStack(path: $coordinator.discussionsPath) {
                    DiscussionsTabView()
                }
                .tabItem {
                    Label(MainTab.discussions.tabTitle(for: dynamicTypeSize), systemImage: "text.bubble.fill")
                }
                .tag(MainTab.discussions)

                NavigationStack(path: $coordinator.schedulePath) {
                    ScheduleTabView()
                }
                .tabItem {
                    Label(MainTab.schedule.tabTitle(for: dynamicTypeSize), systemImage: "calendar")
                }
                .tag(MainTab.schedule)

                NavigationStack {
                    SettingsView()
                }
                .tabItem {
                    Label(MainTab.settings.tabTitle(for: dynamicTypeSize), systemImage: "gearshape.fill")
                }
                .tag(MainTab.settings)
            }
            }
            #endif
        }
        .environment(unsentDrafts)
        .task {
            activeClubStore.reconcileWithVisibleClubs(visibleClubs)
            await refreshSharedClubs()
            goodreadsInbox.refresh()
            goodreadsInbox.prefetchAll()
            #if os(iOS)
            goodreadsInbox.presentNextIfNeeded()
            #endif
            guard let route = AppLaunchOptions.screenshotRoute else { return }
            try? await Task.sleep(for: .milliseconds(350))
            navigateToScreenshotRoute(route)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await refreshSharedClubs() }
            goodreadsInbox.refresh()
            goodreadsInbox.prefetchAll()
            #if os(iOS)
            goodreadsInbox.presentNextIfNeeded()
            #endif
        }
        // Follow the club the tabs actually show: the stored selection can go
        // stale when a club vanishes while a pushed screen covers its tab.
        .onChange(of: activeClubStore.resolveActiveClub(from: visibleClubs)?.cloudZoneName, initial: true) { _, zoneName in
            coordinator.activeClubDidChange(to: zoneName)
        }
        .onReceive(sharedSyncTimer) { _ in
            guard scenePhase == .active else { return }
            Task { await refreshSharedClubs() }
        }
        .onOpenURL { url in
            handleIncomingURL(url)
        }
        #if os(macOS)
        .bookLoomTrailingSidebar(
            item: $goodreadsInbox.presentedItem,
            width: 520,
            onDismiss: { goodreadsInbox.dismiss(saved: false) }
        ) { item in
            goodreadsImportView(for: item)
        }
        #else
        .modifier(
            GoodreadsImportPresentation(item: $goodreadsInbox.presentedItem) { item in
                goodreadsImportView(for: item)
            }
        )
        #endif
    }

    private func handleIncomingURL(_ url: URL) {
        guard url.scheme == BookLoomURL.scheme else { return }
        switch url.host() {
        case BookLoomURL.Host.screenshot:
            guard AppLaunchOptions.isSampleDataEnabled else { return }
            let rawRoute = url.pathComponents.filter { $0 != "/" }.first ?? ScreenshotRoute.books.rawValue
            navigateToScreenshotRoute(ScreenshotRoute(rawValueOrBooks: rawRoute))
        case BookLoomURL.Host.import:
            handleImportURL(url)
        default:
            break
        }
    }

    private func handleImportURL(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let raw = components.queryItems?.first(where: { $0.name == "url" })?.value,
              let goodreadsURL = URL(string: raw),
              let canonical = GoodreadsLinkExtractor.extract(from: goodreadsURL) else {
            return
        }
        SharedImportInbox.enqueue(canonical)
        #if os(macOS)
        coordinator.select(.library)
        goodreadsInbox.refresh()
        goodreadsInbox.prefetchAll()
        #else
        coordinator.select(.books)
        goodreadsInbox.refresh()
        goodreadsInbox.prefetchAll()
        goodreadsInbox.present(canonical)
        #endif
    }

    private var visibleClubs: [BookClub] {
        clubs.filter { !SchemaPrimeDataCleanup.isSchemaPrime($0) }
    }

    private func refreshSharedClubs() async {
        guard sharingStartupState.isReady, memberIdentity.isConfigured else { return }
        let targets = visibleClubs.filter(\.shareIsActive)
        guard !targets.isEmpty else { return }
        await SharedClubSync.refreshIfNeeded(
            targets,
            context: context,
            localMemberID: memberIdentity.memberID,
            localMemberName: memberIdentity.name
        )
    }

    private func goodreadsImportView(for item: SharedImportInbox.PendingImport) -> some View {
        GoodreadsImportSheet(
            pendingItem: item,
            clubs: visibleClubs,
            initiallyActiveClub: activeClubStore.resolveActiveClub(from: visibleClubs),
            onDismiss: handleGoodreadsImportCompletion
        )
    }

    private func handleGoodreadsImportCompletion(_ completion: GoodreadsImportCompletion) {
        goodreadsInbox.dismiss(saved: completion.didSave)
        if let primaryClub = completion.primaryClub {
            activeClubStore.setActiveClub(primaryClub)
            coordinator.select(.books)
        } else if completion.didSave {
            coordinator.select(.library)
        }
    }

    /// Resolves the club-derived navigation targets for `route` and hands them to
    /// the coordinator, which owns the actual tab/path mutations. Setting the
    /// active club (a side effect on `ActiveClubStore`) stays here in the view.
    private func navigateToScreenshotRoute(_ route: ScreenshotRoute) {
        let club = visibleClubs.first
        if let club {
            activeClubStore.setActiveClub(club)
        }
        coordinator.applyScreenshotRoute(
            route,
            clubZoneName: club?.cloudZoneName,
            presentFirstPendingImport: {
                if let firstPending = goodreadsInbox.pending.first {
                    goodreadsInbox.present(firstPending.url)
                }
            },
            pushCurrentRead: {
                if let current = club?.sections.current {
                    coordinator.pushBooks(current)
                }
            },
            pushFirstSelectionPoll: {
                if let poll = club?.recentSelectionPolls.first {
                    coordinator.pushBooks(poll)
                }
            },
            pushFirstMeeting: {
                if let meeting = club?.upcomingMeetings.first ?? club?.pastMeetings.first {
                    coordinator.pushSchedule(meeting)
                }
            }
        )
    }
}

#if os(iOS)
private struct GoodreadsImportPresentation<ImportContent: View>: ViewModifier {
    @Binding var item: SharedImportInbox.PendingImport?
    let importContent: (SharedImportInbox.PendingImport) -> ImportContent

    init(
        item: Binding<SharedImportInbox.PendingImport?>,
        @ViewBuilder importContent: @escaping (SharedImportInbox.PendingImport) -> ImportContent
    ) {
        _item = item
        self.importContent = importContent
    }

    func body(content: Content) -> some View {
        if AppLaunchOptions.screenshotRoute?.usesFullScreenImport == true {
            content.fullScreenCover(item: $item, content: importContent)
        } else {
            content.sheet(item: $item, content: importContent)
        }
    }
}
#endif

enum MainTab: Hashable {
    case library
    case books
    case polls
    case discussions
    case schedule
    case settings

    static var defaultSelection: MainTab {
        #if os(macOS)
        return .library
        #else
        return .books
        #endif
    }

    var title: String {
        switch self {
        case .library: return "Shelf"
        case .books: return "Club"
        case .polls: return "Polls"
        case .discussions: return "Discussions"
        case .schedule: return "Schedule"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .library: return "books.vertical.fill"
        case .books: return "person.2.fill"
        case .polls: return "list.number"
        case .discussions: return "text.bubble.fill"
        case .schedule: return "calendar"
        case .settings: return "gearshape.fill"
        }
    }

    func tabTitle(for dynamicTypeSize: DynamicTypeSize) -> String {
        guard dynamicTypeSize.prefersExpandedControlLayout else { return title }
        switch self {
        case .discussions: return "Chat"
        case .schedule: return "Events"
        default: return title
        }
    }
}

#if os(macOS)
private struct ShowClubWrapKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (BookClub) -> Void = { _ in }
}

extension EnvironmentValues {
    var showClubWrap: @MainActor @Sendable (BookClub) -> Void {
        get { self[ShowClubWrapKey.self] }
        set { self[ShowClubWrapKey.self] = newValue }
    }
}

private struct DesktopMainView: View {
    @State private var wrapClub: BookClub?
    @Binding var selectedTab: MainTab
    @Binding var booksPath: NavigationPath
    @Binding var pollsPath: NavigationPath
    @Binding var discussionsPath: NavigationPath
    @Binding var schedulePath: NavigationPath

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedTab) {
                Section("Shelf") {
                    DesktopSidebarRow(tab: .library)
                        .tag(MainTab.library)
                }

                Section("Book Club") {
                    DesktopSidebarRow(tab: .books)
                        .tag(MainTab.books)
                    DesktopSidebarRow(tab: .polls)
                        .tag(MainTab.polls)
                    DesktopSidebarRow(tab: .discussions)
                        .tag(MainTab.discussions)
                    DesktopSidebarRow(tab: .schedule)
                        .tag(MainTab.schedule)
                }

                Section {
                    DesktopSidebarRow(tab: .settings)
                        .tag(MainTab.settings)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("BookLoom")
            .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 280)
        } detail: {
            switch selectedTab {
            case .library:
                NavigationStack {
                    DesktopLibraryView()
                }
            case .books:
                NavigationStack(path: $booksPath) {
                    BooksTabView(path: $booksPath)
                }
            case .polls:
                NavigationStack(path: $pollsPath) {
                    PollsTabView()
                }
            case .discussions:
                NavigationStack(path: $discussionsPath) {
                    DiscussionsTabView()
                }
            case .schedule:
                NavigationStack(path: $schedulePath) {
                    ScheduleTabView()
                }
            case .settings:
                NavigationStack {
                    SettingsView()
                }
            }
        }
        .environment(\.showClubWrap, { wrapClub = $0 })
        .disabled(wrapClub != nil)
        .accessibilityHidden(wrapClub != nil)
        .overlay {
            if let club = wrapClub {
                BookLoomWrapView(club: club) { wrapClub = nil }
                    .id(club.cloudZoneName)
            }
        }
    }
}

private struct DesktopSidebarRow: View {
    let tab: MainTab

    var body: some View {
        Label(tab.title, systemImage: tab.systemImage)
    }
}
#endif
