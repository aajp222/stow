import CryptoKit
import Foundation

/// Which of the project's folders each file goes in.
nonisolated struct OffloadLayout: Equatable, Sendable {
    /// The folders inside the project folder, from the template.
    var subfolders: [[String]]
    /// RAW, JPEG, video and anything else in folders of their own, or all together.
    var sortByType: Bool

    /// What people call these folders. If the template has one, files go there.
    private static let rawNames: Set = ["raw", "raws", "raw files", "raf", "nef", "originals"]
    private static let photoNames: Set = ["jpeg", "jpegs", "jpg", "jpgs"]
    private static let videoNames: Set = ["video", "videos", "footage", "clips"]

    /// The first of the template's folders with one of these names, at any depth.
    private func folder(named names: Set<String>) -> [String]? {
        for path in subfolders {
            if let index = path.lastIndex(where: { names.contains($0.lowercased()) }) { return Array(path[...index]) }
        }
        return nil
    }

    func folder(for kind: CardFileKind) -> [String] {
        let raw = folder(named: Self.rawNames)
        guard sortByType else { return raw ?? subfolders.first ?? [] }
        return switch kind {
        case .raw: raw ?? ["RAW"]
        case .photo: folder(named: Self.photoNames) ?? (raw ?? ["RAW"]).dropLast() + ["JPEG"]
        case .video: folder(named: Self.videoNames) ?? ["Video"]
        case .other: ["Other"]
        }
    }

    /// The template's folders plus the ones these files need.
    func allFolders(for kinds: Set<CardFileKind>) -> [[String]] {
        let needed = [CardFileKind.raw, .photo, .video, .other].filter(kinds.contains).map(folder)
        return needed.reduce(into: subfolders) { all, folder in
            if !folder.isEmpty, !all.contains(folder) { all.append(folder) }
        }
    }
}

/// Something that stops the whole offload until it's sorted out. Nothing is lost:
/// it can carry on from where it was.
nonisolated enum OffloadProblem: Error, Equatable {
    case sourceGone(String)
    case destinationGone(String)
    case destinationFull(String)
    case destinationLocked(String)
    /// Everything was copied, but the card couldn't be looked over one last time.
    case cannotRecheck(String)

    var message: String {
        switch self {
        case .sourceGone(let name): "“\(name)” was taken out. Put it back, then click Resume."
        case .destinationGone(let name): "“\(name)” was disconnected, or the project folder was moved. Reconnect it, then click Resume."
        case .destinationFull(let name): "“\(name)” is full. Free some space, then click Resume."
        case .destinationLocked(let name): "macOS isn't letting Stow save to “\(name)”. Check that it isn't locked and that you can save files there, then click Resume."
        case .cannotRecheck(let name): "Stow couldn't look over “\(name)” again to make sure nothing was missed. Click Resume to try again."
        }
    }
}

/// One file that couldn't be copied. The rest carry on.
nonisolated struct OffloadFileFailure: Error, Equatable {
    var reason: String
}

/// A file that's safely on the destination: read back from it, with the same
/// checksum as the original.
nonisolated struct OffloadedFile: Equatable, Codable, Sendable {
    /// Where it is on the card, and in the project folder.
    var sourcePath: String
    var path: String
    var size: Int64
    /// SHA-256, in hexadecimal.
    var checksum: String
}

/// How many bytes the current file has been through, counted on the copying thread
/// and looked at from the main one.
nonisolated final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0

    func add(_ count: Int) { lock.withLock { bytes += Int64(count) } }
    func reset() { lock.withLock { bytes = 0 } }
    var value: Int64 { lock.withLock { bytes } }
}

