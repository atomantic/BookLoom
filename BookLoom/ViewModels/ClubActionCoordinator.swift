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

    @discardableResult
    func assignCurrent(_ submission: BookSubmission, in club: BookClub) -> Bool {
        saveClubChanges(club) {
            SelectionPollCoordinator.promoteWinner(submission, in: club, actorMemberID: localMemberID)
            SelectionPollCoordinator.closePolls(picking: submission, in: club, actorMemberID: localMemberID)
            DiscussionPromptLibrary.ensureStarterPrompts(for: submission, context: context)
        }
    }

    @discardableResult
    func markComplete(_ submission: BookSubmission, in club: BookClub) -> Bool {
        saveClubChanges(club) {
            BookSubmissionStatusEditor.markComplete(submission, in: club, actorMemberID: localMemberID)
        }
    }

    @discardableResult
    func moveCurrentToProposals(_ submission: BookSubmission, in club: BookClub) -> Bool {
        saveClubChanges(club) {
            BookSubmissionStatusEditor.moveToProposals(submission, in: club, actorMemberID: localMemberID)
        }
    }

    /// Sets the current member's rating, or removes it when the selected stars
    /// are cleared. The caller persists a changed mutation so it can surface save
    /// errors in its own UI. Invalid values are treated as unrated so a zero
    /// star row can never be published to other club members.
    @discardableResult
    func setRating(_ stars: Int, for submission: BookSubmission) -> Bool {
        let existing = submission.rating(for: localMemberID, memberName: localMemberName)
        guard Rating.validStars.contains(stars) else {
            guard let existing else { return false }
            var ratings = submission.ratings ?? []
            ratings.removeAll { $0.persistentModelID == existing.persistentModelID }
            submission.ratings = ratings
            context.delete(existing)
            return true
        }

        if let existing {
            guard existing.stars != stars else { return false }
            existing.memberID = localMemberID
            existing.memberName = localMemberName
            existing.createdAt = max(.now, existing.createdAt.addingTimeInterval(0.001))
            existing.stars = stars
        } else {
            let rating = Rating(memberID: localMemberID, memberName: localMemberName, stars: stars)
            rating.submission = submission
            context.insert(rating)
        }
        return true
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
        do {
            return try ClubItemCreation.startPoll(
                candidates: proposed,
                in: club,
                context: context,
                actorMemberID: localMemberID,
                actorMemberName: localMemberName
            )
        } catch {
            mutationError = normalized(error, operation: "save the club changes")
            return nil
        }
    }

    // MARK: - Deletion

    func delete(_ items: [BookSubmission], at offsets: IndexSet, in club: BookClub) {
        delete(offsets.map { items[$0] }, in: club)
    }

    @discardableResult
    func delete(_ submission: BookSubmission, in club: BookClub) -> Bool {
        delete([submission], in: club)
    }

    @discardableResult
    private func delete(_ submissions: [BookSubmission], in club: BookClub) -> Bool {
        let coverURLs = submissions.map(\.coverURL)
        let saved = saveClubChanges(club) {
            for submission in submissions {
                BookSubmissionDetailsEditor.recordDeletion(submission, in: club, actorMemberID: localMemberID)
                context.delete(submission)
            }
        }
        guard saved else { return false }
        BookCoverCache.pruneUnreferencedManualCovers(previously: coverURLs, in: context)
        return true
    }

    /// Moves a club proposal into the shared import inbox. Returns `true` when
    /// the move succeeded so the view can switch tabs or dismiss.
    func moveSubmissionToImports(_ submission: BookSubmission, inbox: GoodreadsImportInbox, in club: BookClub) -> Bool {
        do {
            let moved = try BookSubmissionDetailsEditor.moveSubmissionToImports(
                submission,
                inbox: inbox,
                in: club,
                context: context,
                actorMemberID: localMemberID,
                actorMemberName: localMemberName
            )
            mutationError = nil
            return moved
        } catch {
            mutationError = normalized(error, operation: "save the club changes")
            return false
        }
    }

    // MARK: - Personal library

    /// Marks an existing Shelf copy read. A new copy counts as read only once
    /// the club has finished the book, so saving a proposal doesn't record a read.
    @discardableResult
    func saveToPersonalLibrary(_ submission: BookSubmission) -> Bool {
        let existing: LibraryBook?
        do {
            existing = try existingLibraryBook(matching: submission)
        } catch {
            // An unreadable Shelf isn't an empty one: inserting could duplicate a copy.
            mutationError = normalized(error, operation: "save this book to your Shelf")
            return false
        }

        if let existing {
            existing.didRead = true
            existing.updatedAt = .now
            return savePersonalLibraryChanges()
        }

        let book = LibraryBook.fromSubmission(submission)
        book.didRead = submission.status == .completed
        context.insert(book)
        return savePersonalLibraryChanges()
    }

    /// True when the submission already has a Shelf copy, so the view can skip
    /// offering to keep it again.
    func hasPersonalLibraryCopy(of submission: BookSubmission) -> Bool {
        (try? existingLibraryBook(matching: submission)) != nil
    }

    /// Matches the way Submission Detail does, so manually entered books
    /// (no external identifiers) are found by ISBN or title/author too. The
    /// whole Shelf is loaded only when there is no exact provider match.
    private func existingLibraryBook(matching submission: BookSubmission) throws -> LibraryBook? {
        let newestFirst = [SortDescriptor(\LibraryBook.updatedAt, order: .reverse)]
        let provider = submission.externalProvider
        let externalID = submission.externalID
        if !provider.isEmpty, !externalID.isEmpty {
            var exact = FetchDescriptor<LibraryBook>(
                predicate: #Predicate { $0.externalProvider == provider && $0.externalID == externalID },
                sortBy: newestFirst
            )
            exact.fetchLimit = 1
            if let book = try context.fetch(exact).first { return book }
        }
        return submission.shelfCopy(in: try context.fetch(FetchDescriptor(sortBy: newestFirst)))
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

    /// Applies `changes` and saves. A failed save undoes the override logs they
    /// recorded along with the rolled-back rows.
    @discardableResult
    private func saveClubChanges(_ club: BookClub, applying changes: () -> Void = {}) -> Bool {
        let overrideLogs = OverrideLogCheckpoint(zone: club.cloudZoneName)
        let pickState = PickStateCheckpoint(club)
        changes()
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
            pickState.restore()
            context.rollbackFailedSave()
            overrideLogs.restore()
            mutationError = normalized(error, operation: "save the club changes")
            return false
        }
    }

    private func normalized(_ error: Error, operation: String) -> LibraryMutationError {
        error as? LibraryMutationError ?? LibraryMutationError(operation: operation, underlying: error)
    }
}

