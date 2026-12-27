import AppKit
import SwiftUI

/// A floating Liquid Glass card like the progress window, near the top of the screen.
/// `takesKeyboard` lets you type in it, without making Stow the active app.
final class GlassCardPanel: NSPanel {
    /// Which end of the screen it sits at, and stays put at when it changes size.
    enum Edge { case top, bottom }

    private let takesKeyboard: Bool
    private let edge: Edge

    init(width: CGFloat, takesKeyboard: Bool = false, edge: Edge = .top) {
        self.takesKeyboard = takesKeyboard
        self.edge = edge
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { takesKeyboard }

    /// Shows `view` at the top (or bottom) centre of the screen you're on, clear of the
    /// menu bar and the Dock.
    func present(_ view: some View) {
        let glass = NSGlassEffectView()
        glass.cornerRadius = 24
        glass.contentView = FirstClickHostingView(rootView: view)
        contentView = glass
        fitToContent()
        if let visible = (ShelfPanelController.screenWithMouse() ?? NSScreen.main)?.visibleFrame {
            let y = edge == .top ? visible.maxY - frame.height - 24 : visible.minY + 24
            setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: y))
        }
        orderFrontRegardless()
        if takesKeyboard {
            makeKey()
        }
    }

    /// Fits the window to its contents, keeping its edge where it is.
    func fitToContent() {
        guard let hosting = (contentView as? NSGlassEffectView)?.contentView else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard size != frame.size else { return }
        let y = edge == .top ? frame.maxY - size.height : frame.minY
        setFrame(NSRect(x: frame.minX, y: y, width: size.width, height: size.height), display: true)
        invalidateShadow()
    }
}

/// The project panel: names the client and the shoot, shows where everything will go,
/// makes the folders and starts the copy.
final class OffloadSetupController {
    private let settings: AppSettings
    private let panel = GlassCardPanel(width: OffloadSetupView.width, takesKeyboard: true)
    private var model: OffloadSetupModel?

    var source: OffloadSource? { model?.source }
    var onReady: ([OffloadJob]) -> Void = { _ in }
    var isBusy: () -> Bool = { false }

    init(settings: AppSettings) {
        self.settings = settings
    }

    func show(_ source: OffloadSource, _ inventory: CardInventory) {
        // Already open for this card: keep what's been typed.
        if let model, model.source === source {
            panel.orderFrontRegardless()
            panel.makeKey()
            return
        }
        let model = OffloadSetupModel(source: source, inventory: inventory, settings: settings)
        self.model = model
        model.isBusy = { [weak self] in self?.isBusy() ?? false }
        model.onReady = { [weak self] jobs in
            self?.close()
            self?.onReady(jobs)
        }
        panel.present(OffloadSetupView(
            model: model,
            settings: settings,
            onResize: { [weak self] in self?.panel.fitToContent() },
            onClose: { [weak self] in self?.close() }
        ))
        model.readShootDate()
    }

    func close() {
        model = nil
        panel.close()
    }
}

@Observable
final class OffloadSetupModel {
    let source: OffloadSource
    let inventory: CardInventory
    /// Already copied in an earlier offload, and what's left.
    let known: [String: KnownCopy]
    let newFiles: [CardFile]
    private let settings: AppSettings

    /// Make the second copy too, when there's somewhere for it to go.
    var makesSecondCopy = true
    var client = ""
    var project = ""
    /// Changing it by hand stops the date read from the card from replacing it.
    var date = Date() {
        didSet { hasChosenDate = true }
    }
    private(set) var shootDate: ShootDate?
    private(set) var isCreating = false
    private(set) var failure: String?

    /// The folders are made: start copying into them.
    @ObservationIgnored var onReady: ([OffloadJob]) -> Void = { _ in }
    /// Another card is still being copied.
    @ObservationIgnored var isBusy: () -> Bool = { false }

    @ObservationIgnored private var hasChosenDate = false

