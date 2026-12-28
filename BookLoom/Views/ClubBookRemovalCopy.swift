import Foundation

/// Confirmation copy for actions that remove a club book for every member.
/// Shared by every confirmation that removes a book from a club so the
/// wording stays identical wherever the action is offered.
enum ClubBookRemovalCopy {
    static let moveToImportsMessage = "This removes the book from the club for every member, along with everyone's ratings, notes and discussion prompts. Adding it again from Imports won't bring them back."

    static let deleteProposalMessage = "This removes the proposal from the club for every member, along with everyone's ratings, notes and discussion prompts. This can't be undone."
}
