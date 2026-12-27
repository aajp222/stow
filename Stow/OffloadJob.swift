import Foundation
import Observation

/// One card being copied to one project folder. It belongs to the app rather than to
/// a window, so it carries on whatever is open or closed.
@Observable
final class OffloadJob {
    enum State: Equatable {
        case copying
        /// Something has to be sorted out first.
        case paused(OffloadProblem)
        /// You stopped it.
        case stopped
        /// Every file has been tried. Whether they all made it is `isComplete`.
        case finished
    }

    struct Failure: Equatable, Identifiable {
        var file: CardFile
        var reason: String
        var id: String { file.path }
    }

    let id = UUID()
    let source: OffloadSource
    /// Everything on the card. Photos taken after it was first counted join at the end.
    private(set) var files: [CardFile]
    /// What to call it in the history.
    var client = ""
    var project = ""
    var shootDate = Date()
    let destinationName: String
    private(set) var projectFolder: URL

    private(set) var state = State.copying
    /// Copied, read back and matching.
    private(set) var verified: [OffloadedFile] = []
    private(set) var failures: [Failure] = []
    /// Files copied in an earlier offload. Each is read again and checked, not copied.
    private(set) var known: [String: KnownCopy]
    /// 0...1, by bytes. A file to copy counts twice: once copied, once checked.
    private(set) var fraction = 0.0
    /// The same as a whole number, which changes far less often.
    private(set) var percent = 0
    /// Bytes safely copied, plus what's been copied of the current file.
    private(set) var copiedBytes: Int64 = 0

    private(set) var totalBytes: Int64

    /// Finds the card or folder again when resuming: a card put back in can turn up
    /// at a different path.
    @ObservationIgnored var locateSource: () -> URL?
    @ObservationIgnored var onProgress: () -> Void = {}
    /// Paused, stopped or finished.
    @ObservationIgnored var onStop: () -> Void = {}
    @ObservationIgnored var beforeCheck: (@Sendable (URL) -> Void)?

    /// Noted at the start: the card gets counted again later on.
    @ObservationIgnored private let cameras: [CameraMake]
    @ObservationIgnored private let layout: OffloadLayout
    @ObservationIgnored private let projectBookmark: Data?
    @ObservationIgnored private let counter = ByteCounter()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runStarted = Date()
    @ObservationIgnored private var fractionAtStart = 0.0
    /// Work done, and in all, in bytes read from the card or the destination.
    @ObservationIgnored private var finishedWork: Int64 = 0
    @ObservationIgnored private var totalWork: Int64 = 0
    @ObservationIgnored private var verifiedBytes: Int64 = 0

    init(source: OffloadSource, files: [CardFile], projectFolder: URL, destinationName: String, layout: OffloadLayout, known: [String: KnownCopy] = [:]) {
        self.source = source
        self.files = files
        self.projectFolder = projectFolder
        self.destinationName = destinationName
        self.layout = layout
        self.known = known
        cameras = if case .ready(let inventory) = source.state { inventory.cameras } else { [] }
        totalBytes = files.reduce(0) { $0 + $1.size }
        projectBookmark = ScreenshotWatcher.bookmark(for: projectFolder)
        locateSource = { [url = source.url] in url }
    }

    /// Every single file on the card is on the destination and matches, including any
    /// that turned up since it was first counted. The only thing that may ever be shown
    /// as a success. (It only reaches `.finished` after looking the card over again.)
    var isComplete: Bool {
        state == .finished && failures.isEmpty && Set(verified.map(\.sourcePath)) == Set(files.map(\.path))
    }

    // MARK: - Running