    init(source: OffloadSource, inventory: CardInventory, settings: AppSettings) {
        self.source = source
        self.inventory = inventory
        self.settings = settings
        known = source.memory?.known ?? [:]
        newFiles = inventory.files.filter { [known] in known[$0.path] == nil }
        // More from a card you've used before: usually the same client.
        client = source.memory?.latest?.client ?? ""
    }

    func readShootDate() {
        Task { [weak self, url = source.url, newFiles] in
            guard let found = await ShootDate.read(from: url, CardInventory(files: newFiles)), let self else { return }
            self.shootDate = found
            if !self.hasChosenDate {
                self.date = found.date
                self.hasChosenDate = false
            }
            // The same day as last time: carry on with the same shoot.
            if let latest = self.source.memory?.latest, self.project.isEmpty,
               Calendar.current.isDate(latest.shootDate, inSameDayAs: found.date) {
                self.project = latest.project
            }
        }
    }

    // MARK: - What it adds up to

    var destination: OffloadDestination? {
        settings.offloadDestinationBookmark.flatMap { OffloadDestination(bookmark: $0) }
    }

    /// The second destination, if it's connected.
    var secondDestination: OffloadDestination? {
        settings.secondDestinationBookmark.flatMap { OffloadDestination(bookmark: $0) }
    }

    /// Its name when it's set but not connected.
    func missingSecondName(_ second: OffloadDestination?) -> String? {
        guard second == nil, let bookmark = settings.secondDestinationBookmark else { return nil }
        return OffloadDestination.savedName(in: bookmark) ?? "The second drive"
    }

    private var knownOnSecond: [String: KnownCopy] { source.memory?.onSecond ?? [:] }

    private var trimmedClient: String { FolderTemplate.safeName(client) }
    private var trimmedProject: String { FolderTemplate.safeName(project) }

    /// Only what the folder template has a place for is asked for.
    var needsClient: Bool { settings.folderTemplate.usesClient }
    var needsProject: Bool { settings.folderTemplate.usesProject }

    private var hasNames: Bool {
        (!needsClient || !trimmedClient.isEmpty) && (!needsProject || !trimmedProject.isEmpty)
    }

    var projectPath: [String] {
        settings.folderTemplate.projectPath(client: trimmedClient, project: trimmedProject, date: date)
    }

    private func layout(client: String, project: String) -> OffloadLayout {
        OffloadLayout(
            subfolders: settings.folderTemplate.subfolderPaths(client: client, project: project, date: date),
            sortByType: settings.sortOffloadByType
        )
    }

    /// The preview, with stand-ins for what hasn't been typed yet.
    func treeLines(destination: OffloadDestination?) -> [FolderTreeLine] {
        let client = trimmedClient.isEmpty ? "Client" : trimmedClient
        let project = trimmedProject.isEmpty ? "Shoot name" : trimmedProject
        let template = settings.folderTemplate
        return FolderTreeLine.lines(
            destination: destination?.name ?? "Destination",
            project: template.projectPath(client: client, project: project, date: date),
            subfolders: layout(client: client, project: project).allFolders(for: Set(newFiles.map(\.kind)))
        )
    }

    /// Recent clients that match what's typed so far, to fill in with a click.
    var clientSuggestions: [String] {
        Self.suggestions(for: client, from: settings.recentClients)
    }

    static func suggestions(for typed: String, from recent: [String]) -> [String] {
        let typed = typed.trimmingCharacters(in: .whitespaces)
        return Array(recent.filter {
            $0 != typed && (typed.isEmpty || $0.localizedStandardContains(typed))
        }.prefix(3))
    }

