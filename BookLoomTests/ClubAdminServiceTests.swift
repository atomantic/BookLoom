import Foundation
import SwiftData
import XCTest
@testable import BookLoom

/// Tests for `ClubAdminService`, the `@MainActor` orchestrator extracted from
/// `ClubManagementView` (delete/leave, remove member, toggle admin, rename,
/// creator backfill).
///
/// Destructive workflows inject their CloudKit side-effects so tests can prove
/// that remote failure leaves the complete local club available for retry.
@MainActor
final class ClubAdminServiceTests: XCTestCase {
    private static let activeClubDefaultsKey = "net.shadowpuppet.BookLoom.activeClubZoneName"
    private var savedActiveClub: Any?

    override func setUp() async throws {
        try await super.setUp()
        let defaults = UserDefaults.standard
        savedActiveClub = defaults.object(forKey: Self.activeClubDefaultsKey)
        defaults.removeObject(forKey: Self.activeClubDefaultsKey)
    }

    override func tearDown() async throws {
        let defaults = UserDefaults.standard
        if let savedActiveClub {
            defaults.set(savedActiveClub, forKey: Self.activeClubDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.activeClubDefaultsKey)
        }
        try await super.tearDown()
    }

    private enum TestFailure: Error {
        case cloudKit
        case localSave
    }

    // MARK: - rename

    func test_rename_appliesTrimmedNameAndStampsTimestamp() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        context.insert(club)
        try context.save()

        let applied = try ClubAdminService.rename(
            club,
            to: "  Sunday Mornings  ",
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertTrue(applied, "A real rename returns true")
        XCTAssertEqual(club.name, "Sunday Mornings", "Name is trimmed before applying")
        XCTAssertGreaterThan(club.nameUpdatedAt, .distantPast, "Rename stamps the tie-break clock")
    }

    func test_rename_isNoOpWhenNameUnchanged() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.name = "Sunday Pages"
        context.insert(club)
        try context.save()
        let originalStamp = club.nameUpdatedAt

        let applied = try ClubAdminService.rename(
            club,
            to: "Sunday Pages",
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertFalse(applied, "Renaming to the same name is a no-op")
        XCTAssertEqual(club.nameUpdatedAt, originalStamp, "A no-op rename must not bump the timestamp")
    }

    func test_rename_isNoOpForBlankName() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.name = "Sunday Pages"
        context.insert(club)
        try context.save()

        let applied = try ClubAdminService.rename(
            club,
            to: "   ",
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertFalse(applied, "A whitespace-only name trims to nil and is rejected")
        XCTAssertEqual(club.name, "Sunday Pages")
    }

    func test_rename_rejectedWhenCallerIsNotAdmin() throws {
        let context = try makeContext()
        // Creator is someone else; the local member is a non-owner participant with no admin rights.
        let club = makeOwnedActiveClub(creator: "member-alex")
        club.ownerUserRecordName = "cloud-alex"
        club.name = "Sunday Pages"
        context.insert(club)
        try context.save()

        let applied = try ClubAdminService.rename(
            club,
            to: "Hostile Takeover",
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertFalse(applied, "A non-admin participant cannot rename the club")
        XCTAssertEqual(club.name, "Sunday Pages")
    }

    func test_rename_allowedForOwnerSecondDeviceOnUnsharedAndSharedClub() throws {
        let context = try makeContext()
        let unsharedClub = makeOwnedActiveClub(creator: "member-eve-phone")
        unsharedClub.name = "Original Local"
        context.insert(unsharedClub)

        let sharedClub = makeOwnedActiveClub(creator: "member-eve-phone")
        sharedClub.name = "Original Shared"
        sharedClub.memberIdentityBindings = [
            "member-eve-phone": "cloud-eve",
            "member-eve-mac": "cloud-eve"
        ]
        context.insert(sharedClub)
        try context.save()

        XCTAssertTrue(sharedClub.isCreator(memberID: "member-eve-mac"))
        XCTAssertTrue(sharedClub.isAdmin(memberID: "member-eve-mac"))

        XCTAssertTrue(try ClubAdminService.rename(
            unsharedClub,
            to: "Renamed Local",
            context: context,
            localMemberID: "member-eve-mac",
            localMemberName: "Eve"
        ))
        XCTAssertEqual(unsharedClub.name, "Renamed Local")

        XCTAssertTrue(try ClubAdminService.rename(
            sharedClub,
            to: "Renamed Shared",
            context: context,
            localMemberID: "member-eve-mac",
            localMemberName: "Eve"
        ))
        XCTAssertEqual(sharedClub.name, "Renamed Shared")
    }

    func test_rename_allowedForAdminParticipantSecondBoundDevice() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-owner")
        club.ownerUserRecordName = "cloud-owner"
        club.name = "Sunday Pages"
        club.setAdmin(true, memberID: "member-sam-phone")
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam",
            "member-bob": "cloud-bob"
        ]
        context.insert(club)
        try context.save()

