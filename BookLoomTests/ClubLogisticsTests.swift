import SwiftData
import XCTest
@testable import BookLoom

final class ClubLogisticsTests: XCTestCase {
    func test_meetingReminderPlanner_filtersPastReminderDatesAndSortsAscending() {
        let now = Date(timeIntervalSince1970: 1_000)
        let meetingDate = Date(timeIntervalSince1970: 4_600)

        let reminders = MeetingReminderPlanner.reminderDates(
            scheduledAt: meetingDate,
            offsetsMinutes: [1440, 15, 60, 0],
            now: now
        )

        // Hardcoded expected output (not re-derived via the production `> now`
        // filter): offset 1440min lands at t=-81800 (dropped, in the past),
        // offset 60min lands at t=1000 == now (dropped, must be strictly after
        // now), offset 15min lands at t=3700, and offset 0 lands at the meeting
        // time t=4600. An off-by-one regression (`>=` instead of `>`) would
        // wrongly include the t=1000 reminder and fail this assertion.
        XCTAssertEqual(reminders, [
            Date(timeIntervalSince1970: 3_700),
            Date(timeIntervalSince1970: 4_600)
        ])
    }

    func test_meetingReminderOffsetsKeepOnlySupportedUniqueValues() {
        let raw = "0, 60,15,15,30,unknown,1440,0"
        XCTAssertEqual(ClubMeeting.decodeReminderOffsets(raw), [1440, 60, 15, 0])
        XCTAssertEqual(ClubMeeting.sanitizedReminderOffsetsRaw(raw), "1440,60,15,0")
        XCTAssertEqual(ClubMeeting.sanitizedReminderOffsetsRaw("30,unknown"), "")

        let meeting = ClubMeeting(reminderOffsets: [15, 30, 0, 15])
        XCTAssertEqual(meeting.reminderOffsetsRaw, "15,0")
        meeting.reminderOffsetsRaw = raw
        XCTAssertEqual(meeting.reminderOffsets, [1440, 60, 15, 0])
        meeting.reminderOffsets = []
        XCTAssertEqual(meeting.reminderOffsetsRaw, "")
    }

    func test_selectionPollReplacesBallotForSameMember() {
        let first = BookSubmission(title: "A")
        let second = BookSubmission(title: "B")
        let poll = SelectionPoll(title: "Vote", candidates: [first, second])

        poll.replaceVote(memberID: "member-1", memberName: "Alex", rankedSubmissionIDs: [first.selectionID])
        poll.replaceVote(memberID: "member-1", memberName: "Alex", rankedSubmissionIDs: [second.selectionID, first.selectionID])

        XCTAssertEqual(poll.votes?.count, 1)
        XCTAssertEqual(poll.votes?.first?.rankedSubmissionIDs, [second.selectionID, first.selectionID])
    }

    func test_syncedPollPreservesFirstOccurrenceOfEveryCandidate() {
        let poll = SelectionPoll()
        poll.candidateIDsRaw = "b,a, b ,c,,d,c"
        XCTAssertEqual(poll.candidateIDs, ["b", "a", "c", "d"])
    }

    @MainActor
    func test_selectionPollCandidateIndexSkipsEmptyIDsAndKeepsFirstDuplicate() {
        let first = BookSubmission(title: "First")
        first.selectionID = "shared"
        let duplicate = BookSubmission(title: "Duplicate")
        duplicate.selectionID = "shared"
        let emptyFirst = BookSubmission(title: "Empty first")
        emptyFirst.selectionID = ""
        let emptySecond = BookSubmission(title: "Empty second")
        emptySecond.selectionID = ""

        let candidatesByID = SelectionPollDetailView.indexCandidates([
            first, emptyFirst, duplicate, emptySecond
        ])

        XCTAssertEqual(Array(candidatesByID.keys), ["shared"])
        XCTAssertTrue(candidatesByID["shared"] === first)
    }

    @MainActor
    func test_selectionPollPromotionRequiresAvailableLeader() {
        let winner = BookSubmission(title: "Winner")
        let other = BookSubmission(title: "Other")
        let club = BookClub(name: "Tuesday")
        let poll = SelectionPoll(title: "Vote", candidates: [winner, other])
        club.addSelectionPoll(poll)
        let vote = BookVote(rankedSubmissionIDs: [winner.selectionID])
        let tally = SelectionPollScorer.tally(votes: [vote], candidateIDs: poll.candidateIDs)

        XCTAssertFalse(SelectionPollDetailView.canPromote(poll, tally: tally, candidatesByID: [:]))
        XCTAssertTrue(SelectionPollDetailView.canPromote(
            poll,
            tally: tally,
            candidatesByID: SelectionPollDetailView.indexCandidates([winner, other])
        ))
    }

