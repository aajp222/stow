import AppKit
import SwiftUI

/// The card that drops in when a camera card is plugged in: the same floating Liquid
/// Glass card as the progress window, near the top of the screen. It never takes
/// focus, and stays until you close it or take the card out, since "don't format" is
/// worth leaving up.
final class CardNoticePanel {
    private let panel = GlassCardPanel(width: CardNoticeView.width)
    private(set) var source: OffloadSource?
    /// Offload… was clicked.
    var onOffload: (OffloadSource) -> Void = { _ in }

    func show(_ source: OffloadSource) {
        self.source = source
        let view = CardNoticeView(
            source: source,
            onRetry: { [weak self] in
                source.read { self?.contentChanged() }
                self?.contentChanged()
            },
            onOffload: { [weak self] in self?.onOffload(source) },
            onClose: { [weak self] in self?.close() }
        )
        panel.present(view)
        announce()
    }

    /// The card has been counted, or counting failed, while the notice was up.
    func contentChanged() {
        guard panel.isVisible else { return }
        panel.fitToContent()
        announce()
    }

    func close() {
        source = nil
        panel.close()
    }

    /// The window never takes focus, so VoiceOver has to be told about it.
    private func announce() {
        guard let source else { return }
        let text = CardNoticeText(source)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: [text.caption, text.title, text.status].compactMap { $0 }.joined(separator: ". "),
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// The notice's words, kept apart from its looks so they can be tested.
struct CardNoticeText: Equatable {
    /// "Fujifilm card detected"
    var caption: String
    /// "512 files, 23.6 GB"
    var title: String
    /// "None copied yet. Don't format."
    var status: String?
    /// "312 RAW · 180 photos · 20 videos · “NO NAME”"
    var detail: String?

    init(_ source: OffloadSource) {
        self.init(name: source.name, isCard: source.isCard, state: source.state, memory: source.memory)
    }

    init(name: String, isCard: Bool, state: OffloadSource.State, memory: CardMemory? = nil) {
        let thing = isCard ? "card" : "folder"
        switch state {
        case .reading:
            caption = isCard ? "Card detected" : "Folder chosen"
            title = "Counting files…"
            detail = "“\(name)”"
        case .failed(let reason, _):
            caption = isCard ? "Card detected" : "Folder chosen"
            title = "Couldn't read this \(thing)"
            status = isCard ? "Don't format." : nil
            detail = reason
        case .ready(let inventory):
            let cameras = inventory.cameras.map(\.rawValue).joined(separator: " + ")
            caption = switch (isCard, cameras.isEmpty) {
            case (true, true): "Card detected"
            case (true, false): "\(cameras) card detected"
            case (false, true): "Folder chosen"
            case (false, false): "\(cameras) folder chosen"
            }
            guard !inventory.files.isEmpty else {
                title = "This \(thing) is empty"
                detail = "“\(name)”"
                return
            }
            let count = inventory.files.count
            let size = inventory.totalSize.formatted(.byteCount(style: .file))
            title = "\(count.formatted()) \(count == 1 ? "file" : "files"), \(size)"
            status = isCard ? "None copied yet. Don't format." : "None copied yet."
            detail = Self.breakdown(of: inventory, name: name)
            guard let memory, isCard else { return }
            let known = memory.known.count
            if known > 0 {
                title = "\(known.formatted()) of \(count.formatted()) already on \(memory.destinationNames)"
                let new = count - known
                status = new > 0
                    ? "\(new.formatted()) not copied yet. Don't format."
                    : "Check the copies before you format."
            } else if let second = memory.onSecond.values.first {
                status = "Only on \(second.destinationName) so far. Don't format."
            } else if !memory.missingDrives.isEmpty {
                let drives = memory.missingDrives.formatted(.list(type: .and))
                status = "Copied to \(drives) before, but it isn't connected. Don't format."
            }
        }
    }

    private static func breakdown(of inventory: CardInventory, name: String) -> String {
        func part(_ kind: CardFileKind, _ one: String, _ many: String) -> String? {
            let count = inventory.count(of: kind)
            return count == 0 ? nil : "\(count.formatted()) \(count == 1 ? one : many)"
        }
        let parts = [
            part(.raw, "RAW", "RAW"),
            part(.photo, "photo", "photos"),
            part(.video, "video", "videos"),
            part(.other, "other", "other"),
        ]
        return (parts.compactMap { $0 } + ["“\(name)”"]).joined(separator: " · ")
    }
}

struct CardNoticeView: View {
    let source: OffloadSource
    let onRetry: () -> Void
    let onOffload: () -> Void
    let onClose: () -> Void

    static let width: CGFloat = 380

    var body: some View {
        let text = CardNoticeText(source)
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(.quaternary)
                Image(systemName: source.isCard ? "sdcard.fill" : "folder.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 58, height: 58)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(text.caption)
                    .font(.caption.weight(.semibold))
                    .textCase(.uppercase)
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Text(text.title)
                    .font(.headline)
                    .monospacedDigit()
                if let status = text.status {
                    Label(status, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail = text.detail {
                    Text(detail)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                buttons
                    .controlSize(.small)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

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
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: Self.width)
    }

    @ViewBuilder
    private var buttons: some View {
        HStack {
            if case .failed(_, let needsPermission) = source.state {
                Button("Try Again", action: onRetry)
                if needsPermission {
                    Button("Open Privacy Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            } else {
                if case .ready(let inventory) = source.state, !inventory.files.isEmpty {
                    Button(source.isAllCopied ? "Check Copies" : "Offload…", action: onOffload)
                        .buttonStyle(.borderedProminent)
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.open(source.url)
                }
            }
        }
    }
}
