import Foundation

/// Works out a folder template from a shoot that's already organised, so Stow can
/// carry on with whatever system someone has.
nonisolated struct FolderMatch: Equatable, Sendable {
    /// What one folder on the way to the shoot stands for.
    enum Role: Hashable, Sendable {
        /// Always this name, such as "Client Work".
        case fixed
        case client
        case shoot
        /// Has a date in it; the text is its piece of template.
        case dated(String)
    }

    struct Level: Equatable, Sendable {
        var name: String
        var role: Role
        /// The roles that make sense for it, for the menu.
        var choices: [Role]

        var template: String {
            switch role {
            case .fixed: name
            case .client: "{client}"
            case .shoot: "{project}"
            case .dated(let template): template
            }
        }
    }

    /// The folder all shoots are kept in.
    var root: URL
    /// The folders from there to the shoot, the shoot itself last.
    var levels: [Level]
    /// The folders inside the shoot.
    var subfolders: [String]

    var template: FolderTemplate {
        FolderTemplate(project: levels.map(\.template).joined(separator: "/"), subfolders: subfolders.joined(separator: ", "))
    }

    /// `path` is the folder names from `root` down to the shoot.
    init(root: URL, path: [String], subfolders: [String], dayFirst: Bool = Self.localeIsDayFirst) {
        self.root = root
        self.subfolders = subfolders
        var hasYear = false
        var levels: [Level] = []
        for (index, name) in path.enumerated() {
            let isShoot = index == path.count - 1
            let dated = Self.datedTemplate(for: name, isShoot: isShoot, insideYear: hasYear, dayFirst: dayFirst)
            if dated != nil { hasYear = true }
            var choices: [Role] = [.fixed, .client]
            if isShoot { choices = [.shoot] }
            if let dated { choices.insert(.dated(dated), at: 0) }
            levels.append(Level(name: name, role: dated.map(Role.dated) ?? (isShoot ? .shoot : .fixed), choices: choices))
        }
        // The nearest folder above the shoot without a date is usually who it was for.
        if let client = levels.dropLast().lastIndex(where: { $0.role == .fixed }) {
            levels[client].role = .client
        }
        self.levels = levels
    }

    // MARK: - Looking at a real folder

    /// Reads the shoot folder you picked. `root` is where shoots are kept, when known.
    static func reading(_ shoot: URL, root: URL? = nil) -> FolderMatch {
        let shoot = shoot.standardizedFileURL
        let root = root ?? likelyRoot(for: shoot)
        let path = Array(shoot.pathComponents.dropFirst(root.standardizedFileURL.pathComponents.count))
        return FolderMatch(root: root, path: path, subfolders: subfolders(of: shoot))
    }

    /// The folders that could be where all shoots are kept: everything above the shoot
    /// up to its disk or your home folder, nearest first.
    static func possibleRoots(for shoot: URL) -> [URL] {
        let shoot = shoot.standardizedFileURL
        let volume = (try? shoot.resourceValues(forKeys: [.volumeURLKey]))?.volume?.standardizedFileURL.path
        let home = ScreenshotWatcher.realHomeFolder.standardizedFileURL.path
        var roots: [URL] = []
        var folder = shoot.deletingLastPathComponent()
        while folder.path != "/" {
            roots.append(folder)
            if folder.path == volume || folder.path == home { break }
            folder.deleteLastPathComponent()
        }
        return roots
    }

    /// Just outside the outermost folder with a date in it, such as "2027".
    private static func likelyRoot(for shoot: URL) -> URL {
        let roots = possibleRoots(for: shoot)
        let outermost = roots.last { folder in
            datedTemplate(for: folder.lastPathComponent, isShoot: false, insideYear: false, dayFirst: false) != nil
        }
        return (outermost ?? shoot).deletingLastPathComponent()
    }

    /// The innermost folders inside a shoot, two levels down at most. Leaves out the
    /// folders cameras make, and things that only look like files (a Lightroom
    /// catalog's previews, say).
    static func subfolders(of shoot: URL) -> [String] {
        func folders(in url: URL) -> [URL] {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
            let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
            return contents.filter { item in
                let values = try? item.resourceValues(forKeys: Set(keys))
                let name = item.lastPathComponent
                return values?.isDirectory == true && values?.isPackage != true && item.pathExtension != "lrdata"
                    && name != "DCIM" && name.wholeMatch(of: /\d{3}[A-Z0-9_]{5}/) == nil && !name.contains(/[,{}]/)
            }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        let found = folders(in: shoot).flatMap { folder in
            let inner = folders(in: folder).map { "\(folder.lastPathComponent)/\($0.lastPathComponent)" }
            return inner.isEmpty ? [folder.lastPathComponent] : inner
        }
        return Array(found.prefix(20))
    }

    // MARK: - Dates in names

    static var localeIsDayFirst: Bool {
        DateFormatter.dateFormat(fromTemplate: "Md", options: 0, locale: .current)?.first == "d"
    }

    /// "2027.01.20 Football vs RPI" becomes "{date} {project}", "2027" becomes "{year}",
    /// and so on. Nil when there's no date in the name.
    ///
    /// Only the shoot's own folder turns the rest of its name into {project}; in the
    /// folders above it, as in "2027 Shoots", the rest stays as it is.
    static func datedTemplate(for name: String, isShoot: Bool, insideYear: Bool, dayFirst: Bool) -> String? {
        let monthDay = dayFirst ? ["dd", "MM"] : ["MM", "dd"]
        let other = Array(monthDay.reversed())
        // The most complete dates first, so "2027-01-20" isn't taken for just a year.
        // The usual day and month order goes first; "20-01-2027" can only be the other.
        var layouts: [[String]] = [["yyyy", "MM", "dd"]]
        layouts += [monthDay + ["yyyy"], other + ["yyyy"]]
        var formats: [(format: String, wholeName: Bool)] = []
        for layout in layouts {
            formats += ["-", ".", "_", " ", ""].map { (layout.joined(separator: $0), false) }
        }
        for layout in [monthDay + ["yy"], ["yy", "MM", "dd"], other + ["yy"]] {
            formats += ["-", ".", "_"].map { (layout.joined(separator: $0), false) }
        }
        formats += [("yyMMdd", false)]
        formats += ["-", ".", "_", " "].map { ("yyyy\($0)MM", false) }
        formats += [("MMMM yyyy", false), ("yyyy MMMM", false), ("MMM yyyy", false), ("yyyy MMM", false), ("yyyy", false)]
        // On its own, "01" or "January" is only a month when it's inside a year.
        if insideYear {
            formats += ["-", ".", "_", " ", " - "].flatMap { [("MM\($0)MMMM", true), ("MM\($0)MMM", true)] }
            formats += [("MMMM", true), ("MMM", true), ("MM", true)]
        }

        for (format, wholeName) in formats {
            guard let range = find(format, in: name), !wholeName || range == name.startIndex..<name.endIndex else { continue }
            let token = switch format {
            case FolderTemplate.standardDateFormat: "{date}"
            case "yyyy": "{year}"
            case "MM": "{month}"
            default: "{date:\(format)}"
            }
            let before = String(name[..<range.lowerBound]), after = String(name[range.upperBound...])
            guard isShoot else { return before + token + after }
            // The longer side is the shoot's name; the other is kept, like "Shoot - ".
            func asProject(_ text: String) -> String {
                let separators = CharacterSet(charactersIn: " -_.,–—")
                let lead = text.prefix { $0.unicodeScalars.allSatisfy(separators.contains) }
                guard lead.count < text.count else { return text }
                let trail = text.reversed().prefix { $0.unicodeScalars.allSatisfy(separators.contains) }
                return lead + "{project}" + String(trail.reversed())
            }
            return before.count > after.count ? asProject(before) + token + after : before + token + asProject(after)
        }
        return nil
    }

    /// Where a date written in `format` is in `name`, not counting part of a longer number.
    private static func find(_ format: String, in name: String) -> Range<String.Index>? {
        func names(_ list: [String]) -> String {
            "(?:" + list.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + ")"
        }
        let calendar = FolderTemplate.calendar
        let pattern = FolderTemplate.datePieces(of: format).map { piece in
            switch piece {
            case "yyyy": "(?:19|20)[0-9]{2}"
            case "yy": "[0-9]{2}"
            case "MMMM": names(calendar.monthSymbols)
            case "MMM": names(calendar.shortMonthSymbols)
            case "MM": "(?:0[1-9]|1[0-2])"
            case "dd": "(?:0[1-9]|[12][0-9]|3[01])"
            default: NSRegularExpression.escapedPattern(for: piece)
            }
        }.joined()
        return name.range(of: "(?<![0-9\\p{L}])\(pattern)(?![0-9])", options: .regularExpression)
    }
}