    /// Why the folders can't be made yet, when it's something to fix rather than a
    /// field to fill in.
    func problem(destination: OffloadDestination?) -> String? {
        if let failure { return failure }
        if isBusy() {
            return "Stow is still copying another card. This one can start when that's done."
        }
        if let problem = settings.folderTemplate.problem {
            return "The folder template in Settings needs fixing. \(problem)"
        }
        guard let destination else {
            guard let bookmark = settings.offloadDestinationBookmark else { return nil }
            let name = OffloadDestination.savedName(in: bookmark) ?? "The destination"
            return "“\(name)” isn't connected. Plug it in, or choose another destination."
        }
        if destination.isInside(source.url) {
            return "The destination is on the \(source.isCard ? "card" : "folder") you're offloading. Choose another one."
        }
        let needed = newFiles.reduce(0) { $0 + $1.size }
        if let free = destination.freeSpace, free < needed {
            let short = (needed - free).formatted(.byteCount(style: .file))
            return "“\(destination.name)” needs \(short) more free space for these files."
        }
        if makesSecondCopy, let second = secondDestination {
            if second.isInside(source.url) {
                return "The second copy would go on the \(source.isCard ? "card" : "folder") you're offloading. Choose another place in Settings."
            }
            let needed = inventory.files.filter { knownOnSecond[$0.path] == nil }.reduce(0) { $0 + $1.size }
            if let free = second.freeSpace, free < needed {
                let short = (needed - free).formatted(.byteCount(style: .file))
                return "“\(second.name)” needs \(short) more free space. Free some, or turn off the second copy."
            }
        }
        return nil
    }

    func canCreate(destination: OffloadDestination?) -> Bool {
        destination != nil && !isCreating && hasNames
            && problem(destination: destination) == nil
    }

    /// The same client and shoot offloaded before, or a folder made by hand.
    func alreadyExists(destination: OffloadDestination?) -> Bool {
        guard let destination, hasNames else { return false }
        let folder = projectPath.reduce(destination.url) { $0.appending(path: $1) }
        return ProjectFolders.isFolder(folder) == true
    }

    // MARK: - Actions

    func clearFailure() {
        failure = nil
    }

    func chooseDestination() {
        guard let folder = Self.pickDestination() else { return }
        settings.offloadDestinationBookmark = folder
        failure = nil
    }

    /// Asks for the destination and returns a bookmark to it.
    static func pickDestination() -> Data? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the drive or folder your shoots are kept on."
        guard Dialog.run({ panel.runModal() }) == .OK, let folder = panel.url else { return nil }
        guard let bookmark = ScreenshotWatcher.bookmark(for: folder) else {
            Dialog.showProblem("Couldn't use that folder", details: "Stow couldn't remember where “\(folder.lastPathComponent)” is. Choose another one.")
            return nil
        }
        return bookmark
    }

    func create() {
        guard let destination, canCreate(destination: destination) else { return }
        isCreating = true
        let path = projectPath
        let layout = layout(client: trimmedClient, project: trimmedProject)
        let second = makesSecondCopy ? secondDestination : nil
        Task {
            do {
                var places = [(destination, known)]
                if let second, second.url.standardizedFileURL != destination.url.standardizedFileURL {
                    places.append((second, knownOnSecond))
                }
                var jobs: [OffloadJob] = []
                for (place, known) in places {
                    let folder = try await ProjectFolders.create(in: place.url, project: path, subfolders: layout.subfolders)
                    let job = OffloadJob(
                        source: source,
                        files: inventory.files,
                        projectFolder: folder,
                        destinationName: place.name,
                        layout: layout,
                        known: known
                    )
                    job.client = trimmedClient
                    job.project = trimmedProject
                    job.shootDate = date
                    jobs.append(job)
                }
                settings.rememberClient(client)
                onReady(jobs)
            } catch {
                failure = error.localizedDescription
            }
            isCreating = false
        }
    }
}

struct OffloadSetupView: View {
    @Bindable var model: OffloadSetupModel
    let settings: AppSettings
    let onResize: () -> Void
    let onClose: () -> Void

    @FocusState private var focus: Field?

    private enum Field { case client, project }

    static let width: CGFloat = 420

