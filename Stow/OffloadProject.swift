import Foundation
import ImageIO

/// Where a shoot's files go: the folder template from Settings, filled in with the
/// client, shoot name and date.
nonisolated struct FolderTemplate: Equatable, Sendable {
    /// The project folder's path inside the destination.
    var project: String
    /// The folders made inside it, separated by commas.
    var subfolders: String

    static let standard = FolderTemplate(
        project: "{year}/Client Work/{client}/{date} {project}",
        subfolders: "Photo/RAW, Photo/Selects, Photo/Exports"
    )

    static let tokens = ["year", "client", "date", "project"]

    /// What's wrong with the template, in plain words, or nil if it can be used.
    var problem: String? {
        for text in [project, subfolders] {
            for match in text.matches(of: /\{([^{}]*)\}/) where !Self.tokens.contains(String(match.1)) {
                return "Stow doesn't know {\(match.1)}. Use {year}, {client}, {date} and {project}."
            }
        }
        if !project.contains("{project}") {
            return "The project folder needs {project} in it, so each shoot gets a folder of its own."
        }
        return nil
    }

    /// The project folder as a list of folder names, outermost first.
    func projectPath(client: String, project name: String, date: Date) -> [String] {
        fill(project, client: client, project: name, date: date)
    }

    /// Each folder inside the project folder, as a list of folder names.
    func subfolderPaths(client: String, project name: String, date: Date) -> [[String]] {
        subfolders.split(separator: ",")
            .map { fill(String($0), client: client, project: name, date: date) }
            .filter { !$0.isEmpty }
    }

    private func fill(_ template: String, client: String, project: String, date: Date) -> [String] {
        let day = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        let year = String(format: "%04d", day.year ?? 0)
        let values = [
            "year": year,
            "date": String(format: "%@.%02d.%02d", year, day.month ?? 0, day.day ?? 0),
            "client": client,
            "project": project,
        ]
        // Split into folders first, so a "/" typed in a name can't add one, and
        // replace in one pass, so a name containing "{date}" stays as typed.
        return template.split(separator: "/").compactMap { part in
            let filled = String(part).replacing(/\{([^{}]*)\}/) { match in
                values[String(match.1)] ?? String(match.0)
            }
            let name = Self.safeName(filled)
            return name.isEmpty ? nil : name
        }
    }

    /// A folder name that works on any disk, exFAT included: characters some disks
    /// refuse become "-", and dots at the ends go (a leading one hides the folder).
    static func safeName(_ name: String) -> String {
        let refused = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters).union(.newlines)
        let replaced = String(String.UnicodeScalarView(name.unicodeScalars.map { refused.contains($0) ? "-" : $0 }))
        return replaced.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
    }
}

/// One line of the folder preview.
nonisolated struct FolderTreeLine: Equatable, Sendable {
    var depth: Int
    var name: String

    /// The folders as an indented list, each one once.
    static func lines(destination: String, project: [String], subfolders: [[String]]) -> [FolderTreeLine] {
        var lines = [FolderTreeLine(depth: 0, name: destination)]
        var seen: Set<[String]> = []
        for path in [project] + subfolders.map({ project + $0 }) {
            for depth in path.indices where seen.insert(Array(path[...depth])).inserted {
                lines.append(FolderTreeLine(depth: depth + 1, name: path[depth]))
            }
        }
        return lines
    }
}

