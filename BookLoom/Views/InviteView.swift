import SwiftUI
import SwiftData
import CloudKit

/// The slice of `CloudKitSharingService` the invite flow depends on. Injecting
/// it lets previews/tests stub sharing without a provisioned CloudKit container.
@MainActor
protocol ClubSharingProviding {
    func createOrFetchShare(for club: BookClub, context: ModelContext, ownerMemberID: String, ownerName: String) async throws -> CKShare
    func migrateShareToPrivate(_ share: CKShare, for club: BookClub) async throws -> CKShare
    func stoppedZoneHasRemoteShare(zoneName: String) async throws -> Bool
    func deleteStoppedSharedZone(zoneName: String) async throws
    func cloudKitContainer() -> CKContainer
}

extension CloudKitSharingService: ClubSharingProviding {}

@MainActor
enum ClubSharingState {
    static func recordSavedShare(
        _ share: CKShare,
        for club: BookClub,
        context: ModelContext,
        save: (() throws -> Void)? = nil
    ) throws {
        guard club.isAttachedToContext else { return }
        club.shareIsActive = true
        club.shareAwaitingInitialSync = false
        club.shareParticipantCount = max(
            1,
            share.participants.filter {
                $0.role == .owner || $0.acceptanceStatus == .accepted
            }.count
        )
        try context.saveOrRollback(save)
        SharedClubSync.cancelStoppedZoneCleanup(club.cloudZoneName)
    }

    static func recordStoppedSharing(
        for club: BookClub,
        context: ModelContext,
        localMemberID: String = "",
        defaults: UserDefaults = .standard,
        save: (() throws -> Void)? = nil
    ) throws {
        guard club.isAttachedToContext else { return }
        guard club.isOwner else { throw SharingError.notOwner }
        // Write the retry marker before committing so startup can verify
        // iCloud's sharing state if the app exits before the local save.
        SharedClubSync.recordStoppedZone(club.cloudZoneName, defaults: defaults)
        club.shareIsActive = false
        club.shareAwaitingInitialSync = false
        club.shareParticipantCount = 1
        club.inviteURLString = ""
        club.lastSharedSnapshotAt = nil
        club.publishedWrapData = nil
        MemberShareSnapshotStore.keepFormerMemberRows(in: club, context: context, localMemberID: localMemberID)
        try context.saveOrRollback(save)
        SharedClubSync.clearLocalZoneSyncState(zoneName: club.cloudZoneName)
    }
}

