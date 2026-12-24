import AppKit

/// Runs slow polling work one at a time and drops ticks while a poll is in flight.
/// Pause/resume generations ensure a result begun before a lifecycle change is ignored.
final class SerialPollScheduler {
    private let queue: DispatchQueue
    private let completionQueue: DispatchQueue
    private let lock = NSLock()
    private var isActive = false
    private var isStopped = false
    private var isInFlight = false
    private var generation: UInt = 0

    init(
        queue: DispatchQueue = DispatchQueue(label: "com.mike.movebreak.detection", qos: .utility),
        completionQueue: DispatchQueue = .main
    ) {
        self.queue = queue
        self.completionQueue = completionQueue
    }

    func resume() {
        lock.withLock {
            guard !isStopped else { return }
            generation &+= 1
            isActive = true
        }
    }

    func pause() {
        lock.withLock {
            generation &+= 1
            isActive = false
        }
    }

    func shutdown() {
        lock.withLock {
            generation &+= 1
            isActive = false
            isStopped = true
        }
    }

    /// Returns false when the tick was skipped because polling is paused, stopped, or busy.
    @discardableResult
    func request<Input, Output>(
        inspect: @escaping () -> Input,
        accept: @escaping (Input) -> Output,
        completion: @escaping (Output) -> Void
    ) -> Bool {
        let requestID: UInt? = lock.withLock {
            guard isActive, !isStopped, !isInFlight else { return nil }
            isInFlight = true
            return generation
        }
        guard let requestID else { return false }

        queue.async { [weak self] in
            guard let self else { return }
            let input = inspect()

            let output: Output? = self.lock.withLock {
                defer { self.isInFlight = false }
                guard self.isActive, !self.isStopped, self.generation == requestID else {
                    return nil
                }
                return accept(input)
            }

            guard let output else { return }
            self.completionQueue.async { [weak self] in
                guard let self else { return }
                let shouldDeliver = self.lock.withLock {
                    self.isActive && !self.isStopped && self.generation == requestID
                }
                if shouldDeliver { completion(output) }
            }
        }
        return true
    }

    /// Serializes non-poll detector mutations with classification acceptance.
    func perform(_ work: @escaping () -> Void) {
        let shouldSchedule = lock.withLock { !isStopped }
        if shouldSchedule { queue.async(execute: work) }
    }
}

/// Pure launch selection; preserve PT, prompt, then builder precedence regardless of flag order.
enum LaunchMode: Equatable {
    case normal
    case demo
    case demoPT
    case demoBuilder

    init(arguments: [String]) {
        if arguments.contains("--demo-pt") {
            self = .demoPT
        } else if arguments.contains("--demo") {
            self = .demo
        } else if arguments.contains("--demo-builder") {
            self = .demoBuilder
        } else {
            self = .normal
        }
    }
}

/// The menu's Groundwork sync status line and its Retry item.
final class GroundworkSyncMenuItems {
    let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let retry: NSMenuItem

    init(target: AnyObject, retryAction: Selector) {
        retry = NSMenuItem(title: "Retry Groundwork Sync", action: retryAction, keyEquivalent: "")
        retry.target = target
        status.isEnabled = false
    }

    func add(to menu: NSMenu) {
        // Otherwise AppKit enables every item whose action has a target, including Retry.
        menu.autoenablesItems = false
        menu.addItem(status)
        menu.addItem(retry)
    }

    func update(_ outbox: GroundworkOutboxStatus) {
        status.title = outbox.summary
        retry.isEnabled = outbox.canRetry
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let detector = SessionDetector()
    private let prompt = PromptPanelController()
    private let routineWindow = RoutineWindowController()
    private let routineBuilder = RoutineBuilderWindowController()
    private let routineStore = RoutineStore.shared
    private let routineProvider = GroundworkRoutineProvider()
    private lazy var pollScheduler = SerialPollScheduler()
    private lazy var offerGate = RoutineOfferGate(
        checklist: routineWindow,
        currentState: { [weak self] in self?.detectedState ?? .idle },
        present: { [weak self] state in self?.showRoutineOffer(for: state) }
    )

    private lazy var syncItems = GroundworkSyncMenuItems(
        target: self, retryAction: #selector(retryGroundworkSync(_:))
    )
    private var statusItem: NSStatusItem?
    private var pollTimer: Timer?
    private var isPaused = false
    private var detectedState: SessionState = .idle

    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpControlSurfaces()
        guard detector.isSupported else {
            reportUnsupported()
            return
        }

        let mode = LaunchMode(arguments: CommandLine.arguments)
        switch mode {
        case .normal:
            startNormalRuntime()
        case .demo, .demoPT, .demoBuilder:
            presentDemo(mode)
        }
    }

