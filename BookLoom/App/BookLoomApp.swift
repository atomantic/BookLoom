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

    @State private var memberIdentity = MemberIdentity()
    @State private var activeClubStore = ActiveClubStore()
    @State private var goodreadsInbox: GoodreadsImportInbox
    @State private var shareAcceptance = ShareAcceptanceQueue<CKShare.Metadata>(
        identifier: ShareAcceptance.identifier
    )
    @State private var sharingStartupGate = SharingStartupGate()
    @State private var sharingStartupState = SharingStartupState()
    private let acceptedShareInbox = AcceptedShareInbox.shared
    private let cloudKitChangeInbox = CloudKitChangeInbox.shared
    #if os(macOS)
    private let reopenMainWindowInbox = ReopenMainWindowInbox.shared
    @Environment(\.openWindow) private var openWindow
    #endif
    @AppStorage(AppAppearance.storageKey) private var appAppearanceRaw = AppAppearance.system.rawValue
    private let cloudRefreshCoordinator = CloudRefreshCoordinator()

    private let modelBootstrap: ModelBootstrap

    init() {
        LegacyDefaultsMigration.migrateBookLoomKeys()
        let importInboxDefaults = AppLaunchOptions.isSampleDataEnabled ? UserDefaults.standard : SharedImportInbox.defaults
        _goodreadsInbox = State(initialValue: GoodreadsImportInbox(defaults: importInboxDefaults))
        modelBootstrap = Self.makeModelBootstrap()

        #if DEBUG
        if CloudKitSchemaPrimer.isRequested {
            Task { @MainActor in
                await CloudKitSchemaPrimer.runIfRequested()
            }
        }
        #endif
    }

    /// Stable identifier for the primary scene so it can be reopened via
    /// `openWindow(id:)` (Dock click, Show Main Window) and restored reliably.
    private static let mainWindowID = "main"

    static let appSchema = Schema([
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
    ])

    private static func makeModelBootstrap() -> ModelBootstrap {
        ModelBootstrap.make(
            schema: appSchema,
            sampleDataEnabled: AppLaunchOptions.isSampleDataEnabled,
            factory: ProductionModelContainerFactory(),
            populateSampleData: ScreenshotSampleData.populate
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
                    // Make the free, author-hosted edition discoverable from
                    // the Shelf on a fresh install. Existing Accelerando
                    // entries are recognized so upgrades never duplicate one.
                    _ = try? AccelerandoBook.ensureOnShelf(context: sharedModelContainer.mainContext)

                    #if DEBUG
                    await CloudKitSchemaPrimer.runIfRequested()
                    #endif

                    SchemaPrimeDataCleanup.removeSchemaPrimeData(from: sharedModelContainer.mainContext)
                    CoverDataCleanup.clearPersistedCoverData(in: sharedModelContainer.mainContext)
                    if !AppLaunchOptions.isSampleDataEnabled {
                        await BookLoomDataReset.retryPendingLocalCleanup(
                            memberIdentity: memberIdentity,
                            onLocalErasureComplete: {
                                activeClubStore.clearActiveClub()
                                goodreadsInbox.reset()
                            }
                        )
                    }
                    if !memberIdentity.isConfigured {
                        await BookLoomDataReset.retryPendingCloudKitCleanup(context: sharedModelContainer.mainContext)
                    }
                    // A cold-launch share callback may arrive before onboarding.
                    // Move it into the serial queue now, but leave that queue
                    // unconfigured so it cannot import with an empty name.
                    await drainAcceptedShares()
                    if sharingStartupGate.applicationDidBecomeReady(
                        identityIsConfigured: memberIdentity.isConfigured
                    ) {
                        await startSharingServices(for: memberIdentity.memberID)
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
                        await startSharingServices(for: memberID)
                    }
                }
                .onChange(of: acceptedShareInbox.pending.count) { _, _ in
                    Task { @MainActor in
                        await drainAcceptedShares()
                    }
                }
                .onChange(of: sharingStartupState.isReady ? cloudKitChangeInbox.pendingChangeCount : 0) { _, changeCount in
                    guard changeCount > 0 else { return }
                    Task { @MainActor in
                        await refreshCloudChanges()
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
                    .preferredColorScheme(AppAppearance.resolved(from: appAppearanceRaw).preferredColorScheme)
                    .modelContainer(sharedModelContainer)
            }
        }
        #endif
    }

    @MainActor
    private func startSharingServices(for memberID: String) async {
        // A reset can replace the identity while a startup operation is suspended.
        guard isCurrentSharingIdentity(memberID) else { return }
        await BookLoomDataReset.retryPendingCloudKitCleanup(context: sharedModelContainer.mainContext)
        guard isCurrentSharingIdentity(memberID) else { return }
        // This is the sole point where the acceptance queue becomes active.
        // Pending callbacks remain safely buffered until the member has chosen
        // a non-empty name and startup cleanup has completed.
        configureShareAcceptance(for: memberID)
        await shareAcceptance.waitForActiveOperation()
        guard isCurrentSharingIdentity(memberID) else { return }
        await restoreAcceptedShares()
        guard isCurrentSharingIdentity(memberID) else { return }
        await CloudKitChangeNotifications.configureIfNeeded()
        guard isCurrentSharingIdentity(memberID) else { return }
        await SharedClubSync.synchronizeSharedClubs(
            in: sharedModelContainer.mainContext,
            localMemberID: memberID,
            localMemberName: memberIdentity.name
        )
        guard isCurrentSharingIdentity(memberID) else { return }
        sharingStartupState.isReady = true
    }

    @MainActor
    private func isCurrentSharingIdentity(_ memberID: String) -> Bool {
        memberIdentity.isConfigured && memberIdentity.memberID == memberID
    }

    @MainActor
    private func drainAcceptedShares() async {
        // Drain any shares that were accepted via the scene/app delegate before
        // SwiftUI was ready, and also shares that arrive after the first task.
        let pending = AcceptedShareInbox.shared.drain()
        guard Features.cloudKitSharing else {
            if !pending.isEmpty {
                appLogger.info("Share acceptance is unavailable; discarded \(pending.count, privacy: .public) pending callback(s)")
            }
            return
        }
        for metadata in pending {
            enqueueAcceptedShare(metadata)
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
    private func configureShareAcceptance(for memberID: String) {
        shareAcceptance.configure { metadata in
            guard isCurrentSharingIdentity(memberID) else { throw CancellationError() }
            do {
                return try await ShareAcceptance.handleAccept(
                    metadata: metadata,
                    context: sharedModelContainer.mainContext,
                    localMemberID: memberID,
                    localMemberName: memberIdentity.name
                )
            } catch {
                appLogger.error("⚠️ Share accept failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }

    @MainActor
    private func restoreAcceptedShares() async {
        guard Features.cloudKitSharing, memberIdentity.isConfigured else { return }
        let localMemberID = memberIdentity.memberID
        do {
            // Clubs already in the store are synchronized by `SharedClubSync`.
            let localClubs = (try? sharedModelContainer.mainContext.fetch(FetchDescriptor<BookClub>())) ?? []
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
                        context: sharedModelContainer.mainContext,
                        localMemberID: localMemberID,
                        localMemberName: memberIdentity.name,
                        mayImport: {
                            // A reset can commit while discovery or a publish is in flight.
                            guard memberIdentity.isConfigured, memberIdentity.memberID == localMemberID,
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

    @MainActor
    private func refreshCloudChanges() async {
        let memberID = memberIdentity.memberID
        await cloudRefreshCoordinator.request {
            guard sharingStartupState.isReady, isCurrentSharingIdentity(memberID) else { return }
            await CloudKitChangeNotifications.refreshSharedClubs(
                in: sharedModelContainer.mainContext,
                localMemberID: memberID,
                localMemberName: memberIdentity.name
            )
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
            Text("Your library is read-only and unavailable because its database could not be opened. Quit BookLoom, make sure this device has free storage and iCloud Drive is available, then reopen the app.\n\n\(errorMessage)")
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
