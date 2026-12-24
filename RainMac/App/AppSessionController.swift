// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import OSLog
import WebKit

/// Application lifecycle bridge over the validated workspace and session coordinator.
/// It does not present UI, replace the store, or terminate the process.
@MainActor
final class AppSessionController {
    let workspace: BrowserWorkspace
    let privateWorkspace: BrowserWorkspace
    let websiteData: WebsiteDataController

    private(set) var isLoading = true
    private(set) var isQuitting = false

    var onRestoreFailure: ((SessionStoreError) -> Void)?
    var onSaveFailure: ((SessionStoreError) -> Void)?
    var onLibraryFailure: ((Error) -> Void)?
    var onWorkspaceFailure: ((Error) -> Void)?

    private var interactionClearTasks: [UUID: Task<Void, Never>] = [:]
    private var purgeInteractionStates: ((UUID) async throws -> Void)?
    private let lifecycle: SessionLifecycleCoordinatorOf<SessionSnapshot2>
    private var temporaryBrowsingAllowed = false
    private var pendingDockReopen = false
    private var restoreIssue: SessionStoreError?
    private var didPresentRestoreIssue = false
    private var didPresentLaunchWindows = false
    private var appStartTask: Task<Void, Never>?
    private var terminationGeneration = 0
    private var activeTermination: Int?
    private var didTerminate = false
    /// Set when restore kept an unread catalog from folding, so that launch error is not a corrupt session.
    private let catalogHold = CatalogHold()
    private var pendingExternalOpens: [ExternalBrowserOpen] = []

    var phase: SessionLifecycleCoordinatorOf<SessionSnapshot2>.Phase { lifecycle.phase }

    /// False while loading, quitting, or waiting to choose temporary browsing.
    var canMutate: Bool {
        if isLoading || isQuitting || didTerminate { return false }
        switch phase {
        case .writable:
            return true
        case .preservingOriginal:
            return temporaryBrowsingAllowed
        case .loading, .terminating:
            return false
        }
    }

    init(
        workspace: BrowserWorkspace,
        store: SessionStoreOf<SessionSnapshot2>,
        privateWorkspace: BrowserWorkspace? = nil,
        websiteData: WebsiteDataController? = nil
    ) {
        self.workspace = workspace
        self.privateWorkspace = Self.adoptPrivateWorkspace(privateWorkspace, normal: workspace)
        self.websiteData = websiteData ?? WebsiteDataController(store: workspace.browsingContext.websiteDataStore)
        self.websiteData.suspend()
        workspace.commandsSuspended = true
        self.privateWorkspace.commandsSuspended = true
        workspace.library?.suspend()
        let hold = catalogHold
        let lifecycle = SessionLifecycleCoordinatorOf<SessionSnapshot2>(
            store: store,
            applyInitial: { [weak workspace] snapshot in
                guard let workspace else { throw SessionStoreError.cancelled }
                try Self.applyLaunch(snapshot, to: workspace, hold: hold)
            },
            capture: { [weak workspace] in
                guard let workspace else { throw SessionStoreError.cancelled }
                return try workspace.captureSnapshot()
            }
        )
        self.lifecycle = lifecycle
        self.purgeInteractionStates = { profileID in try await store.clearInteractionStates(profileID: profileID) }
        bind(lifecycle)
    }

    init(
        workspace: BrowserWorkspace,
        load: @escaping @MainActor () async throws -> SessionSnapshot2?,
        pipeline: SessionSavePipelineOf<SessionSnapshot2>,
        privateWorkspace: BrowserWorkspace? = nil,
        websiteData: WebsiteDataController? = nil
    ) {
        self.workspace = workspace
        self.privateWorkspace = Self.adoptPrivateWorkspace(privateWorkspace, normal: workspace)
        self.websiteData = websiteData ?? WebsiteDataController(store: workspace.browsingContext.websiteDataStore)
        self.websiteData.suspend()
        workspace.commandsSuspended = true
        self.privateWorkspace.commandsSuspended = true
        workspace.library?.suspend()
        let hold = catalogHold
        let lifecycle = SessionLifecycleCoordinatorOf<SessionSnapshot2>(
            load: load,
            pipeline: pipeline,
            applyInitial: { [weak workspace] snapshot in
                guard let workspace else { throw SessionStoreError.cancelled }
                try Self.applyLaunch(snapshot, to: workspace, hold: hold)
            },
            capture: { [weak workspace] in
                guard let workspace else { throw SessionStoreError.cancelled }
                return try workspace.captureSnapshot()
            }
        )
        self.lifecycle = lifecycle
        bind(lifecycle)
    }