        XCTAssertTrue(club.isAdmin(memberID: "member-sam-mac"))
        XCTAssertFalse(club.isAdmin(memberID: "member-bob"))

        let adminApplied = try ClubAdminService.rename(
            club,
            to: "Sunday Mornings",
            context: context,
            localMemberID: "member-sam-mac",
            localMemberName: "Sam"
        )
        XCTAssertTrue(adminApplied)
        XCTAssertEqual(club.name, "Sunday Mornings")

        let nonAdminApplied = try ClubAdminService.rename(
            club,
            to: "Bob's Club",
            context: context,
            localMemberID: "member-bob",
            localMemberName: "Bob"
        )
        XCTAssertFalse(nonAdminApplied)
        XCTAssertEqual(club.name, "Sunday Mornings")

        // A removed participant's sibling device loses admin rights even if a
        // stale admin grant remains on one of its device IDs.
        club.removedMemberIDs = ["member-sam-phone"]
        XCTAssertFalse(club.isAdmin(memberID: "member-sam-mac"))
        XCTAssertFalse(try ClubAdminService.rename(
            club,
            to: "Removed Admin Rename",
            context: context,
            localMemberID: "member-sam-mac",
            localMemberName: "Sam"
        ))
        XCTAssertEqual(club.name, "Sunday Mornings")
    }

    // MARK: - setAdmin

    func test_setAdmin_grantsAndRevokesAdminMembership() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        context.insert(club)
        try context.save()

        try ClubAdminService.setAdmin(
            true,
            memberID: "member-sam",
            in: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )
        XCTAssertTrue(club.isAdmin(memberID: "member-sam"), "Granting admin adds the member to the admin set")

        try ClubAdminService.setAdmin(
            false,
            memberID: "member-sam",
            in: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )
        XCTAssertFalse(club.isAdmin(memberID: "member-sam"), "Revoking admin removes the member from the admin set")
    }

    func test_setAdmin_cannotDemoteCreator() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        context.insert(club)
        try context.save()

        try ClubAdminService.setAdmin(
            false,
            memberID: "member-eve",
            in: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertTrue(club.isAdmin(memberID: "member-eve"), "The creator always counts as admin and can't be demoted")
    }

    func test_setAdmin_avoidsDuplicateAccountGrantsAndRevokesAllRelatedGrants() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.memberIdentityBindings = [
            "member-eve": "cloud-eve",
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]
        context.insert(club)
        try context.save()

        club.setAdmin(true, memberID: "member-sam-phone")
        club.setAdmin(true, memberID: "member-sam-mac")
        XCTAssertEqual(club.adminMemberIDs, ["member-sam-phone"], "Granting a sibling device should not duplicate the account grant")
        XCTAssertTrue(club.isAdmin(memberID: "member-sam-phone"))
        XCTAssertTrue(club.isAdmin(memberID: "member-sam-mac"))

        // Even if legacy metadata stored both device IDs, revoking either clears all.
        club.adminMemberIDs = ["member-sam-phone", "member-sam-mac"]
        club.setAdmin(false, memberID: "member-sam-mac")
        XCTAssertTrue(club.adminMemberIDs.isEmpty)
        XCTAssertFalse(club.isAdmin(memberID: "member-sam-phone"))
        XCTAssertFalse(club.isAdmin(memberID: "member-sam-mac"))
    }

    func test_setAdmin_participantCannotChangeOwnerPublishedAdminList() throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-owner")
        club.ownerUserRecordName = "cloud-owner"
        context.insert(club)
        try context.save()

        try ClubAdminService.setAdmin(
            true,
            memberID: "member-attacker",
            in: club,
            context: context,
            localMemberID: "member-attacker",
            localMemberName: "Attacker"
        )

        XCTAssertFalse(club.isAdmin(memberID: "member-attacker"))
    }

    // MARK: - monotonic metadata clock

    func test_setAdminFalse_isNotRolledBackByOtherOwnerDeviceWithFutureClock() throws {
        let context = try makeContext()
        let (club, otherDevice) = try makeClubSyncedWithFutureOwnerDevice(context: context)

        try ClubAdminService.setAdmin(
            false,
            memberID: "member-sam",
            in: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )
        try mergeOwnerDevices(club, otherDevice: otherDevice, context: context)

        XCTAssertFalse(club.isAdmin(memberID: "member-sam"))
    }

    func test_removeMember_isNotRolledBackByOtherOwnerDeviceWithFutureClock() async throws {
        let context = try makeContext()
        let (club, otherDevice) = try makeClubSyncedWithFutureOwnerDevice(context: context)

        try await ClubAdminService.removeMember(
            "member-sam",
            from: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )
        try mergeOwnerDevices(club, otherDevice: otherDevice, context: context)

        XCTAssertTrue(club.removedMemberIDs.contains("member-sam"))
        XCTAssertFalse(club.isAdmin(memberID: "member-sam"))
    }

    /// A club with admin Sam whose metadata clock already matches a snapshot
    /// from a second owner device running ahead of this one.
    private func makeClubSyncedWithFutureOwnerDevice(
        context: ModelContext
    ) throws -> (BookClub, MemberShareSnapshot) {
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.setAdmin(true, memberID: "member-sam")
        club.clubMetaUpdatedAt = Date.now.addingTimeInterval(86_400)
        context.insert(club)
        try context.save()
        let snapshot = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-eve-mac",
            authorName: "Eve",
            includeClubMeta: true
        )
        return (club, snapshot)
    }

    private func mergeOwnerDevices(
        _ club: BookClub,
        otherDevice: MemberShareSnapshot,
        context: ModelContext
    ) throws {
        let local = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-eve",
            authorName: "Eve",
            includeClubMeta: true
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [otherDevice, local],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )
    }

    // MARK: - removeMember

    func test_removeMember_marksMemberRemovedAndStripsAdmin() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.setAdmin(true, memberID: "member-sam")
        var roster = club.knownMemberRoster
        roster["member-sam"] = "Sam"
        club.knownMemberRoster = roster
        context.insert(club)
        try context.save()

        try await ClubAdminService.removeMember(
            "member-sam",
            from: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertTrue(club.removedMemberIDs.contains("member-sam"), "Removed member is added to the removal list")
        XCTAssertFalse(club.isAdmin(memberID: "member-sam"), "A removed member loses admin status")
        XCTAssertNil(club.knownMemberRoster["member-sam"], "A removed member is dropped from the roster")
    }

    func test_removeMember_refusesToRemoveCreator() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        context.insert(club)
        try context.save()

        try await ClubAdminService.removeMember(
            "member-eve",
            from: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertFalse(club.removedMemberIDs.contains("member-eve"), "The creator can never be removed")
    }

    func test_removeMember_ignoresEmptyMemberID() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        context.insert(club)
        try context.save()

        try await ClubAdminService.removeMember(
            "",
            from: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertTrue(club.removedMemberIDs.isEmpty, "An empty memberID is a no-op")
    }

    func test_removeMember_participantCannotChangeOwnerPublishedRemovalList() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-owner")
        club.ownerUserRecordName = "cloud-owner"
        context.insert(club)
        try context.save()

        try await ClubAdminService.removeMember(
            "member-victim",
            from: club,
            context: context,
            localMemberID: "member-attacker",
            localMemberName: "Attacker"
        )

        XCTAssertFalse(club.removedMemberIDs.contains("member-victim"))
    }

    func test_removeMember_remoteFailureLeavesEveryLocalIdentityUntouched() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.memberIdentityBindings = [
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]
        club.knownMemberRoster = [
            "member-sam-phone": "Sam",
            "member-sam-mac": "Sam"
        ]
        club.adminMemberIDs = ["member-sam-phone", "member-sam-mac"]
        context.insert(club)
        try context.save()
        let sideEffects = ClubAdminSideEffects(
            cleanupClub: { _, _ in },
            revokeMember: { _, memberIDs in
                XCTAssertEqual(memberIDs, ["member-sam-phone", "member-sam-mac"])
                throw TestFailure.cloudKit
            }
        )

        do {
            try await ClubAdminService.removeMember(
                "member-sam-phone",
                from: club,
                context: context,
                localMemberID: "member-eve",
                localMemberName: "Eve",
                sideEffects: sideEffects
            )
            XCTFail("A failed CKShare revocation must fail the removal")
        } catch TestFailure.cloudKit {
            // Expected.
        }

        XCTAssertTrue(club.removedMemberIDs.isEmpty)
        XCTAssertEqual(club.adminMemberIDs, ["member-sam-phone", "member-sam-mac"])
        XCTAssertEqual(Set(club.knownMemberRoster.keys), ["member-sam-phone", "member-sam-mac"])
        XCTAssertEqual(Set(club.memberIdentityBindings.keys), ["member-sam-phone", "member-sam-mac"])
    }

    func test_removeMember_revokesBeforeRemovingEveryDeviceIdentity() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.memberIdentityBindings = [
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]
        club.knownMemberRoster = [
            "member-sam-phone": "Sam",
            "member-sam-mac": "Sam"
        ]
        club.adminMemberIDs = ["member-sam-mac"]
        context.insert(club)
        try context.save()
        var revokedIDs: Set<String> = []
        let sideEffects = ClubAdminSideEffects(
            cleanupClub: { _, _ in },
            revokeMember: { _, memberIDs in
                XCTAssertTrue(club.removedMemberIDs.isEmpty, "Local tombstones must wait for remote revocation")
                revokedIDs = memberIDs
            }
        )

        try await ClubAdminService.removeMember(
            "member-sam-phone",
            from: club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            sideEffects: sideEffects
        )

        XCTAssertEqual(revokedIDs, ["member-sam-phone", "member-sam-mac"])
        XCTAssertEqual(club.removedMemberIDs, revokedIDs)
        XCTAssertTrue(club.adminMemberIDs.isEmpty)
        XCTAssertTrue(club.knownMemberRoster.isEmpty)
        XCTAssertEqual(
            club.memberIdentityBindings,
            [
                "member-sam-phone": "cloud-sam",
                "member-sam-mac": "cloud-sam"
            ],
            "Removal keeps authenticated identity tombstones for a safe future re-invitation"
        )
    }

    // MARK: - backfillCreatorIfNeeded

    func test_backfillCreator_setsCreatorWhenAbsentAndOwner() throws {
        let context = try makeContext()
        let club = BookClub(name: "Legacy Club") // isOwner == true (no ownerUserRecordName)
        XCTAssertTrue(club.creatorMemberID.isEmpty)
        context.insert(club)
        try context.save()

        ClubAdminService.backfillCreatorIfNeeded(club, context: context, localMemberID: "member-eve")

        XCTAssertEqual(club.creatorMemberID, "member-eve", "A legacy owned club backfills the local member as creator")
    }

    func test_backfillCreator_isNoOpWhenAlreadySet() throws {
        let context = try makeContext()
        let club = BookClub(name: "Already Set")
        club.creatorMemberID = "member-original"
        context.insert(club)
        try context.save()

        ClubAdminService.backfillCreatorIfNeeded(club, context: context, localMemberID: "member-eve")

        XCTAssertEqual(club.creatorMemberID, "member-original", "An existing creator must not be overwritten")
    }

    func test_backfillCreator_isNoOpWhenNotOwner() throws {
        let context = try makeContext()
        let club = BookClub(name: "Joined Club")
        club.ownerUserRecordName = "remote-owner" // makes isOwner false
        context.insert(club)
        try context.save()

        ClubAdminService.backfillCreatorIfNeeded(club, context: context, localMemberID: "member-eve")

        XCTAssertTrue(club.creatorMemberID.isEmpty, "A participant (non-owner) must not claim creator")
    }

    func test_backfillCreator_isNoOpForEmptyLocalMember() throws {
        let context = try makeContext()
        let club = BookClub(name: "Owned, no identity yet")
        context.insert(club)
        try context.save()

        ClubAdminService.backfillCreatorIfNeeded(club, context: context, localMemberID: "")

        XCTAssertTrue(club.creatorMemberID.isEmpty, "An empty local member ID can't be backfilled as creator")
    }

    // MARK: - deleteClub

    func test_deleteClub_removesRowAndClearsActiveClubWhenActive() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        context.insert(club)
        try context.save()

        let activeStore = ActiveClubStore()
        activeStore.setActiveClub(club)
        XCTAssertEqual(activeStore.activeClubZoneName, club.cloudZoneName)
        let meeting = ClubMeeting()
        meeting.meetingID = "meeting-1"
        context.insert(meeting)
        club.addMeeting(meeting)
        try context.save()
        let deletedZone = club.cloudZoneName
        var clearedZone: String?
        var cancelled: [String] = []
        var sideEffects = ClubAdminSideEffects.production
        sideEffects.removeClubReminders = { zone, markers in
            clearedZone = zone
            cancelled = markers
        }

        try await ClubAdminService.deleteClub(
            club,
            context: context,
            localMemberID: "member-eve",
            activeClubStore: activeStore,
            sideEffects: sideEffects
        )

        XCTAssertTrue(cancelled.contains("bookloom.meeting.meeting-1."), "Deleting cancels the meetings' reminders")
        XCTAssertEqual(clearedZone, deletedZone)

        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty, "Deleting removes the local row")
        XCTAssertNil(activeStore.activeClubZoneName, "Deleting the active club clears the active selection")
    }

    func test_deleteClub_leavesActiveSelectionWhenDeletingDifferentClub() async throws {
        let context = try makeContext()
        let active = makeOwnedActiveClub(creator: "member-eve")
        let other = makeOwnedActiveClub(creator: "member-eve")
        context.insert(active)
        context.insert(other)
        try context.save()

        let activeStore = ActiveClubStore()
        activeStore.setActiveClub(active)

        try await ClubAdminService.deleteClub(
            other,
            context: context,
            localMemberID: "member-eve",
            activeClubStore: activeStore
        )

        XCTAssertEqual(
            activeStore.activeClubZoneName,
            active.cloudZoneName,
            "Deleting a non-active club must leave the active selection untouched"
        )
    }

    func test_deleteClub_remoteFailureKeepsClubAndActiveSelection() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        context.insert(club)
        try context.save()
        let clubID = club.persistentModelID
        let activeStore = ActiveClubStore()
        activeStore.setActiveClub(club)
        let sideEffects = ClubAdminSideEffects(
            cleanupClub: { target, memberID in
                XCTAssertEqual(target.zoneName, club.cloudZoneName)
                XCTAssertEqual(memberID, "member-eve")
                throw TestFailure.cloudKit
            },
            revokeMember: { _, _ in }
        )

        do {
            try await ClubAdminService.deleteClub(
                club,
                context: context,
                localMemberID: "member-eve",
                activeClubStore: activeStore,
                sideEffects: sideEffects
            )
            XCTFail("A failed remote delete must not discard the local club")
        } catch TestFailure.cloudKit {
            // Expected.
        }

        XCTAssertEqual(try context.fetch(FetchDescriptor<BookClub>()).map(\.persistentModelID), [clubID])
        XCTAssertEqual(activeStore.activeClubZoneName, club.cloudZoneName)
    }

    func test_deleteClub_withTwoRowsForOneZoneKeepsTheOtherAndItsContent() async throws {
        for (ownerName, deletesFirst) in [(nil, true), (nil, false), ("owner-ada", true), ("owner-ada", false)] {
            let context = try makeContext()
            let rows = [makeOwnedActiveClub(creator: "member-eve"), makeOwnedActiveClub(creator: "member-eve")]
            for (index, row) in rows.enumerated() {
                row.cloudZoneName = "BookClub-duplicated"
                row.ownerUserRecordName = ownerName
                context.insert(row)
                let book = BookSubmission(title: "Book \(index)", author: "Author")
                let meeting = ClubMeeting()
                meeting.meetingID = "meeting-\(index)"
                let poll = SelectionPoll()
                context.insert(book)
                context.insert(meeting)
                context.insert(poll)
                row.addSubmission(book)
                row.addMeeting(meeting)
                row.addSelectionPoll(poll)
            }
            try context.save()
            let tapped = rows[deletesFirst ? 0 : 1]
            let keptID = rows[deletesFirst ? 1 : 0].persistentModelID
            let activeStore = ActiveClubStore()
            activeStore.setActiveClub(tapped)

            try await ClubAdminService.deleteClub(
                tapped, context: context, localMemberID: "member-eve", activeClubStore: activeStore,
                sideEffects: ClubAdminSideEffects(
                    cleanupClub: { _, _ in XCTFail("The zone is still in use") },
                    revokeMember: { _, _ in },
                    removeClubReminders: { _, _ in XCTFail("The kept club still needs its reminders") }
                )
            )

            XCTAssertFalse(context.hasChanges)
            let clubs = try context.fetch(FetchDescriptor<BookClub>())
            XCTAssertEqual(clubs.map(\.persistentModelID), [keptID])
            XCTAssertEqual(activeStore.resolveActiveClub(from: clubs)?.persistentModelID, keptID)
            XCTAssertEqual(activeStore.activeClubZoneName, "BookClub-duplicated")
            let books = try context.fetch(FetchDescriptor<BookSubmission>())
            let meetings = try context.fetch(FetchDescriptor<ClubMeeting>())
            let polls = try context.fetch(FetchDescriptor<SelectionPoll>())
            XCTAssertEqual(Set(books.map(\.title)), ["Book 0", "Book 1"])
            XCTAssertEqual(Set(meetings.map(\.meetingID)), ["meeting-0", "meeting-1"])
            XCTAssertEqual(polls.count, 2)
            XCTAssertTrue(books.allSatisfy { $0.bookClub?.persistentModelID == keptID })
            XCTAssertTrue(meetings.allSatisfy { $0.bookClub?.persistentModelID == keptID })
            XCTAssertTrue(polls.allSatisfy { $0.bookClub?.persistentModelID == keptID })
        }
    }

    func test_deleteClub_removingASharedCopyKeepsTheShareOnTheOtherRow() async throws {
        let context = try makeContext()
        let shared = makeOwnedActiveClub(creator: "member-eve")
        let stale = makeOwnedActiveClub(creator: "member-eve")
        stale.cloudZoneName = shared.cloudZoneName
        stale.shareIsActive = false
        context.insert(shared)
        context.insert(stale)
        try context.save()

        try await ClubAdminService.deleteClub(
            shared, context: context, localMemberID: "member-eve", activeClubStore: ActiveClubStore()
        )

        let kept = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        XCTAssertTrue(kept.shareIsActive, "A later delete must still reach CloudKit")
    }

    func test_deleteClub_failedSaveWithTwoRowsKeepsBoth() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        let copy = makeOwnedActiveClub(creator: "member-eve")
        copy.cloudZoneName = club.cloudZoneName
        context.insert(club)
        context.insert(copy)
        try context.save()

        do {
            try await ClubAdminService.deleteClub(
                club, context: context, localMemberID: "member-eve", activeClubStore: ActiveClubStore(),
                sideEffects: ClubAdminSideEffects(
                    cleanupClub: { _, _ in XCTFail("The zone is still in use") }, revokeMember: { _, _ in }
                ),
                save: { throw TestFailure.localSave }
            )
            XCTFail("Expected deletion to fail when the local save fails")
        } catch TestFailure.localSave {
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookClub>()), 2)
        }
    }

    func test_deleteClub_cleansUpWhenTheOtherRowBelongsToAnotherOwnerOrHasNoZone() async throws {
        for zone in ["BookClub-same-name", ""] {
            let context = try makeContext()
            let club = makeOwnedActiveClub(creator: "member-eve")
            let other = makeOwnedActiveClub(creator: "member-eve")
            club.cloudZoneName = zone
            other.cloudZoneName = zone
            if !zone.isEmpty { other.ownerUserRecordName = "owner-ada" }
            context.insert(club)
            context.insert(other)
            try context.save()
            let otherID = other.persistentModelID
            var cleanups = 0

            try await ClubAdminService.deleteClub(
                club, context: context, localMemberID: "member-eve", activeClubStore: ActiveClubStore(),
                sideEffects: ClubAdminSideEffects(
                    cleanupClub: { _, _ in cleanups += 1 }, revokeMember: { _, _ in },
                    removeClubReminders: { _, _ in }
                )
            )

            XCTAssertEqual(cleanups, 1)
            XCTAssertEqual(try context.fetch(FetchDescriptor<BookClub>()).map(\.persistentModelID), [otherID])
        }
    }

    func testFailedAdminSavesRestoreClubMetadata() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        club.adminMemberIDs = ["current-admin"]
        context.insert(club)
        try context.save()
        let initialMetaVersion = club.clubMetaUpdatedAt
        let initialNameVersion = club.nameUpdatedAt
        var failedSaves = 0
        func failSave() throws {
            failedSaves += 1
            XCTAssertTrue(context.hasChanges)
            throw TestFailure.localSave
        }

        XCTAssertThrowsError(try ClubAdminService.setAdmin(
            true, memberID: "new-admin", in: club, context: context,
            localMemberID: "member-eve", localMemberName: "Eve", save: failSave
        ))
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(club.adminMemberIDs, ["current-admin"])
        XCTAssertEqual(club.clubMetaUpdatedAt, initialMetaVersion)

        XCTAssertThrowsError(try ClubAdminService.rename(
            club, to: "Never saved", context: context,
            localMemberID: "member-eve", localMemberName: "Eve", save: failSave
        ))
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(club.name, "Sunday Pages")
        XCTAssertEqual(club.nameUpdatedAt, initialNameVersion)
        XCTAssertEqual(club.clubMetaUpdatedAt, initialMetaVersion)

        let sideEffects = ClubAdminSideEffects(
            cleanupClub: { _, _ in }, revokeMember: { club, _ in club.shareParticipantCount = 1 }
        )
        do {
            try await ClubAdminService.removeMember(
                "current-admin", from: club, context: context, localMemberID: "member-eve",
                localMemberName: "Eve", sideEffects: sideEffects, save: failSave
            )
            XCTFail("Expected removal to fail when the local save fails")
        } catch TestFailure.localSave {
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(club.adminMemberIDs, ["current-admin"])
            XCTAssertTrue(club.removedMemberIDs.isEmpty)
            XCTAssertEqual(club.shareParticipantCount, 2)
            XCTAssertEqual(club.clubMetaUpdatedAt, initialMetaVersion)
        }

        club.creatorMemberID = ""
        try context.save()
        ClubAdminService.backfillCreatorIfNeeded(club, context: context, localMemberID: "member-eve", save: failSave)
        XCTAssertEqual(failedSaves, 4)
        XCTAssertFalse(context.hasChanges)
        XCTAssertTrue(club.creatorMemberID.isEmpty)
        XCTAssertEqual(club.clubMetaUpdatedAt, initialMetaVersion)
    }

    func testFailedDeleteSaveRestoresClubAndKeepsActiveSelection() async throws {
        let context = try makeContext()
        let club = makeOwnedActiveClub(creator: "member-eve")
        let meeting = ClubMeeting()
        context.insert(club)
        context.insert(meeting)
        club.addMeeting(meeting)
        try context.save()
        let clubID = club.persistentModelID
        let meetingID = meeting.persistentModelID
        let zone = club.cloudZoneName
        let activeStore = ActiveClubStore()
        activeStore.setActiveClub(club)
        let sideEffects = ClubAdminSideEffects(
            cleanupClub: { _, _ in }, revokeMember: { _, _ in },
            removeClubReminders: { _, _ in XCTFail("Reminders must survive a failed delete") }
        )

        do {
            try await ClubAdminService.deleteClub(
                club, context: context, localMemberID: "member-eve", activeClubStore: activeStore,
                sideEffects: sideEffects, save: {
                    XCTAssertTrue(context.deletedModelsArray.contains { $0.persistentModelID == clubID })
                    throw TestFailure.localSave
                }
            )
            XCTFail("Expected deletion to fail when the local save fails")
        } catch TestFailure.localSave {
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(activeStore.activeClubZoneName, zone)
            try context.save()
            XCTAssertEqual(try context.fetch(FetchDescriptor<BookClub>()).map(\.persistentModelID), [clubID])
            XCTAssertEqual(try context.fetch(FetchDescriptor<ClubMeeting>()).map(\.persistentModelID), [meetingID])
        }
    }

    func testAdminOperationsSkipLocalSavesIfCloudKitCompletionFindsDeletedClub() async throws {
        for isDeletingClub in [false, true] {
            let context = try makeContext()
            let club = makeOwnedActiveClub(creator: "member-eve")
            context.insert(club)
            try context.save()
            let activeStore = ActiveClubStore()
            activeStore.setActiveClub(club)
            let sideEffects = ClubAdminSideEffects(
                cleanupClub: { _, _ in
                    context.delete(club)
                    try context.save()
                },
                revokeMember: { club, _ in
                    context.delete(club)
                    try context.save()
                }
            )
            func unexpectedSave() throws { XCTFail("A detached club reached the local save") }

            if isDeletingClub {
                try await ClubAdminService.deleteClub(
                    club, context: context, localMemberID: "member-eve", activeClubStore: activeStore,
                    sideEffects: sideEffects, save: unexpectedSave
                )
                XCTAssertNil(activeStore.activeClubZoneName)
            } else {
                try await ClubAdminService.removeMember(
                    "member-other", from: club, context: context, localMemberID: "member-eve",
                    localMemberName: "Eve", sideEffects: sideEffects, save: unexpectedSave
                )
            }
            XCTAssertFalse(context.hasChanges)
            XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
        }
    }

    // MARK: - Helpers

    /// A club this device owns (no `ownerUserRecordName`) with `creatorMemberID`
    /// set, so admin/rename rights resolve for the creator.
    private func makeOwnedActiveClub(creator: String, name: String = "Sunday Pages") -> BookClub {
        let club = BookClub(name: name)
        club.creatorMemberID = creator
        club.shareIsActive = true
        club.shareParticipantCount = 2
        return club
    }

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: BookClub.self,
            BookSubmission.self,
            Rating.self,
            BookNote.self,
            ClubMeeting.self,
            MeetingRSVP.self,
            SelectionPoll.self,
            BookVote.self,
            DiscussionPrompt.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }
}