    func test_duplicateCandidatesDoNotCrashScoringOrMultiplyVotes() {
        let vote = BookVote(rankedSubmissionIDs: ["b", "b", "c"])
        let tally = SelectionPollScorer.tally(votes: [vote], candidateIDs: ["d", "b", "a", "b", "c", "d"])
        XCTAssertEqual(tally.results.map(\.id), ["b", "c", "d", "a"])
        XCTAssertEqual(tally.results.map(\.score), [3, 2, 0, 0])
        XCTAssertEqual(tally.results.map(\.rankedVotes), [1, 1, 0, 0])
        XCTAssertFalse(tally.hasTie)
    }

    func test_selectionPollScoringDetectsTie() {
        let first = BookSubmission(title: "A")
        let second = BookSubmission(title: "B")
        let poll = SelectionPoll(title: "Vote", candidates: [first, second])

        poll.replaceVote(memberID: "member-1", memberName: "Alex", rankedSubmissionIDs: [first.selectionID])
        poll.replaceVote(memberID: "member-2", memberName: "Sam", rankedSubmissionIDs: [second.selectionID])

        let tally = SelectionPollScorer.tally(votes: poll.votes ?? [], candidateIDs: poll.candidateIDs)

        XCTAssertTrue(tally.hasTie)
        XCTAssertEqual(Set(tally.winningResults.map(\.id)), Set([first.selectionID, second.selectionID]))
    }

    func test_memberCollectorCollapsesDeviceIDsBoundToSameCloudUser() throws {
        let club = BookClub(name: "Tuesday")
        club.creatorMemberID = "member-sam-phone"
        club.memberIdentityBindings = [
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]
        club.knownMemberRoster = [
            "member-sam-phone": "Sam",
            "member-sam-mac": "Sam"
        ]

        let member = try XCTUnwrap(ClubMemberCollector.collect(from: club).first)

        XCTAssertEqual(ClubMemberCollector.collect(from: club).count, 1)
        XCTAssertEqual(member.id, "member-sam-phone", "The creator identity remains the representative row")
        XCTAssertEqual(member.memberIDs, ["member-sam-phone", "member-sam-mac"])
        XCTAssertEqual(member.name, "Sam")
        XCTAssertFalse(member.isNameOnly)
    }

    func test_memberCollectorHidesEveryDeviceIdentityForRemovedPerson() {
        let club = BookClub(name: "Tuesday")
        club.memberIdentityBindings = [
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]
        club.removedMemberIDs = ["member-sam-phone"]
        club.knownMemberRoster = [
            "member-sam-phone": "Sam",
            "member-sam-mac": "Sam"
        ]
        let submission = BookSubmission(
            title: "Sam's Pick",
            submittedBy: "Sam",
            submittedByMemberID: "member-sam-mac"
        )
        club.addSubmission(submission)

        XCTAssertTrue(ClubMemberCollector.collect(from: club).isEmpty)
    }

    func test_memberCollectorKeepsSchedulerNameWhenMeetingHostIsTypedAsAnotherMember() {
        let club = BookClub(name: "Tuesday")
        club.knownMemberRoster = [
            "member-sam": "Sam",
            "member-lena": "Lena"
        ]
        club.addMeeting(ClubMeeting(title: "Book chat", hostName: "Lena", hostMemberID: "member-sam"))

        let members = ClubMemberCollector.collect(from: club)

        XCTAssertEqual(members.count, 2)
        XCTAssertEqual(members.map(\.name).sorted(), ["Lena", "Sam"])
        let sam = members.first { $0.id == "member-sam" }
        XCTAssertEqual(sam?.name, "Sam")
        XCTAssertEqual(sam?.activityCount, 1, "The meeting still counts towards the scheduler's activity")
        XCTAssertEqual(members.first { $0.name == "Lena" }?.id, "member-lena")
    }