    var body: some View {
        // Looked up once per update: it asks the disk.
        let destination = model.destination
        VStack(alignment: .leading, spacing: 12) {
            header
            form(destination)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
        .onExitCommand(perform: onClose)
        .onAppear { focus = model.needsClient ? .client : .project }
        .onChange(of: [model.client, model.project]) { model.clearFailure() }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(caption)
                    .font(.caption.weight(.semibold))
                    .textCase(.uppercase)
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Text(CardNoticeText(model.source).title)
                    .font(.headline)
                    .monospacedDigit()
            }
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .background(.quaternary, in: Circle())
            .help("Close")
            .accessibilityLabel("Close")
        }
    }

    private var caption: String {
        let cameras = model.inventory.cameras.map(\.rawValue).joined(separator: " + ")
        let thing = model.source.isCard ? "card" : "folder"
        return cameras.isEmpty ? "Offload \(thing)" : "Offload \(cameras) \(thing)"
    }

    @ViewBuilder
    private func form(_ destination: OffloadDestination?) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            if model.needsClient {
                GridRow {
                    label("Client")
                    VStack(alignment: .leading, spacing: 5) {
                        TextField("Client", text: $model.client, prompt: Text("WPI Athletics"))
                            .focused($focus, equals: .client)
                            .onSubmit { focus = .project }
                        if !model.clientSuggestions.isEmpty {
                            suggestions
                        }
                    }
                }
            }
            if model.needsProject {
                GridRow {
                    label("Shoot")
                    TextField("Shoot", text: $model.project, prompt: Text("Football vs RPI"))
                        .focused($focus, equals: .project)
                        .onSubmit { model.create() }
                }
            }
            GridRow {
                label("Date")
                HStack {
                    DatePicker("Date", selection: $model.date, displayedComponents: .date)
                        .labelsHidden()
                    if let days = model.shootDate?.dayCount, days > 1 {
                        Text("Files from \(days) days; this is the latest")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            GridRow {
                label("Save to")
                HStack {
                    if let destination {
                        Text(destination.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let free = destination.freeSpace {
                            Text("\(free.formatted(.byteCount(style: .file))) free")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button(destination == nil ? "Choose…" : "Change…") { model.chooseDestination() }
                        .controlSize(.small)
                }
            }
            secondCopyRow(destination)
        }
        .textFieldStyle(.roundedBorder)
        .labelsHidden()

        tree(destination)

        if let problem = model.problem(destination: destination) {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if model.alreadyExists(destination: destination) {
            Label("This project folder already exists. Stow will add to it and leave what's in it alone.", systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        HStack {
            FolderStyleMenu(settings: settings)
                .fixedSize()
            Spacer()
            Button("Cancel", action: onClose)
            Button("Create and Copy") { model.create() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canCreate(destination: destination))
        }
    }

    @ViewBuilder
    private func secondCopyRow(_ destination: OffloadDestination?) -> some View {
        let second = model.secondDestination
        if let second {
            GridRow {
                label("Also to")
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Toggle("Also copy to \(second.name)", isOn: $model.makesSecondCopy)
                        Text(second.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let free = second.freeSpace {
                            Text("\(free.formatted(.byteCount(style: .file))) free")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let destination, destination.isOnSameDrive(as: second) {
                        Text("On the same drive as the first copy")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        } else if let missing = model.missingSecondName(second) {
            GridRow {
                label("Also to")
                Text("“\(missing)” isn't connected, so this makes one copy.")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
            .accessibilityHidden(true)
    }

    private var suggestions: some View {
        HStack(spacing: 6) {
            ForEach(model.clientSuggestions, id: \.self) { client in
                Button {
                    model.client = client
                    focus = .project
                } label: {
                    Text(client)
                        .font(.caption)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Use “\(client)”")
            }
        }
    }

    private func tree(_ destination: OffloadDestination?) -> some View {
        FolderTreeView(lines: model.treeLines(destination: destination))
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Folders to create")
    }
}
