// LLMessenger/AppDelegate.swift
import AppKit
import GRDB
import UserNotifications

extension UserDefaults {
    @objc dynamic var realtimeFirewallDisabled: Bool {
        return bool(forKey: "realtimeFirewallDisabled")
    }
}

extension Notification.Name {
    static let serviceConfigDidChange = Notification.Name("com.llmessenger.serviceConfigDidChange")
    /// Posted by LLMSettingsTab when provider, API key, or cloud consent changes.
    /// AppDelegate observes this to hot-swap the LLM client without requiring a restart.
    static let llmProviderDidChange = Notification.Name("com.llmessenger.llmProviderDidChange")
    /// Posted after any health-record write (retry, poll completion, error). The
    /// Settings tab listens to re-read the health dict and repaint cards.
    static let serviceHealthDidChange = Notification.Name("com.llmessenger.serviceHealthDidChange")
    /// Posted when privacy mode changes require runtime adapter/provider reconciliation.
    static let privacyModeDidChange = Notification.Name("com.llmessenger.privacyModeDidChange")
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    var menuBarController: MenuBarController?
    var pollEngine: PollEngine?
    var briefEngine: BriefEngine?
    var chatWindowController: ChatWindowController?
    var settingsWindowController: SettingsWindowController?
    var appState: AppState?
    var database: AppDatabase?
    var notificationManager: NotificationManager?
    var startTask: Task<Void, Never>?
    var onboardingWindowController: OnboardingWindowController?
    var updateChecker: UpdateChecker?
    var digestScheduler: DigestScheduler?
    var realtimeMonitor: RealtimeMonitor?
    var realtimeKillSwitchObserver: NSKeyValueObservation?
    var agentEngine: AgentEngine?
    var llmGateway: LLMGateway?
    var briefRefreshCoordinator: BriefRefreshCoordinator?
    private var telegramAdapter: SubprocessAdapter?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Not run under LLMESSENGER_UI_TEST_MODE: marking any window
        // accessibilityElement=false during launch confuses XCUITest's own
        // window-discovery for the whole app (verified — it made the real main
        // window fail waitForExistence), so it would break AccessibilityUITests
        // itself rather than fix it. Real VoiceOver users only run the
        // production path below, which is what this actually needs to fix.
        if ProcessInfo.processInfo.environment["LLMESSENGER_UI_TEST_MODE"] != "1" {
            hideNoopWindowFromAccessibility()
        }
        if ProcessInfo.processInfo.environment["LLMESSENGER_UI_TEST_MODE"] == "1" {
            do {
                try launchUITestFixture()
            } catch {
                assertionFailure("Could not launch UI test fixture: \(error)")
            }
            return
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        CrashGuard.install()
        guard let db = openProductionDatabaseOrOfferRecovery() else {
            NSApp.terminate(nil)
            return
        }
        do {
            database = db

            // First run: say what LLMessenger is before asking for anything. The window is
            // on screen before any system prompt or alert below can appear.
            if !UserDefaults.standard.bool(forKey: OnboardingFlag.completedKey) {
                quietFirstLaunchServices(db)
                presentOnboarding(startAt: .welcome)
            }

            // One-time explanation, only when there is a saved credential macOS may ask
            // to unlock. A fresh install has none, so it sees nothing here.
            if KeychainExplanation.shouldShow(
                hasSeen: UserDefaults.standard.bool(forKey: KeychainExplanation.seenKey),
                hasStoredCredentials: KeychainExplanation.hasStoredCredentials()
            ) {
                UserDefaults.standard.set(true, forKey: KeychainExplanation.seenKey)
                let alert = NSAlert()
                alert.messageText = "Unlock your saved credentials"
                alert.informativeText = """
                    macOS may ask for your login password once to unlock the API keys and \
                    service credentials LLMessenger saved earlier. This is a standard macOS \
                    security check \u{2014} everything stays on this Mac and is never sent anywhere.

                    Click "Always Allow" and you'll never be asked again.
                    """
                alert.addButton(withTitle: "OK, got it")
                alert.alertStyle = .informational
                alert.runModal()
            }

            // Migrate any per-item legacy credentials into the single-blob store.
            // Covers both old service names so nothing is lost on upgrade.
            let store = KeychainStore()
            let legacyServices = ["com.llmessenger.app", "LLMessenger Credentials"]
            let migrateAccounts = ["anthropic", "openai", "telegram_api_id", "telegram_api_hash", "signal_account"]
            for svc in legacyServices {
                for account in migrateAccounts {
                    store.migrateIfNeeded(account: account, legacyService: svc)
                }
            }

            let llm = resolvedProvider()
            SetupProgress.shared.needsAIChoice = !llm.isConfigured
            let gateway = LLMGateway(
                database: db,
                client: llm.client,
                provider: llm.provider,
                model: llm.model
            )
            llmGateway = gateway

            let savedPrompt = SettingsRepository(database: db).loadBasePrompt()
            let basePrompt = savedPrompt.isEmpty ? PromptBuilder.defaultBasePrompt : savedPrompt

            let state = AppState(
                database: db,
                llmClient: gateway,
                llmModel: llm.model,
                llmProvider: llm.provider,
                isLLMConfigured: llm.isConfigured,
                basePrompt: basePrompt
            )
            appState = state
            onboardingWindowController?.model.appState = state

            let briefGenerator = BriefEngine(
                database: db,
                client: gateway,
                model: llm.model,
                basePrompt: basePrompt
            )
            briefEngine = briefGenerator

            let windowController = ChatWindowController(appState: state)
            chatWindowController = windowController
            windowController.onRetryService = { [weak self] serviceID in
                guard let self else { return }
                Task { @MainActor in await self.retryService(serviceID) }
            }

            let notifications = NotificationManager()
            // The permission prompt belongs to onboarding, where it is explained first.
            // Setting the delegate here keeps notification taps and banners working.
            UNUserNotificationCenter.current().delegate = notifications
            notifications.onNotificationTap = { [weak windowController, weak state] briefID in
                state?.selectedBriefID = briefID
                state?.markAsOpen(briefID: briefID)
                windowController?.show(selectingBriefID: briefID)
            }
            notificationManager = notifications

            let menuBar = MenuBarController()
            let engine = PollEngine(database: db)
            pollEngine = engine
            let refreshCoordinator = BriefRefreshCoordinator(
                database: db,
                state: state,
                pollEngine: engine,
                briefEngine: briefGenerator,
                notificationManager: notifications,
                menuBarController: menuBar
            )
            briefRefreshCoordinator = refreshCoordinator
            let runBriefRefresh: () -> Void = { [weak refreshCoordinator] in
                Task { @MainActor in await refreshCoordinator?.refreshNow() }
            }
            menuBar.onNewBrief = {
                InstrumentationManager.shared.track(event: .refreshTriggered, metadata: ["source": "menuBar"])
                runBriefRefresh()
            }
            state.onRequestRefresh = runBriefRefresh
            menuBar.onLast24h = { [weak refreshCoordinator] in
                Task { @MainActor in
                    await refreshCoordinator?.refreshHistory(hours: 48, title: "48h Summary")
                }
            }
            menuBar.onLast7d = { [weak refreshCoordinator] in
                Task { @MainActor in
                    await refreshCoordinator?.refreshHistory(hours: 168, title: "7-Day Summary")
                }
            }
            menuBar.onSelectBrief = { [weak windowController, weak state] briefID in
                state?.selectedBriefID = briefID
                state?.markAsOpen(briefID: briefID)
                windowController?.show(selectingBriefID: briefID)
            }
            let settingsController = SettingsWindowController(database: db)
            settingsWindowController = settingsController
            let runSetupWizard: () -> Void = { [weak self] in self?.resumeOnboarding() }
            settingsController.onRunSetup = runSetupWizard
            state.onDemoModeStarted = { [weak self] in self?.pollEngine?.suspendAllForDemo() }
            state.onExitDemo = { [weak state, weak self] in
                state?.selectedBriefID = nil
                // The setup wizard opens over the sample data, so the user keeps seeing
                // the product while connecting accounts. The samples are removed when
                // the wizard starts building the real first digest.
                self?.resumeOnboarding()
            }
            settingsController.onBuild7DaySummaries = { [weak refreshCoordinator] in
                await refreshCoordinator?.buildHistory(hours: 168)
            }
            settingsController.onSyncContacts = { [weak self] in
                self?.appState?.contactDirectory.refresh()
            }
            settingsController.onRetryService = { [weak self] serviceID in
                guard let self else { return }
                await self.retryService(serviceID)
            }
            settingsController.onTelegramSignIn = { [weak self] apiId, apiHash in
                guard let self, !DemoSeeder.isActive,
                      let adapter = self.getTelegramAdapter() else { return nil }
                // Sign-in can use the helper while Telegram polling is disabled.
                return try await adapter.prepareTelegramSignIn(apiId: apiId, apiHash: apiHash)
            }
            settingsController.onScheduleChanged = { [weak self] in
                guard let self else { return }
                let settings = SettingsRepository().loadDigestSettings()
                self.digestScheduler?.reschedule(settings: settings)
            }
            let openSettings: () -> Void = { [weak settingsController] in settingsController?.show() }
            menuBar.onOpenSettings = openSettings
            state.onOpenSettings = openSettings
            MainMenuBuilder.install(appState: state, openSettings: openSettings)

            state.onBriefsChanged = { [weak self] in
                guard let self else { return }
                self.menuBarController?.setUnreadCount(self.appState?.unreadCount ?? 0)
                self.menuBarController?.setBriefs(self.appState?.briefs ?? [])
                self.menuBarController?.setNowNeedsAttention(self.appState?.nowNeedsAttention ?? false)
                self.menuBarController?.setOwedCount(self.appState?.owedCount ?? 0)
                self.menuBarController?.setActionsReady(self.appState?.actionsReadyCount ?? 0)
                self.menuBarController?.setArmedAutoSendCount(self.appState?.armedAutoSendCount ?? 0)
                self.menuBarController?.setHasDelegatedLanes(self.appState?.hasDelegatedLanes ?? false)
            }
            menuBar.onUndoAutoSends = { [weak self] in
                // An undone send must never be reported later as "couldn't send".
                self?.appState?.userStagedSendIDs.removeAll()
                self?.appState?.undoAllAutoSends()
            }

            menuBar.onRestartSignalWatch = { [weak self] in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard let signalAdapter = self.appState?.adapters["signal"] as? SignalCLIAdapter else { return }
                    let ok = await signalAdapter.restartWatchDaemon()
                    if ok {
                        self.menuBarController?.setSignalHealthWarning(nil)
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        try? await self.pollEngine?.pollNow(serviceID: "signal")
                    } else {
                        self.menuBarController?.setSignalHealthWarning("Failed to restart Signal watch daemon")
                    }
                }
            }

            // Apply saved theme
            let savedTheme = UserDefaults.standard.string(forKey: "app_theme") ?? "system"
            applyTheme(savedTheme)
            menuBarController = menuBar

            engine.onPollSucceeded = { [weak refreshCoordinator] in
                await refreshCoordinator?.processPollSuccess()
            }

            engine.onPollFailed = { [weak self] serviceID, error in
                guard let self else { return }
                let msg = "Could not reach \(serviceID): \(error.localizedDescription)"
                self.appState?.lastError = msg
                if let health = self.pollEngine?.currentServiceHealth {
                    self.appState?.updateServiceHealth(health)
                }
                self.menuBarController?.setLastError(msg)
            }

            engine.onHealthWarning = { [weak self] serviceID, reason in
                guard let self else { return }
                if serviceID == "signal" {
                    self.menuBarController?.setSignalHealthWarning(reason)
                }
                if let health = self.pollEngine?.currentServiceHealth {
                    self.appState?.updateServiceHealth(health)
                }
            }

            // Register every service that's configurable. Each is a no-op if its
            // prerequisites aren't met (Signal account empty, Telegram binary missing,
            // Slack workspace list empty, etc) — reregisterAdapter() re-runs the same
            // logic later when the user adds credentials in Settings or clicks Retry.
            for svc in ["telegram", "signal", "imessage", "slack", "whatsapp"] {
                self.registerAdapter(serviceID: svc, engine: engine, db: db, state: state)
            }

            NotificationCenter.default.addObserver(
                forName: .serviceConfigDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor [weak self] in self?.reloadServicesFromDatabase() }
            }

