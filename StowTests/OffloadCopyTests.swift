import CryptoKit
import Foundation
import Testing
@testable import Stow

/// A scratch card and project folder.
private struct Bench {
    let root: URL
    let card: URL
    let project: URL
    static let layout = OffloadLayout(subfolders: [["Photo", "RAW"], ["Photo", "Selects"]], sortByType: true)

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "StowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        card = root.appending(path: "CARD", directoryHint: .isDirectory)
        project = root.appending(path: "Shoot", directoryHint: .isDirectory)
        for folder in [card, project] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func add(_ path: String, _ data: Data) throws -> CardFile {
        let url = card.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return CardFile(path: path, size: Int64(data.count), modified: .now)
    }

    func copier() -> OffloadCopier {
        OffloadCopier(source: card, project: project, layout: Self.layout, sourceName: "CARD", destinationName: "SSD", counter: ByteCounter())
    }

    func copied(_ path: String) -> Data? { try? Data(contentsOf: project.appending(path: path)) }

    /// Everything in the project folder, hidden files included.
    var everything: [String] {
        (FileManager.default.enumerator(atPath: project.path)?.allObjects as? [String] ?? []).sorted()
    }

    @MainActor func job(_ files: [CardFile]) -> OffloadJob {
        OffloadJob(source: OffloadSource(url: card, isCard: false), files: files, projectFolder: project, destinationName: "SSD", layout: Self.layout)
    }
}

private func random(_ count: Int) -> Data {
    Data((0..<count).map { _ in UInt8.random(in: 0...255) })
}

@MainActor private func run(_ job: OffloadJob) async {
    await withCheckedContinuation { done in
        job.onStop = { done.resume() }
        job.start()
    }
    job.onStop = {}
}

struct OffloadLayoutTests {
    @Test func sortsNextToTheRAWFolder() {
        let layout = Bench.layout
        #expect(layout.folder(for: .raw) == ["Photo", "RAW"])
        #expect(layout.folder(for: .photo) == ["Photo", "JPEG"])
        #expect(layout.folder(for: .video) == ["Video"])
        #expect(layout.allFolders(for: [.raw, .video]) == [["Photo", "RAW"], ["Photo", "Selects"], ["Video"]])
    }

    @Test func unsortedFilesStayTogether() {
        let layout = OffloadLayout(subfolders: [["Originals"], ["Edits"]], sortByType: false)
        #expect(layout.folder(for: .raw) == ["Originals"])
        #expect(layout.folder(for: .video) == ["Originals"])
        #expect(OffloadLayout(subfolders: [], sortByType: false).folder(for: .raw) == [])
    }
}

struct OffloadCopierTests {
    @Test func aCopyMatchesAndKeepsItsDate() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        // More than one read's worth, and not a round number.
        let data = random(5_000_003)
        let file = try bench.add("DCIM/100_FUJI/DSCF0001.RAF", data)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: bench.card.appending(path: file.path).path)

        let result = try await bench.copier().copy(file)
        #expect(result.path == "Photo/RAW/DSCF0001.RAF")
        #expect(result.checksum == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        #expect(bench.copied(result.path) == data)
        #expect(bench.everything == ["Photo", "Photo/RAW", "Photo/RAW/DSCF0001.RAF"])
        let copy = try FileManager.default.attributesOfItem(atPath: bench.project.appending(path: result.path).path)
        #expect(copy[.modificationDate] as? Date == date)
    }

    @Test func anEmptyFileIsCopiedToo() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let result = try await bench.copier().copy(bench.add("DCIM/100_FUJI/DSCF0001.JPG", Data()))
        #expect(bench.copied(result.path) == Data())
    }

    @Test func aDifferentFileWithTheSameNameIsKept() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        // The same size, as uncompressed RAW files always are.
        let (first, second) = (random(1000), random(1000))
        let a = try await bench.copier().copy(bench.add("DCIM/100_FUJI/DSCF0001.RAF", first))
        let b = try await bench.copier().copy(bench.add("DCIM/101_FUJI/DSCF0001.RAF", second))
        #expect(a.path == "Photo/RAW/DSCF0001.RAF")
        #expect(b.path == "Photo/RAW/DSCF0001 2.RAF")
        #expect(bench.copied(a.path) == first)
        #expect(bench.copied(b.path) == second)
    }

    @Test func aFileAlreadyThereIsCheckedNotCopiedAgain() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let file = try bench.add("DCIM/100_FUJI/DSCF0001.RAF", random(1000))
        let first = try await bench.copier().copy(file)
        let again = try await bench.copier().copy(file)
        #expect(first == again)
        #expect(bench.everything.count == 3)
    }

    @Test func aDamagedCopyIsCaughtAndRemoved() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let file = try bench.add("DCIM/100_FUJI/DSCF0001.RAF", random(1000))
        var copier = bench.copier()
        copier.beforeCheck = { url in
            let handle = try! FileHandle(forUpdating: url)
            let byte = try! handle.read(upToCount: 1)![0]
            try! handle.seek(toOffset: 0)
            try! handle.write(contentsOf: Data([byte ^ 1]))
            try! handle.close()
        }
        await #expect(throws: OffloadFileFailure.self) { try await copier.copy(file) }
        #expect(bench.everything == ["Photo", "Photo/RAW"])
    }

    @Test func aFileThatShrankIsAFailure() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        var file = try bench.add("DCIM/100_FUJI/DSCF0001.RAF", random(1000))
        file.size = 2000
        await #expect(throws: OffloadFileFailure.self) { try await bench.copier().copy(file) }
        #expect(bench.everything == ["Photo", "Photo/RAW"])
    }

    @Test func aLockedDestinationStopsTheOffload() async throws {
        let bench = try Bench()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bench.project.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bench.project.path)
            bench.cleanUp()
        }
        let file = try bench.add("DCIM/100_FUJI/DSCF0001.RAF", random(10))
        await #expect(throws: OffloadProblem.destinationLocked("SSD")) { try await bench.copier().copy(file) }
    }
}

