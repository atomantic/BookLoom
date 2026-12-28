import SwiftUI
import SwiftData
import CloudKit
import Observation
import os
#if os(macOS)
import AppKit
#endif

private let appLogger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "App")

enum ModelContainerStorage: Equatable {
    case persistentCloudKit
    case memory
}

/// Holds Club networking until both the persistent store is ready and
/// onboarding has established the local identity used to sign snapshots.
/// Share callbacks can still queue before then; configuring their operation is
/// what allows the queue to begin mutating the model context.
struct SharingStartupGate {
    private(set) var isApplicationReady = false
    private(set) var hasStarted = false

    mutating func applicationDidBecomeReady(identityIsConfigured: Bool) -> Bool {
        isApplicationReady = true
        return identityConfigurationDidChange(isConfigured: identityIsConfigured)
    }

    mutating func identityConfigurationDidChange(isConfigured: Bool) -> Bool {
        guard isConfigured else {
            hasStarted = false
            return false
        }
        guard isApplicationReady, !hasStarted else {
            return false
        }
        hasStarted = true
        return true
    }
}

@MainActor
@Observable
final class SharingStartupState {
    var isReady = false
    @ObservationIgnored private var startup: (memberID: String, task: Task<Void, Never>)?
    @ObservationIgnored private var readyMemberID: String?

    func prepare(
        for memberID: String,
        isCurrent: @MainActor () -> Bool,
        operation: @escaping @MainActor () async -> Void
    ) async {
        // Window startup and a cold background push can arrive together.
        while let active = startup {
            await active.task.value
            if active.memberID == memberID { return }
        }
        guard isCurrent(), !isReady || readyMemberID != memberID else { return }
        isReady = false

        let task = Task { @MainActor in
            defer { startup = nil }
            await operation()
            if isReady { readyMemberID = memberID }
        }
        startup = (memberID, task)
        await task.value
    }
}

@MainActor
protocol ModelContainerBuilding {
    func makeContainer(schema: Schema, storage: ModelContainerStorage) throws -> ModelContainer
}

@MainActor
struct ProductionModelContainerFactory: ModelContainerBuilding {
    func makeContainer(schema: Schema, storage: ModelContainerStorage) throws -> ModelContainer {
        let configuration: ModelConfiguration
        switch storage {
        case .persistentCloudKit:
            configuration = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: false,
                cloudKitDatabase: .automatic
            )
        case .memory:
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        }
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}