            // Hot-swap the LLM client when provider, API key, or consent changes in Settings.
            // Without this, revoked cloud consent only takes effect on next restart.
            NotificationCenter.default.addObserver(
                forName: .llmProviderDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor [weak self] in self?.applyLLMProviderFromSettings() }
            }

            NotificationCenter.default.addObserver(
                forName: .privacyModeDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self, let db = self.database,
                          let engine = self.pollEngine, let state = self.appState
                    else { return }
                    let llm = self.resolvedProvider()
                    self.llmGateway?.update(
                        client: llm.client,
                        provider: llm.provider,
                        model: llm.model
                    )
                    state.updateLLMConfiguration(
                        model: llm.model,
                        provider: llm.provider,
                        isConfigured: llm.isConfigured
                    )

                    if SettingsRepository().loadLocalOnlyMode() {
                        engine.unregister(serviceID: "slack")
                        state.adapters.removeValue(forKey: "slack")?.stop()
                    } else {
                        self.registerAdapter(serviceID: "slack", engine: engine, db: db, state: state)
                    }
                    state.lastError = nil
                    NotificationCenter.default.post(name: .serviceHealthDidChange, object: nil)
                }
            }

            // refreshBriefs loads off the main actor — await it before reading
            // state.briefs, which was previously always empty at this point.
            Task { @MainActor [weak self] in
                guard let self, let state = self.appState else { return }
                await state.refreshBriefs().value
                state.briefGenerationState = state.briefs.isEmpty ? .noNewMessages : .cached
                self.menuBarController?.setBriefs(state.briefs)
                self.menuBarController?.setUnreadCount(state.unreadCount)
            }

            RetentionPruner.pruneIfDue(repository: state.repository)

            let checker = UpdateChecker()
            checker.onUpdateAvailable = { [weak self] update in
                self?.menuBarController?.setAvailableUpdate(update)
            }
            updateChecker = checker
            checker.checkIfDue()
            checker.startPeriodicChecks()

            // Morning Digest — fire brief generation + notification at scheduled time
            let digest = DigestScheduler()
            digest.onFire = { [weak refreshCoordinator] in
                await refreshCoordinator?.processDigest()
            }
            digestScheduler = digest
            digest.start(settings: SettingsRepository().loadDigestSettings())

            // Real-Time Firewall (P3)
            var monitoredAdapters = state.adapters
            // Keep a Telegram reference for live re-enabling. The monitor checks
            // the stored setting on every tick before using it.
            if monitoredAdapters["telegram"] == nil, !DemoSeeder.isActive {
                monitoredAdapters["telegram"] = getTelegramAdapter()
            }
            let monitor = RealtimeMonitor(
                adapters: monitoredAdapters,
                db: db,
                ingestionCoordinator: engine.ingestionCoordinator,
                notificationManager: notifications,
                llmClient: gateway,
                llmModel: llm.model,
                rulesProvider: {
                    (try? await db.dbQueue.read { db in try PriorityRule.fetchAll(db) }) ?? []
                }
            )
            realtimeMonitor = monitor
            startTask = Task {
                // Install the ingestion subscriber before any startup catch-up poll
                // can insert messages, so realtime triage never misses that batch.
                await monitor.start()
                await engine.start()
                state.nextPollDate = engine.nextFireDate
            }

            realtimeKillSwitchObserver = UserDefaults.standard.observe(
                \.realtimeFirewallDisabled, options: [.new]
            ) { [weak self] _, change in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self, let monitor = self.realtimeMonitor else { return }
                    if change.newValue == true {
                        await monitor.stop()
                    } else {
                        await monitor.start()
                    }
                }
            }

            // Agent (P1) — proposes actions you approve. Mirrors realtimeMonitor wiring.
            let agent = AgentEngine(
                db: db,
                llmClient: gateway,
                llmModel: llm.model,
                repository: state.repository,
                rulesProvider: {
                    (try? await db.dbQueue.read { db in try PriorityRule.fetchAll(db) }) ?? []
                }
            )
            agentEngine = agent
            Task { [weak self] in
                await agent.setOnActionsChanged {
                    await MainActor.run {
                        self?.appState?.reloadAgentActions()
                    }
                }
                await agent.start()
            }

            NotificationCenter.default.addObserver(
                forName: .resumeOnboardingRequested, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.resumeOnboarding() }
            }

            // LLMessenger has no Dock icon: the first time the main window closes, say where it went.
            if let mainWindow = windowController.window {
                NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification, object: mainWindow, queue: .main
                ) { _ in
                    Task { @MainActor in MenuBarHint.showOnceIfNeeded() }
                }
            }
        }
    }

    // MARK: - Onboarding

    /// A fresh install must not poll iMessage (and trigger the Contacts prompt) before
    /// the user has seen the welcome screen. The wizard enables it when they ask.
    private func quietFirstLaunchServices(_ db: AppDatabase) {
        let repo = SettingsRepository(database: db)
        guard (try? repo.loadServiceConfig(for: "imessage")) == nil else { return }
        var config = ServiceConfig.default(for: "imessage")
        config.enabled = false
        try? repo.saveServiceConfig(config)
    }

    private func resumeOnboarding() {
        if let existing = onboardingWindowController {
            existing.show()
        } else {
            presentOnboarding(startAt: .services)
        }
    }

    private func presentOnboarding(startAt step: OnboardingStep) {
        guard let db = database else { return }
        let controller = OnboardingWindowController(
            database: db,
            startAt: step,
            environment: .live(applyChanges: { [weak self] buildDigest in
                Task { @MainActor [weak self] in await self?.applyOnboardingChanges(buildDigest: buildDigest) }
            })
        )
        controller.model.appState = appState
        controller.onFinish = { [weak self] outcome in self?.handleOnboarding(outcome) }
        onboardingWindowController = controller
        controller.show()
    }

    /// The only place onboarding is marked complete: the user finished, skipped, or
    /// chose the sample data. Closing the window mid-way leaves it incomplete, so
    /// setup comes back on next launch and the main window offers "Finish setup".
    private func handleOnboarding(_ outcome: OnboardingOutcome) {
        let defaults = UserDefaults.standard
        let wasComplete = defaults.bool(forKey: OnboardingFlag.completedKey)
        OnboardingFlag.apply(outcome, to: defaults)
        onboardingWindowController = nil
        appState?.isDemoTransitioning = false
        SetupProgress.shared.setupUnfinished = !defaults.bool(forKey: OnboardingFlag.completedKey)
        // Closing a re-run of setup changes nothing and shouldn't pull the main window forward.
        if outcome == .dismissed && wasComplete { return }
        didFinishOnboarding()
    }

    private func applyOnboardingChanges(buildDigest: Bool) async {
        reloadServicesFromDatabase()
        applyLLMProviderFromSettings()
        if buildDigest { await briefRefreshCoordinator?.refreshNow() }
    }

    private func reloadServicesFromDatabase() {
        guard let db = database, let engine = pollEngine, let state = appState else { return }
        let configs = (try? db.dbQueue.read { db in try ServiceConfig.fetchAll(db) }) ?? []
        for config in configs { engine.reload(config: config) }
        // Adapters added after launch (e.g. user pastes Signal account or
        // a Slack token) need to actually be instantiated and started.
        // reload() only updates configs of already-registered adapters.
        for svc in ["telegram", "signal", "imessage", "slack", "whatsapp"] {
            registerAdapter(serviceID: svc, engine: engine, db: db, state: state)
        }
    }

    private func applyLLMProviderFromSettings() {
        let llm = resolvedProvider()
        llmGateway?.update(client: llm.client, provider: llm.provider, model: llm.model)
        appState?.updateLLMConfiguration(model: llm.model, provider: llm.provider, isConfigured: llm.isConfigured)
        SetupProgress.shared.needsAIChoice = !llm.isConfigured
    }

    /// Opens the production store. If that fails (e.g. a migration error), explains why,
    /// shows where the store is, and offers Quit or — after a second confirmation —
    /// moving the store aside and starting fresh. Returns nil when the user quits.
    private func openProductionDatabaseOrOfferRecovery() -> AppDatabase? {
        var failure: Error
        do {
            return try AppDatabase.production()
        } catch {
            failure = error
        }
        let path = AppDatabase.productionPath
        while true {
            let canMoveAside = FileManager.default.fileExists(atPath: path)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "LLMessenger couldn't open its database"
            alert.informativeText = """
                LLMessenger can't start because its local database could not be opened. \
                Your messages are still in their original apps.

                Database: \(path)

                Error: \(failure.localizedDescription)
                """
            alert.addButton(withTitle: "Quit") // first button = default
            if canMoveAside { alert.addButton(withTitle: "Move Aside and Start Fresh…") }
            guard canMoveAside, alert.runModal() == .alertSecondButtonReturn else { return nil }

            let confirm = NSAlert()
            confirm.alertStyle = .warning
            confirm.messageText = "Start with a fresh database?"
            confirm.informativeText = """
                The current database and its companion files will be renamed with a \
                ".corrupt-<timestamp>" suffix next to the original, not deleted. LLMessenger \
                will start empty: brief history and other data kept in that database will not \
                be visible, and messages will be fetched again from your services.
                """
            confirm.addButton(withTitle: "Cancel")
            confirm.addButton(withTitle: "Move Aside and Start Fresh")
            guard confirm.runModal() == .alertSecondButtonReturn else { continue }

            do {
                try AppDatabase.moveStoreAside(at: path)
                return try AppDatabase.production()
            } catch {
                failure = error
            }
        }
    }

    /// LLMessengerApp's WindowGroup(id: "_noop") (needed so Settings{} doesn't
    /// intercept Cmd+,) creates a real 0x0 NSWindow. `.accessibilityHidden(true)`
    /// on its SwiftUI content does nothing — that window's own AXWindow object
    /// comes from AppKit, not from the hidden content — so performAccessibilityAudit()
    /// still visits it and can crash if it vanishes mid-query. SwiftUI creates the
    /// window asynchronously relative to this delegate callback, so poll briefly
    /// for it instead of assuming it already exists.
    private func hideNoopWindowFromAccessibility(attempt: Int = 0) {
        // Matched by identifier, not frame size or title: SwiftUI gives this
        // window the same default title ("LLMessenger") as the real main
        // window, so a size- or title-based match can hide the wrong one.
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("_noop") == true }) else {
            guard attempt < 20 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.hideNoopWindowFromAccessibility(attempt: attempt + 1)
            }
            return
        }
        // Not orderOut(nil): this app toggles NSApp.activationPolicy between
        // .accessory and .regular around showing/hiding its one real window, and
        // ordering out a window during that dance disrupted the main window's
        // own visibility in testing. setAccessibilityElement(false) alone is
        // enough to exclude it from the AX tree.
        window.setAccessibilityElement(false)
    }

    private func launchUITestFixture() throws {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let db = try AppDatabase(inMemory: true)
        try DemoSeeder.seed(into: db, activateDemoMode: false)
        let defaultsSuite = "com.llmessenger.ui-tests"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.removePersistentDomain(forName: defaultsSuite)
        let state = AppState(
            database: db,
            llmClient: UnconfiguredLLMClient(),
            llmModel: "ui-test",
            llmProvider: nil,
            isLLMConfigured: false,
            basePrompt: PromptBuilder.defaultBasePrompt,
            defaults: defaults
        )
        let repository = BriefRepository(database: db)
        let briefs = try repository.fetchRecentBriefs()
        state.briefs = briefs
        state.briefCardsByBriefID = try repository.fetchBriefCards(briefIDs: briefs.compactMap(\.id))
        state.selectedBriefID = briefs.first?.id
        state.handledCardKeys = []
        var metrics = ProductLoveMetrics.empty
        metrics.activeDays = 1
        metrics.firstSeenAt = Date()
        metrics.openedDigests = 1
        metrics.firstRealDigestAcknowledged = true
        state.productLoveMetrics = metrics

        database = db
        appState = state
        let windowController = ChatWindowController(appState: state)
        chatWindowController = windowController
        windowController.show(selectingBriefID: briefs.first?.id)
        windowController.window?.setContentSize(NSSize(width: 1040, height: 900))
        windowController.window?.center()
    }

    /// Routes onboarding completion: demo mode lands directly on the seeded
    /// morning brief with every service quiet; the normal path just shows
    /// the panel.
    private func didFinishOnboarding() {
        if DemoSeeder.isActive {
            appState?.detachAdaptersForDemo()
            appState?.requestedSection = .act
            for service in ["imessage", "signal", "telegram", "slack", "whatsapp"] {
                var config = ServiceConfig.default(for: service)
                config.enabled = false
                pollEngine?.reload(config: config)
            }
            appState?.refreshBriefs()
            let latest = (try? appState?.repository.latestBriefID()) ?? nil
            chatWindowController?.show(selectingBriefID: latest)
        } else {
            chatWindowController?.show()
        }
    }

    /// Reopen events (Dock-less `open -a LLMessenger`, Spotlight relaunch)
    /// should surface the panel — standard menu-bar-app behaviour.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { chatWindowController?.show() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        startTask?.cancel()
        if appState?.adapters["telegram"] == nil {
            telegramAdapter?.stop()
        }
        for adapter in appState?.adapters.values ?? [:].values {
            adapter.stop()
        }
    }

    private func applyTheme(_ theme: String) {
        let appearance: NSAppearance? = switch theme {
        case "light": NSAppearance(named: .aqua)
        case "dark":  NSAppearance(named: .darkAqua)
        default:      nil
        }
        NSApp.appearance = appearance
    }

    private struct ResolvedProvider {
        let provider: LLMProvider?
        let client: LLMClient
        let model: String
        let isConfigured: Bool
    }

    private func resolvedProvider() -> ResolvedProvider {
        let repo = SettingsRepository()
        // Local-only mode short-circuits provider selection: Ollama only, no cloud LLMs.
        if repo.loadLocalOnlyMode() {
            let savedModel = repo.loadOllamaModel()
            let provider: LLMProvider = .ollama
            let model = savedModel.isEmpty ? provider.defaultModel : savedModel
            return ResolvedProvider(
                provider: provider,
                client: provider.makeClient(apiKey: nil),
                model: model,
                isConfigured: true
            )
        }

        guard let provider = repo.loadSelectedLLMProvider() else {
            // "Decide later" in onboarding: no model, and the window says so.
            if UserDefaults.standard.bool(forKey: OnboardingFlag.aiDecideLaterKey) {
                return ResolvedProvider(provider: nil, client: UnconfiguredLLMClient(), model: "", isConfigured: false)
            }
            let provider: LLMProvider = AppleFM.isAvailable ? .appleIntelligence : .ollama
            let savedModel = repo.loadOllamaModel()
            let model = provider == .ollama && !savedModel.isEmpty ? savedModel : provider.defaultModel
            return ResolvedProvider(
                provider: provider,
                client: provider.makeClient(apiKey: nil),
                model: model,
                isConfigured: provider == .appleIntelligence ? AppleFM.isAvailable : true
            )
        }

        switch provider {
        case .anthropic, .openai:
            guard let key = try? repo.loadLLMKey(provider: provider), !key.isEmpty else {
                return ResolvedProvider(
                    provider: provider,
                    client: UnconfiguredLLMClient(),
                    model: provider.defaultModel,
                    isConfigured: false
                )
            }
            guard repo.loadCloudAutoBriefsConsent() else {
                return ResolvedProvider(
                    provider: provider,
                    client: UnconfiguredLLMClient(),
                    model: provider.defaultModel,
                    isConfigured: false
                )
            }
            return ResolvedProvider(
                provider: provider,
                client: provider.makeClient(apiKey: key),
                model: provider.defaultModel,
                isConfigured: true
            )
        case .ollama:
            let savedModel = repo.loadOllamaModel()
            let model = savedModel.isEmpty ? provider.defaultModel : savedModel
            return ResolvedProvider(
                provider: provider,
                client: provider.makeClient(apiKey: nil),
                model: model,
                isConfigured: true
            )
        case .appleIntelligence:
            return ResolvedProvider(
                provider: provider,
                client: provider.makeClient(apiKey: nil),
                model: provider.defaultModel,
                isConfigured: AppleFM.isAvailable
            )
        }
    }

    /// Shared retry handler — wired to both the chrome chip and the per-card
    /// "Retry now" button. Ensures the adapter exists (re-registers from settings
    /// if needed), takes service-specific auto-repair actions before polling
    /// (e.g. restart the Signal watch daemon if it looks stuck), polls once,
    /// and surfaces any failure via appState.lastError so the user sees what
    /// actually went wrong instead of a silent no-op or a vague "daemon stuck".
    @MainActor
    private func retryService(_ serviceID: String) async {
        guard let engine = pollEngine, let db = database, let state = appState else { return }
        // If credentials were added after launch, register the adapter on demand.
        registerAdapter(serviceID: serviceID, engine: engine, db: db, state: state)

        guard state.adapters[serviceID] != nil else {
            state.lastError = "\(Theme.serviceName(serviceID)) isn't configured yet — set it up in Settings → Services first."
            return
        }

        if serviceID == "telegram" {
            _ = telegramAdapter?.stopUnlessSigningIn()
        }

        // Service-specific auto-repair: don't just tell the user the daemon
        // might be stuck — *fix* it before polling.
        if serviceID == "signal",
           let signal = state.adapters["signal"] as? SignalCLIAdapter {
            _ = await signal.restartWatchDaemon()
            // Brief pause so the daemon's first poll lands before we retry.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // Reset lastCheck to 48h ago so the poll window covers recent data.
            // Without this, a lastCheck set to "now" skips everything the daemon
            // just synced — the chip turns green but no messages appear.
            try? await db.dbQueue.write { grdb in
                if var h = try ServiceHealth.fetchOne(grdb, key: "signal") {
                    h.lastCheck = Date().addingTimeInterval(-48 * 3600)
                    try h.save(grdb)
                }
            }
        }
        do {
            try await engine.pollNow(serviceID: serviceID, waitForCurrentPoll: serviceID == "telegram")
            state.lastError = nil
        } catch {
            state.lastError = "\(Theme.serviceName(serviceID)) retry failed: \(error.localizedDescription)"
        }
        state.updateServiceHealth(engine.currentServiceHealth)
        // Tell the Settings tab to re-read health from the DB so the card repaints
        // green/red without the user having to navigate away and back.
        NotificationCenter.default.post(name: .serviceHealthDidChange, object: nil)
    }

    /// Registers (or refreshes) a single service adapter from current settings.
    /// Safe to call repeatedly — skipping a service if prerequisites aren't met,
    /// replacing an existing registration when something changed. Used at launch,
    /// when settings change, and when the user clicks Retry on a broken service.
    @MainActor
    private func registerAdapter(serviceID: String,
                                 engine: PollEngine,
                                 db: AppDatabase,
                                 state: AppState) {
        let config = (try? db.dbQueue.read { db in
            try ServiceConfig.fetchOne(db, key: serviceID)
        }) ?? ServiceConfig.default(for: serviceID)
        let isLocalOnly = SettingsRepository().loadLocalOnlyMode()

        // The sample world has no live connections; a real adapter would be the
        // one thing that could send a sample draft. Setup re-registers on exit.
        guard !DemoSeeder.isActive else { return }

        switch serviceID {
        case "imessage":
            // iMessage is always available; FDA/permission errors surface via health.
            if state.adapters["imessage"] == nil {
                let adapter = iMessageAdapter()
                engine.register(adapter: adapter, config: config)
                state.adapters["imessage"] = adapter
            }

        case "signal":
            let repo = SettingsRepository(database: db)
            guard let account = try? repo.loadSignalAccount(), !account.isEmpty else { return }
            // Replace existing adapter if account changed.
            if let existing = state.adapters["signal"] as? SignalCLIAdapter {
                existing.stop()
            }
            let adapter = SignalCLIAdapter(accountNumber: account)
            engine.register(adapter: adapter, config: config)
            state.adapters["signal"] = adapter

        case "telegram":
            guard config.enabled else {
                if let adapter = state.adapters.removeValue(forKey: serviceID) as? SubprocessAdapter {
                    engine.unregister(serviceID: serviceID, stopAdapter: false)
                    _ = adapter.stopUnlessSigningIn()
                }
                return
            }
            guard let adapter = getTelegramAdapter() else { return }
            if state.adapters[serviceID] == nil {
                engine.register(adapter: adapter, config: config)
                state.adapters[serviceID] = adapter
            }

        case "slack":
            guard !isLocalOnly, !SlackWorkspaceStore.load().isEmpty else { return }
            if let existing = state.adapters["slack"] as? SlackAdapter {
                existing.reloadWorkspaces()
                return
            }
            let adapter = SlackAdapter()
            engine.register(adapter: adapter, config: config)
            state.adapters["slack"] = adapter

        case "whatsapp":
            // Opt-in and read-only: the adapter only exists while the service is enabled,
            // so a disabled WhatsApp never touches the store (the realtime monitor polls
            // every registered adapter regardless of config).
            if !config.enabled {
                if state.adapters["whatsapp"] != nil {
                    engine.unregister(serviceID: "whatsapp")
                    state.adapters["whatsapp"] = nil
                }
                return
            }
            if state.adapters["whatsapp"] == nil {
                let adapter = WhatsAppAdapter()
                engine.register(adapter: adapter, config: config)
                state.adapters["whatsapp"] = adapter
            }

        default:
            break
        }
    }

    private func getTelegramAdapter() -> SubprocessAdapter? {
        let credentials = telegramCredentials()
        if let telegramAdapter {
            telegramAdapter.updateSavedTelegramCredentials(apiId: credentials.apiId, apiHash: credentials.apiHash)
            return telegramAdapter
        }
        guard let binaryPath = telegramAdapterPath() else { return nil }
        let sessionPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/llmessenger/data/telegram/session").path
        let adapter = SubprocessAdapter(serviceID: "telegram", adapterPath: binaryPath, config: [
            "api_id": credentials.apiId,
            "api_hash": credentials.apiHash,
            "session_path": sessionPath
        ])
        telegramAdapter = adapter
        return adapter
    }

    private func telegramAdapterPath() -> String? {
        let bundled = Bundle.main.path(forResource: "telegram-adapter", ofType: nil)
        if let p = bundled, FileManager.default.fileExists(atPath: p) { return p }

        let community = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/llmessenger/adapters/telegram/telegram-adapter")
        if FileManager.default.fileExists(atPath: community.path) { return community.path }

        return nil
    }

    private func telegramCredentials() -> (apiId: String, apiHash: String) {
        let creds = SettingsRepository().loadTelegramCredentials()
        let environment = ProcessInfo.processInfo.environment
        return (
            creds.apiId.isEmpty ? (environment["TELEGRAM_API_ID"] ?? "") : creds.apiId,
            creds.apiHash.isEmpty ? (environment["TELEGRAM_API_HASH"] ?? "") : creds.apiHash
        )
    }
}
