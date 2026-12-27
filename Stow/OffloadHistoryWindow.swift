import AppKit
import SwiftUI

/// "Offload History…": every offload, newest first.
final class OffloadHistoryWindowController {
    private let history: OffloadHistory
    private var window: NSWindow?

    init(history: OffloadHistory) {
        self.history = history
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: OffloadHistoryView(history: history)))
        window.title = "Offload History"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 520, height: 460))
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}

struct OffloadHistoryView: View {
    let history: OffloadHistory

    var body: some View {
        Group {
            if history.records.isEmpty {
                ContentUnavailableView(
                    "No offloads yet",
                    systemImage: "sdcard",
                    description: Text("Plug in a camera card and choose Offload… to copy it.")
                )
            } else {
                List(history.records) { OffloadRecordRow(record: $0) }
            }
        }
        .frame(minWidth: 420, minHeight: 260)
    }
}

private struct OffloadRecordRow: View {
    let record: OffloadRecord

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: record.isComplete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(record.isComplete ? .green : .orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(record.resultText)
                    .monospacedDigit()
                Text("\(record.date.formatted(date: .abbreviated, time: .shortened)) · \(record.cardText) to “\(record.destinationName)”")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Show in Finder") {
                if let folder = record.projectFolder {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                } else {
                    Dialog.showProblem(
                        "Couldn't find the folder",
                        details: "“\(record.destinationName)” isn't connected, or the project folder has been moved or deleted."
                    )
                }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}

extension OffloadRecord {
    var title: String {
        let names = [client, project].filter { !$0.isEmpty }.joined(separator: " · ")
        return names.isEmpty ? (projectPath as NSString).lastPathComponent : names
    }

    /// "512 of 512 files verified, 23.6 GB"
    var resultText: String {
        let size = totalSize.formatted(.byteCount(style: .file))
        let result = "\(verifiedCount.formatted()) of \(fileCount.formatted()) \(fileCount == 1 ? "file" : "files") verified, \(size)"
        return isComplete ? result : result + ". Not finished."
    }

    /// "Fujifilm card “UNTITLED”"
    var cardText: String {
        let camera = cameras.map(\.rawValue).joined(separator: " + ")
        return (camera.isEmpty ? "“" : "\(camera) “") + cardName + "”"
    }
}
