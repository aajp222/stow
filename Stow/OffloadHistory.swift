import Foundation
import Observation

/// One offload in the history.
nonisolated struct OffloadRecord: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var date: Date
    /// The card's volume ID; nil for a folder picked by hand, or a disk without one.
    var cardID: String?
    var cardName: String
    var cameras: [CameraMake]
    var client: String
    var project: String
    var shootDate: Date
    var destinationName: String
    var projectBookmark: Data?
    var projectPath: String
    /// Every file on the card, and how many of them were safe when it ended.
    var fileCount: Int
    var verifiedCount: Int
    /// How many were copied this time, rather than found already copied.
    var copiedCount: Int
    var totalSize: Int64
    /// Every file on the card was copied and matched.
    var isComplete: Bool

    var projectFolder: URL? {
        guard let projectBookmark else { return ProjectFolders.isFolder(URL(filePath: projectPath)) == true ? URL(filePath: projectPath) : nil }
        return OffloadDestination(bookmark: projectBookmark)?.url
    }
}

/// A file copied off a card, as it was on the card then.
nonisolated struct RememberedFile: Codable, Equatable, Sendable {
    var card: CardFile
    /// Where the copy is, inside the project folder.
    var path: String
    var checksum: String
}

/// A card's file that was copied before, and is still where it was put.
nonisolated struct KnownCopy: Equatable, Sendable {
    var url: URL
    var checksum: String
    var projectFolder: URL
    var destinationName: String
}

/// What Stow remembers about a card that's plugged in.
nonisolated struct CardMemory: Equatable, Sendable {
    /// By path on the card. Only files that haven't changed since, whose copies are
    /// there now.
    var known: [String: KnownCopy] = [:]
    /// The same for copies on the second destination, which count on their own.
    var onSecond: [String: KnownCopy] = [:]
    /// Drives that aren't connected and hold copies of some of the other files.
    var missingDrives: [String] = []
    /// The latest offload of this card.
    var latest: OffloadRecord?

    /// "Work SSD", or "Work SSD and Archive".
    var destinationNames: String {
        Set(known.values.map(\.destinationName) + (onSecond.count == known.count ? onSecond.values.map(\.destinationName) : [])).sorted().formatted(.list(type: .and))
    }
}

/// Remembers every offload, in `~/Library/Application Support/Stow/Offloads/`:
/// `History.plist` lists them, and each one's files are in a file of its own, read
/// only when its card comes back.
@Observable
final class OffloadHistory {
    /// Newest first.
    private(set) var records: [OffloadRecord] = []

    @ObservationIgnored private let folder: URL
    private var indexFile: URL { folder.appending(path: "History.plist") }

    /// `folder` is where it's saved; tests pass a scratch folder.
    init(folder: URL = URL.applicationSupportDirectory.appending(path: "Stow/Offloads", directoryHint: .isDirectory)) {
        self.folder = folder
        guard let data = try? Data(contentsOf: indexFile) else { return }
        do {
            records = try PropertyListDecoder().decode([OffloadRecord].self, from: data)
        } catch {
            // Keep a list that can't be read rather than saving over it.
            NSLog("Stow: couldn't read the offload history: \(error.localizedDescription)")
            try? FileManager.default.moveItem(at: indexFile, to: folder.appending(path: "History (unreadable \(UUID().uuidString)).plist"))
        }
    }

    /// Adds an offload, or updates it when it's been carried on.
    func save(_ record: OffloadRecord, files: [RememberedFile]) {
        var updated = records.filter { $0.id != record.id }
        updated.insert(record, at: 0)
        records = updated
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            // The files first: a record without them would only be less helpful.
            try encoder.encode(files).write(to: Self.filesURL(record.id, in: folder), options: .atomic)
            try encoder.encode(records).write(to: indexFile, options: .atomic)
        } catch {
            NSLog("Stow: couldn't save the offload history: \(error.localizedDescription)")
        }
    }

    private nonisolated static func filesURL(_ id: UUID, in folder: URL) -> URL {
        folder.appending(path: "\(id.uuidString).plist")
    }

    /// What's already been copied off this card. Nil for a card Stow hasn't seen.
    /// `second` is where second copies go, if anywhere.
    func memory(ofCard cardID: String?, _ inventory: CardInventory, second: URL? = nil) async -> CardMemory? {
        guard let cardID else { return nil }
        let records = records.filter { $0.cardID == cardID }
        guard !records.isEmpty else { return nil }
        return await Self.recall(records, inventory, second: second, in: folder)
    }

    /// Off the main thread, since it looks at every copy on what may be a slow drive.
    @concurrent
    private nonisolated static func recall(_ records: [OffloadRecord], _ inventory: CardInventory, second: URL?, in folder: URL) async -> CardMemory {
        var memory = CardMemory(latest: records.first)
        let onCard = Dictionary(inventory.files.map { ($0.path, $0) }) { first, _ in first }
        var onMissingDrive: [String: String] = [:]
        for record in records {
            guard let data = try? Data(contentsOf: filesURL(record.id, in: folder)),
                  let files = try? PropertyListDecoder().decode([RememberedFile].self, from: data) else { continue }
            let project = record.projectFolder
            let isSecond = if let project, let second { OffloadDestination(url: project).isInside(second) } else { false }
            for file in files where (isSecond ? memory.onSecond : memory.known)[file.card.path] == nil {
                // A camera reuses names after formatting, and uncompressed RAW files are
                // all one size, so the time has to match too.
                guard let now = onCard[file.card.path], isSame(now, file.card) else { continue }
                guard let project else {
                    onMissingDrive[file.card.path] = record.destinationName
                    continue
                }
                let copy = project.appending(path: file.path)
                let values = try? copy.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values?.isRegularFile == true, values?.fileSize.map(Int64.init) == file.card.size else { continue }
                let known = KnownCopy(
                    url: copy, checksum: file.checksum, projectFolder: project, destinationName: record.destinationName
                )
                if isSecond {
                    memory.onSecond[file.card.path] = known
                } else {
                    memory.known[file.card.path] = known
                }
            }
        }
        let missing = onMissingDrive.filter { memory.known[$0.key] == nil }
        memory.missingDrives = Set(missing.values).sorted()
        return memory
    }

    /// FAT cards keep times to two seconds.
    nonisolated static func isSame(_ a: CardFile, _ b: CardFile) -> Bool {
        a.path == b.path && a.size == b.size && abs(a.modified.timeIntervalSince(b.modified)) <= 2
    }
}
