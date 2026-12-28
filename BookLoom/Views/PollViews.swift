import OSLog
import SwiftData
import SwiftUI

private let pollLogger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "PollViews")

struct SelectionPollRow: View {
    @Bindable var poll: SelectionPoll
    let candidates: [BookSubmission]

    var body: some View {
        let tally = SelectionPollScorer.tally(votes: poll.votes ?? [], candidateIDs: poll.candidateIDs)
        let leader = tally.leader.flatMap { result in
            candidates.first { $0.selectionID == result.id }
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(poll.displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(BookLoomStyle.ink)
                    Text("\((poll.votes ?? []).count) ballots")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TintedCapsuleLabel(
                    text: poll.status.displayName,
                    tint: poll.isOpen ? BookLoomStyle.sage : BookLoomStyle.indigo,
                    horizontalPadding: 7,
                    verticalPadding: 3
                )
            }

            if !poll.isOpen, let winner = candidates.first(where: { $0.selectionID == poll.winnerSubmissionID }) {
                Label("Winner: \(winner.displayTitle)", systemImage: "checkmark.seal.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if let leader {
                Label(tally.hasTie ? "Tie includes \(leader.displayTitle)" : "Leader: \(leader.displayTitle)", systemImage: tally.hasTie ? "equal.circle.fill" : "chart.bar.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text("No votes yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .bookLoomCard(padding: 10)
    }
}

struct StartPollView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(MemberIdentity.self) private var memberIdentity

    @Bindable var club: BookClub
    let candidates: [BookSubmission]

    @State private var title: String = "Next Book Vote"
    @State private var hideVoterNames: Bool = true
    @State private var saveErrorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Poll") {
                    TextField("Title", text: $title)
                    Toggle("Hide voter names", isOn: $hideVoterNames)
                }

                Section("Candidates") {
                    ForEach(candidates) { candidate in
                        Label(candidate.displayTitle, systemImage: "book.closed")
                    }
                }
            }
            .navigationTitle("Start Poll")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start", action: save)
                        .disabled(candidates.count < 2)
                }
            }
            .alert(
                "Couldn't Start Poll",
                isPresented: .presence(of: $saveErrorMessage),
                presenting: saveErrorMessage
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
        }
    }

    private func save() {
        let poll = SelectionPoll(
            title: title.trimmedOrNil ?? "Next Book Vote",
            candidates: candidates,
            isAnonymousResults: hideVoterNames
        )
        poll.createdByMemberID = memberIdentity.memberID
        context.insert(poll)
        club.addSelectionPoll(poll)
        do {
            try SharedClubSync.saveAndPublish(
                context: context,
                club: club,
                localMemberID: memberIdentity.memberID,
                localMemberName: memberIdentity.name
            )
        } catch {
            pollLogger.error("Failed to save poll: \(error.localizedDescription)")
            context.rollbackFailedSave()
            saveErrorMessage = "Your poll wasn't started. Please try again."
            return
        }
        dismiss()
    }
}

/// The three ranking pickers, edited and reloaded as one ballot so a merge can
/// never produce a mix of two ballots.
struct PollBallot: Equatable {
    var first = ""
    var second = ""
    var third = ""

    var rankedIDs: [String] { [first, second, third] }

    init() {}

    /// The member's stored ballot, limited to the poll's candidates. A candidate
    /// whose book has not synced yet keeps its rank.
    init(poll: SelectionPoll, memberID: String, memberName: String) {
        let ranks = SelectionPoll.uniqueRankedIDs(
            poll.vote(for: memberID, memberName: memberName)?.rankedSubmissionIDs ?? [],
            allowedIDs: Set(poll.candidateIDs)
        )
        first = ranks[safe: 0] ?? ""
        second = ranks[safe: 1] ?? ""
        third = ranks[safe: 2] ?? ""
    }
}

