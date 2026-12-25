#if os(macOS)
import SwiftData
import SwiftUI
import XCTest
@testable import BookLoom

/// Hosts a real `ClubScopedScaffold` to check what SwiftUI keeps across a club
/// switch (#120).
@MainActor
final class ClubScopedScaffoldTests: XCTestCase {
    private static let defaultsKey = "net.shadowpuppet.BookLoom.activeClubZoneName"

    private final class Log {
        var entries: [(club: String, draft: String)] = []
    }

    /// Stands in for a tab's content: records the draft it holds on arriving at
    /// a club, then "types" one.
    private struct DraftProbe: View {
        let club: BookClub
        let log: Log
        @State private var draft = ""

        var body: some View {
            Text(draft)
                .onChange(of: club.cloudZoneName, initial: true) { _, zoneName in
                    log.entries.append((zoneName, draft))
                    draft = "typed in \(zoneName)"
                }
        }
    }

    func test_switchingClubsDiscardsContentStateAndShowsTheNewClub() async throws {
        let previousZone = UserDefaults.standard.string(forKey: Self.defaultsKey)
        defer { UserDefaults.standard.set(previousZone, forKey: Self.defaultsKey) }

        let container = try ModelContainer(
            for: BookLoomApp.appSchema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let first = BookClub(name: "A")
        let second = BookClub(name: "B")
        container.mainContext.insert(first)
        container.mainContext.insert(second)
        try container.mainContext.save()

        let store = ActiveClubStore()
        store.setActiveClub(first)
        let log = Log()
        let host = NSHostingView(
            rootView: ClubScopedScaffold(title: "Club") { DraftProbe(club: $0, log: log) }
                .modelContainer(container)
                .environment(store)
                .environment(MemberIdentity())
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        try await waitForEntries(1, in: log, host: host)
        store.setActiveClub(second)
        try await waitForEntries(2, in: log, host: host)

        XCTAssertEqual(log.entries.map(\.club), [first.cloudZoneName, second.cloudZoneName])
        XCTAssertEqual(log.entries.last?.draft, "", "Club A's draft must not reach club B")
    }

    private func waitForEntries(_ count: Int, in log: Log, host: NSView) async throws {
        for _ in 0..<200 where log.entries.count < count {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(log.entries.count, count)
    }
}
#endif
