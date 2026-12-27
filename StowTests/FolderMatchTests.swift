import Foundation
import Testing
@testable import Stow

struct FolderMatchTests {
    @Test(arguments: [
        ("2027.01.20 Football vs RPI", "{date} {project}"),
        ("2027-01-20 Football vs RPI", "{date:yyyy-MM-dd} {project}"),
        ("20270120_Football", "{date:yyyyMMdd}_{project}"),
        ("270120 Football", "{date:yyMMdd} {project}"),
        ("01-20-2027 Football", "{date:MM-dd-yyyy} {project}"),
        ("20-01-2027 Football", "{date:dd-MM-yyyy} {project}"),
        ("01-12-27 Football", "{date:MM-dd-yy} {project}"),
        ("Football vs RPI - 2027-01-20", "{project} - {date:yyyy-MM-dd}"),
        ("Football January 2027", "{project} {date:MMMM yyyy}"),
        ("2027-01-20", "{date:yyyy-MM-dd}"),
    ])
    func readsDatesInShootNames(name: String, template: String) {
        #expect(FolderMatch.datedTemplate(for: name, isShoot: true, insideYear: false, dayFirst: false) == template)
    }

    @Test func namesWithoutADateHaveNone() {
        for name in ["Football vs RPI", "DSC12345678", "May Wedding", "Room 01"] {
            #expect(FolderMatch.datedTemplate(for: name, isShoot: true, insideYear: true, dayFirst: false) == nil, "\(name)")
        }
    }

    @Test func dayFirstCountriesReadDatesTheirWay() {
        #expect(FolderMatch.datedTemplate(for: "05-06-2027 X", isShoot: true, insideYear: false, dayFirst: true) == "{date:dd-MM-yyyy} {project}")
        #expect(FolderMatch.datedTemplate(for: "05-06-2027 X", isShoot: true, insideYear: false, dayFirst: false) == "{date:MM-dd-yyyy} {project}")
    }

    @Test func monthsOnlyCountInsideAYear() {
        #expect(FolderMatch.datedTemplate(for: "01", isShoot: false, insideYear: true, dayFirst: false) == "{month}")
        #expect(FolderMatch.datedTemplate(for: "01 - January", isShoot: false, insideYear: true, dayFirst: false) == "{date:MM - MMMM}")
        #expect(FolderMatch.datedTemplate(for: "01", isShoot: false, insideYear: false, dayFirst: false) == nil)
        #expect(FolderMatch.datedTemplate(for: "2027 Shoots", isShoot: false, insideYear: false, dayFirst: false) == "{year} Shoots")
    }

    /// Stow's own standard layout, read back, is the standard template.
    @Test func theStandardLayoutReadsBackAsItself() {
        let match = FolderMatch(
            root: URL(filePath: "/Volumes/SSD"),
            path: ["2027", "Client Work", "WPI Athletics", "2027.01.20 Football vs RPI"],
            subfolders: ["Photo/RAW", "Photo/Selects", "Photo/Exports"]
        )
        #expect(match.template == .standard)
        #expect(match.template.problem == nil)
    }

    @Test func aRoleCanBeCorrected() {
        var match = FolderMatch(root: URL(filePath: "/Volumes/SSD"), path: ["Sports", "2027-01-20 Game"], subfolders: [])
        #expect(match.template.project == "{client}/{date:yyyy-MM-dd} {project}")
        match.levels[0].role = .fixed
        #expect(match.template.project == "Sports/{date:yyyy-MM-dd} {project}")
    }

    @Test func readsARealFolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let shoot = root.appending(path: "Jobs/2027/01 - January/2027-01-20 Gala", directoryHint: .isDirectory)
        for folder in ["RAW", "Edits/Web", "Edits/Print", "DCIM/100_FUJI", "Catalog.lrdata", ".hidden"] {
            try FileManager.default.createDirectory(at: shoot.appending(path: folder), withIntermediateDirectories: true)
        }
        let match = FolderMatch.reading(shoot)
        #expect(match.root.lastPathComponent == "Jobs")
        #expect(match.template == FolderTemplate(
            project: "{year}/{date:MM - MMMM}/{date:yyyy-MM-dd} {project}", subfolders: "Edits/Print, Edits/Web, RAW"
        ))
        // The next shoot in the same style.
        let date = Calendar.current.date(from: DateComponents(year: 2027, month: 3, day: 5))!
        #expect(match.template.projectPath(client: "", project: "Race", date: date) == ["2027", "03 - March", "2027-03-05 Race"])
        #expect(!match.template.usesClient)
    }

    @Test func everyPresetWorks() {
        for preset in FolderTemplate.presets {
            #expect(preset.template.problem == nil, "\(preset.name)")
        }
    }

    @Test func badDateFormatsAreExplained() {
        #expect(FolderTemplate(project: "{date:hh} {project}", subfolders: "").problem != nil)
        #expect(FolderTemplate(project: "{date:} {project}", subfolders: "").problem != nil)
    }

    @Test func otherNamesForTheSameFoldersAreUsed() {
        let layout = OffloadLayout(subfolders: [["Edits"], ["Originals"], ["JPGs"], ["Footage", "A Cam"]], sortByType: true)
        #expect(layout.folder(for: .raw) == ["Originals"])
        #expect(layout.folder(for: .photo) == ["JPGs"])
        #expect(layout.folder(for: .video) == ["Footage"])
    }
}
