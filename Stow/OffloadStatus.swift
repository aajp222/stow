import AppKit
import SwiftUI

/// Runs offloads: starts the job, shows it in the bubble above the shelf, and opens
/// the status card when it needs you or has finished.
@Observable
final class OffloadController {
    /// The copies being made: one for each destination.
    private(set) var jobs: [OffloadJob] = []
    /// The one that's running, or that needs you. Nil once its card is closed.
    private(set) var job: OffloadJob?

    /// Finds a card that's been put back in.
    @ObservationIgnored var findCard: (OffloadSource) -> URL? = { $0.url }
    /// Makes the bubble; the shelf has to be on screen for it to rise out of.
    @ObservationIgnored var makeProgress: () -> any JobProgress = { VideoProgressPanel() }

    /// All of it has ended, or stopped for now.
    @ObservationIgnored var onEnded: (OffloadJob) -> Void = { _ in }
    /// Turned off in the unit tests.
    @ObservationIgnored var showsStatus = true
    @ObservationIgnored private var waiting: [OffloadJob] = []

    /// An offload ended, one way or another: remember it.
    @ObservationIgnored var onRecord: (OffloadJob) -> Void = { _ in }
    @ObservationIgnored var onAddToShelf: (OffloadJob) -> Void = { _ in }
    /// Why the card couldn't be ejected, if it couldn't.
    private(set) var ejectProblem: String?
    private(set) var isEjecting = false

    @ObservationIgnored private var progress: (any JobProgress)?
    @ObservationIgnored private let panel = GlassCardPanel(width: OffloadStatusView.width)

    var isCopying: Bool { job?.state == .copying }

    /// Every file on the card is on every destination, and matches. Nothing else is
    /// ever called safe.
    var isComplete: Bool {
        !jobs.isEmpty && jobs.allSatisfy(\.isComplete) && jobs.allSatisfy { Self.haveSameFiles($0, jobs[0]) }
    }

    /// Through all the copies, 0...1.
    var fraction: Double {
        jobs.isEmpty ? 0 : jobs.reduce(0) { $0 + $1.fraction } / Double(jobs.count)
    }

    var percent: Int {
        // Only read `percent`, which changes far less often than `fraction`.
        jobs.isEmpty ? 0 : jobs.reduce(0) { $0 + $1.percent } / jobs.count
    }

    /// "Copy 1 of 2", when there's more than one.
    var copyText: String? {
        guard jobs.count > 1, let index = jobs.firstIndex(where: { $0 === job }) else { return nil }
        return "Copy \(index + 1) of \(jobs.count)"
    }

    /// Photos taken during the second copy would only be in that one.
    private static func haveSameFiles(_ a: OffloadJob, _ b: OffloadJob) -> Bool {
        guard a !== b else { return true }
        guard a.files.count == b.files.count else { return false }
        let other = Dictionary(b.files.map { ($0.path, $0) }) { first, _ in first }
        return a.files.allSatisfy { file in other[file.path].map { OffloadHistory.isSame($0, file) } ?? false }
    }

    /// Makes each copy in turn, straight from the card.
    func start(_ jobs: [OffloadJob]) {
        guard !isCopying, let first = jobs.first else { return }
        panel.close()
        self.jobs = jobs
        job = first
        ejectProblem = nil
        for job in jobs {
            let source = job.source
            if source.isCard {
                job.locateSource = { [weak self] in self?.findCard(source) }
            }
            job.onProgress = { [weak self] in self?.showProgress() }
            job.onStop = { [weak self] in self?.jobStopped() }
        }
        run()
    }

    /// Resume and Try Again: carry on with whatever isn't safely copied yet.
    func resume() {
        guard job != nil, !isCopying else { return }
        panel.close()
        run()
    }

    /// The second copy can't be made for now: finish with the first.
    var canSkipSecond: Bool {
        jobs.count > 1 && !isCopying && job === jobs.last && jobs.last?.isComplete == false
    }

    func skipSecond() {
        guard canSkipSecond else { return }
        jobs.removeLast()
        job = jobs.first
        panel.close()
        run()
    }

    private func run() {
        guard let name = job?.projectFolder.lastPathComponent else { return }
        waiting = jobs.filter { !$0.isComplete }
        // All copied already: just look the card over again.
        if waiting.isEmpty { waiting = Array(jobs.prefix(1)) }

        let progress = makeProgress()
        self.progress = progress
        // Text rather than the file itself: asking for each photo's thumbnail would
        // have Quick Look reading the card at the same time.
        progress.begin("Copying", ShelfItem(content: .text(name)), index: 0, count: 1)
        progress.show { [weak self] in self?.job?.stop() }
        runNext()
    }