    func test_memberCollectorUsesUnknownMemberWhenSchedulerHasNoRosterName() {
        let club = BookClub(name: "Tuesday")
        club.addMeeting(ClubMeeting(title: "Book chat", hostName: "Lena", hostMemberID: "member-sam"))

        let members = ClubMemberCollector.collect(from: club)

        XCTAssertEqual(members.count, 1)
        XCTAssertEqual(members.first?.id, "member-sam")
        XCTAssertEqual(members.first?.name, "Unknown member")
        XCTAssertEqual(members.first?.activityCount, 1)
    }

    func test_memberCollectorFallsBackToActivityNamesWhenRosterHasNone() {
        let club = BookClub(name: "Tuesday")
        club.addSubmission(BookSubmission(title: "Sam's Pick", submittedBy: "Sam", submittedByMemberID: "member-sam"))
        club.addMeeting(ClubMeeting(title: "Book chat", hostName: "Lena", hostMemberID: "member-sam"))
        let meeting = ClubMeeting(title: "Follow-up", hostName: "Ann", hostMemberID: "member-ann")
        meeting.rsvps = [MeetingRSVP(memberID: "member-ann", memberName: "Ann")]
        club.addMeeting(meeting)

        let members = ClubMemberCollector.collect(from: club)

        XCTAssertEqual(members.first { $0.id == "member-sam" }?.name, "Sam")
        XCTAssertEqual(members.first { $0.id == "member-sam" }?.activityCount, 2)
        XCTAssertEqual(members.first { $0.id == "member-ann" }?.name, "Ann")
    }

    func test_promoteWinnerCompletesExistingCurrentBook() {
        let club = BookClub(name: "Tuesday")
        let current = BookSubmission(title: "Current", status: .current)
        let winner = BookSubmission(title: "Winner", status: .proposed)
        club.addSubmission(current)
        club.addSubmission(winner)

        let pickedAt = Date(timeIntervalSince1970: 10)
        SelectionPollCoordinator.promoteWinner(winner, in: club, pickedAt: pickedAt)

        XCTAssertEqual(current.status, .completed)
        XCTAssertEqual(current.completedAt, pickedAt)
        XCTAssertEqual(winner.status, .current)
        XCTAssertEqual(winner.pickedAt, pickedAt)
    }

    func test_promoteWinnerMovesExtraCurrentBooksBackToProposals() throws {
        let club = BookClub(name: "Tuesday")
        defer { StatusOverrideStore.clear(forZone: club.cloudZoneName) }
        let earlierPick = Date(timeIntervalSince1970: 10)
        let laterPick = Date(timeIntervalSince1970: 20)
        let promotion = Date(timeIntervalSince1970: 30)
        let extra = BookSubmission(title: "Concurrent pick", status: .current)
        extra.pickedAt = earlierPick
        extra.completedAt = earlierPick
        let primary = BookSubmission(title: "Primary pick", status: .current)
        primary.pickedAt = laterPick
        let winner = BookSubmission(title: "Poll winner", status: .proposed)
        for submission in [extra, primary, winner] {
            club.addSubmission(submission)
        }

        SelectionPollCoordinator.promoteWinner(winner, in: club, pickedAt: promotion, actorMemberID: "member-a")

        XCTAssertEqual(club.allSubmissions.filter { $0.status == .current }.map(\.selectionID), [winner.selectionID])
        XCTAssertEqual(primary.status, .completed)
        XCTAssertEqual(primary.pickedAt, laterPick)
        XCTAssertEqual(primary.completedAt, promotion)
        XCTAssertEqual(extra.status, .proposed)
        XCTAssertNil(extra.pickedAt)
        XCTAssertNil(extra.completedAt)

        let recorded = club.statusOverrideLog
        XCTAssertEqual(recorded.count, 3)
        let demotion = try XCTUnwrap(recorded.first { $0.submissionSelectionID == extra.selectionID })
        XCTAssertEqual(demotion.statusRaw, BookSubmissionStatus.proposed.rawValue)
        XCTAssertNil(demotion.pickedAt)
        XCTAssertNil(demotion.completedAt)
        XCTAssertEqual(demotion.occurredAt, promotion)
        XCTAssertEqual(demotion.actorMemberID, "member-a")
    }