@main
struct BookLoomApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(BookLoomAppDelegate.self) var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(BookLoomAppDelegate.self) var appDelegate
    #endif

    @State private var memberIdentity: MemberIdentity
    @State private var activeClubStore: ActiveClubStore
    @State private var goodreadsInbox: GoodreadsImportInbox
    @State private var dataResetNotice = DataResetNotice()
    private let shareAcceptance: ShareAcceptanceQueue<CKShare.Metadata>
    @State private var sharingStartupGate = SharingStartupGate()
    private let sharingStartupState: SharingStartupState
    private let acceptedShareInbox = AcceptedShareInbox.shared
    #if os(macOS)
    private let reopenMainWindowInbox = ReopenMainWindowInbox.shared
    @Environment(\.openWindow) private var openWindow
    #endif
    @AppStorage(AppAppearance.storageKey) private var appAppearanceRaw = AppAppearance.system.rawValue

    private let modelBootstrap: ModelBootstrap
    private let startupCleanup: Task<Void, Never>
    private let prepareSharing: @MainActor (String) async -> Void

    init() {
        LegacyDefaultsMigration.migrateBookLoomKeys()
        let sampleDataEnabled = AppLaunchOptions.isSampleDataEnabled
        let importInboxDefaults = sampleDataEnabled ? UserDefaults.standard : SharedImportInbox.defaults
        let goodreadsInbox = GoodreadsImportInbox(defaults: importInboxDefaults)
        let memberIdentity = MemberIdentity()
        let activeClubStore = ActiveClubStore()
        let shareAcceptance = ShareAcceptanceQueue<CKShare.Metadata>(identifier: ShareAcceptance.identifier)
        let sharingStartupState = SharingStartupState()
        self.shareAcceptance = shareAcceptance
        self.sharingStartupState = sharingStartupState
        _goodreadsInbox = State(initialValue: goodreadsInbox)
        _memberIdentity = State(initialValue: memberIdentity)
        _activeClubStore = State(initialValue: activeClubStore)

        #if DEBUG
        CloudKitSchemaPrimer.primePrivateSyncSchemaIfRequested()
        #endif

        let bootstrap = Self.makeModelBootstrap()
        modelBootstrap = bootstrap
        let container = bootstrap.container
        // Only the mirrored store can say what happened to a meeting.
        let reconcilesReminders = bootstrap.presentation != .recovery
            && !sampleDataEnabled && !Features.isRunningTests
        if reconcilesReminders {
            // Registered now, so the first import can't finish unobserved.
            MeetingReminderScheduler.reconcileAfterImports(into: container)
        }
        let cleanup = Task { @MainActor in
            guard bootstrap.presentation != .recovery else { return }

            // The author-hosted edition remains discoverable on fresh installs.
            // Existing Accelerando entries are recognized on upgrade.
            _ = try? AccelerandoBook.ensureOnShelf(context: container.mainContext)

            #if DEBUG
            await CloudKitSchemaPrimer.runIfRequested()
            #endif

            SchemaPrimeDataCleanup.removeSchemaPrimeData(from: container.mainContext)
            CoverDataCleanup.clearPersistedCoverData(in: container.mainContext)
            if !sampleDataEnabled {
                await BookLoomDataReset.retryPendingLocalCleanup(
                    memberIdentity: memberIdentity,
                    onLocalErasureComplete: {
                        activeClubStore.clearActiveClub()
                        goodreadsInbox.reset()
                    }
                )
            }
            // Hosted tests keep their own zone state in the standard defaults.
            if !Features.isRunningTests {
                SharedClubSync.sweepDeletedClubState(
                    presentation: bootstrap.presentation,
                    sampleDataEnabled: sampleDataEnabled,
                    fetchClubZones: {
                        Set(try container.mainContext.fetch(FetchDescriptor<BookClub>()).map(\.cloudZoneName))
                    }
                )
            }
            if reconcilesReminders {
                MeetingReminderScheduler.reconcileReminders(in: container, importFinished: false)
            }
            if !memberIdentity.isConfigured {
                await BookLoomDataReset.retryPendingCloudKitCleanup(context: container.mainContext)
            }
        }
        startupCleanup = cleanup

        let prepareSharing: @MainActor (String) async -> Void = { memberID in
            await cleanup.value
            await sharingStartupState.prepare(for: memberID, isCurrent: {
                Self.isCurrentSharingIdentity(memberIdentity, memberID: memberID)
            }) {
                await Self.startSharingServices(
                    for: memberID, context: container.mainContext,
                    identity: memberIdentity, queue: shareAcceptance, state: sharingStartupState
                )
            }
        }
        self.prepareSharing = prepareSharing

        let coordinator = CloudRefreshCoordinator()
        CloudKitChangeInbox.shared.configure {
            guard bootstrap.presentation != .recovery,
                  Features.cloudKitSharing,
                  memberIdentity.isConfigured else { return .noData }
            let memberID = memberIdentity.memberID
            return await coordinator.request {
                await prepareSharing(memberID)
                guard sharingStartupState.isReady,
                      Self.isCurrentSharingIdentity(memberIdentity, memberID: memberID) else { return .noData }
                return await CloudKitChangeNotifications.refreshSharedClubs(
                    in: container.mainContext,
                    localMemberID: memberID,
                    localMemberName: memberIdentity.name
                )
            }
        }
    }

    /// Stable identifier for the primary scene so it can be reopened via
    /// `openWindow(id:)` (Dock click, Show Main Window) and restored reliably.
    private static let mainWindowID = "main"

    static var modelTypes: [any PersistentModel.Type] {
        [
            BookClub.self,
            BookSubmission.self,
            LibraryBook.self,
            Rating.self,
            BookNote.self,
            ClubMeeting.self,
            MeetingRSVP.self,
            SelectionPoll.self,
            BookVote.self,
            DiscussionPrompt.self,
        ]
    }

    static let appSchema = Schema(modelTypes)

    private static func makeModelBootstrap() -> ModelBootstrap {
        // The unit-test host gets an in-memory store so it never opens the
        // unsandboxed default.store shared by other SwiftData apps on the Mac.
        ModelBootstrap.make(
            schema: appSchema,
            sampleDataEnabled: AppLaunchOptions.isSampleDataEnabled || Features.isRunningTests,
            factory: ProductionModelContainerFactory(),
            populateSampleData: AppLaunchOptions.isSampleDataEnabled ? ScreenshotSampleData.populate : { _ in }
        )
    }

    private var sharedModelContainer: ModelContainer { modelBootstrap.container }

    var body: some Scene {
        WindowGroup("BookLoom", id: Self.mainWindowID) {
            if modelBootstrap.presentation == .recovery,
               let errorMessage = modelBootstrap.errorMessage {
                ModelStoreRecoveryView(errorMessage: errorMessage)
            } else {
                RootView()
                .environment(memberIdentity)
                .environment(activeClubStore)
                .environment(goodreadsInbox)
                .environment(shareAcceptance)
                .environment(dataResetNotice)
                .environment(sharingStartupState)
                .onAppear {
                    goodreadsInbox.modelContext = sharedModelContainer.mainContext
                    #if os(macOS)
                    reopenMainWindowInbox.mainWindowDidAppear()
                    #endif
                }
                #if os(macOS)
                .onDisappear { reopenMainWindowInbox.mainWindowDidDisappear() }
                #endif
                .preferredColorScheme(AppAppearance.resolved(from: appAppearanceRaw).preferredColorScheme)
                .modifier(ScreenshotAppearanceOverride())
                .modifier(ScreenshotDynamicTypeOverride())
                #if os(macOS)
                // Gives `.windowResizability(.contentMinSize)` a concrete floor;
                // without a content minimum that modifier has nothing to derive.
                // `.topLeading` so that if content ever exceeds the window it
                // anchors to the top-left and clips off-screen at the trailing
                // edge, rather than centering and hiding the sidebar on the left.
                .frame(minWidth: 800, minHeight: 600, alignment: .topLeading)
                .modifier(ScreenshotWindowFrameOverride())
                #endif
                .onContinueUserActivity(ShareAcceptance.activityType) { activity in
                    guard Features.cloudKitSharing,
                          let metadata = ShareAcceptance.metadata(from: activity) else { return }
                    enqueueAcceptedShare(metadata)
                }
                .task {
                    await startupCleanup.value
                    guard !Task.isCancelled else { return }
                    // A cold-launch share callback may arrive before onboarding.
                    // Move it into the serial queue now, but leave that queue
                    // unconfigured so it cannot import with an empty name.
                    Self.drainAcceptedShares(identity: memberIdentity, queue: shareAcceptance)
                    if sharingStartupGate.applicationDidBecomeReady(
                        identityIsConfigured: memberIdentity.isConfigured
                    ) {
                        await prepareSharing(memberIdentity.memberID)
                    }
                }
                .onChange(of: memberIdentity.isConfigured) { _, isConfigured in
                    if !isConfigured {
                        sharingStartupState.isReady = false
                        shareAcceptance.suspend()
                    }
                    guard sharingStartupGate.identityConfigurationDidChange(
                        isConfigured: isConfigured
                    ) else { return }
                    let memberID = memberIdentity.memberID
                    Task { @MainActor in
                        await prepareSharing(memberID)
                    }
                }
                .onChange(of: acceptedShareInbox.pending.count) { _, _ in
                    Task { @MainActor in
                        Self.drainAcceptedShares(identity: memberIdentity, queue: shareAcceptance)
                    }
                }
            }
        }
        .modelContainer(sharedModelContainer)
        #if os(macOS)
        // Observe at the Scene level, not in the window content: when the last
        // window closes the content view is torn down, which is exactly the
        // Dock-reopen case this bridge handles. A Scene-level onChange survives.
        .onChange(of: reopenMainWindowInbox.reopenRequestCount) { _, _ in
            openWindow(id: Self.mainWindowID)
        }
        .defaultSize(width: 1100, height: 750)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .windowArrangement) {
                Button("Show Main Window") {
                    openWindow(id: Self.mainWindowID)
                }
                .keyboardShortcut("0", modifiers: .command)
            }
        }
        #endif

        // Separate #if: the modifiers above attach to WindowGroup, while
        // Settings is its own Scene. A merged #if puts a Scene statement after
        // a modifier chain, which the @SceneBuilder #if handling rejects.
        #if os(macOS)
        // Standard Settings scene (Cmd+,). RootView also exposes an in-app
        // Settings tab; both surface the same SettingsView intentionally so the
        // macOS-conventional menu item works without removing the tab that
        // iOS relies on.
        Settings {
            if modelBootstrap.presentation == .recovery,
               let errorMessage = modelBootstrap.errorMessage {
                ModelStoreRecoveryView(errorMessage: errorMessage)
            } else {
                SettingsView()
                    .environment(memberIdentity)
                    .environment(activeClubStore)
                    .environment(goodreadsInbox)
                    .environment(dataResetNotice)
                    .preferredColorScheme(AppAppearance.resolved(from: appAppearanceRaw).preferredColorScheme)
                    .modelContainer(sharedModelContainer)
            }
        }
        #endif
    }

    @MainActor
    private static func startSharingServices(
        for memberID: String,
        context: ModelContext,
        identity: MemberIdentity,
        queue: ShareAcceptanceQueue<CKShare.Metadata>,
        state: SharingStartupState
    ) async {
        guard isCurrentSharingIdentity(identity, memberID: memberID) else { return }
        await BookLoomDataReset.retryPendingCloudKitCleanup(context: context)
        guard isCurrentSharingIdentity(identity, memberID: memberID) else { return }

        drainAcceptedShares(identity: identity, queue: queue)
        queue.configure { metadata in
            guard isCurrentSharingIdentity(identity, memberID: memberID) else { throw CancellationError() }
            do {
                return try await ShareAcceptance.handleAccept(
                    metadata: metadata,
                    context: context,
                    localMemberID: memberID,
                    localMemberName: identity.name
                )
            } catch {
                appLogger.error("⚠️ Share accept failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
        await queue.waitForActiveOperation()
        guard isCurrentSharingIdentity(identity, memberID: memberID) else { return }
        await restoreAcceptedShares(context: context, identity: identity)
        guard isCurrentSharingIdentity(identity, memberID: memberID) else { return }
        await CloudKitChangeNotifications.configureIfNeeded()
        guard isCurrentSharingIdentity(identity, memberID: memberID) else { return }
        await SharedClubSync.synchronizeSharedClubs(
            in: context, localMemberID: memberID, localMemberName: identity.name
        )
        guard isCurrentSharingIdentity(identity, memberID: memberID) else { return }
        state.isReady = true
    }

    @MainActor
    private static func isCurrentSharingIdentity(_ identity: MemberIdentity, memberID: String) -> Bool {
        identity.isConfigured && identity.memberID == memberID
            && !UserDefaults.standard.bool(forKey: BookLoomDataReset.pendingLocalCleanupKey)
    }

    @MainActor
    private static func drainAcceptedShares(
        identity: MemberIdentity,
        queue: ShareAcceptanceQueue<CKShare.Metadata>
    ) {
        let pending = AcceptedShareInbox.shared.drain()
        guard Features.cloudKitSharing else {
            if !pending.isEmpty {
                appLogger.info("Share acceptance is unavailable; discarded \(pending.count, privacy: .public) pending callback(s)")
            }
            return
        }
        if !identity.isConfigured {
            queue.suspend()
        }
        for metadata in pending where !queue.enqueue(metadata) {
            appLogger.debug("Ignored duplicate share-acceptance callback")
        }
    }

    @MainActor
    private func enqueueAcceptedShare(_ metadata: CKShare.Metadata) {
        // A platform callback can arrive before SwiftUI delivers the identity change.
        if !memberIdentity.isConfigured {
            shareAcceptance.suspend()
        }
        if !shareAcceptance.enqueue(metadata) {
            appLogger.debug("Ignored duplicate share-acceptance callback")
        }
    }

    @MainActor
    private static func restoreAcceptedShares(context: ModelContext, identity: MemberIdentity) async {
        guard Features.cloudKitSharing, identity.isConfigured else { return }
        let localMemberID = identity.memberID
        do {
            // Clubs already in the store are synchronized by `SharedClubSync`.
            let localClubs = (try? context.fetch(FetchDescriptor<BookClub>())) ?? []
            let skippingZoneKeys = CloudKitSharingService.restorationSkipKeys(
                for: localClubs,
                pendingCleanups: BookLoomDataReset.loadPendingCleanups()
            )
            let acceptedShares = try await CloudKitSharingService.shared.restoreAcceptedShares(
                skippingZoneKeys: skippingZoneKeys
            )
            for info in acceptedShares {
                do {
                    _ = try await ShareAcceptance.restoreAcceptedShare(
                        info,
                        context: context,
                        localMemberID: localMemberID,
                        localMemberName: identity.name,
                        mayImport: {
                            // A reset can commit while discovery or a publish is in flight.
                            guard identity.isConfigured, identity.memberID == localMemberID,
                                  !UserDefaults.standard.bool(forKey: BookLoomDataReset.pendingLocalCleanupKey)
                            else { return false }
                            let pendingKeys = CloudKitSharingService.restorationSkipKeys(
                                for: [],
                                pendingCleanups: BookLoomDataReset.loadPendingCleanups()
                            )
                            let zoneID = CKRecordZone.ID(zoneName: info.zoneName, ownerName: info.ownerUserRecordName)
                            return CloudKitSharingService.shouldRestore(zoneID, skippingZoneKeys: pendingKeys)
                        }
                    )
                } catch is CancellationError {
                    continue
                } catch {
                    appLogger.error("⚠️ Restoring shared club \(info.zoneName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            // A temporary shared-database failure should not block the app. The
            // existing local rows and the normal refresh path remain available,
            // and a later launch can retry zone discovery.
            appLogger.error("⚠️ Accepted shared-club discovery failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

struct ModelBootstrap {
    enum Presentation: Equatable {
        case library
        case recovery
    }

    let container: ModelContainer
    let errorMessage: String?

    var presentation: Presentation {
        errorMessage == nil ? .library : .recovery
    }

    @MainActor
    static func make(
        schema: Schema,
        sampleDataEnabled: Bool,
        factory: any ModelContainerBuilding,
        populateSampleData: (ModelContainer) -> Void = { _ in }
    ) -> ModelBootstrap {
        if sampleDataEnabled {
            do {
                let container = try factory.makeContainer(schema: schema, storage: .memory)
                populateSampleData(container)
                return ModelBootstrap(container: container, errorMessage: nil)
            } catch {
                fatalError("Failed to create sample ModelContainer: \(error)")
            }
        }

        do {
            return ModelBootstrap(
                container: try factory.makeContainer(schema: schema, storage: .persistentCloudKit),
                errorMessage: nil
            )
        } catch {
            appLogger.fault("ModelContainer init failed: \(error.localizedDescription, privacy: .public)")
            // A temporary container exists only so SwiftUI can render the
            // blocking recovery screen. RootView is never mounted, preventing
            // edits that would appear to save but disappear on relaunch.
            do {
                return ModelBootstrap(
                    container: try factory.makeContainer(schema: schema, storage: .memory),
                    errorMessage: error.localizedDescription
                )
            } catch let fallbackError {
                fatalError("Failed to create ModelContainer: \(fallbackError) (original error: \(error))")
            }
        }
    }
}

private struct ModelStoreRecoveryView: View {
    let errorMessage: String

    var body: some View {
        ContentUnavailableView {
            Label("BookLoom couldn't open your library", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text("Your library is unavailable because its database could not be opened. Quit BookLoom, make sure this device has free storage and iCloud Drive is available, then reopen the app.\n\n\(errorMessage)")
        }
        .padding(32)
    }
}

#if os(macOS)
private struct ScreenshotWindowFrameOverride: ViewModifier {
    func body(content: Content) -> some View {
        content.task {
            guard AppLaunchOptions.screenshotRoute != nil else { return }
            // Let the window finish materializing before we reposition it.
            try? await Task.sleep(for: .milliseconds(300))
            guard let screen = NSScreen.main,
                  let window = NSApplication.shared.windows.first(where: { $0.isVisible }) else {
                return
            }

            let visibleFrame = screen.visibleFrame
            let size = NSSize(width: 1440, height: 900)
            let origin = NSPoint(
                x: visibleFrame.midX - size.width / 2,
                y: visibleFrame.maxY - size.height
            )

            window.setFrame(NSRect(origin: origin, size: size), display: true)
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}
#endif

/// Keeps App Store screenshot captures independent from the simulator or
/// developer device appearance setting.
private struct ScreenshotAppearanceOverride: ViewModifier {
    func body(content: Content) -> some View {
        if AppLaunchOptions.screenshotRoute != nil {
            content.preferredColorScheme(.light)
        } else {
            content
        }
    }
}

/// Applies the `-screenshotDynamicType <size>` launch arg as a `dynamicTypeSize`
/// override. No-op when the arg is absent or unrecognized so the user's system
/// setting wins in production.
private struct ScreenshotDynamicTypeOverride: ViewModifier {
    private let resolvedSize: DynamicTypeSize? = .fromScreenshotArgument(AppLaunchOptions.screenshotDynamicType)

    func body(content: Content) -> some View {
        if let resolvedSize {
            content.dynamicTypeSize(resolvedSize)
        } else {
            content
        }
    }
}