/// Copies files off a card, one at a time, and proves each copy.
///
/// A file is written under a temporary hidden name, flushed to the disk itself, then
/// read back and compared with the checksum of what was read from the card. Only then
/// does it get its real name. So a file with a proper name in the project folder is
/// always complete, whatever happens halfway through.
///
/// Files are read in pieces, so a video of any size uses the same few megabytes of
/// memory. Nothing on the card is ever changed.
nonisolated struct OffloadCopier: Sendable {
    let source: URL
    let project: URL
    let layout: OffloadLayout
    let sourceName: String
    let destinationName: String
    let counter: ByteCounter
    /// Lets tests damage a copy before it's checked.
    var beforeCheck: @Sendable (URL) -> Void = { _ in }

    private let sourceDevice: dev_t?
    private let destinationDevice: dev_t?

    static let temporarySuffix = ".stow-partial"
    private static let pieceSize = 4 * 1024 * 1024

    init(source: URL, project: URL, layout: OffloadLayout, sourceName: String, destinationName: String, counter: ByteCounter) {
        self.source = source
        self.project = project
        self.layout = layout
        self.sourceName = sourceName
        self.destinationName = destinationName
        self.counter = counter
        // Which disks these are, to notice if one goes away and something else (or
        // just an empty folder) is left at the same path.
        sourceDevice = Self.device(of: source)
        destinationDevice = Self.device(of: project)
    }

    /// Throws OffloadProblem (stop and ask), OffloadFileFailure (this file only) or
    /// CancellationError.
    @concurrent
    func copy(_ file: CardFile) async throws -> OffloadedFile {
        do {
            try checkDisks()
            return try copyAndCheck(file)
        } catch let failure as DiskFailure {
            throw await explain(failure)
        }
    }

    /// Reads a copy made earlier and compares it with the checksum it had then. False
    /// if it's gone or has changed; the file is then copied again.
    @concurrent
    func isIntact(_ copy: KnownCopy) async throws -> Bool {
        counter.reset()
        do {
            return try checksum(of: copy.url, side: .destination, expecting: nil) == copy.checksum
        } catch is DiskFailure {
            // Give a drive that's just been unplugged a moment to disappear.
            for _ in 0..<5 where ProjectFolders.isFolder(copy.projectFolder) == true {
                try await Task.sleep(for: .milliseconds(200))
            }
            guard ProjectFolders.isFolder(copy.projectFolder) == true else {
                throw OffloadProblem.destinationGone(copy.destinationName)
            }
            return false
        }
    }

    // MARK: - One file

    private func copyAndCheck(_ file: CardFile) throws -> OffloadedFile {
        let original = source.appending(path: file.path)
        let folderPath = layout.folder(for: file.kind)
        let folder = try makeFolder(folderPath)
        var originalChecksum: String?

        // Find a free name. A file that's already there is never replaced: if it's the
        // same file, it counts once it has been checked; otherwise this one becomes
        // "DSCF0001 2.RAF".
        for number in 1... {
            try Task.checkCancellation()
            let name = Self.name(file.name, number: number)
            let target = folder.appending(path: name)
            let path = (folderPath + [name]).joined(separator: "/")

            if let existing = Self.info(target) {
                guard existing.isFile, existing.size == file.size else { continue }
                let checksum: String
                if let originalChecksum {
                    checksum = originalChecksum
                } else {
                    counter.reset()
                    checksum = try self.checksum(of: original, side: .source, expecting: file.size)
                    originalChecksum = checksum
                }
                guard try self.checksum(of: target, side: .destination, expecting: nil) == checksum else { continue }
                return OffloadedFile(sourcePath: file.path, path: path, size: file.size, checksum: checksum)
            }

            counter.reset()
            let temporary = folder.appending(path: ".\(name)\(Self.temporarySuffix)")
            // Only Stow makes these; one that's here is left from an interrupted copy.
            unlink(temporary.path)
            var isInPlace = false
            defer { if !isInPlace { unlink(temporary.path) } }

            let written = try write(original, to: temporary, size: file.size)
            beforeCheck(temporary)
            guard try checksum(of: temporary, side: .destination, expecting: nil) == written else {
                throw OffloadFileFailure(reason: "The copy didn't match the original.")
            }
            keepDates(of: original, on: temporary)
            guard try rename(temporary, to: target) else { continue }
            isInPlace = true
            return OffloadedFile(sourcePath: file.path, path: path, size: file.size, checksum: written)
        }
        fatalError("unreachable: the loop above has no end")
    }

    /// Copies the bytes and returns the checksum of what came off the card.
    private func write(_ original: URL, to copy: URL, size: Int64) throws -> String {
        let input = open(original.path, O_RDONLY)
        guard input >= 0 else { throw DiskFailure(side: .source, code: errno) }
        defer { close(input) }
        let output = open(copy.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard output >= 0 else { throw DiskFailure(side: .destination, code: errno) }
        var isOpen = true
        defer { if isOpen { close(output) } }
        // Keep both out of the Mac's memory cache. Otherwise the check below could be
        // answered from memory instead of from the disk.
        _ = fcntl(input, F_NOCACHE, 1)
        _ = fcntl(output, F_NOCACHE, 1)

        var hasher = SHA256()
        var total: Int64 = 0
        try readPieces(from: input, side: .source) { piece in
            hasher.update(bufferPointer: piece)
            var offset = 0
            while offset < piece.count {
                let count = Darwin.write(output, piece.baseAddress! + offset, piece.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw DiskFailure(side: .destination, code: errno)
                }
                offset += count
            }
            total += Int64(piece.count)
        }
        guard total == size else {
            throw OffloadFileFailure(reason: "It changed while it was being copied.")
        }
        // Past the drive's own cache too, where the drive supports it.
        if fcntl(output, F_FULLFSYNC) != 0, fsync(output) != 0 {
            throw DiskFailure(side: .destination, code: errno)
        }
        isOpen = false
        // Some disks only report a failed write here.
        guard close(output) == 0 else { throw DiskFailure(side: .destination, code: errno) }
        return Self.hex(hasher.finalize())
    }

    private func checksum(of url: URL, side: DiskFailure.Side, expecting size: Int64?) throws -> String {
        let input = open(url.path, O_RDONLY)
        guard input >= 0 else { throw DiskFailure(side: side, code: errno) }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)
        var hasher = SHA256()
        var total: Int64 = 0
        try readPieces(from: input, side: side) { piece in
            hasher.update(bufferPointer: piece)
            total += Int64(piece.count)
        }
        if let size, total != size {
            throw OffloadFileFailure(reason: "It changed while it was being copied.")
        }
        return Self.hex(hasher.finalize())
    }

    private func readPieces(from input: Int32, side: DiskFailure.Side, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.pieceSize, alignment: Int(getpagesize()))
        defer { buffer.deallocate() }
        while true {
            try Task.checkCancellation()
            let count = read(input, buffer.baseAddress, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw DiskFailure(side: side, code: errno)
            }
            if count == 0 { return }
            try body(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            counter.add(count)
        }
    }

    /// Gives the checked copy its real name. False if something has just taken it.
    private func rename(_ temporary: URL, to target: URL) throws -> Bool {
        if renameatx_np(AT_FDCWD, temporary.path, AT_FDCWD, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
        switch errno {
        case EEXIST:
            return false
        case ENOTSUP, EINVAL:
            // Some disks can't refuse to replace as part of the rename, so look first.
            if Self.info(target) != nil { return false }
            guard Darwin.rename(temporary.path, target.path) == 0 else { throw DiskFailure(side: .destination, code: errno) }
            return true
        default:
            throw DiskFailure(side: .destination, code: errno)
        }
    }

    /// The copy keeps the original's dates. The photo itself is already safe, so a
    /// disk that won't take them isn't a failure.
    private func keepDates(of original: URL, on copy: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: original.path) else { return }
        let dates = attributes.filter { $0.key == .creationDate || $0.key == .modificationDate }
        try? FileManager.default.setAttributes(dates, ofItemAtPath: copy.path)
    }

    /// Makes a folder inside the project folder. The project folder itself is never
    /// made here: if it's gone, that's a problem to report.
    private func makeFolder(_ path: [String]) throws -> URL {
        var folder = project
        for part in path {
            folder.append(path: part, directoryHint: .isDirectory)
            guard mkdir(folder.path, 0o755) != 0 else { continue }
            let code = errno
            guard code == EEXIST else { throw DiskFailure(side: .destination, code: code) }
            guard ProjectFolders.isFolder(folder) == true else {
                throw OffloadFileFailure(reason: "A file called “\(part)” is where its folder needs to go.")
            }
        }
        return folder
    }

    /// "DSCF0001.RAF", then "DSCF0001 2.RAF", like Finder.
    static func name(_ name: String, number: Int) -> String {
        guard number > 1 else { return name }
        let parts = name as NSString
        let suffix = parts.pathExtension
        return "\(parts.deletingPathExtension) \(number)" + (suffix.isEmpty ? "" : ".\(suffix)")
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func info(_ url: URL) -> (isFile: Bool, size: Int64)? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return (info.st_mode & S_IFMT == S_IFREG, Int64(info.st_size))
    }

    // MARK: - What went wrong

    private struct DiskFailure: Error {
        enum Side { case source, destination }
        var side: Side
        var code: Int32
    }

    private static func device(of url: URL) -> dev_t? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }

    private func checkDisks() throws {
        guard let sourceDevice, Self.device(of: source) == sourceDevice else {
            throw OffloadProblem.sourceGone(sourceName)
        }
        guard let destinationDevice, Self.device(of: project) == destinationDevice else {
            throw OffloadProblem.destinationGone(destinationName)
        }
    }

    /// Turns an error code into something to do about it. A disk that's just been
    /// unplugged gives read and write errors for a moment before it disappears, so
    /// those wait to see whether it does.
    private func explain(_ failure: DiskFailure) async -> Error {
        do {
            try checkDisks()
            if [EIO, ENXIO, ENODEV, ENOENT, EBADF, ESTALE, ETIMEDOUT].contains(failure.code) {
                for _ in 0..<10 {
                    try await Task.sleep(for: .milliseconds(200))
                    try checkDisks()
                }
            }
        } catch {
            return error
        }
        switch (failure.side, failure.code) {
        case (.destination, ENOSPC), (.destination, EDQUOT):
            return OffloadProblem.destinationFull(destinationName)
        case (.destination, EACCES), (.destination, EPERM), (.destination, EROFS):
            return OffloadProblem.destinationLocked(destinationName)
        case (.destination, EFBIG):
            return OffloadFileFailure(reason: "It's too big for the way “\(destinationName)” is formatted.")
        case (.source, EACCES), (.source, EPERM):
            return OffloadFileFailure(reason: "macOS wouldn't let Stow read it.")
        case (.source, ENOENT):
            return OffloadFileFailure(reason: "It isn't on “\(sourceName)” any more.")
        case (.source, _):
            return OffloadFileFailure(reason: "It couldn't be read from “\(sourceName)” (\(String(cString: strerror(failure.code)))).")
        case (.destination, _):
            return OffloadFileFailure(reason: "It couldn't be saved to “\(destinationName)” (\(String(cString: strerror(failure.code)))).")
        }
    }
}
