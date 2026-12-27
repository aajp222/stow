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

    let source: OffloadSource
    let files: [CardFile]
    let destinationName: String
    private(set) var projectFolder: URL

    private(set) var state = State.copying
    /// Copied, read back and matching.
    private(set) var verified: [OffloadedFile] = []
    private(set) var failures: [Failure] = []
    /// 0...1, by bytes. Each file counts twice: once copied, once checked.
    private(set) var fraction = 0.0
    /// The same as a whole number, which changes far less often.
    private(set) var percent = 0
    /// Bytes safely copied, plus what's been copied of the current file.
    private(set) var copiedBytes: Int64 = 0

    let totalBytes: Int64

    /// Finds the card or folder again when resuming: a card put back in can turn up
    /// at a different path.
    @ObservationIgnored var locateSource: () -> URL?
    @ObservationIgnored var onProgress: () -> Void = {}
    /// Paused, stopped or finished.
    @ObservationIgnored var onStop: () -> Void = {}
    @ObservationIgnored var beforeCheck: (@Sendable (URL) -> Void)?

    @ObservationIgnored private let layout: OffloadLayout
    @ObservationIgnored private let projectBookmark: Data?
    @ObservationIgnored private let counter = ByteCounter()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runStarted = Date()
    @ObservationIgnored private var fractionAtStart = 0.0
    @ObservationIgnored private var finishedBytes: Int64 = 0

    init(source: OffloadSource, files: [CardFile], projectFolder: URL, destinationName: String, layout: OffloadLayout) {
        self.source = source
        self.files = files
        self.projectFolder = projectFolder
        self.destinationName = destinationName
        self.layout = layout
        totalBytes = files.reduce(0) { $0 + $1.size }
        projectBookmark = ScreenshotWatcher.bookmark(for: projectFolder)
        locateSource = { [url = source.url] in url }
    }

    /// Every single file is on the destination and matches. The only thing that may
    /// ever be shown as a success.
    var isComplete: Bool {
        state == .finished && failures.isEmpty && Set(verified.map(\.sourcePath)) == Set(files.map(\.path))
    }

    // MARK: - Running

    /// Starts, or carries on from where it got to. Files that failed are tried again.
    func start() {
        guard task == nil else { return }
        failures = []
        state = .copying
        let done = Set(verified.map(\.sourcePath))
        let remaining = files.filter { !done.contains($0.path) }
        finishedBytes = verified.reduce(0) { $0 + $1.size }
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
            let result = await run(remaining)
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

    private func run(_ remaining: [CardFile]) async -> State {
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

        for file in remaining {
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
                verified.append(try await copier.copy(file))
            } catch let problem as OffloadProblem {
                return .paused(problem)
            } catch let failure as OffloadFileFailure {
                failures.append(Failure(file: file, reason: failure.reason))
            } catch {
                return .stopped
            }
            finishedBytes += file.size
        }
        return .finished
    }

    private func updateProgress(current: CardFile?) {
        let work = current.map { min(counter.value, $0.size * 2) } ?? 0
        let copied = current.map { min(work, $0.size) } ?? 0
        copiedBytes = verified.reduce(0) { $0 + $1.size } + copied
        let fraction = totalBytes > 0 ? Double(finishedBytes * 2 + work) / Double(totalBytes * 2) : 1
        self.fraction = min(max(fraction, 0), 1)
        let percent = Int(self.fraction * 100)
        if percent != self.percent { self.percent = percent }
        onProgress()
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