    func test_statusEditorMarksProposedBookAlreadyRead() throws {
        let club = BookClub(name: "Tuesday")
        let proposal = BookSubmission(title: "Already Read", status: .proposed)
        club.addSubmission(proposal)

        let completedAt = Date(timeIntervalSince1970: 42)
        StatusOverrideStore.clear(forZone: club.cloudZoneName)
        defer { StatusOverrideStore.clear(forZone: club.cloudZoneName) }

        BookSubmissionStatusEditor.markComplete(
            proposal,
            in: club,
            actorMemberID: "member-1",
            now: completedAt
        )

        XCTAssertEqual(proposal.status, .completed)
        XCTAssertNil(proposal.pickedAt)
        XCTAssertEqual(proposal.completedAt, completedAt)

        let override = try XCTUnwrap(club.statusOverrideLog.first)
        XCTAssertEqual(club.statusOverrideLog.count, 1)
        XCTAssertEqual(override.submissionSelectionID, proposal.selectionID)
        XCTAssertEqual(override.statusRaw, BookSubmissionStatus.completed.rawValue)
        XCTAssertNil(override.pickedAt)
        XCTAssertEqual(override.completedAt, completedAt)
        XCTAssertEqual(override.actorMemberID, "member-1")
    }

    @MainActor
    func test_meetingReminders_areScopedAndStillMatchLegacyRequests() throws {
        let container = try ModelContainer(
            for: BookClub.self, BookSubmission.self, ClubMeeting.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let club = BookClub(name: "West")
        club.cloudZoneName = "zone-west"
        let meeting = ClubMeeting(reminderOffsets: [60])
        meeting.meetingID = "meeting-1"
        context.insert(club)
        context.insert(meeting)
        club.addMeeting(meeting)
        try context.save()

        let stable = MeetingReminderScheduler.identifiers(for: meeting)
        XCTAssertEqual(stable, ["bookloom.club-meeting.em9uZS13ZXN0.bWVldGluZy0x.60.0"])

        let markers = MeetingReminderScheduler.cancellationMarkers(for: [meeting])
        let storeURL = try XCTUnwrap(markers.first { $0.hasPrefix("<x-coredata://") })
        // An older build's request: same store URL, different memory address.
        let legacy = "bookloom.meeting.PersistentIdentifier(managedObjectID(0x1234 \(storeURL))).60.0"
        let unscoped = "bookloom.meeting.meeting-1.60.0"
        let unrelated = [
            "bookloom.meeting.meeting-10.60.0",
            "bookloom.meeting.meeting-1.extra.60.0",
            "bookloom.meeting.PersistentIdentifier(managedObjectID(0x1234 \(storeURL.dropLast())0>)).60.0",
            "bookloom.wrap.meeting-1.",
        ]

        XCTAssertEqual(
            MeetingReminderScheduler.identifiers(stable + [legacy, unscoped] + unrelated, matching: markers),
            stable + [legacy, unscoped]
        )
    }

    @MainActor
    func test_meetingReminders_doNotMatchAnotherClubsRequestsWithTheSameMeetingID() throws {
        let container = try ModelContainer(
            for: BookClub.self, BookSubmission.self, ClubMeeting.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let meetings = ["west", "east"].map { zone in
            let club = BookClub(name: zone)
            club.cloudZoneName = zone
            context.insert(club)
            let meeting = ClubMeeting(reminderOffsets: [60])
            meeting.meetingID = "same.meeting"
            context.insert(meeting)
            club.addMeeting(meeting)
            return meeting
        }
        try context.save()
        let westIDs = MeetingReminderScheduler.identifiers(for: meetings[0])
        let eastIDs = MeetingReminderScheduler.identifiers(for: meetings[1])
        XCTAssertEqual(westIDs.count, 1)
        XCTAssertEqual(eastIDs.count, 1)
        XCTAssertNotEqual(westIDs, eastIDs)
        let markers = MeetingReminderScheduler.cancellationMarkers(for: [meetings[0]])
        let legacy = "bookloom.meeting.same.meeting.60.0"
        let pending = westIDs + eastIDs + [legacy]
        XCTAssertEqual(MeetingReminderScheduler.identifiers(pending, matching: markers), westIDs)

        let deletionMarkers = MeetingReminderScheduler.cancellationMarkers(
            for: [meetings[0]], discardingAmbiguousLegacy: true
        )
        XCTAssertEqual(
            MeetingReminderScheduler.identifiers(pending, matching: deletionMarkers),
            westIDs + [legacy]
        )
    }

    @MainActor
    func test_meetingReminderOperations_runInTheOrderRequested() async {
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        let (events, log) = AsyncStream.makeStream(of: String.self)

        MeetingReminderScheduler.enqueue {
            for await _ in gate {}
            log.yield("schedule")
        }
        let cancellation = MeetingReminderScheduler.enqueue { log.yield("cancel") }
        release.finish()
        await cancellation.value
        log.finish()

        var order: [String] = []
        for await event in events { order.append(event) }
        XCTAssertEqual(order, ["schedule", "cancel"])
    }

    func test_meetingReminderSchedule_hasNoRemindersOnceCompleted() {
        let meeting = ClubMeeting(reminderOffsets: [60])
        meeting.completedAt = .now

        XCTAssertTrue(MeetingReminderScheduler.reminderDetails(for: meeting).offsetsMinutes.isEmpty)
    }

    func test_discussionPromptLibraryAddsStarterPromptsOnce() throws {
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
        let context = ModelContext(container)
        let submission = BookSubmission(title: "Piranesi")
        context.insert(submission)

        DiscussionPromptLibrary.ensureStarterPrompts(for: submission, context: context)
        DiscussionPromptLibrary.ensureStarterPrompts(for: submission, context: context)

        XCTAssertEqual(submission.activeDiscussionPrompts.count, DiscussionPromptLibrary.starterQuestions.count)
    }

    func test_meetingURLValidationAllowsOnlyPlainHTTPSLinks() {
        XCTAssertNotNil(ClubMeeting.validatedMeetingURL(from: "https://facetime.apple.com/join/example"))
        XCTAssertNotNil(ClubMeeting.validatedMeetingURL(from: "  https://example.com/call  "))

        let rejected = [
            "http://example.com/call",
            "file:///Users/alex/secret.txt",
            "smb://fileserver/share",
            "shortcuts://run-shortcut?name=Wipe",
            "tel:+15555550100",
            "javascript:alert(1)",
            "bookloom://open",
            "https://",
            "https:example.com",
            "https://alex:hunter2@example.com/call"
        ]
        for raw in rejected {
            XCTAssertNil(ClubMeeting.validatedMeetingURL(from: raw), "Expected rejection for \(raw)")
            XCTAssertEqual(ClubMeeting.sanitizedMeetingURLString(raw), "", "Expected sanitizing to clear \(raw)")
        }
        XCTAssertEqual(ClubMeeting.sanitizedMeetingURLString("  https://example.com/call "), "https://example.com/call")
        XCTAssertEqual(ClubMeeting.sanitizedMeetingURLString(""), "")
    }

    @MainActor
    func test_mergeStripsUnsafeMeetingURLFromRemoteSnapshot() throws {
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
        let context = ModelContext(container)
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Meeting-URL"
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        func meetingPayload(id: String, url: String) -> MemberShareSnapshot.MeetingPayload {
            MemberShareSnapshot.MeetingPayload(
                meetingID: id,
                title: "Chapter Club",
                scheduledAt: Date(timeIntervalSince1970: 8_000),
                hostName: "Alex",
                hostMemberID: "member-alex",
                location: "",
                meetingURL: url,
                reminderOffsetsRaw: "1440,60",
                agenda: "",
                createdAt: Date(timeIntervalSince1970: 4_000),
                completedAt: nil,
                submissionSelectionID: nil
            )
        }
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [
                meetingPayload(id: "meeting-safe", url: "https://example.com/call"),
                meetingPayload(id: "meeting-smb", url: "smb://attacker.example/share"),
                meetingPayload(id: "meeting-file", url: "file:///Applications/Calculator.app")
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )

        let meetings = try context.fetch(FetchDescriptor<ClubMeeting>())
        let urlsByID = Dictionary(uniqueKeysWithValues: meetings.map { ($0.meetingID, $0.meetingURL) })
        XCTAssertEqual(urlsByID["meeting-safe"], "https://example.com/call")
        XCTAssertEqual(urlsByID["meeting-smb"], "")
        XCTAssertEqual(urlsByID["meeting-file"], "")
    }

    func test_pollWithoutVotesHasNoLeaderAndNoTie() {
        let tally = SelectionPollScorer.tally(votes: [], candidateIDs: ["a", "b"])

        XCTAssertNil(tally.leader)
        XCTAssertTrue(tally.winningResults.isEmpty)
        XCTAssertFalse(tally.hasTie)
    }

    @MainActor
    func test_tieBreakOffersOnlyTiedBooksStillInTheClub() {
        let books = ["One", "Two", "Three", "Four"].map { BookSubmission(title: $0) }
        let ids = books.map(\.selectionID)
        let tally = SelectionPollScorer.tally(
            votes: [
                BookVote(memberID: "a", rankedSubmissionIDs: [ids[0], ids[2]]),
                BookVote(memberID: "b", rankedSubmissionIDs: [ids[1], ids[2]]),
                BookVote(memberID: "c", rankedSubmissionIDs: [ids[3]])
            ],
            candidateIDs: ids
        )
        // "Three" scores 4; the rest score 3.
        XCTAssertEqual(
            SelectionPollDetailView.leadingCandidates(
                tally, candidatesByID: SelectionPollDetailView.indexCandidates(books)
            ).map(\.title),
            ["Three"]
        )

        let tied = SelectionPollScorer.tally(
            votes: [
                BookVote(memberID: "a", rankedSubmissionIDs: [ids[0]]),
                BookVote(memberID: "b", rankedSubmissionIDs: [ids[1]]),
                BookVote(memberID: "c", rankedSubmissionIDs: [ids[3]])
            ],
            candidateIDs: ids
        )
        XCTAssertTrue(tied.hasTie)
        XCTAssertEqual(
            SelectionPollDetailView.leadingCandidates(
                tied, candidatesByID: SelectionPollDetailView.indexCandidates([books[0], books[1], books[2]])
            ).map(\.title),
            ["One", "Two"]
        )
    }

    @MainActor
    func test_editMeetingSavesOnlyTheFieldTheMemberEdited() throws {
        let container = try ModelContainer(
            for: BookClub.self, BookSubmission.self, Rating.self, BookNote.self, ClubMeeting.self,
            MeetingRSVP.self, SelectionPoll.self, BookVote.self, DiscussionPrompt.self, LibraryBook.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        club.cloudZoneName = "edit-meeting-\(UUID().uuidString)"
        context.insert(club)
        let meeting = ClubMeeting(
            title: "Dune", scheduledAt: Date(timeIntervalSince1970: 1_000),
            hostName: "Maya", location: "Library", agenda: ""
        )
        context.insert(meeting)
        club.addMeeting(meeting)
        try context.save()

        var draft = MeetingFormDraft()
        draft.load(MeetingFormDraft.Stored(meeting))
        draft.agenda.value = "Chapters 1-3"

        // Another member's change syncs in underneath the open form.
        meeting.scheduledAt = Date(timeIntervalSince1970: 90_000)
        meeting.location = "Cafe"
        draft.load(MeetingFormDraft.Stored(meeting))

        draft.write(to: meeting, fallbackHostName: "Maya")
        try ClubMeetingEditor.saveDetailsEdit(
            meeting, in: club, context: context, actorMemberID: "maya", actorMemberName: "Maya",
            scheduleReminders: { _, _ in }
        )

        XCTAssertEqual(meeting.scheduledAt, Date(timeIntervalSince1970: 90_000))
        XCTAssertEqual(meeting.location, "Cafe")
        XCTAssertEqual(meeting.agenda, "Chapters 1-3")
        let saved = try XCTUnwrap(club.meetingOverrideLog.first)
        XCTAssertEqual(saved.scheduledAt, Date(timeIntervalSince1970: 90_000))
        XCTAssertEqual(saved.location, "Cafe")
        XCTAssertEqual(saved.agenda, "Chapters 1-3")
    }

    func test_canonicalMemberKeyResolver_matchesPerCallKeys() {
        let club = BookClub(name: "Tuesday")
        club.memberIdentityBindings = ["phone-maya": "cloud-maya", "mac-maya": "cloud-maya", "lena": "cloud-lena"]
        let memberKey = club.canonicalMemberKeyResolver()

        for memberID in ["phone-maya", "mac-maya", "lena", "unbound", ""] {
            XCTAssertEqual(memberKey(memberID), club.canonicalMemberKey(for: memberID), memberID)
        }
        XCTAssertEqual(memberKey("phone-maya"), memberKey("mac-maya"))
        XCTAssertEqual(memberKey("unbound"), "member:unbound")
    }
}