    /// Shared application bootstrap. A second caller waits for the same load and apply.
    func start() async {
        if let appStartTask {
            await appStartTask.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.runStart()
        }
        appStartTask = task
        await task.value
    }

    /// The app delegate and hosted flows share this admission and routing path.
    func openExternalURLs(_ urls: [URL]) {
        guard !isQuitting, !didTerminate else { return }
        pendingExternalOpens.append(contentsOf: urls.compactMap(ExternalBrowserOpen.parse))
        catalogHold.hasExternalOpen = !pendingExternalOpens.isEmpty
        if !isLoading { drainExternalOpens() }
    }

    private func drainExternalOpens() {
        guard canMutate, !pendingExternalOpens.isEmpty else { return }
        let pending = pendingExternalOpens
        pendingExternalOpens.removeAll()
        pendingDockReopen = false
        for destination in pending {
            do { try workspace.openExternal(destination) }
            catch { onWorkspaceFailure?(error) }
        }
    }

    /// Coalesced while loading. Ignored while quitting. Not replayed while the original file is awaiting a choice.
    func reopenFromDock() {
        if isQuitting || didTerminate { return }
        if isLoading || (phase == .preservingOriginal && !temporaryBrowsingAllowed) {
            pendingDockReopen = true
            return
        }
        guard canMutate else { return }
        performDockReopen()
    }