    private func setUpControlSurfaces() {
        setUpStatusItem()
        SessionLogger.shared.recoverAndRetry()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshGroundworkSyncStatus),
            name: .groundworkOutboxChanged,
            object: nil
        )

        // The menu bar may be full, in which case the status item is never shown and this
        // is the only way to reach a running instance.
        RemoteControl.listen { [weak self] command in
            guard let self else { return }
            switch command {
            case .show:
                let state = self.detectedState == .idle ? .meeting : self.detectedState
                self.requestOfferManually(for: state)
            case .quit:
                NSApplication.shared.terminate(nil)
            case .pause:
                self.setPaused(!self.isPaused)
            }
        }

    }

    /// Present demo panels without starting polling or the updater.
    private func presentDemo(_ mode: LaunchMode) {
        switch mode {
        case .demoPT:
            wirePromptCallbacks()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.routineWindow.show(Routines.demoGenerated)
            }
        case .demo:
            wirePromptCallbacks()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.prompt.show(for: .meeting, offer: .generated(Routines.demoGenerated))
            }
        case .demoBuilder:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.routineBuilder.show(store: self.routineStore)
            }
        case .normal:
            return
        }
    }

    private func startNormalRuntime() {
        // Polling runs on a background queue, so this callback arrives off the main
        // thread. Every UI touch from here must hop back, or AppKit aborts the process.
        detector.onPromptDue = { [weak self] state in
            onMain {
                guard let self, !self.isPaused else { return }
                self.offerGate.request(for: state)
            }
        }
        wirePromptCallbacks()
        startPolling()

        Updater.shared.isSafeToInstall = { [weak self] in
            guard let self else { return false }
            return !self.isPaused
                && self.detectedState == .idle
                && !self.prompt.isVisible
                && !self.routineWindow.isVisible
                && !self.routineBuilder.isVisible
        }
        Updater.shared.start()
    }

    private func wirePromptCallbacks() {
        prompt.onChoose = { [weak self] routine in
            onMain {
                guard let self else { return }
                self.pollScheduler.perform { [detector = self.detector] in
                    detector.recordRoutineStarted()
                }
                self.routineWindow.show(routine.shuffledForSession())
            }
        }
        prompt.onDecline = { [weak self] in
            guard let self else { return }
            self.pollScheduler.perform { [detector = self.detector] in detector.recordDecline() }
        }
        prompt.onTimeout = { [weak self] in
            guard let self else { return }
            self.pollScheduler.perform { [detector = self.detector] in detector.recordTimeout() }
        }
        prompt.onDismiss = { [weak self] in
            self?.routineProvider.cancel()
        }
        routineWindow.onFinish = { completion, saved in
            SessionLogger.shared.logCompletion(completion: completion) { result in
                saved(result.map { _ in () })
            }
        }
    }

    /// Asked for by the user, so an open checklist comes forward instead of nothing happening.
    private func requestOfferManually(for state: SessionState) {
        offerGate.request(for: state)
        routineWindow.bringForward()
    }

    /// Reached only through `offerGate`, which holds prompts while a checklist is open.
    private func showRoutineOffer(for state: SessionState) {
        let presentation = prompt.showLoading(for: state)
        let localRoutines = routineStore.resolvedRoutines
        routineProvider.requestOffer(localRoutines: localRoutines) { [weak self] _, offer in
            guard let self else { return }
            self.prompt.update(presentation, for: state, offer: offer)
        }
    }

    // MARK: - Polling

    private func startPolling() {
        pollScheduler.resume()
        pollTimer = Timer.scheduledTimer(
            withTimeInterval: Preferences.pollInterval, repeats: true
        ) { [weak self] _ in
            guard let self, !self.isPaused else { return }
            self.requestPoll()
        }
        pollTimer?.tolerance = 0.5
    }

    private func requestPoll() {
        pollScheduler.request(
            inspect: { [detector] in detector.inspect() },
            accept: { [detector] classification in
                detector.accept(classification)
                return classification
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.detectedState = result.state
                self.updateStatusTitle(result.state)
                Updater.shared.installStagedUpdateIfPossible()
            }
        )
    }

    // MARK: - Menu bar

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            // If the SF Symbol can't be resolved the button renders with no content and
            // becomes an invisible, unclickable gap in the menu bar — so always leave a
            // visible fallback.
            if let image = NSImage(
                systemSymbolName: "figure.flexibility",
                accessibilityDescription: "MoveBreak"
            ) {
                button.image = image
            } else {
                button.title = "MB"
            }
        }
        item.menu = buildMenu()
        statusItem = item

        // The menu bar silently drops status items when it runs out of room, which looks
        // identical to the app having failed to start. Report the actual geometry so that
        // case is distinguishable.
        if CommandLine.arguments.contains("--status-check") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let frame = item.button?.window?.frame
                FileHandle.standardError.write(Data("""
                status item: visible=\(item.isVisible) \
                length=\(item.length) \
                window=\(frame.map { "\($0)" } ?? "none") \
                hasImage=\(item.button?.image != nil) \
                title=\"\(item.button?.title ?? "")\"

                """.utf8))
            }
        }
    }

    /// The routine list is now user-editable (`RoutineStore`), so the menu is built once
    /// with a placeholder gap between two separators, and `refreshRoutineItems` refills
    /// that gap on every open — see `menuNeedsUpdate`.
    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let status = NSMenuItem(title: "Watching for meetings…", action: nil, keyEquivalent: "")
        status.isEnabled = false
        status.tag = MenuTag.status.rawValue
        menu.addItem(status)
        menu.addItem(.separator())

        let routinesEnd = NSMenuItem.separator()
        routinesEnd.tag = MenuTag.routinesEnd.rawValue
        menu.addItem(routinesEnd)

        let editRoutines = NSMenuItem(
            title: "Edit Routines…",
            action: #selector(editRoutines(_:)),
            keyEquivalent: ""
        )
        editRoutines.target = self
        menu.addItem(editRoutines)

        menu.addItem(.separator())

        syncItems.add(to: menu)
        refreshGroundworkSyncStatus()

        menu.addItem(.separator())

        let pause = NSMenuItem(
            title: "Pause Detection",
            action: #selector(togglePause(_:)),
            keyEquivalent: ""
        )
        pause.target = self
        pause.tag = MenuTag.pause.rawValue
        menu.addItem(pause)

        let quit = NSMenuItem(
            title: "Quit MoveBreak",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quit)

        refreshRoutineItems(in: menu)
        return menu
    }

    /// Removes whatever routine items are currently sitting before the `routinesEnd`
    /// separator and re-adds one per routine that has at least one exercise picked.
    private func refreshRoutineItems(in menu: NSMenu) {
        guard let endIndex = menu.items.firstIndex(where: { $0.tag == MenuTag.routinesEnd.rawValue })
        else { return }

        // Routine items sit between the first separator (index 1) and `routinesEnd`.
        for index in stride(from: endIndex - 1, through: 2, by: -1) {
            menu.removeItem(at: index)
        }

        let generated = NSMenuItem(
            title: "Start Groundwork Break…",
            action: #selector(startRoutine(_:)),
            keyEquivalent: ""
        )
        generated.target = self
        generated.representedObject = MenuTag.generatedRoutineKey
        menu.insertItem(generated, at: 2)

        for (offset, routine) in routineStore.resolvedRoutines.enumerated() {
            let item = NSMenuItem(
                title: "Local: \(routine.title)",
                action: #selector(startRoutine(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = routine.key
            menu.insertItem(item, at: 3 + offset)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshRoutineItems(in: menu)
    }

    private enum MenuTag: Int {
        static let generatedRoutineKey = "__groundwork__"
        case status = 1
        case pause = 2
        case routinesEnd = 3
    }

    private func updateStatusTitle(_ state: SessionState) {
        guard let item = statusItem?.menu?.item(withTag: MenuTag.status.rawValue) else { return }
        if isPaused {
            item.title = "Detection paused"
            return
        }
        switch state {
        case .idle:    item.title = "Watching for meetings…"
        case .meeting: item.title = "In a meeting"
        case .video:   item.title = "Watching a video"
        }
    }

    // MARK: - Actions

    @objc private func startRoutine(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        if key == MenuTag.generatedRoutineKey {
            requestOfferManually(for: detectedState)
            return
        }
        guard
              let routine = routineStore.resolvedRoutines.first(where: { $0.key == key })
        else { return }
        offerGate.discard()
        prompt.dismiss(cancelTimer: true)
        pollScheduler.perform { [detector] in detector.recordRoutineStarted() }
        routineWindow.show(routine.shuffledForSession())
    }

    @objc private func editRoutines(_ sender: NSMenuItem) {
        routineBuilder.show(store: routineStore)
    }

    @objc private func retryGroundworkSync(_ sender: NSMenuItem) {
        GroundworkOutbox.shared.retryFailed()
    }

    @objc private func refreshGroundworkSyncStatus() {
        syncItems.update(GroundworkOutbox.shared.status)
    }

    @objc private func togglePause(_ sender: NSMenuItem) {
        setPaused(!isPaused)
    }

    private func setPaused(_ paused: Bool) {
        isPaused = paused
        if paused {
            pollScheduler.pause()
            pollScheduler.perform { [detector] in detector.recordPause() }
        } else {
            pollScheduler.perform { [detector] in detector.recordResume() }
            pollScheduler.resume()
        }
        statusItem?.menu?.item(withTag: MenuTag.pause.rawValue)?.title =
            paused ? "Resume Detection" : "Pause Detection"
        if paused {
            offerGate.discard()
            prompt.dismiss(cancelTimer: true)
        }
        updateStatusTitle(detectedState)
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        pollTimer = nil
        pollScheduler.shutdown()
        routineProvider.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    private func reportUnsupported() {
        guard let item = statusItem?.menu?.item(withTag: MenuTag.status.rawValue) else { return }
        item.title = "Unsupported: needs macOS 14.4+"
    }
}
