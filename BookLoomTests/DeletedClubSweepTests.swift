import XCTest
import UserNotifications
@testable import BookLoom

@MainActor
final class DeletedClubSweepTests: XCTestCase {
    private let suiteName = "DeletedClubSweepTests"
    private let kept = "BookClub-kept"
    private let gone = "BookClub-gone"
    private var defaults: UserDefaults!
    private var removedPending: [String] = []
    private var removedDelivered: [String] = []

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        removedPending = []
        removedDelivered = []
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func identifier(_ zone: String) -> String {
        "\(MeetingReminderScheduler.identifierPrefix)\(Data(zone.utf8).base64EncodedString()).bWVldGluZw==.60.0"
    }

    private var otherIdentifiers: [String] {
        ["bookloom.meeting.legacy.60.0", "\(MeetingReminderScheduler.identifierPrefix)!.x.60.0", "unrelated"]
    }

    private var notifications: MeetingReminderNotifications {
        let all = [identifier(kept), identifier(gone)] + otherIdentifiers
        return MeetingReminderNotifications(
            pendingIdentifiers: { all },
            removePending: { self.removedPending += $0 },
            deliveredIdentifiers: { all },
            removeDelivered: { self.removedDelivered += $0 },
            canSchedule: { false },
            requestPermission: { false },
            add: { _ in }
        )
    }

    private func storeState() {
        for zone in [kept, gone] {
            for prefix in ZoneOverrideStores.allPrefixes {
                defaults.set(Data("[]".utf8), forKey: prefix + zone)
            }
        }
        defaults.set([kept: ["a"], gone: ["b"]], forKey: MeetingReminderScheduler.remotelyCompletedKey)
    }

    private func overrideCount(_ zone: String) -> Int {
        ZoneOverrideStores.allPrefixes.filter { defaults.data(forKey: $0 + zone) != nil }.count
    }

    private func completionZones() -> Set<String> {
        Set((defaults.dictionary(forKey: MeetingReminderScheduler.remotelyCompletedKey) ?? [:]).keys)
    }

    private func sweep(
        presentation: ModelBootstrap.Presentation = .library,
        sampleDataEnabled: Bool = false,
        fetchClubZones: (() throws -> Set<String>)? = nil
    ) async -> Bool {
        let task = SharedClubSync.sweepDeletedClubState(
            presentation: presentation,
            sampleDataEnabled: sampleDataEnabled,
            fetchClubZones: fetchClubZones ?? { [self.kept] },
            defaults: defaults,
            notifications: notifications
        )
        await task?.value
        return task != nil
    }

    func test_sweepRemovesOnlyStateOfZonesWithoutALocalClub() async {
        storeState()

        let ran = await sweep()

        XCTAssertTrue(ran)
        XCTAssertEqual(overrideCount(gone), 0)
        XCTAssertEqual(overrideCount(kept), ZoneOverrideStores.allPrefixes.count)
        XCTAssertEqual(removedPending, [identifier(gone)])
        XCTAssertEqual(removedDelivered, [identifier(gone)])
        XCTAssertEqual(completionZones(), [kept])
    }

    func test_sweepKeepsOverridesOfZonesAwaitingPublish() async {
        storeState()
        PendingPublishStore.insert(gone, defaults: defaults)

        _ = await sweep()

        XCTAssertEqual(overrideCount(gone), ZoneOverrideStores.allPrefixes.count)
        XCTAssertTrue(PendingPublishStore.contains(gone, defaults: defaults))
        XCTAssertEqual(removedPending, [identifier(gone)])
    }

    func test_sweepRemovesNothingWhenLocalClubsAreUnknown() async {
        storeState()
        struct FetchFailure: Error {}

        let failedFetch = await sweep(fetchClubZones: { throw FetchFailure() })
        let sampleData = await sweep(sampleDataEnabled: true)
        let recovery = await sweep(presentation: .recovery)

        XCTAssertEqual([failedFetch, sampleData, recovery], [false, false, false])
        XCTAssertEqual(overrideCount(gone), ZoneOverrideStores.allPrefixes.count)
        XCTAssertEqual(removedPending, [])
        XCTAssertEqual(removedDelivered, [])
        XCTAssertEqual(completionZones(), [kept, gone])
    }
}
