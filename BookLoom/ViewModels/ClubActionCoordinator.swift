import Foundation
import SwiftData

/// Owns the CloudKit sync orchestration and SwiftData mutations that the Club
/// tab used to perform inline in view methods (see #18). Extracting these keeps
/// `BooksTabContent` declarative and makes the save/publish/insert logic
/// unit-testable without standing up a full SwiftUI view.
///
/// The coordinator deliberately does NOT own the navigation path. Poll creation
/// returns the poll for the view to append, so navigation semantics stay in the
/// view layer where the `NavigationPath` binding lives.
///
/// `context` and `memberIdentity` are stable reference types injected from the
/// environment, so they are held for the coordinator's lifetime. The active
/// `club` is passed into each method instead: the Club tab reuses the same view
/// (and therefore the same `@State` coordinator) when the user switches clubs —
/// SwiftUI swaps the view's `club` value in place rather than rebuilding — so a
/// stored club would go stale. Reading the live club per call matches the
/// original view methods, which always operated on the current `@Bindable club`.
@MainActor
final class ClubActionCoordinator {
    private let context: ModelContext
    private let memberIdentity: MemberIdentity
    private(set) var mutationError: LibraryMutationError?

    init(context: ModelContext, memberIdentity: MemberIdentity) {
        self.context = context
        self.memberIdentity = memberIdentity
    }

    private var localMemberID: String { memberIdentity.memberID }
    private var localMemberName: String { memberIdentity.name }

    // MARK: - Sync

    /// Publish local changes and merge remote snapshots for the active club.
    func synchronizeIfNeeded(_ club: BookClub) async {
        await SharedClubSync.synchronizeIfNeeded(
            club,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName
        )
    }

    // MARK: - Submission status mutations

    func pickRandomNext(in club: BookClub, from proposed: [BookSubmission]) {
        guard let pick = BookPicker.pickNext(from: proposed) else { return }
        assignCurrent(pick, in: club)
    }

    func assignCurrent(_ submission: BookSubmission, in club: BookClub) {
        SelectionPollCoordinator.promoteWinner(submission, in: club, actorMemberID: localMemberID)
        DiscussionPromptLibrary.ensureStarterPrompts(for: submission, context: context)
        saveClubChanges(club)
    }

    func markComplete(_ submission: BookSubmission, in club: BookClub) {
        BookSubmissionStatusEditor.markComplete(submission, in: club, actorMemberID: localMemberID)
        saveClubChanges(club)
    }

    func moveCurrentToProposals(_ submission: BookSubmission, in club: BookClub) {
        BookSubmissionStatusEditor.moveToProposals(submission, in: club, actorMemberID: localMemberID)
        saveClubChanges(club)
    }

    // MARK: - Polls

    /// Returns the open poll if one exists, otherwise creates and inserts a new
    /// poll over the proposed candidates and returns it. Returns `nil` when
    /// there aren't enough proposals to vote on. The caller is responsible for
    /// any navigation.
    func openOrCreatePoll(in club: BookClub, activePoll: SelectionPoll?, proposed: [BookSubmission]) -> SelectionPoll? {
        mutationError = nil
        if let activePoll {
            return activePoll
        }

        guard proposed.count >= 2 else { return nil }
        let poll = SelectionPoll(
            title: "Next Book Vote",
            candidates: proposed,
            isAnonymousResults: true
        )
        poll.createdByMemberID = localMemberID
        context.insert(poll)
        club.addSelectionPoll(poll)
        return saveClubChanges(club) ? poll : nil
    }

    // MARK: - Deletion

    func delete(_ items: [BookSubmission], at offsets: IndexSet, in club: BookClub) {
        let coverURLs = offsets.map { items[$0].coverURL }
        for index in offsets {
            delete(items[index], in: club, shouldSave: false)
        }
        if saveClubChanges(club) {
            BookCoverCache.pruneUnreferencedManualCovers(previously: coverURLs, in: context)
        }
    }

    func delete(_ submission: BookSubmission, in club: BookClub, shouldSave: Bool = true) {
        BookSubmissionDetailsEditor.recordDeletion(
            submission,
            in: club,
            actorMemberID: localMemberID
        )
        let coverURL = submission.coverURL
        context.delete(submission)
        if shouldSave, saveClubChanges(club) {
            BookCoverCache.pruneUnreferencedManualCovers(previously: [coverURL], in: context)
        }
    }

    /// Moves a club proposal into the shared import inbox. Returns `true` when
    /// the move succeeded so the view can switch tabs.
    func moveSubmissionToImports(_ submission: BookSubmission, inbox: GoodreadsImportInbox, in club: BookClub) -> Bool {
        let selectionID = submission.selectionID
        guard inbox.moveSubmissionToShelf(submission, context: context) else { return false }
        CoverDataCleanup.clearPersistedCoverData(in: club)
        do {
            try context.save()
            mutationError = nil
        } catch {
            mutationError = normalized(error, operation: "save the club changes")
            return false
        }
        club.recordSubmissionDeletion(
            SubmissionDeletionEntry(
                submissionSelectionID: selectionID,
                deletedAt: .now,
                actorMemberID: localMemberID
            )
        )
        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName
        )
        return true
    }

    // MARK: - Personal library

    func saveToPersonalLibrary(_ submission: BookSubmission) {
        if let existing = existingLibraryBook(matching: submission) {
            existing.didRead = true
            existing.updatedAt = .now
            savePersonalLibraryChanges()
            return
        }

        let book = LibraryBook.fromSubmission(submission)
        book.didRead = true
        context.insert(book)
        savePersonalLibraryChanges()
    }

    /// True when the submission already has a Shelf copy, so the view can skip
    /// offering to keep it again.
    func hasPersonalLibraryCopy(of submission: BookSubmission) -> Bool {
        existingLibraryBook(matching: submission) != nil
    }

    /// Targeted lookup for the Shelf copy of a submission instead of querying
    /// the whole `LibraryBook` table just to run a `contains` scan. A match
    /// requires the submission to carry external identifiers (see
    /// `LibraryBook.matchesSubmission`), so bail early when it has none.
    private func existingLibraryBook(matching submission: BookSubmission) -> LibraryBook? {
        let provider = submission.externalProvider
        let externalID = submission.externalID
        guard !provider.isEmpty, !externalID.isEmpty else { return nil }

        let descriptor = FetchDescriptor<LibraryBook>(
            predicate: #Predicate { $0.externalProvider == provider && $0.externalID == externalID }
        )
        return try? context.fetch(descriptor).first
    }

    @discardableResult
    private func savePersonalLibraryChanges() -> Bool {
        do {
            try LibraryMutationService.savePersonalLibraryChanges(context: context)
            mutationError = nil
            return true
        } catch {
            mutationError = normalized(error, operation: "save this book to your Shelf")
            return false
        }
    }

    // MARK: - Persistence

    @discardableResult
    private func saveClubChanges(_ club: BookClub) -> Bool {
        do {
            try LibraryMutationService.saveClubChanges(
                club: club,
                memberID: localMemberID,
                memberName: localMemberName,
                context: context
            )
            mutationError = nil
            return true
        } catch {
            mutationError = normalized(error, operation: "save the club changes")
            return false
        }
    }

    private func normalized(_ error: Error, operation: String) -> LibraryMutationError {
        error as? LibraryMutationError ?? LibraryMutationError(operation: operation, underlying: error)
    }
}
