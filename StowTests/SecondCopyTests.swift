import Foundation
import Testing
@testable import Stow

private final class QuietProgress: JobProgress {
    var isFinished = false
    var isClosed = false
    func show(onCancel: @escaping () -> Void) {}
    func begin(_ verb: String, _ item: ShelfItem, index: Int, count: Int) {}
    func update(progress: Double) {}
    func finish(revealing insert: @escaping () -> [ShelfItem.ID]) async { isFinished = true }
    func close() { isClosed = true }
}

@MainActor struct SecondCopyTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var card: URL { root.appending(path: "CARD", directoryHint: .isDirectory) }
    private let controller = OffloadController()
    private let progress = QuietProgress()

    init() { controller.showsStatus = false }

    private func add(_ name: String, _ byte: UInt8) throws {
        let url = card.appending(path: "DCIM/100_FUJI/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: byte, count: 1000).write(to: url)
    }

    private func drive(_ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func jobs(known: [String: KnownCopy] = [:], second: [String: KnownCopy] = [:]) async throws -> [OffloadJob] {
        let files = try await CardScanner.inventory(of: card).files
        let source = OffloadSource(url: card, isCard: false)
        return try [("SSD", known), ("Archive", second)].map { name, known in
            OffloadJob(source: source, files: files, projectFolder: try drive(name), destinationName: name,
                       layout: OffloadLayout(subfolders: [["RAW"]], sortByType: true), known: known)
        }
    }

    /// Runs until everything has ended or stopped.
    private func wait(_ action: () -> Void) async {
        controller.makeProgress = { [progress] in progress }
        await withCheckedContinuation { done in
            controller.onEnded = { _ in done.resume() }
            action()
        }
        controller.onEnded = { _ in }
    }

    private func copies(_ name: String) -> Int {
        let files = try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "\(name)/RAW").path)
        return files?.count ?? 0
    }

    @Test func bothCopiesAreMadeAndSaid() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        try add("DSCF0002.RAF", 2)
        let jobs = try await jobs()
        await wait { controller.start(jobs) }
        #expect(controller.isComplete)
        #expect(copies("SSD") == 2 && copies("Archive") == 2)
        #expect(OffloadStatusText(jobs[1], in: controller).title == "Folder is all on SSD and Archive")
        #expect(controller.percent == 100)
    }

    @Test func oneFinishedCopyIsNotSafeYet() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let jobs = try await jobs()
        try FileManager.default.removeItem(at: root.appending(path: "Archive"))
        await wait { controller.start(jobs) }
        #expect(jobs[0].isComplete)
        #expect(!controller.isComplete)
        #expect(OffloadStatusText(jobs[1], in: controller).isWarning)
        #expect(OffloadStatusText(jobs[0], in: controller).isWarning)
        #expect(!progress.isFinished && progress.isClosed)
        #expect(controller.canSkipSecond)
        await wait { controller.skipSecond() }
        #expect(controller.isComplete)
        #expect(OffloadStatusText(jobs[0], in: controller).title == "Folder is all on SSD")
    }

    /// A photo taken during the second copy has to reach the first one too.
    @Test func aLatePhotoGetsToBothCopies() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let jobs = try await jobs()
        let late = card.appending(path: "DCIM/100_FUJI/DSCF0002.RAF")
        jobs[1].beforeCheck = { _ in
            if !FileManager.default.fileExists(atPath: late.path) { try? Data(repeating: 2, count: 1000).write(to: late) }
        }
        await wait { controller.start(jobs) }
        #expect(controller.isComplete)
        #expect(copies("SSD") == 2 && copies("Archive") == 2)
    }

    @Test func aBadFileDoesNotHoldUpTheOtherCopy() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        try add("DSCF0002.RAF", 2)
        let jobs = try await jobs()
        let bad = card.appending(path: "DCIM/100_FUJI/DSCF0002.RAF").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: bad)
        await wait { controller.start(jobs) }
        #expect(!controller.isComplete)
        #expect(copies("SSD") == 1 && copies("Archive") == 1)
        #expect(controller.job === jobs[0])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: bad)
        await wait { controller.resume() }
        #expect(controller.isComplete)
    }

    @Test func eachDrivesCopiesAreRememberedApart() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let jobs = try await jobs()
        let history = OffloadHistory(folder: root.appending(path: "store"))
        controller.onRecord = { job in
            var record = job.record
            record.cardID = "CARD-1"
            history.save(record, files: job.rememberedFiles)
        }
        await wait { controller.start(jobs) }
        let inventory = try await CardScanner.inventory(of: card)
        let archive = root.appending(path: "Archive")
        let memory = try #require(await history.memory(ofCard: "CARD-1", inventory, second: archive))
        #expect(memory.known.values.map(\.destinationName) == ["SSD"])
        #expect(memory.onSecond.values.map(\.destinationName) == ["Archive"])
        #expect(memory.destinationNames == "Archive and SSD")

        // The first copy is lost: being on the second alone isn't "already copied".
        try FileManager.default.removeItem(at: root.appending(path: "SSD"))
        let after = try #require(await history.memory(ofCard: "CARD-1", inventory, second: archive))
        #expect(after.known.isEmpty)
        #expect(CardNoticeText(name: "X", isCard: true, state: .ready(inventory), memory: after).status == "Only on Archive so far. Don't format.")
    }
}
