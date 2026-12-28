import SwiftUI
import SwiftData

/// Club-level management page. Replaces the per-book-tab "Members" drill-down
/// so the Books tab can stay focused on books. Surfaces club-as-a-whole
/// concerns: editing the club name, member roster + admin status, sharing
/// invites, and deleting the club.
struct ClubManagementView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(MemberIdentity.self) private var memberIdentity
    @Environment(ActiveClubStore.self) private var activeClubStore
    @Bindable var club: BookClub

    @State private var draftName = SyncedDraft("")
    @State private var nameSaved: Bool = false
    @State private var showingInvite = false
    @State private var showingDeleteConfirmation = false
    @State private var isDeleting = false
    @State private var isRemoved = false
    @State private var isRemovingMember = false
    @State private var memberPendingRemoval: ClubMemberDigest? = nil
    @State private var adminErrorMessage: String? = nil

    var body: some View {
        ClubModelDetail(club, isRemoved: isRemoved) {
            detail
        }
    }

    private var detail: some View {
        let members = club.memberDigests
        let unnamedCount = max(0, club.displayedMemberCount - members.count)
        let localID = memberIdentity.memberID
        let canManageClub = club.isOwner || club.isAdmin(memberID: localID)
        let canDelete = club.isOwner
        let canManageAdmins = club.isOwner
        let canInvite = club.isOwner

        return List {
            Section {
                ClubInfoCard(
                    club: club,
                    draftName: $draftName.value,
                    nameSaved: nameSaved,
                    canEditName: canManageClub,
                    saveDisabled: !canManageClub || draftName.value.trimmedOrNil.map { $0 == club.name } ?? true,
                    onSaveName: saveName
                )
            } header: {
                SectionTitle(title: "Club")
            }
            .bookLoomListRow()

            Section {
                if members.isEmpty && unnamedCount == 0 {
                    InlineEmptyState(
                        systemImage: "person.2.fill",
                        title: "No Members Yet",
                        message: "Accepted members appear here as the club syncs."
                    )
                } else {
                    ForEach(members) { member in
                        ClubMemberRow(
                            member: member,
                            isCreator: isCreator(member),
                            isAdmin: member.memberIDs.contains(where: club.isAdmin),
                            canToggleAdmin: canToggleAdmin(for: member, canManage: canManageAdmins),
                            canRemove: !isRemovingMember && canRemoveMember(member, canManage: canManageAdmins),
                            adminToggle: { newValue in
                                toggleAdmin(member: member, isAdmin: newValue)
                            },
                            onRemove: { memberPendingRemoval = member }
                        )
                    }

                    ForEach(0..<unnamedCount, id: \.self) { _ in
                        UnnamedMemberRow()
                    }
                }
            } header: {
                SectionTitle(title: "Members", detail: "\(club.displayedMemberCount)")
            }
            .bookLoomListRow()

            Section {
                if canInvite {
                    Button {
                        showingInvite = true
                    } label: {
                        Label("Invite Members", systemImage: "person.2.fill")
                            .symbolRenderingMode(.monochrome)
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(BookLoomProminentButtonStyle())
                    .bookLoomActionWidth()

                    PermissionsHelpRow(message: "Toggle admin to let a member rename the club. The creator remains the only person who can privately invite or remove members, manage admins, or delete the club.")
                } else {
                    PermissionsHelpRow(
                        message: canManageClub
                            ? "You're an admin and can rename the club. Private invitations, member removal, and admin permissions remain creator-only."
                            : "The creator manages private invitations, member removal, and admin permissions."
                    )
                }
            } header: {
                SectionTitle(title: "Permissions")
            }
            .bookLoomListRow()

            Section {
                ClubDeleteCard(
                    canDelete: canDelete,
                    clubName: club.name,
                    shareIsActive: club.shareIsActive,
                    isDeleting: isDeleting,
                    onTapDelete: { showingDeleteConfirmation = true }
                )
            } header: {
                SectionTitle(title: canDelete ? "Delete Club" : "Leave Club")
            }
            .bookLoomListRow()
        }
        .bookLoomListStyle()
        .scrollContentBackground(.hidden)
        .bookLoomScreenBackground()
        .navigationTitle("Manage Club")
        .bookLoomNavigationBar()
        .sheet(isPresented: $showingInvite) {
            if club.isAttachedToContext {
                InviteView(club: club)
            }
        }
        .confirmationDialog(
            canDelete ? "Delete \(club.name)?" : "Leave \(club.name)?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(canDelete ? "Delete Club" : "Leave Club", role: .destructive) {
                deleteClub()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if canDelete {
                Text(club.shareIsActive
                    ? "This removes the club and its proposals, meetings, votes, ratings, and notes from your devices via iCloud, and from everyone you've shared it with."
                    : "This removes the club and its proposals, meetings, votes, ratings, and notes from this device and your other iCloud devices.")
            } else {
                Text(ClubLeaveWarning.message())
            }
        }
        .confirmationDialog(
            "Remove member?",
            isPresented: Binding(
                get: { memberPendingRemoval != nil },
                set: { if !$0 { memberPendingRemoval = nil } }
            ),
            presenting: memberPendingRemoval,
            actions: { target in
                Button("Remove \(target.name)", role: .destructive) {
                    removeMember(target)
                }
                .disabled(isRemovingMember)
                Button("Cancel", role: .cancel) {}
            },
            message: { _ in
                Text("Removing this member revokes their iCloud access and clears their books, meetings, polls, custom prompts, ratings, notes, votes, and RSVPs for everyone. It also removes group activity attached to items they created.")
            }
        )
        .alert(
            "Something went wrong",
            isPresented: .presence(of: $adminErrorMessage),
            presenting: adminErrorMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .onChange(of: club.name, initial: true) { _, name in
            draftName.load(name)
        }
        .task {
            guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
            ClubAdminService.backfillCreatorIfNeeded(club, context: context, localMemberID: memberIdentity.memberID)
        }
    }

    private func isCreator(_ member: ClubMemberDigest) -> Bool {
        member.memberIDs.contains(where: club.isCreator)
    }

    private func canToggleAdmin(for member: ClubMemberDigest, canManage: Bool) -> Bool {
        guard canManage else { return false }
        // Name-keyed digests have no MemberIdentity.memberID, so admin status
        // would never round-trip through CloudKit.
        guard !member.isNameOnly, !member.isFormerMember else { return false }
        if isCreator(member) { return false }
        return true
    }

    private func canRemoveMember(_ member: ClubMemberDigest, canManage: Bool) -> Bool {
        guard canManage else { return false }
        guard !member.isNameOnly, !member.isFormerMember else { return false }
        if isCreator(member) { return false }
        let localRelated = club.relatedMemberIDs(to: memberIdentity.memberID)
        if !member.memberIDs.isDisjoint(with: localRelated) { return false }
        return true
    }

    private func removeMember(_ member: ClubMemberDigest) {
        guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        guard !isRemovingMember else { return }
        isRemovingMember = true
        Task { @MainActor in
            defer { isRemovingMember = false }
            guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
            do {
                try await ClubAdminService.removeMember(
                    member.id,
                    from: club,
                    context: context,
                    localMemberID: memberIdentity.memberID,
                    localMemberName: memberIdentity.name
                )
            } catch {
                adminErrorMessage = "BookLoom couldn't finish removing this member. Check your connection and try again to complete revoking access and clearing their club data."
            }
        }
    }

    private func toggleAdmin(member: ClubMemberDigest, isAdmin: Bool) {
        guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        do {
            try ClubAdminService.setAdmin(
                isAdmin,
                memberID: member.id,
                in: club,
                context: context,
                localMemberID: memberIdentity.memberID,
                localMemberName: memberIdentity.name
            )
        } catch {
            adminErrorMessage = "Couldn't update admin status. Your changes weren't saved — please try again."
        }
    }

    private func saveName() {
        guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        do {
            guard try ClubAdminService.rename(
                club,
                to: draftName.value,
                context: context,
                localMemberID: memberIdentity.memberID,
                localMemberName: memberIdentity.name
            ) else { return }
            draftName.reset(club.name)
            nameSaved = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                await MainActor.run { nameSaved = false }
            }
        } catch {
            adminErrorMessage = "Couldn't rename the club. Your changes weren't saved — please try again."
        }
    }

    private func deleteClub() {
        guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        guard !isDeleting else { return }
        isDeleting = true
        let deletingOwnedClub = club.isOwner
        Task { @MainActor in
            guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
            do {
                try await ClubAdminService.deleteClub(
                    club,
                    context: context,
                    localMemberID: memberIdentity.memberID,
                    activeClubStore: activeClubStore
                )
                isRemoved = true
                dismiss()
            } catch {
                isDeleting = false
                adminErrorMessage = deletingOwnedClub
                    ? "BookLoom couldn't finish removing this club. It remains on this device — check your connection and try again."
                    : "BookLoom couldn't finish leaving this club. It remains on this device — check your connection and try again."
            }
        }
    }
}