/// The book and poll fields a pick changes. On OS 26 a rolled-back context keeps
/// the unsaved values in memory, so a failed save has to put them back by hand.
@MainActor
private struct PickStateCheckpoint {
    private let restores: [() -> Void]

    init(_ club: BookClub) {
        let books = club.allSubmissions.map { book in
            let status = book.statusRaw, pickedAt = book.pickedAt, completedAt = book.completedAt
            return {
                if book.statusRaw != status { book.statusRaw = status }
                if book.pickedAt != pickedAt { book.pickedAt = pickedAt }
                if book.completedAt != completedAt { book.completedAt = completedAt }
            }
        }
        let polls = (club.selectionPolls ?? []).map { poll in
            let status = poll.statusRaw, winner = poll.winnerSubmissionID
            let updatedAt = poll.statusUpdatedAt, updatedBy = poll.statusUpdatedByMemberID
            return {
                if poll.statusRaw != status { poll.statusRaw = status }
                if poll.winnerSubmissionID != winner { poll.winnerSubmissionID = winner }
                if poll.statusUpdatedAt != updatedAt { poll.statusUpdatedAt = updatedAt }
                if poll.statusUpdatedByMemberID != updatedBy { poll.statusUpdatedByMemberID = updatedBy }
            }
        }
        restores = books + polls
    }

    func restore() {
        restores.forEach { $0() }
    }
}
