import AppKit
import Observation

/// Entry point. Stow is a plain AppKit app with no SwiftUI `App` and no storyboard,
/// so we create the application and its delegate ourselves.
@main
struct StowMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        // `NSApplication.delegate` is a weak reference, so keep our own strong
        // reference alive for as long as the run loop runs.
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

/// Owns the menu bar icon, the shelf, and the pieces that connect them.
///
/// There is no Dock icon and no main window: `INFOPLIST_KEY_LSUIElement = YES` in the
/// target's build settings writes `LSUIElement` into the generated Info.plist, which
/// makes macOS treat Stow as an "agent" app.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = AppSettings()
    private lazy var viewModel = ShelfViewModel(settings: settings)
    private lazy var shelf = ShelfPanelController(viewModel: viewModel, settings: settings)
    private lazy var updateChecker = UpdateChecker(settings: settings)
    private lazy var settingsWindow = SettingsWindowController(settings: settings, updateChecker: updateChecker)
    private lazy var tour = TourController(settings: settings) { [weak self] in self?.viewModel.items.isEmpty ?? true }
    private let dragMonitor = DragMonitor()
    private let screenshotWatcher = ScreenshotWatcher()
    private lazy var clipboardWatcher = ClipboardWatcher(viewModel: viewModel)
    private let shareInbox = ShareInbox()
    private let cardWatcher = CardWatcher()
    private lazy var cardNotice = CardNoticePanel()
    private lazy var offloadSetup = OffloadSetupController(settings: settings)
    private let offload = OffloadController()
    private lazy var history = OffloadHistory()
    private lazy var historyWindow = OffloadHistoryWindowController(history: history)
    private var autosave: ShelfAutosave?
    private var hotKey: HotKey?

    private var statusItem: NSStatusItem?
    private var toggleShelfItem: NSMenuItem?
    private var clearShelfItem: NSMenuItem?
    private var resetPositionItem: NSMenuItem?
    private var updateAvailableItem: NSMenuItem?
    private var offloadCardItem: NSMenuItem?
    private var offloadStatusItem: NSMenuItem?

    /// True when the app is only hosting the unit tests (StowTests), which exercise
    /// the pieces directly: then the menu bar item, shelf and watchers stay off.
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningTests else { return }

        // Bring settings and the shelf over from the old sandboxed build, once.
        SandboxMigration.runIfNeeded()

        // Put back what was on the shelf at the last quit, then clean up Stow's own
        // copies that are no longer on it, and save from now on.
        let archive = ShelfArchive()
        viewModel.loadSaved(archive.load())
        viewModel.trashLeftoverPromisedFiles()
        autosave = ShelfAutosave(viewModel: viewModel, archive: archive)

        setUpStatusItem()
        // Tell AppKit that Stow can hand file URLs to services, so right-clicking
        // shelf items gets a Services submenu (see ShelfCollectionView).
        NSApp.registerServicesMenuSendTypes([.fileURL], returnTypes: [])

        dragMonitor.onDragBegan = { [weak self] point in
            guard let self else { return }
            // A shake brings the shelf right to the pointer.
            self.shelf.dragBegan(at: point, nearPointer: self.settings.shelfTrigger == .shake)
        }
        dragMonitor.onDragEnded = { [weak self] in self?.shelf.dragEnded() }
        dragMonitor.trigger = { [weak self] in self?.settings.shelfTrigger ?? .anyDrag }
        dragMonitor.start()

        // New screenshots, and things shared from other apps' Share menus, land on
        // the shelf like a drop.
        screenshotWatcher.onScreenshots = { [weak self] urls in
            self?.stow(urls.map { .file($0) })
            Verses.shared.happened(.screenshotLanded)
        }
        observeScreenshotSetting()
        observeClipboardSetting()
        shareInbox.onItems = { [weak self] items in self?.stow(items) }
        shareInbox.start()

        cardWatcher.onCardReady = { [weak self] card in self?.cardReady(card) }
        cardWatcher.onCardRemoved = { [weak self] card in
            if self?.cardNotice.source === card {
                self?.cardNotice.close()
            }
            if self?.offloadSetup.source === card {
                self?.offloadSetup.close()
            }
            self?.offload.cardRemoved(card)
        }
        cardWatcher.recall = { [weak self] card, inventory in
            guard let self else { return nil }
            let second = self.settings.secondDestinationBookmark.flatMap { OffloadDestination(bookmark: $0) }
            return await self.history.memory(ofCard: card.volumeID, inventory, second: second?.url)
        }
        offload.onRecord = { [weak self] job in self?.history.save(job.record, files: job.rememberedFiles) }
        offload.onEnded = { [weak self] job in
            // Count the card again, so its notice and Offload Card… know what's copied.
            guard let self, self.cardWatcher.cards.contains(where: { $0 === job.source }) else { return }
            job.source.read {}
        }
        offload.onAddToShelf = { [weak self] job in self?.addToShelf(job) }
        cardNotice.onOffload = { [weak self] source in self?.startOffload(source) }
        offloadSetup.isBusy = { [weak self] in self?.offload.isCopying ?? false }
        offloadSetup.onReady = { [weak self] jobs in self?.offload.start(jobs) }
        offload.findCard = { [weak self] card in self?.cardWatcher.url(of: card) }
        offload.makeProgress = { [weak self] in
            if let bubble = self?.shelf.makeCaptionedBubble() { return bubble }
            return VideoProgressPanel()
        }
        cardWatcher.start()

        // The keyboard shortcut (⌃⌥S unless you pick another in Settings) shows or
        // hides the shelf from anywhere. Shown this way, the shelf takes the keyboard,
        // so the arrow keys and typing to filter work straight away.
        hotKey = HotKey { [weak self] in
            self?.shelf.toggle(focus: true)
            Verses.shared.happened(.usedShortcut)
        }
        observeShortcut()

        // A shelf with items stays on screen, so bring it back after a relaunch.
        if !viewModel.items.isEmpty {
            shelf.show(on: ShelfPanelController.screenWithMouse())
        }

        settings.skipVersesForExistingUsers()
        Verses.shared.start(settings: settings)
        if !settings.hasSeenWelcome {
            tour.show()
        }
        updateChecker.checkIfDue()
    }

    /// The Share extension opens stow://inbox to launch Stow when something was
    /// shared while it wasn't running. (While it runs, ShareInbox notices by itself.)
    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.scheme == "stow" }) {
            shareInbox.importPending()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        offload.confirmQuit() ? .terminateNow : .terminateCancel
    }

    /// Puts things on the shelf that didn't arrive by a drop, and shows it.
    private func stow(_ items: [IncomingItem]) {
        viewModel.add(items)
        shelf.show(on: ShelfPanelController.screenWithMouse())
    }

    /// Starts or stops watching for screenshots as the setting and the chosen
    /// folder change.
    private func observeScreenshotSetting() {
        let bookmark = withObservationTracking {
            settings.stowScreenshots ? settings.screenshotFolderBookmark : nil
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeScreenshotSetting()
            }
        }
        screenshotWatcher.watch(bookmark: bookmark)
    }

    /// Starts or stops clipboard history as the setting changes.
    private func observeClipboardSetting() {
        let isOn = withObservationTracking {
            settings.keepClipboardHistory
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeClipboardSetting()
            }
        }
        if isOn {
            clipboardWatcher.start()
        } else {
            clipboardWatcher.stop()
        }
    }

    // MARK: - Menu bar

    private func setUpStatusItem() {
        // Variable length, so there's room for the item count next to the icon.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.delegate = self
        // We set each item's enabled state ourselves in menuNeedsUpdate.
        menu.autoenablesItems = false

        // Shown only once a newer version has been found (downloaded copies only).
        let updateAvailable = makeItem("", action: #selector(offerUpdate))
        updateAvailable.isHidden = true
        menu.addItem(updateAvailable)
        let toggle = makeItem("Show Shelf", action: #selector(toggleShelf))
        menu.addItem(toggle)
        let resetPosition = makeItem("Reset Shelf Position", action: #selector(resetShelfPosition))
        menu.addItem(resetPosition)
        let clear = makeItem("Clear Shelf", action: #selector(clearShelf))
        menu.addItem(clear)
        menu.addItem(.separator())
        // Shown only while there's an offload to look at.
        let offloadStatus = makeItem("", action: #selector(showOffloadStatus))
        offloadStatus.isHidden = true
        menu.addItem(offloadStatus)
        let offloadCard = makeItem("Offload Card…", action: #selector(offloadCard))
        menu.addItem(offloadCard)
        menu.addItem(makeItem("Offload from Folder…", action: #selector(offloadFromFolder)))
        menu.addItem(makeItem("Offload History…", action: #selector(showOffloadHistory)))
        menu.addItem(.separator())
        menu.addItem(makeItem("Settings…", action: #selector(showSettings), keyEquivalent: ","))
        menu.addItem(makeItem("How to Use Stow", action: #selector(showWelcome)))
        let updatesItem = makeItem("Check for Updates…", action: #selector(checkForUpdates))
        // App Store copies are updated by the App Store.
        updatesItem.isHidden = UpdateChecker.isAppStoreCopy
        menu.addItem(updatesItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Stow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
        toggleShelfItem = toggle
        clearShelfItem = clear
        resetPositionItem = resetPosition
        updateAvailableItem = updateAvailable
        offloadCardItem = offloadCard
        offloadStatusItem = offloadStatus
        observeStatusItem()
    }

    /// Keeps the menu bar icon up to date: a filled tray while the shelf holds
    /// anything, with the number of items next to it (unless that's turned off in
    /// Settings). Re-arms itself after every change, like ShelfViewController's
    /// observeItems.
    private func observeStatusItem() {
        withObservationTracking {
            updateStatusItem()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeStatusItem()
            }
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let count = viewModel.items.count
        // SF Symbols are template images, so the icon adapts to light/dark menu bars.
        button.image = NSImage(systemSymbolName: count > 0 ? "tray.full" : "tray", accessibilityDescription: nil)
        button.title = settings.showCountInMenuBar && count > 0 ? "\(count)" : ""
        button.imagePosition = button.title.isEmpty ? .imageOnly : .imageLeading
        let label = switch count {
        case 0: "Stow"
        case 1: "Stow, 1 item on the shelf"
        default: "Stow, \(count) items on the shelf"
        }
        button.setAccessibilityLabel(label)
        showOffload(on: button)
    }

    /// While a card is being copied, the icon shows how far it's got; if the copy needs
    /// you, it shows that until it's sorted out.
    private func showOffload(on button: NSStatusBarButton) {
        guard let job = offload.job, !offload.isComplete else { return }
        let isCopying = job.state == .copying
        button.image = NSImage(systemSymbolName: isCopying ? "tray.and.arrow.down.fill" : "exclamationmark.triangle.fill", accessibilityDescription: nil)
        button.title = isCopying ? "\(offload.percent)%" : ""
        button.imagePosition = isCopying ? .imageLeading : .imageOnly
        button.setAccessibilityLabel(isCopying ? "Stow, copying a card, \(offload.percent) percent" : "Stow, a card isn't finished copying")
    }

    // MARK: - Camera cards

    /// A card has been counted. The notice may already be up for it (Offload Card…
    /// was picked while it was counting); otherwise show one, if that's on. An empty
    /// card has nothing to lose, so it doesn't interrupt.
    private func cardReady(_ card: OffloadSource) {
        if cardNotice.source === card {
            cardNotice.contentChanged()
            return
        }
        if case .ready(let inventory) = card.state, inventory.files.isEmpty { return }
        if settings.promptOnCardInsert {
            cardNotice.show(card)
        }
    }

    /// Opens the project panel once the files have been counted. Until then, or if
    /// there's nothing to offload, the notice says so.
    private func startOffload(_ source: OffloadSource) {
        // This card's copy is under way or unfinished: that's what to show.
        if let job = offload.job, !offload.isComplete, job.source === source || cardWatcher.isSameCard(job.source, source) {
            cardNotice.close()
            offload.showStatus()
            return
        }
        if case .ready(let inventory) = source.state, !inventory.files.isEmpty {
            cardNotice.close()
            // All copied before: there's nothing to name, only copies to check.
            if source.isAllCopied, let memory = source.memory, let latest = memory.latest,
               let folder = memory.known.values.first(where: { $0.projectFolder.path == latest.projectFolder?.path })?.projectFolder
                ?? memory.known.values.first?.projectFolder,
               !offload.isCopying {
                checkCopies(of: source, inventory, memory, latest, in: folder)
            } else {
                offloadSetup.show(source, inventory)
            }
        } else {
            cardNotice.show(source)
        }
    }

    /// Reads every earlier copy again. If one has been lost or damaged since, it's
    /// copied afresh into the last project.
    private func checkCopies(of source: OffloadSource, _ inventory: CardInventory, _ memory: CardMemory, _ latest: OffloadRecord, in folder: URL) {
        let template = settings.folderTemplate
        let layout = OffloadLayout(
            subfolders: template.subfolderPaths(client: latest.client, project: latest.project, date: latest.shootDate),
            sortByType: settings.sortOffloadByType
        )
        func makeJob(_ folder: URL, _ name: String, _ known: [String: KnownCopy]) -> OffloadJob {
            let job = OffloadJob(
                source: source, files: inventory.files, projectFolder: folder, destinationName: name, layout: layout, known: known
            )
            job.client = latest.client
            job.project = latest.project
            job.shootDate = latest.shootDate
            return job
        }
        let first = makeJob(folder, memory.known.values.first { $0.projectFolder == folder }?.destinationName ?? latest.destinationName, memory.known)
        guard let second = settings.secondDestinationBookmark.flatMap({ OffloadDestination(bookmark: $0) }) else {
            offload.start([first])
            return
        }
        // The second copy is checked too, or made now if it hasn't been.
        let path = template.projectPath(client: latest.client, project: latest.project, date: latest.shootDate)
        Task {
            do {
                let folder = try await ProjectFolders.create(in: second.url, project: path, subfolders: layout.subfolders)
                offload.start([first, makeJob(folder, second.name, memory.onSecond)])
            } catch {
                Dialog.showProblem("Couldn't make the second copy", details: error.localizedDescription)
                offload.start([first])
            }
        }
    }

    /// The folders the photos went into, as a stack named after the shoot.
    private func addToShelf(_ job: OffloadJob) {
        let folders = Set(job.rememberedFiles.map { (($0.path as NSString).deletingLastPathComponent) })
            .filter { !$0.isEmpty }
            .sorted()
            .map { job.projectFolder.appending(path: $0, directoryHint: .isDirectory) }
        viewModel.addStack(folders.count >= 2 ? folders : [job.projectFolder], named: job.projectFolder.lastPathComponent)
        shelf.show(on: ShelfPanelController.screenWithMouse())
    }

    /// Offload Card… is a plain command for one card, and a submenu to pick from when
    /// several are plugged in.
    private func updateOffloadCardItem() {
        guard let item = offloadCardItem else { return }
        let cards = cardWatcher.cards
        item.isEnabled = !cards.isEmpty
        item.representedObject = cards.first
        guard cards.count > 1 else {
            item.submenu = nil
            return
        }
        let submenu = NSMenu()
        for card in cards {
            let choice = makeItem(card.name, action: #selector(offloadCard))
            choice.representedObject = card
            submenu.addItem(choice)
        }
        item.submenu = submenu
    }

    // MARK: - Keyboard shortcut

    /// Registers the shortcut chosen in Settings, and registers it again whenever it
    /// changes. While Settings is recording a new one, none is registered, so pressing
    /// the current shortcut gets recorded instead of toggling the shelf.
    private func observeShortcut() {
        let combo = withObservationTracking {
            settings.isRecordingShortcut ? nil : settings.shortcut
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeShortcut()
            }
        }
        if hotKey?.register(combo) == true {
            settings.shortcutProblem = nil
        } else {
            let name = combo?.display ?? "The shortcut"
            settings.shortcutProblem = "\(name) couldn't be set up. Another app may be using it, so try a different one."
            NSLog("Stow: couldn't register the shortcut \(name).")
        }
    }

    private func makeItem(_ title: String, action: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    /// Called just before the menu opens, so its titles always match the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        toggleShelfItem?.title = shelf.isShown ? "Hide Shelf" : "Show Shelf"
        // Clear Shelf keeps pinned items, so there has to be something unpinned.
        clearShelfItem?.isEnabled = viewModel.items.contains { !$0.isPinned }
        if let update = updateChecker.availableUpdate {
            updateAvailableItem?.title = "Download Stow \(update.version)…"
            updateAvailableItem?.isHidden = false
        } else {
            updateAvailableItem?.isHidden = true
        }
        updateChecker.checkIfDue()
        resetPositionItem?.isEnabled = shelf.hasCustomPlacement
        updateOffloadCardItem()
        offloadStatusItem?.title = offload.menuTitle ?? ""
        offloadStatusItem?.isHidden = offload.menuTitle == nil
    }

    // MARK: - Actions

    @objc private func toggleShelf() {
        shelf.toggle()
    }

    /// Forget where the shelf was dragged to and go back to the screen edge.
    @objc private func resetShelfPosition() {
        shelf.resetPlacement()
    }

    @objc private func clearShelf() {
        viewModel.clear()
    }

    @objc private func offloadCard(_ sender: NSMenuItem) {
        guard let card = sender.representedObject as? OffloadSource else { return }
        startOffload(card)
    }

    @objc private func showOffloadStatus() {
        offload.showStatus()
    }

    @objc private func showOffloadHistory() {
        historyWindow.show()
    }

    /// For anything Stow doesn't recognise as a card: pick the folder yourself.
    @objc private func offloadFromFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the card or folder to offload from."
        guard Dialog.run({ panel.runModal() }) == .OK, let folder = panel.url else { return }
        let source = OffloadSource(url: folder, isCard: false)
        cardNotice.show(source)
        source.read { [weak self] in
            // Unless the notice was closed, or another card's took its place.
            if self?.cardNotice.source === source {
                self?.startOffload(source)
            }
        }
    }

    @objc private func showSettings() {
        settingsWindow.show()
    }

    @objc private func showWelcome() {
        tour.show()
    }

    @objc private func checkForUpdates() {
        Task {
            await updateChecker.check(userInitiated: true)
        }
    }

    @objc private func offerUpdate() {
        if let update = updateChecker.availableUpdate {
            updateChecker.offer(update)
        }
    }
}