struct SelectionPollDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(MemberIdentity.self) private var memberIdentity

    @Bindable var poll: SelectionPoll
    let candidates: [BookSubmission]

    @State private var ballot = SyncedDraft(PollBallot())
    @State private var confirmingDelete = false
    @State private var saveErrorMessage: String?
    @State private var showingTieBreakConfirmation = false

    static func indexCandidates(_ candidates: [BookSubmission]) -> [String: BookSubmission] {
        candidates.reduce(into: [:]) { indexed, candidate in
            let selectionID = candidate.selectionID
            guard !selectionID.isEmpty, indexed[selectionID] == nil else { return }
            indexed[selectionID] = candidate
        }
    }

    /// The books sharing the top score that are still in the club.
    static func leadingCandidates(
        _ tally: SelectionPollTally,
        candidatesByID: [String: BookSubmission]
    ) -> [BookSubmission] {
        tally.winningResults.compactMap { candidatesByID[$0.id] }
    }

    static func canPromote(
        _ poll: SelectionPoll,
        tally: SelectionPollTally,
        candidatesByID: [String: BookSubmission]
    ) -> Bool {
        guard poll.isOpen,
              !tally.hasTie,
              let leader = tally.leader,
              candidatesByID[leader.id] != nil,
              poll.bookClub != nil else {
            return false
        }
        return true
    }

    var body: some View {
        ClubModelDetail(poll) {
            detail
        }
    }

    private var detail: some View {
        let candidateIDs = poll.candidateIDs
        let candidatesByID = Self.indexCandidates(candidates.filter(\.isAttachedToContext))
        let orderedCandidates = candidateIDs.compactMap { candidatesByID[$0] }
        let tally = SelectionPollScorer.tally(votes: poll.votes ?? [], candidateIDs: candidateIDs)

        return List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(poll.displayTitle)
                        .font(.headline.bold())
                        .foregroundStyle(BookLoomStyle.ink)
                    Text(poll.isAnonymousResults ? "Rank up to three books. Results hide voter names." : "Rank up to three books. Voter names are visible.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .bookLoomCard(padding: 12)
            }
            .bookLoomListRow(top: 6, bottom: 8)

            if poll.isOpen {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        rankPicker("First choice", selection: $ballot.value.first, candidates: orderedCandidates, allowEmpty: false)
                        rankPicker("Second choice", selection: $ballot.value.second, candidates: orderedCandidates, allowEmpty: true)
                        rankPicker("Third choice", selection: $ballot.value.third, candidates: orderedCandidates, allowEmpty: true)

                        Button {
                            saveVote()
                        } label: {
                            Label("Save Ballot", systemImage: "checkmark.circle")
                        }
                        .buttonStyle(BookLoomProminentButtonStyle())
                        .bookLoomActionWidth()
                        .disabled(!candidateIDs.contains(ballot.value.first))
                    }
                    .bookLoomCard(padding: 12)
                } header: {
                    SectionTitle(title: "Your Ranking")
                }
                .bookLoomListRow()
            }

            Section {
                ForEach(tally.results) { result in
                    let candidate = candidatesByID[result.id]
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate?.displayTitle ?? "Unknown book")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(BookLoomStyle.ink)
                            Text("\(result.firstPlaceVotes) first-place votes")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(result.score)")
                            .font(.headline.bold())
                            .foregroundStyle(BookLoomStyle.plum)
                    }
                    .bookLoomCard(padding: 10)
                }

                if poll.isOpen {
                    if tally.leader != nil, Self.leadingCandidates(tally, candidatesByID: candidatesByID).isEmpty {
                        Label("The leading book is no longer in this club. Update your votes to promote an available book.", systemImage: "book.closed.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .bookLoomCard(padding: 10)
                    } else if tally.hasTie {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Tie at the top. Keep voting, or pick one of the tied books at random.", systemImage: "equal.circle.fill")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                showingTieBreakConfirmation = true
                            } label: {
                                Label("Pick a Tied Book at Random", systemImage: "shuffle")
                            }
                            .buttonStyle(BookLoomProminentButtonStyle())
                            .bookLoomActionWidth()
                        }
                        .bookLoomCard(padding: 10)
                    }
                } else if let winner = candidatesByID[poll.winnerSubmissionID] {
                    Label("Winner: \(winner.displayTitle)", systemImage: "checkmark.seal.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .bookLoomCard(padding: 10)
                }
            } header: {
                SectionTitle(title: "Results", detail: "\((poll.votes ?? []).count)")
            }
            .bookLoomListRow()

            if !poll.isAnonymousResults {
                Section {
                    ForEach((poll.votes ?? []).sorted { $0.updatedAt > $1.updatedAt }) { vote in
                        Text(vote.memberName.trimmedOrNil ?? "Unknown member")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(BookLoomStyle.ink)
                            .bookLoomCard(padding: 10)
                    }
                } header: {
                    SectionTitle(title: "Voters")
                }
                .bookLoomListRow()
            }
        }
        .bookLoomListStyle()
        .scrollContentBackground(.hidden)
        .bookLoomScreenBackground()
        .navigationTitle("Poll")
        .bookLoomNavigationBar()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    promoteWinner(tally)
                } label: {
                    Label("Promote Winner", systemImage: "checkmark.seal")
                }
                .disabled(!Self.canPromote(poll, tally: tally, candidatesByID: candidatesByID))
            }
            if ClubItemDeletion.isCreator(poll.createdByMemberID, in: poll.bookClub, memberID: memberIdentity.memberID) {
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        confirmingDelete = true
                    } label: {
                        Label("Delete Poll", systemImage: "trash")
                    }
                }
            }
        }
        .confirmationDialog("Delete this poll?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Poll", role: .destructive, action: deletePoll)
        } message: {
            Text("It will be removed for everyone in the club, along with all ballots.")
        }
        .onChange(of: storedBallot, initial: true) { _, stored in
            ballot.load(stored)
        }
        .confirmationDialog(
            "Pick a tied book at random?",
            isPresented: $showingTieBreakConfirmation,
            titleVisibility: .visible
        ) {
            Button("Pick at Random", action: pickTiedBook)
            Button("Cancel", role: .cancel) {}
        } message: {
            if candidates.contains(where: { $0.isAttachedToContext && $0.status == .current }) {
                Text("This will mark the current book as completed, make a tied book the current read, and close this poll.")
            } else {
                Text("This will make a tied book the current read and close this poll.")
            }
        }
        .alert(
            "Couldn't Save Poll Changes",
            isPresented: .presence(of: $saveErrorMessage),
            presenting: saveErrorMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    @ViewBuilder
    private func rankPicker(_ title: String, selection: Binding<String>, candidates: [BookSubmission], allowEmpty: Bool) -> some View {
        Picker(title, selection: selection) {
            // An unranked picker needs a matching row even where a choice is required.
            Text(allowEmpty ? "None" : "Choose a book").tag("")
            ForEach(candidates) { candidate in
                Text(candidate.displayTitle).tag(candidate.selectionID)
            }
            let picked = selection.wrappedValue
            if !picked.isEmpty && !candidates.contains(where: { $0.selectionID == picked }) {
                Text("Unknown book").tag(picked)
            }
        }
    }

    private var storedBallot: PollBallot {
        PollBallot(poll: poll, memberID: memberIdentity.memberID, memberName: memberIdentity.name)
    }

    private func saveVote() {
        guard poll.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        poll.replaceVote(
            memberID: memberIdentity.memberID,
            memberName: memberIdentity.name,
            rankedSubmissionIDs: ballot.value.rankedIDs
        )
        if savePollChanges() {
            ballot.reset(storedBallot)
        }
    }

    private func deletePoll() {
        guard poll.requireAttachment(onRemoval: dismiss.callAsFunction), let club = poll.bookClub else { return }
        do {
            // ClubModelDetail closes the screen once the delete is saved.
            try ClubItemDeletion.delete(
                poll, in: club, context: context,
                actorMemberID: memberIdentity.memberID, actorMemberName: memberIdentity.name
            )
        } catch {
            pollLogger.error("Failed to delete poll: \(error.localizedDescription)")
            saveErrorMessage = "Your poll wasn't deleted. Please try again."
        }
    }

    private func promoteWinner(_ tally: SelectionPollTally) {
        guard poll.requireAttachment(onRemoval: dismiss.callAsFunction),
              let winnerID = tally.leader?.id,
              let winner = candidates.first(where: { $0.isAttachedToContext && $0.selectionID == winnerID }) else {
            return
        }
        assignWinner(winner)
    }

    private func pickTiedBook() {
        // A sync may have closed the poll or broken the tie while the dialog was up.
        guard poll.requireAttachment(onRemoval: dismiss.callAsFunction), poll.isOpen else { return }
        let tally = SelectionPollScorer.tally(votes: poll.votes ?? [], candidateIDs: poll.candidateIDs)
        let candidatesByID = Self.indexCandidates(candidates.filter(\.isAttachedToContext))
        guard tally.hasTie,
              let winner = Self.leadingCandidates(tally, candidatesByID: candidatesByID).randomElement() else {
            return
        }
        assignWinner(winner)
    }

    /// Makes `winner` the current read, which also closes this poll.
    private func assignWinner(_ winner: BookSubmission) {
        guard let club = poll.bookClub else { return }
        let action = ClubActionCoordinator(context: context, memberIdentity: memberIdentity)
        if !action.assignCurrent(winner, in: club) {
            saveErrorMessage = "Your poll changes weren't saved. Please try again."
        }
    }

    @discardableResult
    private func savePollChanges() -> Bool {
        do {
            try context.saveAndPublishIfNeeded(club: poll.bookClub, memberIdentity: memberIdentity)
            return true
        } catch {
            pollLogger.error("Failed to save poll changes: \(error.localizedDescription)")
            context.rollbackFailedSave()
            saveErrorMessage = "Your poll changes weren't saved. Please try again."
            return false
        }
    }
}