    private func runNext() {
        let next = waiting.removeFirst()
        job = next
        next.start()
    }

    private func showProgress() {
        guard let job, let progress else { return }
        progress.update(progress: fraction)
        progress.showDetail([copyText, job.countText, job.sizeText, job.remainingText()].compactMap { $0 })
    }

    private func jobStopped() {
        guard let job else { return }
        onRecord(job)
        // A bad file or two doesn't hold up the other copy. Anything that paused this
        // one, or Stop, does.
        if job.state == .finished {
            if waiting.isEmpty, jobs.allSatisfy(\.isComplete), let behind = jobs.first(where: { !Self.haveSameFiles($0, job) }) {
                waiting = [behind]
            }
            if !waiting.isEmpty {
                runNext()
                return
            }
            self.job = jobs.first { !$0.isComplete } ?? job
        }
        waiting = []

        let progress = self.progress
        self.progress = nil
        onEnded(job)
        if isComplete {
            // The bubble's tick is only for this.
            Task {
                await progress?.finish { [] }
                showStatus()
                if job.source.isCard {
                    Verses.shared.happened(.cardIsSafe)
                }
            }
        } else {
            progress?.close()
            showStatus()
        }
    }

    func showStatus() {
        guard let job, showsStatus else { return }
        panel.present(OffloadStatusView(
            controller: self,
            onResume: { [weak self] in self?.resume() },
            onStop: { [weak self] in self?.job?.stop() },
            onResize: { [weak self] in self?.panel.fitToContent() },
            onClose: { [weak self] in self?.closeStatus() }
        ))
        let text = OffloadStatusText(job, in: self)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: [text.title, text.status].joined(separator: ". "),
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Closing the card never stops a copy, and an unfinished one can still be opened
    /// again from the menu bar.
    private func closeStatus() {
        panel.close()
        if isComplete {
            job = nil
            jobs = []
        }
    }

    /// The card was taken out. "Safe to format" was about the card as it was, so it
    /// doesn't stay up to be believed later.
    func cardRemoved(_ card: OffloadSource) {
        guard let job, isComplete, job.source === card else { return }
        closeStatus()
    }

    /// Only ever from the Eject button. Never forced: if something is using the card,
    /// say what.
    func eject() {
        guard let job, isComplete, !isEjecting, let volume = findCard(job.source) else { return }
        isEjecting = true
        ejectProblem = nil
        Task {
            ejectProblem = await Self.eject(volume)
            isEjecting = false
            if ejectProblem == nil {
                closeStatus()
            }
        }
    }

    /// Nil when it worked, or why it didn't.
    static func eject(_ volume: URL) async -> String? {
        do {
            try await FileManager.default.unmountVolume(at: volume, options: [.allPartitionsAndEjectDisk, .withoutUI])
            return nil
        } catch {
            let process = (error as NSError).userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? Int32
            let app = process.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }
            return "The card is still being used\(app.map { " by \($0)" } ?? ""). Close anything showing its photos, then try again."
        }
    }

    // MARK: - Menu bar

    /// "Copying 143 of 512 files (28%)…"
    var menuTitle: String? {
        guard let job else { return nil }
        return switch job.state {
        case .copying: "Copying \(job.countText) (\(percent)%)…"
        case .paused: "Offload Paused: \(job.countText) Copied…"
        case .stopped: "Offload Stopped: \(job.countText) Copied…"
        case .finished: isComplete ? "Offload Finished: \(job.countText) Copied…" : "Offload Unfinished: \(job.countText) Copied…"
        }
    }

    /// Quitting halfway is safe, but worth asking about. True to go ahead.
    func confirmQuit() -> Bool {
        guard let job, isCopying else { return true }
        let alert = NSAlert()
        alert.messageText = "Stow is still copying “\(job.source.name)”"
        alert.informativeText = "\(job.countText) copied so far. If you quit, don't format the card. Offload it to the same project again to copy the rest."
        alert.addButton(withTitle: "Keep Copying")
        alert.addButton(withTitle: "Quit Anyway")
        guard Dialog.run({ alert.runModal() }) == .alertSecondButtonReturn else { return false }
        job.stop()
        // There's no waiting for it to wind down, so remember what's done now.
        onRecord(job)
        return true
    }
}