    /// Clears website data for the front browser window's profile. A private window clears its own store.
    func clearWebsiteData() throws -> Task<Void, Never> {
        guard !websiteData.isSuspended else { throw WebsiteDataController.Failure.suspended }
        let context = frontBrowserController()?.session.browsingContext ?? workspace.browsingContext
        let store = context.websiteDataStore
        // Admission is synchronous: Quit may suspend new work immediately after return.
        let removal = try websiteData.beginClear(store: store)
        let id = UUID()
        let task = Task { @MainActor in
            defer { self.interactionClearTasks[id] = nil }
            do {
                if context.mode == .normal { try await self.clearInteractionStates(profileID: context.profileID) }
            } catch {
                Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "website-data").error("Website-data clear sidecar purge failed: \(String(describing: error), privacy: .public)")
                self.websiteData.noteClearFailure()
                self.onSaveFailure?(SessionStoreError.normalize(error))
            }
            // A sidecar failure must never skip the admitted WebKit removal.
            await removal.value
        }
        interactionClearTasks[id] = task
        return task
    }

    /// Leaves the original file untouched and opens one blank window when the workspace is empty.
    func continueWithoutRestoring() {
        guard !isLoading, !isQuitting, !didTerminate, phase == .preservingOriginal else { return }
        temporaryBrowsingAllowed = true
        pendingDockReopen = false
        syncSuspension()
        drainExternalOpens()
        guard workspace.controllers.isEmpty else { return }
        do {
            try workspace.newWindow()
        } catch {
            onWorkspaceFailure?(error)
        }
    }

    /// Freezes commands before returning. Duplicate callers share one attempt and one reply.
    func requestTermination(reply: @escaping (Bool) -> Void) {
        if activeTermination != nil || didTerminate { return }
        isQuitting = true
        setCommandsSuspended(true)
        workspace.library?.suspend()
        terminationGeneration += 1
        let generation = terminationGeneration
        activeTermination = generation
        Task { @MainActor [weak self] in
            await self?.runTermination(generation: generation, reply: reply)
        }
    }

    private static var isRunningTests: Bool {
        TestHostIsolation.isXCTestHost
    }

    private func clearInteractionStates(profileID: UUID) async throws {
        workspace.clearInteractionStates(profileID: profileID)
        try await purgeInteractionStates?(profileID)
    }

    private func bind(_ lifecycle: SessionLifecycleCoordinatorOf<SessionSnapshot2>) {
        workspace.onWillDeleteProfile = { [weak self] profileID in
            try await self?.clearInteractionStates(profileID: profileID)
        }
        workspace.library?.onWillClearHistory = { [weak self] profileID in
            try await self?.clearInteractionStates(profileID: profileID)
        }
        lifecycle.onFailure = { [weak self] error in
            guard let self else { return }
            if self.catalogHold.catalogUnavailable, self.isLoading { return }
            if self.isQuitting || self.didTerminate { return }
            if self.isLoading {
                if self.restoreIssue == nil { self.restoreIssue = error }
                return
            }
            self.onSaveFailure?(error)
        }
        workspace.onTopologyChange = { [weak lifecycle] in
            lifecycle?.stateChanged()
        }
        workspace.onFailure = { [weak self] error in
            self?.onWorkspaceFailure?(error)
        }
        privateWorkspace.onFailure = { [weak self] error in
            self?.onWorkspaceFailure?(error)
        }
    }

    private func runStart() async {
        if let library = workspace.library {
            await library.start()
            // The test host opens this library too. Installing here would replace a test's store.
            if !Self.isRunningTests, let shields = library.siteShieldStore {
                SiteShields.install(shields)
                if let dark = library.siteDarkModeStore { SiteDarkMode.shared.install(dark) }
                if let media = library.mediaCaptureStore { SiteMediaPermissions.shared.install(media) }
            }
            // Opening must not leave a requested quit admitting visits.
            if isQuitting || didTerminate {
                library.suspend()
            } else {
                library.resume()
            }
        }
        workspace.defersRestorePresentation = true
        await lifecycle.start()
        workspace.defersRestorePresentation = false
        isLoading = false
        finishLaunch()
        await workspace.applyRestoredTitles()
        // Deleted profiles' stores WebKit still held last session (task 3b.5).
        if !Self.isRunningTests { Task { await PendingProfileStoreRemovals.drain() } }
    }

    /// Also resumed after a quit attempted during restore fails. Presentation runs once,
    /// in the same order as BrowserWorkspace.restore; queued URLs then choose their destination.
    private func finishLaunch() {
        guard !isLoading, !isQuitting, !didTerminate else { return }
        syncSuspension()
        if !didPresentLaunchWindows {
            didPresentLaunchWindows = true
            for controller in workspace.controllers { WindowOrdering.orderFront(controller.window) }
            WindowOrdering.makeKeyAndOrderFront(workspace.controllers.first?.window)
        }
        drainExternalOpens()
        // A failed catalog read keeps the session and shows the library alert. A failed open
        // with nothing on disk stays the usable blank window and does not raise that alert.
        if let library = workspace.library, workspace.holdsSessionForCatalog,
           library.isAvailable || catalogHold.catalogUnavailable {
            onLibraryFailure?(BrowserLibraryController.Failure.unavailable)
        }
        if catalogHold.catalogUnavailable { return }
        if phase == .writable, pendingDockReopen {
            pendingDockReopen = false
            if !isQuitting, !didTerminate {
                performDockReopen()
            }
        }
        guard !isQuitting, !didTerminate, !didPresentRestoreIssue, let restoreIssue else { return }
        didPresentRestoreIssue = true
        self.restoreIssue = nil
        onRestoreFailure?(restoreIssue)
    }

    private func performDockReopen() {
        guard !isQuitting, !didTerminate, canMutate else { return }
        do {
            if !workspace.controllers.isEmpty {
                try workspace.showExistingOrNew()
            } else if !privateWorkspace.controllers.isEmpty {
                try privateWorkspace.showExistingOrNew()
            } else {
                try workspace.newWindow()
            }
        } catch {
            onWorkspaceFailure?(error)
        }
    }

    private func runTermination(generation: Int, reply: @escaping (Bool) -> Void) async {
        await start()
        guard activeTermination == generation else { return }
        for task in Array(interactionClearTasks.values) { await task.value }
        await websiteData.suspendAndDrain()
        guard activeTermination == generation else { return }
        if let library = workspace.library, library.isAvailable {
            do {
                try await library.suspendAndDrain()
            } catch {
                guard activeTermination == generation else { return }
                isQuitting = false
                activeTermination = nil
                syncSuspension()
                finishLaunch()
                reply(false)
                guard activeTermination == nil, !isQuitting, !didTerminate else { return }
                onLibraryFailure?(error)
                return
            }
            guard activeTermination == generation else { return }
        }
        do {
            try await lifecycle.prepareToQuit()
            guard activeTermination == generation else { return }
            pendingDockReopen = false
            workspace.closeAll(recordClosedTabs: false)
            privateWorkspace.closeAll(recordClosedTabs: false)
            isQuitting = true
            setCommandsSuspended(true)
            didTerminate = true
            activeTermination = nil
            reply(true)
        } catch {
            guard activeTermination == generation else { return }
            let failure = error as? SessionStoreError ?? SessionStoreError.normalize(error)
            isQuitting = false
            activeTermination = nil
            syncSuspension()
            finishLaunch()
            reply(false)
            guard activeTermination == nil, !isQuitting, !didTerminate else { return }
            onSaveFailure?(failure)
        }
    }

    private func syncSuspension() {
        if isQuitting || didTerminate || isLoading {
            setCommandsSuspended(true)
            return
        }
        switch phase {
        case .writable:
            setCommandsSuspended(false)
        case .preservingOriginal:
            setCommandsSuspended(!temporaryBrowsingAllowed)
        case .loading, .terminating:
            setCommandsSuspended(true)
        }
    }

    private func setCommandsSuspended(_ suspended: Bool) {
        workspace.commandsSuspended = suspended
        privateWorkspace.commandsSuspended = suspended
        if suspended {
            workspace.library?.suspend()
            websiteData.suspend()
        } else {
            workspace.library?.resume()
            websiteData.resume()
        }
    }

    private static func adoptPrivateWorkspace(
        _ privateWorkspace: BrowserWorkspace?,
        normal: BrowserWorkspace
    ) -> BrowserWorkspace {
        precondition(normal.mode == .normal, "Session lifecycle requires the normal workspace")
        let privateWorkspace = privateWorkspace ?? BrowserWorkspace(mode: .privateBrowsing)
        precondition(privateWorkspace.mode == .privateBrowsing, "Private workspace mode is fixed")
        normal.attachCommandPeer(privateWorkspace)
        return privateWorkspace
    }

    /// The frontmost browser window, including when Settings is the key window.
    func originatingWebsiteDataStore() -> WKWebsiteDataStore {
        if let controller = frontBrowserController() {
            return controller.session.browsingContext.websiteDataStore
        }
        return workspace.browsingContext.websiteDataStore
    }

    private func frontBrowserController() -> BrowserWindowController? {
        let browsers = privateWorkspace.controllers + workspace.controllers
        if let key = browsers.first(where: { $0.window?.isKeyWindow == true }) {
            return key
        }
        for window in NSApp.orderedWindows {
            if let match = browsers.first(where: { $0.window === window }) {
                return match
            }
        }
        return privateWorkspace.mostRecentController ?? workspace.mostRecentController
    }

    private static func applyLaunch(
        _ snapshot: SessionSnapshot2?,
        to workspace: BrowserWorkspace,
        hold: CatalogHold
    ) throws {
        if let snapshot, workspace.holdsSessionForCatalog {
            do {
                try workspace.restore(snapshot: snapshot, reconciling: false)
            } catch {
                if !workspace.controllers.isEmpty {
                    workspace.closeAll(recordClosedTabs: false)
                }
                throw error
            }
            hold.catalogUnavailable = true
            throw WorkspaceError.catalogUnavailable
        }
        if snapshot == nil, hold.hasExternalOpen {
            // Apply the freshly loaded library catalog even when the URL will create
            // the first window. Avoid adding an unused blank tab on external launch.
            try restoreInitial(try SessionSnapshot2(windows: [], spaces: [], essentials: []), to: workspace)
            return
        }
        try restoreInitial(snapshot, to: workspace)
    }

    private static func restoreInitial(_ snapshot: SessionSnapshot2?, to workspace: BrowserWorkspace) throws {
        let resolved = try snapshot ?? blankSnapshot()
        do {
            try workspace.restore(snapshot: resolved)
        } catch {
            if !workspace.controllers.isEmpty {
                workspace.closeAll(recordClosedTabs: false)
            }
            throw error
        }
    }

    /// Launch marker. A class so the apply closure and the controller share one flag.
    private final class CatalogHold {
        var catalogUnavailable = false
        var hasExternalOpen = false
    }

    /// A missing file opens one window on Personal's default space and no tabs.
    /// An explicit empty document stays empty; this value is only the nil-load stand-in.
    private static func blankSnapshot() throws -> SessionSnapshot2 {
        let space = Session2SpaceRef.default(profileID: SessionSnapshot2.personalProfileID)
        let window = Session2Window(id: UUID(), frame: nil, space: space)
        return try SessionSnapshot2(windows: [window], spaces: [], essentials: [])
    }
}