private struct ClubInfoCard: View {
    @Bindable var club: BookClub
    @Binding var draftName: String
    let nameSaved: Bool
    let canEditName: Bool
    let saveDisabled: Bool
    let onSaveName: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                BrandBadge(size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(club.name)
                        .font(.headline.bold())
                        .foregroundStyle(BookLoomStyle.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Label(sharing.label, systemImage: sharing.icon)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            if canEditName {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Club Name")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(BookLoomStyle.ink)
                    HStack(spacing: 8) {
                        TextField("Club name", text: $draftName)
                            #if os(iOS)
                            .textInputAutocapitalization(.words)
                            #endif
                            .textFieldStyle(.roundedBorder)
                            .submitLabel(.done)
                            .onSubmit(onSaveName)

                        Button(action: onSaveName) {
                            Label(
                                nameSaved ? "Saved" : "Save",
                                systemImage: nameSaved ? "checkmark.circle.fill" : "checkmark.circle"
                            )
                        }
                        .buttonStyle(BookLoomProminentButtonStyle(tint: nameSaved ? .green : BookLoomStyle.plum))
                        .disabled(saveDisabled)
                    }
                }
            } else {
                Text("Only the club creator or an admin can rename the club.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .bookLoomCard(padding: 12)
    }

    private var sharing: (label: String, icon: String) {
        if !club.isOwner {
            return ("Shared with you", "person.2.fill")
        }
        return club.shareIsActive
            ? ("Sharing enabled", "icloud.fill")
            : ("Owner only", "person.crop.circle.fill")
    }
}

private struct ClubDeleteCard: View {
    let canDelete: Bool
    let clubName: String
    let shareIsActive: Bool
    let isDeleting: Bool
    let onTapDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(role: .destructive, action: onTapDelete) {
                HStack(spacing: 8) {
                    if isDeleting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Label(buttonTitle, systemImage: "trash.fill")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(BookLoomProminentButtonStyle(tint: BookLoomStyle.coral))
            .bookLoomActionWidth()
            .disabled(isDeleting)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bookLoomCard(padding: 12)
    }

    private var buttonTitle: String {
        if isDeleting {
            return canDelete ? "Deleting…" : "Leaving…"
        }
        return canDelete ? "Delete Club" : "Leave Club"
    }

    private var message: String {
        canDelete
            ? (shareIsActive
                ? "Permanently removes “\(clubName)” from your devices via iCloud, and from everyone you've shared it with. This can't be undone."
                : "Permanently removes “\(clubName)” from this device and your other iCloud devices. This can't be undone.")
            : ClubLeaveWarning.message(for: clubName)
    }
}

enum ClubLeaveWarning {
    static func message(for clubName: String? = nil) -> String {
        let clubDescription = clubName.map { "“\($0)”" } ?? "the club"
        return "Leaving removes \(clubDescription) from this device and leaves its iCloud share. The club stays open for remaining members. When it syncs, everything you added—including books, meetings, polls, prompts, ratings, notes, votes, and RSVPs—will be removed for everyone, along with activity attached to items you added."
    }
}

private struct ClubMemberRow: View {
    let member: ClubMemberDigest
    let isCreator: Bool
    let isAdmin: Bool
    let canToggleAdmin: Bool
    let canRemove: Bool
    let adminToggle: @MainActor (Bool) -> Void
    let onRemove: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isCreator ? "crown.fill" : "person.crop.circle.fill")
                .font(.title3)
                .foregroundStyle(isCreator ? BookLoomStyle.gold : BookLoomStyle.indigo)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(member.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BookLoomStyle.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(activityLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            roleControl

            if canRemove {
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "person.fill.xmark")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(BookLoomStyle.coral)
                .accessibilityLabel("Remove \(member.name)")
            }
        }
        .bookLoomCard(padding: 10)
    }

    @ViewBuilder
    private var roleControl: some View {
        if isCreator {
            TintedCapsuleLabel(
                text: "Creator",
                tint: BookLoomStyle.gold,
                systemImage: "crown.fill"
            )
        } else if canToggleAdmin {
            HStack(spacing: 8) {
                Text("Admin")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BookLoomStyle.ink)
                Toggle(
                    "Admin",
                    isOn: Binding(
                        get: { isAdmin },
                        set: { newValue in adminToggle(newValue) }
                    )
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(BookLoomStyle.indigo)
            }
            .accessibilityElement(children: .combine)
        } else if isAdmin {
            TintedCapsuleLabel(
                text: "Admin",
                tint: BookLoomStyle.indigo,
                systemImage: "checkmark.shield.fill"
            )
        } else {
            EmptyView()
        }
    }

    private var activityLabel: String {
        switch member.activityCount {
        case 0: return "Joined"
        case 1: return "1 club activity"
        default: return "\(member.activityCount) club activities"
        }
    }
}

private struct UnnamedMemberRow: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text("Accepted Member")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BookLoomStyle.ink)
                Text("Name appears after club activity")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .bookLoomCard(padding: 10)
    }
}

private struct PermissionsHelpRow: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(BookLoomStyle.plum)
                .frame(width: 28)

            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .bookLoomCard(padding: 10)
    }
}
