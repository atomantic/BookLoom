import OSLog
import SwiftData
import SwiftUI

struct DiscussionPromptCard: View {
    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "DiscussionViews")

    @Environment(\.modelContext) private var context
    @Environment(MemberIdentity.self) private var memberIdentity
    @Environment(UnsentDrafts.self) private var unsentDrafts

    @Bindable var submission: BookSubmission
    let onStartDiscussion: () -> Void

    @State private var saveErrorMessage: String?
    @State private var promptPendingDeletion: DiscussionPrompt?
    @State private var deleteErrorMessage: String?

    var body: some View {
        if submission.isAttachedToContext {
            card
        }
    }

    private var card: some View {
        let prompts = submission.activeDiscussionPrompts
        // Read the draft here, not in the parent, so typing redraws only this card.
        let draftPrompt = unsentDrafts.question(for: submission)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField("Add a discussion question", text: draftPrompt, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                Button(action: addPrompt) {
                    Label("Add", systemImage: "plus.circle")
                }
                .buttonStyle(BookLoomSecondaryButtonStyle(tint: BookLoomStyle.indigo))
                .disabled(draftPrompt.wrappedValue.trimmed.isEmpty)
            }

            if prompts.isEmpty {
                Button {
                    guard submission.isAttachedToContext else { return }
                    DiscussionPromptLibrary.ensureStarterPrompts(for: submission, context: context)
                    saveDiscussionChanges()
                } label: {
                    Label("Add Starter Prompts", systemImage: "text.bubble")
                }
                .buttonStyle(BookLoomProminentButtonStyle())
                .bookLoomActionWidth()
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(prompts) { prompt in
                        promptRow(prompt)
                    }
                }

                Button {
                    guard submission.isAttachedToContext else { return }
                    onStartDiscussion()
                } label: {
                    Label("Discussion Mode", systemImage: "rectangle.on.rectangle.angled")
                }
                .buttonStyle(BookLoomProminentButtonStyle())
                .bookLoomActionWidth()
            }
        }
        .bookLoomCard(padding: 12)
        .confirmationDialog(
            "Delete this prompt?",
            isPresented: .presence(of: $promptPendingDeletion),
            titleVisibility: .visible,
            presenting: promptPendingDeletion
        ) { prompt in
            Button("Delete Prompt", role: .destructive) { deletePrompt(prompt) }
        } message: { _ in
            Text("It will be removed for everyone in the club.")
        }
        .alert(
            "Couldn't Delete Prompt",
            isPresented: .presence(of: $deleteErrorMessage),
            presenting: deleteErrorMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .alert(
            "Couldn't Save Prompt",
            isPresented: .presence(of: $saveErrorMessage),
            presenting: saveErrorMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    private func promptRow(_ prompt: DiscussionPrompt) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(prompt.question)
                .font(.callout)
                .foregroundStyle(BookLoomStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Starter prompts have no creator and are not shared. This is a button
            // because a context menu inside a List row applies to the whole card.
            if ClubItemDeletion.isCreator(prompt.createdByMemberID, in: submission.bookClub, memberID: memberIdentity.memberID) {
                Menu {
                    Button(role: .destructive) {
                        promptPendingDeletion = prompt
                    } label: {
                        Label("Delete Prompt", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 28, minHeight: 28)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
                .accessibilityLabel("Prompt options")
            }
        }
        .padding(10)
        .bookLoomCardSurface()
    }

    private func addPrompt() {
        guard submission.isAttachedToContext else { return }
        let draft = unsentDrafts.question(for: submission)
        guard let question = draft.wrappedValue.trimmedOrNil else { return }
        do {
            try ClubItemCreation.addPrompt(
                question, to: submission, context: context,
                actorMemberID: memberIdentity.memberID, actorMemberName: memberIdentity.name
            )
            draft.wrappedValue = ""
        } catch {
            Self.logger.error("Failed to save discussion changes: \(error.localizedDescription)")
            saveErrorMessage = "Your discussion prompts weren't saved. Please try again."
        }
    }

    private func deletePrompt(_ prompt: DiscussionPrompt) {
        guard prompt.isAttachedToContext, submission.isAttachedToContext, let club = submission.bookClub else { return }
        do {
            try ClubItemDeletion.delete(
                prompt, in: club, context: context,
                actorMemberID: memberIdentity.memberID, actorMemberName: memberIdentity.name
            )
        } catch {
            Self.logger.error("Failed to delete prompt: \(error.localizedDescription)")
            deleteErrorMessage = "Your prompt wasn't deleted. Please try again."
        }
    }

    private func saveDiscussionChanges() {
        do {
            try context.saveAndPublishIfNeeded(club: submission.bookClub, memberIdentity: memberIdentity)
        } catch {
            Self.logger.error("Failed to save discussion changes: \(error.localizedDescription)")
            saveErrorMessage = "Your discussion prompts weren't saved. Please try again."
        }
    }
}

struct DiscussionSession: Identifiable {
    let id = UUID()
    let title: String
    let questions: [String]

    init(submission: BookSubmission) {
        title = submission.displayTitle
        questions = submission.activeDiscussionPrompts.map(\.question)
    }
}

struct DiscussionModeView: View {
    let submissionTitle: String
    let questions: [String]

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Spacer(minLength: 12)
                Text("Question \(min(index + 1, questions.count)) of \(questions.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(questions[safe: index] ?? "No prompts yet.")
                    .font(.title2.bold())
                    .foregroundStyle(BookLoomStyle.ink)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(24)
                    .frame(maxWidth: 620)
                    .bookLoomCardSurface()
                Spacer(minLength: 12)
                HStack {
                    Button {
                        index = max(index - 1, 0)
                    } label: {
                        Label("Previous", systemImage: "chevron.left")
                    }
                    .disabled(index == 0)

                    Spacer()

                    Button {
                        index = min(index + 1, max(questions.count - 1, 0))
                    } label: {
                        Label("Next", systemImage: "chevron.right")
                    }
                    .disabled(index >= questions.count - 1)
                }
                .buttonStyle(BookLoomProminentButtonStyle())
                .frame(maxWidth: 620)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .bookLoomScreenBackground()
            .navigationTitle(submissionTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