    /// Starts, or carries on from where it got to. Files that failed are tried again.
    func start() {
        guard task == nil else { return }
        failures = []
        state = .copying
        measureWork()
        counter.reset()
        updateProgress(current: nil)
        runStarted = Date()
        fractionAtStart = fraction

        // The Mac stays awake until it's done, even with nobody at the keyboard.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Copying a camera card"
        )
        task = Task {
            let result = await run()
            ProcessInfo.processInfo.endActivity(activity)
            task = nil
            updateProgress(current: nil)
            state = result
            onStop()
        }
    }

    func stop() {
        task?.cancel()
    }

    private func work(for file: CardFile) -> Int64 {
        known[file.path] == nil ? file.size * 2 : file.size
    }

    private func measureWork() {
        let done = Set(verified.map(\.sourcePath))
        totalBytes = files.reduce(0) { $0 + $1.size }
        totalWork = files.reduce(0) { $0 + work(for: $1) }
        verifiedBytes = verified.reduce(0) { $0 + $1.size }
        finishedWork = files.reduce(0) { $0 + (done.contains($1.path) ? work(for: $1) : 0) }
    }

    private func run() async -> State {
        guard let source = locateSource() else { return .paused(.sourceGone(self.source.name)) }
        if let projectBookmark {
            guard let found = OffloadDestination(bookmark: projectBookmark) else {
                return .paused(.destinationGone(destinationName))
            }
            projectFolder = found.url
        }
        var copier = OffloadCopier(
            source: source,
            project: projectFolder,
            layout: layout,
            sourceName: self.source.name,
            destinationName: destinationName,
            counter: counter
        )
        if let beforeCheck { copier.beforeCheck = beforeCheck }

        while true {
            let done = Set(verified.map(\.sourcePath)).union(failures.map(\.id))
            for file in files where !done.contains(file.path) {
                if let stopped = await handle(file, with: copier) { return stopped }
            }
            // Look at the card once more before saying anything about it. It may have
            // been in use all this time, or changed since it was counted.
            let now: CardInventory
            do {
                now = try await CardScanner.inventory(of: source)
            } catch {
                if Task.isCancelled { return .stopped }
                return .paused(locateSource() == nil || ProjectFolders.isFolder(source) != true
                    ? .sourceGone(self.source.name) : .cannotRecheck(self.source.name))
            }
            if !adopt(now) { return .finished }
        }
    }

    /// Takes in what's on the card now. True if there's something new to copy.
    private func adopt(_ inventory: CardInventory) -> Bool {
        let before = Dictionary(files.map { ($0.path, $0) }) { first, _ in first }
        let changed = inventory.files.filter { file in
            before[file.path].map { !OffloadHistory.isSame($0, file) } ?? true
        }
        guard !changed.isEmpty else { return false }
        let paths = Set(changed.map(\.path))
        files = files.filter { !paths.contains($0.path) } + changed
        verified.removeAll { paths.contains($0.sourcePath) }
        failures.removeAll { paths.contains($0.id) }
        for path in paths { known[path] = nil }
        measureWork()
        return true
    }

    /// Copies one file, or checks the copy it already has. Returns a state if the
    /// whole offload has to stop.
    private func handle(_ file: CardFile, with copier: OffloadCopier) async -> State? {
        counter.reset()
        // The copying thread only counts; this looks a few times a second.
        let ticker = Task {
            while !Task.isCancelled {
                updateProgress(current: file)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { ticker.cancel() }
        do {
            if let copy = known[file.path] {
                if try await copier.isIntact(copy) {
                    verified.append(OffloadedFile(sourcePath: file.path, path: copy.url.path, size: file.size, checksum: copy.checksum))
                } else {
                    // Lost or damaged since: treat it as new.
                    known[file.path] = nil
                    measureWork()
                    counter.reset()
                }
            }
            if known[file.path] == nil {
                verified.append(try await copier.copy(file))
            }
            verifiedBytes += file.size
        } catch let problem as OffloadProblem {
            return .paused(problem)
        } catch let failure as OffloadFileFailure {
            failures.append(Failure(file: file, reason: failure.reason))
        } catch {
            return .stopped
        }
        finishedWork += work(for: file)
        return nil
    }

    private func updateProgress(current: CardFile?) {
        let done = current.map { min(counter.value, work(for: $0)) } ?? 0
        copiedBytes = verifiedBytes + (current.map { min(done, $0.size) } ?? 0)
        let fraction = totalWork > 0 ? Double(finishedWork + done) / Double(totalWork) : (state == .copying ? 0 : 1)
        self.fraction = min(max(fraction, 0), 1)
        let percent = Int(self.fraction * 100)
        if percent != self.percent { self.percent = percent }
        onProgress()
    }

    // MARK: - Remembering

    var record: OffloadRecord {
        OffloadRecord(
            id: id, date: Date(), cardID: source.isCard ? source.volumeID : nil, cardName: source.name,
            cameras: cameras, client: client, project: project, shootDate: shootDate,
            destinationName: destinationName, projectBookmark: projectBookmark, projectPath: projectFolder.path,
            fileCount: files.count, verifiedCount: verified.count,
            copiedCount: verified.count { known[$0.sourcePath] == nil },
            totalSize: totalBytes, isComplete: isComplete
        )
    }

    /// What was copied this time, for recognising the card later.
    var rememberedFiles: [RememberedFile] {
        let onCard = Dictionary(files.map { ($0.path, $0) }) { first, _ in first }
        return verified.compactMap { copy in
            guard known[copy.sourcePath] == nil, let file = onCard[copy.sourcePath] else { return nil }
            return RememberedFile(card: file, path: copy.path, checksum: copy.checksum)
        }
    }

    /// Everywhere the copies are: "Work SSD", or "Work SSD and Archive".
    var destinationNames: String {
        var names = Set(verified.compactMap { known[$0.sourcePath]?.destinationName })
        if names.isEmpty || verified.contains(where: { known[$0.sourcePath] == nil }) { names.insert(destinationName) }
        return names.sorted().formatted(.list(type: .and))
    }

    // MARK: - Words

    /// "143 of 512 files"
    var countText: String {
        "\(verified.count.formatted()) of \(files.count.formatted()) \(files.count == 1 ? "file" : "files")"
    }

    /// "6.4 GB of 23.6 GB"
    var sizeText: String {
        "\(copiedBytes.formatted(.byteCount(style: .file))) of \(totalBytes.formatted(.byteCount(style: .file)))"
    }

    /// "about 4 min left", from how this run has gone so far.
    func remainingText(now: Date = Date()) -> String? {
        let elapsed = now.timeIntervalSince(runStarted)
        let done = fraction - fractionAtStart
        guard state == .copying, elapsed >= 4, done >= 0.01 else { return nil }
        let remaining = elapsed / done * (1 - fraction)
        if remaining < 60 { return "under a minute left" }
        let text = Duration.seconds(remaining.rounded())
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
        return "about \(text) left"
    }
}
