import Foundation
import Testing
@testable import Stow

@MainActor struct OffloadHistoryTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var card: URL { root.appending(path: "CARD", directoryHint: .isDirectory) }
    private var project: URL { root.appending(path: "Shoot", directoryHint: .isDirectory) }
    private var store: URL { root.appending(path: "Offloads", directoryHint: .isDirectory) }
    private let layout = OffloadLayout(subfolders: [["RAW"]], sortByType: true)

    private func add(_ name: String, _ byte: UInt8) throws {
        let url = card.appending(path: "DCIM/100_FUJI/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(repeating: byte, count: 1000).write(to: url)
    }

    private func job(known: [String: KnownCopy] = [:]) async throws -> OffloadJob {
        let files = try await CardScanner.inventory(of: card).files
        return OffloadJob(source: OffloadSource(url: card, isCard: false), files: files, projectFolder: project,
                          destinationName: "SSD", layout: layout, known: known)
    }

    private func run(_ job: OffloadJob) async {
        await withCheckedContinuation { done in
            job.onStop = { done.resume() }
            job.start()
        }
        job.onStop = {}
    }

    private func save(_ job: OffloadJob, in history: OffloadHistory) {
        var record = job.record
        record.cardID = "CARD-1"
        history.save(record, files: job.rememberedFiles)
    }

    @Test func aCardThatComesBackIsRecognisedAfterARelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        try add("DSCF0002.RAF", 2)
        let first = try await job()
        await run(first)
        save(first, in: OffloadHistory(folder: store))

        let history = OffloadHistory(folder: store)
        #expect(history.records.count == 1)
        #expect(history.records[0].isComplete)
        try add("DSCF0003.RAF", 3)
        let inventory = try await CardScanner.inventory(of: card)
        let memory = try #require(await history.memory(ofCard: "CARD-1", inventory))
        #expect(memory.known.count == 2)
        #expect(memory.destinationNames == "SSD")
        #expect(await history.memory(ofCard: "CARD-2", inventory) == nil)
        #expect(await history.memory(ofCard: nil, inventory) == nil)

        let text = CardNoticeText(name: "X", isCard: true, state: .ready(inventory), memory: memory)
        #expect(text.title == "2 of 3 already on SSD")
        #expect(text.status == "1 not copied yet. Don't format.")

        // Only the new one is copied.
        let second = try await job(known: memory.known)
        await run(second)
        #expect(second.isComplete)
        #expect(second.record.copiedCount == 1)
        #expect(second.rememberedFiles.map(\.card.name) == ["DSCF0003.RAF"])
    }

    /// After formatting, a camera can reuse a name for a new photo of the same size.
    @Test func aReusedNameIsNotMistakenForTheOldPhoto() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let first = try await job()
        await run(first)
        let history = OffloadHistory(folder: store)
        save(first, in: history)
        try add("DSCF0001.RAF", 9)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)],
                                              ofItemAtPath: card.appending(path: "DCIM/100_FUJI/DSCF0001.RAF").path)
        let memory = await history.memory(ofCard: "CARD-1", try await CardScanner.inventory(of: card))
        #expect(memory?.known.isEmpty == true)
    }

    @Test func deletedCopiesDoNotCount() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let first = try await job()
        await run(first)
        let history = OffloadHistory(folder: store)
        save(first, in: history)
        try FileManager.default.removeItem(at: project.appending(path: "RAW/DSCF0001.RAF"))
        let inventory = try await CardScanner.inventory(of: card)
        #expect(await history.memory(ofCard: "CARD-1", inventory)?.known.isEmpty == true)
        // The whole project gone, like a drive that isn't connected.
        try FileManager.default.removeItem(at: project)
        #expect(await history.memory(ofCard: "CARD-1", inventory)?.missingDrives == ["SSD"])
    }

    /// Same size and place, but the bytes have changed: checking has to notice.
    @Test func aDamagedEarlierCopyIsCopiedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let first = try await job()
        await run(first)
        let history = OffloadHistory(folder: store)
        save(first, in: history)
        let copy = project.appending(path: "RAW/DSCF0001.RAF")
        try Data(repeating: 7, count: 1000).write(to: copy)
        let memory = try #require(await history.memory(ofCard: "CARD-1", try await CardScanner.inventory(of: card)))
        #expect(memory.known.count == 1)
        let second = try await job(known: memory.known)
        await run(second)
        #expect(second.isComplete)
        // The damaged one is left alone, and a good one is next to it.
        #expect(try Data(contentsOf: copy) == Data(repeating: 7, count: 1000))
        #expect(try Data(contentsOf: project.appending(path: "RAW/DSCF0001 2.RAF")) == Data(repeating: 1, count: 1000))
    }

    @Test func photosTakenDuringTheCopyAreCopiedToo() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let job = try await job()
        try add("DSCF0002.RAF", 2)
        await run(job)
        #expect(job.isComplete)
        #expect(job.files.count == 2)
        #expect(job.verified.count == 2)
    }

    @Test func anUnfinishedOffloadIsUpdatedNotRepeated() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let job = try await job()
        let history = OffloadHistory(folder: store)
        save(job, in: history)
        #expect(!history.records[0].isComplete)
        await run(job)
        save(job, in: history)
        #expect(history.records.count == 1)
        #expect(history.records[0].isComplete)
    }

    @Test func anUnreadableHistoryIsKept() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: store.appending(path: "History.plist"))
        #expect(OffloadHistory(folder: store).records.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.path).count == 1)
    }

    @Test func onlyACompleteCardIsSafeToFormat() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try add("DSCF0001.RAF", 1)
        let files = try await CardScanner.inventory(of: card).files
        let source = OffloadSource(url: card, isCard: true)
        let job = OffloadJob(source: source, files: files, projectFolder: project, destinationName: "SSD", layout: layout)
        #expect(!OffloadStatusText(job).status.contains("Safe"))
        await run(job)
        let text = OffloadStatusText(job)
        #expect(text.title == "Card is all on SSD")
        #expect(text.status == "Safe to format.")
        #expect(!text.isWarning)
    }
}