/// Sheet presented when the owner taps "Invite Members". Splits behavior
/// between the native iOS controller and macOS private-recipient share picker.
/// When `Features.cloudKitSharing` is off, shows a "coming soon" placeholder
/// and never touches CloudKit.
struct InviteView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(MemberIdentity.self) private var memberIdentity
    @Bindable var club: BookClub

    private let sharingService: ClubSharingProviding

    @State private var share: CKShare? = nil
    @State private var loadError: InviteLoadError? = nil
    @State private var isLoading: Bool = false
    @State private var showingMigrationConfirmation = false
    @State private var didStopSharing = false
    @State private var controllerErrorMessage: String?

    init(club: BookClub, sharingService: ClubSharingProviding = CloudKitSharingService.shared) {
        self.club = club
        self.sharingService = sharingService
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Invite Members")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                .task { await loadShare() }
                .confirmationDialog(
                    "Make invitations private?",
                    isPresented: $showingMigrationConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Migrate and Re-invite Members", role: .destructive) {
                        Task { await migrateLegacyShare() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Anyone currently joined through the public link will be disconnected and must be invited again by name, email address, or phone number. Their contributions will be hidden from the club until they accept a new private invitation. Their published iCloud records are retained for re-import when they rejoin.")
                }
                .alert(
                    "Couldn't Update Sharing",
                    isPresented: .presence(of: $controllerErrorMessage),
                    presenting: controllerErrorMessage
                ) { _ in
                    Button("OK", role: .cancel) {}
                } message: { message in
                    Text(message)
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !club.isAttachedToContext {
            EmptyView()
        } else if !Features.cloudKitSharing {
            comingSoonView
        } else if !club.isOwner {
            InviteStatusView(
                systemImage: "lock.fill",
                title: "Invitations are creator only",
                message: "Ask the club creator to invite each new member privately through iCloud."
            )
        } else if didStopSharing {
            InviteStatusView(
                systemImage: "person.crop.circle.fill",
                title: "Sharing Stopped",
                message: "This club is now owner-only. Previous participants no longer have access."
            )
        } else if let loadError {
            errorView(loadError)
        } else if let share {
            shareView(share)
        } else {
            PreparingInviteView()
        }
    }

    private func errorView(_ error: InviteLoadError) -> some View {
        VStack(spacing: 12) {
            Image(systemName: error.systemImage)
                .font(.largeTitle)
                .foregroundStyle(error.tint)
            Text(error.title)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            Text(error.body)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
            if let hint = error.actionHint {
                Text(hint)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
            }
            Button {
                Task { await loadShare(force: true) }
            } label: {
                Label("Try Again", systemImage: "arrow.clockwise")
            }
            .buttonStyle(BookLoomProminentButtonStyle())
            .controlSize(.large)
            .disabled(isLoading)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bookLoomScreenBackground()
    }

    private var comingSoonView: some View {
        VStack(spacing: 12) {
            Image(systemName: "icloud.and.arrow.up")
                .font(.largeTitle)
                .foregroundStyle(.tint)
            Text("Coming Soon")
                .font(.title2.bold())
            Text("Group sharing via iCloud is being set up. This invite flow will light up in a future build.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bookLoomScreenBackground()
    }

    @ViewBuilder
    private func shareView(_ share: CKShare) -> some View {
        if share.publicPermission != .none {
            LegacyShareMigrationView(
                clubName: club.name,
                isLoading: isLoading,
                onMigrate: { showingMigrationConfirmation = true }
            )
        } else {
            #if os(iOS)
            CloudSharingControllerView(
                share: share,
                container: sharingService.cloudKitContainer(),
                onSaveFailure: { shareSaveFailed($0) },
                onShareSaved: { shareSaved($0) },
                onSharingStopped: { sharingStopped() }
            )
            .ignoresSafeArea()
            #else
            MacCloudSharingPickerView(
                clubName: club.name,
                share: share,
                container: sharingService.cloudKitContainer(),
                onSaveFailure: { shareSaveFailed($0) },
                onShareSaved: { shareSaved($0) },
                onSharingStopped: { sharingStopped() }
            )
            .frame(minWidth: 460, minHeight: 300)
            #endif
        }
    }

    private func shareSaveFailed(_ error: Error) {
        controllerErrorMessage = InviteLoadError.from(error).body
    }

    private func shareSaved(_ savedShare: CKShare) {
        guard club.isAttachedToContext, !didStopSharing else { return }
        do {
            try ClubSharingState.recordSavedShare(savedShare, for: club, context: context)
            share = savedShare
        } catch {
            controllerErrorMessage = "The invitation was saved in iCloud, but BookLoom couldn't update its local sharing status. Close this sheet and try again."
        }
    }

    private func sharingStopped() {
        guard club.isAttachedToContext else { return }
        do {
            try ClubSharingState.recordStoppedSharing(
                for: club, context: context, localMemberID: memberIdentity.memberID
            )
            share = nil
            didStopSharing = true
            let zoneName = club.cloudZoneName
            Task {
                do {
                    try await SharedClubSync.deleteStoppedZoneIfNeeded(
                        zoneName: zoneName,
                        context: context,
                        hasRemoteShare: { try await sharingService.stoppedZoneHasRemoteShare(zoneName: $0) },
                        deleteZone: { try await sharingService.deleteStoppedSharedZone(zoneName: $0) }
                    )
                } catch {
                    controllerErrorMessage = "Sharing stopped. BookLoom will retry removing the club’s shared iCloud data the next time it opens."
                }
            }
        } catch {
            controllerErrorMessage = "iCloud stopped sharing, but BookLoom couldn't save that status locally. Close this sheet and reopen the club."
        }
    }

    private func loadShare(force: Bool = false) async {
        guard Features.cloudKitSharing, club.isAttachedToContext, club.isOwner else { return }
        guard force || share == nil else { return }
        isLoading = true
        loadError = nil
        if force {
            share = nil
        }
        defer { isLoading = false }
        do {
            let s = try await sharingService.createOrFetchShare(
                for: club,
                context: context,
                ownerMemberID: memberIdentity.memberID,
                ownerName: memberIdentity.name
            )
            guard club.isAttachedToContext else { return }
            try context.saveOrRollback()
            self.share = s
        } catch {
            guard club.isAttachedToContext else { return }
            self.loadError = InviteLoadError.from(error)
        }
    }

    private func migrateLegacyShare() async {
        guard club.isAttachedToContext, let share else { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let migratedShare = try await sharingService.migrateShareToPrivate(share, for: club)
            guard club.isAttachedToContext else { return }
            try context.saveOrRollback()
            self.share = migratedShare
        } catch {
            guard club.isAttachedToContext else { return }
            loadError = InviteLoadError.from(error)
        }
    }
}

/// Categorized error states for the invite flow. Each case produces user-actionable
/// copy explaining what to do — never raw `localizedDescription` strings, since the
/// CKError messages ("Account temporarily unavailable due to bad or missing auth token")
/// are useless to a non-developer.
enum InviteLoadError: Equatable {
    case notSignedIntoICloud
    case iCloudDriveOff
    case networkUnavailable
    case productionSchemaMissing
    case other(String)

    static func from(_ error: Error) -> InviteLoadError {
        let diagnostic = CloudKitErrorDescriber.describe(error)
        let message = diagnostic.lowercased()
        if message.contains(productionSchemaMarker) {
            return .productionSchemaMissing
        }

        // CloudKit batch operations wrap the actionable cause in per-record
        // errors. Inspect those alongside the outer error before using text
        // heuristics or exposing an unknown diagnostic.
        let candidates = expandedErrors(error)
        if candidates.contains(where: isNotAuthenticatedError) {
            return .notSignedIntoICloud
        }
        if candidates.contains(where: isAccountTemporarilyUnavailableError) {
            return .iCloudDriveOff
        }
        if candidates.contains(where: isNetworkFailure) {
            return .networkUnavailable
        }

        if let sharingError = error as? SharingError, let description = sharingError.errorDescription {
            return .other(description)
        }
        // Heuristic fallback: the wording "auth token" / "temporarily unavailable"
        // shows up in messages even when the code path doesn't expose CKErrorDomain.
        if message.contains("auth token") || message.contains("temporarily unavailable") {
            return .iCloudDriveOff
        }
        if message.contains("not authenticated") || message.contains("not signed in") {
            return .notSignedIntoICloud
        }
        return .other(diagnostic)
    }

    private static func expandedErrors(_ error: Error) -> [Error] {
        let nsError = error as NSError
        let nested = (nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error])?
            .values.flatMap { expandedErrors($0) } ?? []
        return [error] + nested
    }

    private static func isNotAuthenticatedError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == CKErrorDomain && nsError.code == CKError.notAuthenticated.rawValue
    }

    private static func isAccountTemporarilyUnavailableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == CKErrorDomain && nsError.code == CKError.accountTemporarilyUnavailable.rawValue
    }

    private static func isNetworkFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == CKErrorDomain {
            return nsError.code == CKError.networkUnavailable.rawValue || nsError.code == CKError.networkFailure.rawValue
        }
        guard nsError.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorTimedOut
        ].contains(nsError.code)
    }

    static let productionSchemaMarker = "cannot create new type cloudkit.share in production schema"

    var systemImage: String {
        switch self {
        case .notSignedIntoICloud: return "icloud.slash"
        case .iCloudDriveOff: return "icloud.and.arrow.down"
        case .networkUnavailable: return "wifi.slash"
        case .productionSchemaMissing: return "icloud.and.arrow.up"
        case .other: return "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .productionSchemaMissing, .other: return BookLoomStyle.coral
        default: return BookLoomStyle.indigo
        }
    }

    var title: String {
        switch self {
        case .notSignedIntoICloud: return "Sign in to iCloud"
        case .iCloudDriveOff: return "Turn on iCloud Drive"
        case .networkUnavailable: return "No internet connection"
        case .productionSchemaMissing: return "CloudKit setup needed"
        case .other: return "Couldn't prepare invite"
        }
    }

    var body: String {
        switch self {
        case .notSignedIntoICloud:
            return "BookLoom needs an iCloud account to share clubs across devices and people."
        case .iCloudDriveOff:
            return "BookLoom uses iCloud to sync your book clubs, so iCloud Drive needs to be enabled."
        case .networkUnavailable:
            return "Connect to Wi-Fi or cellular and try again."
        case .productionSchemaMissing:
            return "The production CloudKit schema does not include iCloud sharing yet."
        case .other(let detail):
            return detail
        }
    }

    var actionHint: String? {
        switch self {
        case .notSignedIntoICloud:
            #if os(macOS)
            return "Open System Settings and sign in with your Apple Account, then come back."
            #else
            return "Open Settings and sign in with your Apple Account, then come back."
            #endif
        case .iCloudDriveOff:
            #if os(macOS)
            return "Open System Settings → Apple Account → iCloud, turn on iCloud Drive, then come back."
            #else
            return "Open Settings → Apple Account → iCloud, turn on iCloud Drive, then come back."
            #endif
        case .productionSchemaMissing:
            return "Run a Development build once, create an invite, then deploy schema changes in CloudKit Console."
        case .networkUnavailable, .other:
            return nil
        }
    }
}

private struct LegacyShareMigrationView: View {
    let clubName: String
    let isLoading: Bool
    let onMigrate: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.tint)
                Text("Secure \"\(clubName)\" Invitations")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text("This club still uses a legacy public link. Migrate it before inviting anyone else so only people the creator specifies can join and write club data.")
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: onMigrate) {
                    Label("Migrate to Private Invitations", systemImage: "lock.fill")
                }
                .buttonStyle(BookLoomProminentButtonStyle())
                .disabled(isLoading)
                Text("Existing members will need a new private invitation. Their contributions will be hidden until they accept it, then return automatically.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bookLoomScreenBackground()
    }
}

private struct InviteStatusView: View {
    let systemImage: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.largeTitle)
                .foregroundStyle(.tint)
            Text(title)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bookLoomScreenBackground()
    }
}

private struct PreparingInviteView: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            VStack(spacing: 6) {
                Text("Preparing Invite")
                    .font(.title3.bold())
                    .foregroundStyle(BookLoomStyle.ink)
                Text("Creating a private iCloud share for this club.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bookLoomScreenBackground()
    }
}
