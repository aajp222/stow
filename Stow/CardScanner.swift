import Foundation

/// The cameras Stow can recognise from how they name their folders and files.
nonisolated enum CameraMake: String, CaseIterable, Codable, Sendable {
    case fujifilm = "Fujifilm"
    case nikon = "Nikon"
    case insta360 = "Insta360"

    /// Works out which camera wrote a file, from the DCIM folder it's in and its name:
    ///
    /// - Fujifilm: `100_FUJI/DSCF0001.RAF` (`_DSF0001` in Adobe RGB)
    /// - Nikon: `100D3400/DSC_0001.NEF` (`_DSC0001` in Adobe RGB, which Sony uses too,
    ///   so that one only counts in a Nikon folder)
    /// - Insta360: `Camera01/VID_20270120_190000_00_001.insv`
    ///
    /// Nil when nothing gives it away.
    init?(folder: String, fileName: String) {
        let folder = folder.uppercased()
        let name = fileName.uppercased()
        switch (name as NSString).pathExtension {
        case "RAF":
            self = .fujifilm
            return
        case "NEF", "NRW":
            self = .nikon
            return
        case "INSV", "INSP":
            self = .insta360
            return
        default:
            break
        }
        if folder.wholeMatch(of: /\d{3}_FUJI/) != nil || name.hasPrefix("DSCF") || name.hasPrefix("_DSF") {
            self = .fujifilm
        } else if folder.wholeMatch(of: /\d{3}(D\d{1,4}|NIKON|NZ.*|NCZ.*)/) != nil || name.prefixMatch(of: /DSC_\d{4}/) != nil {
            self = .nikon
        } else if folder.wholeMatch(of: /CAMERA\d{2}/) != nil {
            self = .insta360
        } else {
            return nil
        }
    }
}

/// What sort of file something on a card is.
nonisolated enum CardFileKind: String, Codable, Sendable {
    case raw, photo, video, other

    init(fileName: String) {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "raf", "nef", "nrw", "dng", "cr2", "cr3", "arw", "orf", "rw2":
            self = .raw
        // .hif is Fujifilm's HEIF; .insp is an Insta360 photo.
        case "jpg", "jpeg", "hif", "heif", "heic", "tif", "tiff", "png", "insp":
            self = .photo
        // .lrv is the small preview an Insta360 records next to each video.
        case "mov", "mp4", "m4v", "avi", "mts", "m2ts", "insv", "lrv":
            self = .video
        default:
            self = .other
        }
    }
}

/// One file on a card.
nonisolated struct CardFile: Equatable, Codable, Sendable {
    /// Where it is, from the top of the card: "DCIM/100_FUJI/DSCF0001.RAF".
    var path: String
    var size: Int64
    var modified: Date

    var name: String { (path as NSString).lastPathComponent }
    var kind: CardFileKind { CardFileKind(fileName: path) }
}

/// Everything found on a card, or in a folder you picked.
nonisolated struct CardInventory: Equatable, Sendable {
    /// Every file, sorted by path. Only macOS's own hidden files are left out: a file
    /// Stow doesn't recognise is still listed, so nothing goes unmentioned.
    var files: [CardFile] = []
    /// The cameras that wrote them, the one with the most files first.
    var cameras: [CameraMake] = []

    var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }

    func count(of kind: CardFileKind) -> Int {
        files.count { $0.kind == kind }
    }
}

/// Finds camera cards among mounted disks, and lists what's on them.
nonisolated enum CardScanner {
    enum Problem: Error {
        /// macOS (or the card) didn't let Stow read everything.
        case noPermission
        /// Something couldn't be read, so the list would be incomplete.
        case unreadable(String)
    }

    /// Whether a mounted disk looks like a camera card: it has a DCIM folder at the
    /// top, which every camera makes, and isn't formatted for a Mac. Cameras only
    /// write FAT and exFAT, so that leaves out a backup disk that happens to hold a
    /// copied DCIM folder.
    ///
    /// This only asks whether the folder exists, which never makes macOS ask for
    /// permission, so other disks are left alone.
    static func isCameraCard(_ volume: URL) -> Bool {
        var info = statfs()
        guard statfs(volume.path, &info) == 0, info.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        let format = withUnsafeBytes(of: info.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard format != "apfs", format != "hfs" else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: volume.appending(path: "DCIM").path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Lists every file under `root`. Throws rather than returning a partial list:
    /// a file missing from here would never be copied or mentioned.
    @concurrent
    static func inventory(of root: URL) async throws -> CardInventory {
        try list(root)
    }

    private static func list(_ root: URL) throws -> CardInventory {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var failure: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.producesRelativePathURLs],
            errorHandler: { url, error in
                // macOS keeps its own folders on every disk (.Trashes, .Spotlight-V100)
                // locked. Those aren't yours, so they don't matter.
                if isSystemFile(url.relativePath) { return true }
                failure = error
                return false
            }
        ) else {
            throw Problem.unreadable(root.lastPathComponent)
        }

        var files: [CardFile] = []
        var votes: [CameraMake: Int] = [:]
        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let path = url.relativePath
            if isSystemFile(path) {
                enumerator.skipDescendants()
                continue
            }
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keys)
            } catch {
                throw problem(for: error, at: path)
            }
            guard values.isRegularFile == true else { continue }
            guard let size = values.fileSize else { throw Problem.unreadable(path) }
            files.append(CardFile(path: path, size: Int64(size), modified: values.contentModificationDate ?? .distantPast))
            let folder = url.deletingLastPathComponent().lastPathComponent
            if let camera = CameraMake(folder: folder, fileName: url.lastPathComponent) {
                votes[camera, default: 0] += 1
            }
        }
        if let failure {
            throw problem(for: failure, at: root.lastPathComponent)
        }
        files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        let cameras = CameraMake.allCases
            .filter { votes[$0] != nil }
            .sorted { votes[$0, default: 0] > votes[$1, default: 0] }
        return CardInventory(files: files, cameras: cameras)
    }

    /// Hidden files and folders macOS or Windows left on the disk, such as .DS_Store,
    /// .Trashes, "._" companions and System Volume Information. Cameras don't make
    /// hidden files.
    static func isSystemFile(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.contains { $0.hasPrefix(".") } || parts.first == "System Volume Information"
    }

    private static func problem(for error: Error, at path: String) -> Problem {
        let error = error as NSError
        let code = (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? error.code
        let denied = error.code == NSFileReadNoPermissionError || code == Int(EPERM) || code == Int(EACCES)
        return denied ? .noPermission : .unreadable(path)
    }
}