@MainActor struct OffloadJobTests {
    @Test func everyFileCopiedIsComplete() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let files = try (1...5).map { try bench.add("DCIM/100_FUJI/DSCF000\($0).RAF", random(1000)) }
        let job = bench.job(files)
        #expect(!job.isComplete)
        await run(job)
        #expect(job.isComplete)
        #expect(job.fraction == 1)
        #expect(job.copiedBytes == 5000)
        #expect(!OffloadStatusText(job).isWarning)
    }

    @Test func oneBadFileMeansNotComplete() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        var files = try (1...3).map { try bench.add("DCIM/100_FUJI/DSCF000\($0).RAF", random(1000)) }
        let missing = bench.card.appending(path: files[1].path)
        try FileManager.default.moveItem(at: missing, to: bench.root.appending(path: "aside"))
        let job = bench.job(files)
        await run(job)
        #expect(job.state == .finished)
        #expect(!job.isComplete)
        #expect(job.verified.count == 2)
        #expect(job.failures.map(\.file.path) == [files[1].path])
        #expect(OffloadStatusText(job).isWarning)

        // Try Again copies just that one.
        try FileManager.default.moveItem(at: bench.root.appending(path: "aside"), to: missing)
        await run(job)
        #expect(job.isComplete)
        files.removeAll()
    }

    @Test func aMissingCardPausesAndResumes() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let job = bench.job([try bench.add("DCIM/100_FUJI/DSCF0001.RAF", random(1000))])
        let away = bench.root.appending(path: "away")
        try FileManager.default.moveItem(at: bench.card, to: away)
        await run(job)
        #expect(job.state == .paused(.sourceGone("CARD")))
        #expect(OffloadStatusText(job).isWarning)
        // Back at a different path, as a card can be.
        job.locateSource = { away }
        await run(job)
        #expect(job.isComplete)
    }

    @Test func aMissingProjectFolderPausesAndIsNotRemade() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let job = bench.job([try bench.add("DCIM/100_FUJI/DSCF0001.RAF", random(1000))])
        try FileManager.default.removeItem(at: bench.project)
        await run(job)
        #expect(job.state == .paused(.destinationGone("SSD")))
        #expect(ProjectFolders.isFolder(bench.project) == nil)
    }

    @Test func stoppingLeavesNoHalfFilesAndResumes() async throws {
        let bench = try Bench()
        defer { bench.cleanUp() }
        let files = try (1...40).map { try bench.add("DCIM/100_FUJI/DSCF\(1000 + $0).RAF", random(20_000)) }
        let job = bench.job(files)
        job.beforeCheck = { _ in usleep(20_000) }
        await withCheckedContinuation { done in
            job.onStop = { done.resume() }
            job.start()
            Task {
                try? await Task.sleep(for: .milliseconds(250))
                job.stop()
            }
        }
        #expect(job.state == .stopped)
        #expect(!job.isComplete)
        #expect(job.verified.count < 40)
        #expect(!bench.everything.contains { $0.hasSuffix(OffloadCopier.temporarySuffix) })
        await run(job)
        #expect(job.isComplete)
        #expect(bench.everything.filter { $0.hasSuffix(".RAF") }.count == 40)
    }
}
