import Foundation
import Testing
@testable import Stow

struct CameraMakeTests {
    @Test(arguments: [
        ("100_FUJI", "DSCF0001.RAF", CameraMake.fujifilm),
        ("100_FUJI", "DSCF0001.MOV", .fujifilm),
        ("101_FUJI", "_DSF0002.JPG", .fujifilm),
        ("100D3400", "DSC_0001.NEF", .nikon),
        ("100D3400", "DSC_0001.JPG", .nikon),
        ("100D3400", "_DSC0001.JPG", .nikon),
        ("Camera01", "VID_20270120_190000_00_001.insv", .insta360),
        ("Camera01", "IMG_20270120_190000_00_002.insp", .insta360),
        ("Camera01", "LRV_20270120_190000_01_001.lrv", .insta360),
    ])
    func knowsTheCamera(folder: String, file: String, camera: CameraMake) {
        #expect(CameraMake(folder: folder, fileName: file) == camera)
    }

    @Test(arguments: [("100CANON", "IMG_0001.CR3"), ("100MSDCF", "DSC00001.ARW"), ("100MSDCF", "_DSC0001.JPG"), ("100GOPRO", "GX010001.MP4")])
    func doesNotGuessAtOtherCameras(folder: String, file: String) {
        #expect(CameraMake(folder: folder, fileName: file) == nil)
    }
}

struct CardInventoryTests {
    /// Makes a scratch folder laid out like a card. Each path becomes a file of `size` bytes.
    private func makeCard(_ paths: [String], size: Int = 100) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        for path in paths {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: file)
        }
        return root
    }

    @Test func countsEverythingButSystemFiles() async throws {
        let root = try makeCard([
            "DCIM/100_FUJI/DSCF0001.RAF", "DCIM/100_FUJI/DSCF0001.JPG", "DCIM/100_FUJI/DSCF0002.MOV",
            "DCIM/100_FUJI/._DSCF0001.RAF", "DCIM/.DS_Store", ".Trashes/501/old.jpg",
            "System Volume Information/WPSettings.dat", "notes.txt",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let inventory = try await CardScanner.inventory(of: root)
        #expect(inventory.files.map(\.path) == [
            "DCIM/100_FUJI/DSCF0001.JPG", "DCIM/100_FUJI/DSCF0001.RAF", "DCIM/100_FUJI/DSCF0002.MOV", "notes.txt",
        ])
        #expect(inventory.totalSize == 400)
        #expect(inventory.count(of: .raw) == 1)
        #expect(inventory.count(of: .other) == 1)
        #expect(inventory.cameras == [.fujifilm])
    }

    @Test func aCardFromTwoCamerasNamesBothMostFilesFirst() async throws {
        let root = try makeCard(["DCIM/100_FUJI/DSCF0001.RAF", "DCIM/100D3400/DSC_0001.NEF", "DCIM/100D3400/DSC_0002.NEF"])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try await CardScanner.inventory(of: root).cameras == [.nikon, .fujifilm])
    }

    /// A folder that can't be read has to be an error, never a shorter list.
    @Test func anUnreadableFolderIsAnError() async throws {
        let root = try makeCard(["DCIM/100_FUJI/DSCF0001.RAF", "DCIM/101_FUJI/DSCF0002.RAF"])
        let locked = root.appending(path: "DCIM/101_FUJI")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        await #expect(throws: CardScanner.Problem.self) { try await CardScanner.inventory(of: root) }
    }

    @Test func aMissingFolderIsAnError() async {
        let root = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)")
        await #expect(throws: (any Error).self) { try await CardScanner.inventory(of: root) }
    }

    /// The Mac's own disk isn't a card, whatever folders are on it.
    @Test func aMacDiskIsNotACard() throws {
        let root = try makeCard(["DCIM/100_FUJI/DSCF0001.RAF"])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(!CardScanner.isCameraCard(root))
    }
}

struct CardNoticeTextTests {
    private func inventory(_ names: [String], size: Int64) -> CardInventory {
        CardInventory(files: names.map { CardFile(path: "DCIM/100_FUJI/\($0)", size: size, modified: .now) }, cameras: [.fujifilm])
    }

    @Test func saysWhatIsOnTheCardAndNotToFormatIt() {
        let state = OffloadSource.State.ready(inventory(["DSCF0001.RAF", "DSCF0001.JPG", "DSCF0002.MOV"], size: 1_000_000_000))
        let text = CardNoticeText(name: "UNTITLED", isCard: true, state: state)
        #expect(text.caption == "Fujifilm card detected")
        #expect(text.title.hasPrefix("3 files, 3"))
        #expect(text.status == "None copied yet. Don't format.")
        #expect(text.detail == "1 RAW · 1 photo · 1 video · “UNTITLED”")
    }

    @Test func aCardThatCouldNotBeReadStillSaysNotToFormatIt() {
        let text = CardNoticeText(name: "UNTITLED", isCard: true, state: .failed("No.", needsPermission: true))
        #expect(text.status == "Don't format.")
    }

    @Test func anEmptyCardHasNoWarning() {
        let text = CardNoticeText(name: "UNTITLED", isCard: true, state: .ready(CardInventory()))
        #expect(text.title == "This card is empty")
        #expect(text.status == nil)
    }
}