/// Makes a project's folders.
nonisolated enum ProjectFolders {
    enum Problem: LocalizedError, Equatable {
        case destinationMissing(String)
        case fileInTheWay(String)
        case noPermission(String)
        case full(String)
        case readOnly(String)

        var errorDescription: String? {
            switch self {
            case .destinationMissing(let name): "“\(name)” isn't connected, or the folder has been moved. Plug it in or choose another destination."
            case .fileInTheWay(let name): "There's already a file called “\(name)” where a folder needs to go. Rename it, or change the shoot's name."
            case .noPermission(let name): "macOS isn't letting Stow make folders on “\(name)”. Check its permissions, or choose another destination."
            case .full(let name): "“\(name)” is full. Free some space or choose another destination."
            case .readOnly(let name): "“\(name)” can only be read, not written to. Choose another destination."
            }
        }
    }

    /// Makes the project folder and the folders in it, and returns the project folder.
    /// Folders that already exist are used as they are; nothing is ever replaced.
    @concurrent
    static func create(in destination: URL, project: [String], subfolders: [[String]]) async throws -> URL {
        let name = destination.lastPathComponent
        // Checked first, so an unplugged drive's folders are never made on the Mac's
        // own disk instead.
        guard isFolder(destination) == true else { throw Problem.destinationMissing(name) }
        let projectFolder = try make(project, in: destination, destinationName: name)
        for path in subfolders {
            _ = try make(path, in: projectFolder, destinationName: name)
        }
        return projectFolder
    }

    private static func make(_ path: [String], in parent: URL, destinationName: String) throws -> URL {
        var folder = parent
        for part in path {
            folder.append(path: part, directoryHint: .isDirectory)
            switch isFolder(folder) {
            case true?: continue
            case false?: throw Problem.fileInTheWay(part)
            case nil: break
            }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch let error as CocoaError {
                switch error.code {
                case .fileWriteFileExists where isFolder(folder) == true: continue
                case .fileWriteNoPermission: throw Problem.noPermission(destinationName)
                case .fileWriteOutOfSpace: throw Problem.full(destinationName)
                case .fileWriteVolumeReadOnly: throw Problem.readOnly(destinationName)
                default: throw error
                }
            }
        }
        return folder
    }

    /// True for a folder, false for a file, nil when nothing is there.
    static func isFolder(_ url: URL) -> Bool? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue
    }
}

/// When the photos on a card were taken.
nonisolated struct ShootDate: Equatable, Sendable {
    /// The latest day on the card: the shoot you most likely just came back from.
    var date: Date
    /// How many different days the files are from.
    var dayCount: Int

    /// The files' own dates find the latest day, and a photo from it gives the date
    /// the camera recorded (EXIF), which copying or editing a file can't change.
    @concurrent
    static func read(from root: URL, _ inventory: CardInventory) async -> ShootDate? {
        let calendar = Calendar.current
        let media = inventory.files.filter { $0.kind != .other }
        let dated = (media.isEmpty ? inventory.files : media).filter { $0.modified > .distantPast }
        let days = Dictionary(grouping: dated) { calendar.startOfDay(for: $0.modified) }
        guard let latest = days.keys.max(), let files = days[latest] else { return nil }
        // JPEGs first: ImageIO may not know a new camera's RAW files yet.
        let photos = files.filter { $0.kind == .photo } + files.filter { $0.kind == .raw }
        for file in photos.prefix(5) {
            if let taken = dateTaken(root.appending(path: file.path)) {
                return ShootDate(date: calendar.startOfDay(for: taken), dayCount: days.count)
            }
        }
        return ShootDate(date: latest, dayCount: days.count)
    }

    /// The EXIF date. Only the start of the file is read, not the picture.
    static func dateTaken(_ url: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)
    }
}

/// The drive or folder offloads go to, remembered as a bookmark.
nonisolated struct OffloadDestination: Equatable, Sendable {
    let url: URL
    let name: String

    init(url: URL) {
        self.url = url
        name = (try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? url.lastPathComponent
    }

    /// Nil when it isn't connected or no longer exists.
    init?(bookmark: Data) {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ), ProjectFolders.isFolder(url) == true else { return nil }
        self.init(url: url)
    }

    /// The name saved in a bookmark, which is there even when the drive isn't.
    static func savedName(in bookmark: Data) -> String? {
        URL.resourceValues(forKeys: [.localizedNameKey, .nameKey], fromBookmarkData: bookmark)
            .flatMap { $0.localizedName ?? $0.name }
    }

    var freeSpace: Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The first counts space macOS can clear, but it's 0 on disks not formatted for a Mac.
        if let space = values?.volumeAvailableCapacityForImportantUsage, space > 0 { return space }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Copying a card into itself wouldn't be a copy at all.
    func isInside(_ source: URL) -> Bool {
        let source = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: source)
    }
}