/// The status card's words, kept apart from its looks so they can be tested.
struct OffloadStatusText: Equatable {
    var caption: String
    var title: String
    var status: String
    /// Anything short of every file being safe.
    var isWarning: Bool

    init(_ job: OffloadJob, in controller: OffloadController) {
        self.init(job, copies: controller.jobs, isComplete: controller.isComplete)
    }

    init(_ job: OffloadJob) {
        self.init(job, copies: [job], isComplete: job.isComplete)
    }

    private init(_ job: OffloadJob, copies: [OffloadJob], isComplete: Bool) {
        let isSecond = copies.count > 1 && job === copies.last
        let warning = job.source.isCard ? " Don't format." : ""
        title = "\(job.countText) copied"
        isWarning = true
        switch job.state {
        case .copying:
            caption = "\(isSecond ? "Second copy" : "Copying") to \(job.destinationName)"
            title = job.countText
            status = "Still copying.\(warning)"
        case .paused(let problem):
            caption = isSecond ? "Second copy paused" : "Paused"
            status = problem.message + warning
        case .stopped:
            caption = "Stopped"
            status = "You stopped the copy.\(warning)"
        case .finished where isComplete:
            caption = "\(job.countText) verified\(copies.count > 1 ? " twice" : "")"
            let places = copies.map(\.destinationNames).formatted(.list(type: .and))
            title = "\(job.source.isCard ? "Card" : "Folder") is all on \(places)"
            status = job.source.isCard ? "Safe to format." : "Every copy matches the original."
            isWarning = false
        case .finished:
            caption = isSecond ? "Second copy not finished" : "Not finished"
            let count = job.files.count - job.verified.count
            status = "\(count.formatted()) \(count == 1 ? "file" : "files") couldn't be copied.\(warning)"
        }
    }
}

struct OffloadStatusView: View {
    let controller: OffloadController
    let onResume: () -> Void
    let onStop: () -> Void
    let onResize: () -> Void
    let onClose: () -> Void

    static let width: CGFloat = 400

    var body: some View {
        if let job = controller.job {
            card(job)
        }
    }

    private func card(_ job: OffloadJob) -> some View {
        let text = OffloadStatusText(job, in: controller)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(text.caption)
                        .font(.caption.weight(.semibold))
                        .textCase(.uppercase)
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                    Text(text.title)
                        .font(.headline)
                        .monospacedDigit()
                    Text(job.projectFolder.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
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
                .help(job.state == .copying ? "Close (the copy carries on)" : "Close")
                .accessibilityLabel("Close")
            }

            if job.state == .copying {
                ProgressView(value: job.fraction)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text([job.sizeText, job.remainingText(now: context.date)].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Label(text.status, systemImage: text.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(text.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.green))
                .fixedSize(horizontal: false, vertical: true)

            if controller.isComplete {
                Text(copiesNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem = controller.ejectProblem {
                Label(problem, systemImage: "eject")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if job.state != .copying, !job.failures.isEmpty {
                failureList(job)
            }
            buttons(job)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
    }

    private var copiesNote: String {
        let folders = controller.jobs.map { OffloadDestination(url: $0.projectFolder) }
        guard folders.count > 1 else { return "It's one copy, though. Keep a second one somewhere else too." }
        return folders[0].isOnSameDrive(as: folders[1])
            ? "Both copies are on the same drive, though. Keep one somewhere else too."
            : "Two copies on two drives, both checked."
    }

    private func failureList(_ job: OffloadJob) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(job.failures) { failure in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(failure.file.path)
                            .font(.caption.weight(.medium))
                            .textSelection(.enabled)
                        Text(failure.reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(height: min(CGFloat(job.failures.count) * 38 + 16, 180))
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func buttons(_ job: OffloadJob) -> some View {
        HStack {
            Spacer()
            if job.state == .copying {
                Button("Stop", action: onStop)
            } else {
                if controller.canSkipSecond {
                    Button("Skip Second Copy") { controller.skipSecond() }
                }
                if controller.isComplete {
                    Button("Add to Shelf") { controller.onAddToShelf(controller.jobs.first ?? job) }
                        .help("Put the project's folders on the shelf as a stack")
                }
                Button("Open in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([job.projectFolder])
                }
                if controller.isComplete {
                    if job.source.isCard {
                        Button("Eject Card") { controller.eject() }
                            .buttonStyle(.borderedProminent)
                            .disabled(controller.isEjecting)
                    } else {
                        Button("Done", action: onClose)
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    Button(job.state == .finished ? "Try Again" : "Resume", action: onResume)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}
