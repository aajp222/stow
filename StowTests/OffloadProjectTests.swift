import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Stow

private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
    Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

private func scratchFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct FolderTemplateTests {
    private let template = FolderTemplate.standard

    @Test func theStandardTemplateMakesTheUsualTree() {
        let date = day(2027, 1, 20)
        let lines = FolderTreeLine.lines(
            destination: "Work SSD",
            project: template.projectPath(client: "WPI Athletics", project: "Football vs RPI", date: date),
            subfolders: template.subfolderPaths(client: "WPI Athletics", project: "Football vs RPI", date: date)
        )
        #expect(lines.map { String(repeating: ">", count: $0.depth) + $0.name } == [
            "Work SSD", ">2027", ">>Client Work", ">>>WPI Athletics", ">>>>2027.01.20 Football vs RPI",
            ">>>>>Photo", ">>>>>>RAW", ">>>>>>Selects", ">>>>>>Exports",
        ])
    }

    @Test func namesCannotAddOrEscapeFolders() {
        let path = template.projectPath(client: "../../A/B", project: "x: \"final\"?", date: day(2027, 1, 20))
        #expect(path.count == 4)
        #expect(!path.contains { $0.contains("/") || $0.contains(":") || $0 == ".." || $0.hasPrefix(".") })
    }

    @Test func aTemplateCannotClimbOutOfTheDestination() {
        let climbing = FolderTemplate(project: "../../{project}", subfolders: "../x")
        #expect(climbing.projectPath(client: "C", project: "P", date: day(2027, 1, 20)) == ["P"])
        #expect(climbing.subfolderPaths(client: "C", project: "P", date: day(2027, 1, 20)) == [["x"]])
    }

    @Test func aTokenTypedInANameIsLeftAlone() {
        #expect(template.projectPath(client: "{date}", project: "P", date: day(2027, 1, 20))[2] == "{date}")
    }

    @Test func badTemplatesAreExplained() {
        #expect(template.problem == nil)
        #expect(FolderTemplate(project: "{yaer}/{project}", subfolders: "").problem?.contains("{yaer}") == true)
        #expect(FolderTemplate(project: "{year}", subfolders: "").problem != nil)
    }
}

struct ProjectFoldersTests {
    @Test func makesFoldersAndLeavesExistingFilesAlone() async throws {
        let root = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try await ProjectFolders.create(in: root, project: ["2027", "P"], subfolders: [["Photo", "RAW"], ["Photo", "Selects"]])
        let photo = folder.appending(path: "Photo/RAW/DSCF0001.RAF")
        try Data("keep".utf8).write(to: photo)
        _ = try await ProjectFolders.create(in: root, project: ["2027", "P"], subfolders: [["Photo", "RAW"], ["Photo", "Exports"]])
        #expect(try Data(contentsOf: photo) == Data("keep".utf8))
        #expect(ProjectFolders.isFolder(folder.appending(path: "Photo/Exports")) == true)
    }

    @Test func aMissingDestinationIsNeverCreated() async throws {
        let gone = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)")
        await #expect(throws: ProjectFolders.Problem.destinationMissing(gone.lastPathComponent)) {
            try await ProjectFolders.create(in: gone, project: ["P"], subfolders: [])
        }
        #expect(ProjectFolders.isFolder(gone) == nil)
    }

    @Test func aFileInTheWayIsNotReplaced() async throws {
        let root = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("keep".utf8).write(to: root.appending(path: "2027"))
        await #expect(throws: ProjectFolders.Problem.fileInTheWay("2027")) {
            try await ProjectFolders.create(in: root, project: ["2027", "P"], subfolders: [])
        }
        #expect(try Data(contentsOf: root.appending(path: "2027")) == Data("keep".utf8))
    }

    @Test func aLockedDestinationIsExplained() async throws {
        let root = try scratchFolder()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        await #expect(throws: ProjectFolders.Problem.noPermission(root.lastPathComponent)) {
            try await ProjectFolders.create(in: root, project: ["P"], subfolders: [])
        }
    }

    @Test func aDestinationOnTheCardIsNoticed() {
        let card = URL(filePath: "/Volumes/CARD")
        #expect(OffloadDestination(url: URL(filePath: "/Volumes/CARD/Backup")).isInside(card))
        #expect(!OffloadDestination(url: URL(filePath: "/Volumes/CARD 2")).isInside(card))
    }
}

struct ShootDateTests {
    private func writeJPEG(to url: URL, taken: String) throws {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        let exif = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken]] as CFDictionary
        CGImageDestinationAddImage(destination, context.makeImage()!, exif)
        #expect(CGImageDestinationFinalize(destination))
    }

    @Test func thePhotosOwnDateWinsOverTheFileDate() async throws {
        let root = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeJPEG(to: root.appending(path: "DSCF0001.JPG"), taken: "2027:01:20 19:30:00")
        let found = await ShootDate.read(from: root, try await CardScanner.inventory(of: root))
        #expect(found == ShootDate(date: day(2027, 1, 20, hour: 0), dayCount: 1))
    }

    @Test func withoutEXIFTheLatestFileDateIsUsed() async throws {
        let files = [
            CardFile(path: "a.MOV", size: 1, modified: day(2027, 1, 18)),
            CardFile(path: "b.MOV", size: 1, modified: day(2027, 1, 20)),
            CardFile(path: "index.dat", size: 1, modified: day(2027, 2, 1)),
        ]
        let found = await ShootDate.read(from: URL(filePath: "/nowhere"), CardInventory(files: files))
        #expect(found == ShootDate(date: day(2027, 1, 20, hour: 0), dayCount: 2))
    }
}

struct RecentClientsTests {
    private func freshSettings() -> AppSettings {
        AppSettings(defaults: UserDefaults(suiteName: "StowTests-\(UUID().uuidString)")!)
    }

    @Test func theLatestClientComesFirstOnce() {
        let settings = freshSettings()
        settings.rememberClient("WPI Athletics")
        settings.rememberClient("Acme")
        settings.rememberClient(" wpi athletics ")
        settings.rememberClient("  ")
        #expect(settings.recentClients == ["wpi athletics", "Acme"])
    }

    @Test func suggestionsMatchWhatIsTyped() {
        let recent = ["WPI Athletics", "Acme", "WPI Theatre", "Other"]
        #expect(OffloadSetupModel.suggestions(for: "wpi", from: recent) == ["WPI Athletics", "WPI Theatre"])
        #expect(OffloadSetupModel.suggestions(for: "", from: recent).count == 3)
        #expect(OffloadSetupModel.suggestions(for: "Acme", from: recent).isEmpty)
    }

    @Test func theFolderTemplateIsSaved() {
        let settings = freshSettings()
        #expect(settings.folderTemplate == .standard)
        settings.folderTemplate.project = "{project}"
        #expect(settings.folderTemplate == FolderTemplate(project: "{project}", subfolders: FolderTemplate.standard.subfolders))
    }
}
