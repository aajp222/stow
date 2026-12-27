import AppKit
import SwiftUI

/// Runs offloads: starts the job, shows it in the bubble above the shelf, and opens
/// the status card when it needs you or has finished.
@Observable
final class OffloadController {
    /// The current offload, or the last one until its card is closed.
    private(set) var job: OffloadJob?

    /// Finds a card that's been put back in.
    @ObservationIgnored var findCard: (OffloadSource) -> URL? = { $0.url }
    /// Makes the bubble; the shelf has to be on screen for it to rise out of.
    @ObservationIgnored var makeProgress: () -> any JobProgress = { VideoProgressPanel() }

    @ObservationIgnored private var progress: (any JobProgress)?
    @ObservationIgnored private let panel = GlassCardPanel(width: OffloadStatusView.width)

    var isCopying: Bool { job?.state == .copying }

    func start(_ job: OffloadJob) {
        guard !isCopying else { return }
        panel.close()
        self.job = job
        let source = job.source
        if source.isCard {
            job.locateSource = { [weak self] in self?.findCard(source) }
        }
        job.onProgress = { [weak self] in self?.showProgress() }
        job.onStop = { [weak self] in self?.jobStopped() }
        run()
    }

    /// Resume and Try Again: carry on with whatever isn't safely copied yet.
    func resume() {
        guard job != nil, !isCopying else { return }
        panel.close()
        run()
    }

    private func run() {
        guard let job else { return }
        let progress = makeProgress()
        self.progress = progress
        // Text rather than the file itself: asking for each photo's thumbnail would
        // have Quick Look reading the card at the same time.
        progress.begin("Copying", ShelfItem(content: .text(job.projectFolder.lastPathComponent)), index: 0, count: 1)
        progress.show { [weak job] in job?.stop() }
        job.start()
    }

    private func showProgress() {
        guard let job, let progress else { return }
        progress.update(progress: job.fraction)
        progress.showDetail([job.countText, job.sizeText, job.remainingText()].compactMap { $0 })
    }

    private func jobStopped() {
        guard let job else { return }
        let progress = self.progress
        self.progress = nil
        if job.isComplete {
            // The bubble's tick is only for this.
            Task {
                await progress?.finish { [] }
                showStatus()
            }
        } else {
            progress?.close()
            showStatus()
        }
    }

    func showStatus() {
        guard let job else { return }
        panel.present(OffloadStatusView(
            job: job,
            onResume: { [weak self] in self?.resume() },
            onStop: { [weak job] in job?.stop() },
            onResize: { [weak self] in self?.panel.fitToContent() },
            onClose: { [weak self] in self?.closeStatus() }
        ))
        let text = OffloadStatusText(job)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: [text.title, text.status].joined(separator: ". "),
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Closing the card never stops a copy, and an unfinished one can still be opened
    /// again from the menu bar.
    private func closeStatus() {
        panel.close()
        if job?.isComplete == true {
            job = nil
        }
    }

    // MARK: - Menu bar

    /// "Copying 143 of 512 files (28%)…"
    var menuTitle: String? {
        guard let job else { return nil }
        return switch job.state {
        case .copying: "Copying \(job.countText) (\(job.percent)%)…"
        case .paused: "Offload Paused: \(job.countText) Copied…"
        case .stopped: "Offload Stopped: \(job.countText) Copied…"
        case .finished: job.isComplete ? "Offload Finished: \(job.countText) Copied…" : "Offload Unfinished: \(job.countText) Copied…"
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

    init(_ job: OffloadJob) {
        let warning = job.source.isCard ? " Don't format." : ""
        title = "\(job.countText) copied"
        isWarning = true
        switch job.state {
        case .copying:
            caption = "Copying to \(job.destinationName)"
            title = job.countText
            status = "Still copying.\(warning)"
        case .paused(let problem):
            caption = "Paused"
            status = problem.message + warning
        case .stopped:
            caption = "Stopped"
            status = "You stopped the copy.\(warning)"
        case .finished where job.isComplete:
            caption = "Finished"
            title = "\(job.countText) copied and checked"
            status = "Every copy on “\(job.destinationName)” matches the original."
            isWarning = false
        case .finished:
            caption = "Not finished"
            let count = job.files.count - job.verified.count
            status = "\(count.formatted()) \(count == 1 ? "file" : "files") couldn't be copied.\(warning)"
        }
    }
}

struct OffloadStatusView: View {
    let job: OffloadJob
    let onResume: () -> Void
    let onStop: () -> Void
    let onResize: () -> Void
    let onClose: () -> Void

    static let width: CGFloat = 400

    var body: some View {
        let text = OffloadStatusText(job)
        VStack(alignment: .leading, spacing: 10) {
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

            Label(text.status, systemImage: text.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle")
                .font(.callout.weight(.medium))
                .foregroundStyle(text.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                .fixedSize(horizontal: false, vertical: true)

            if job.state != .copying, !job.failures.isEmpty {
                failureList
            }
            buttons
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
    }

    private var failureList: some View {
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

    private var buttons: some View {
        HStack {
            Spacer()
            if job.state == .copying {
                Button("Stop", action: onStop)
            } else {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([job.projectFolder])
                }
                if job.isComplete {
                    Button("Done", action: onClose)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(job.state == .finished ? "Try Again" : "Resume", action: onResume)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}
