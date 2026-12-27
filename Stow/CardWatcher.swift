import AppKit
import Observation

/// A camera card that's plugged in, or a folder you picked to offload from.
@Observable
final class OffloadSource: Identifiable {
    enum State {
        case reading
        case ready(CardInventory)
        /// Couldn't be read. `needsPermission` when macOS is what said no.
        case failed(String, needsPermission: Bool)
    }

    let url: URL
    let name: String
    /// Identifies the disk itself, whatever it's called or wherever it's mounted.
    let volumeID: String?
    /// False for a folder picked by hand.
    let isCard: Bool
    private(set) var state = State.reading
    /// What's been copied off this card before; nil if it's new to Stow.
    private(set) var memory: CardMemory?
    @ObservationIgnored var recall: (CardInventory) async -> CardMemory? = { _ in nil }

    @ObservationIgnored private var scan: Task<Void, Never>?

    init(url: URL, isCard: Bool) {
        self.url = url
        self.isCard = isCard
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeLocalizedNameKey, .localizedNameKey])
        volumeID = values?.volumeUUIDString
        name = (isCard ? values?.volumeLocalizedName : values?.localizedName) ?? url.lastPathComponent
    }

    /// Counts what's there, then calls `onDone` (unless the card is gone by then).
    func read(onDone: @escaping () -> Void) {
        scan?.cancel()
        state = .reading
        scan = Task { [weak self, url] in
            let result: State
            do {
                result = .ready(try await CardScanner.inventory(of: url))
            } catch CardScanner.Problem.noPermission {
                result = .failed("macOS isn't letting Stow read it.", needsPermission: true)
            } catch CardScanner.Problem.unreadable(let path) {
                result = .failed("“\(path)” couldn't be read, so Stow can't be sure what's on it.", needsPermission: false)
            } catch {
                result = .failed(error.localizedDescription, needsPermission: false)
            }
            guard !Task.isCancelled, let self else { return }
            var memory: CardMemory?
            if case .ready(let inventory) = result {
                memory = await self.recall(inventory)
            }
            guard !Task.isCancelled else { return }
            self.memory = memory
            self.state = result
            onDone()
        }
    }

    /// Everything on it was copied before, and the copies are still there.
    var isAllCopied: Bool {
        guard case .ready(let inventory) = state, let memory, !inventory.files.isEmpty else { return false }
        return memory.known.count == inventory.files.count
    }

    func cancel() {
        scan?.cancel()
    }
}

/// Notices camera cards being plugged in and taken out, and keeps `cards` up to date.
@Observable
final class CardWatcher {
    private(set) var cards: [OffloadSource] = []

    /// A card was plugged in (or was already there at launch) and has been counted.
    @ObservationIgnored var onCardReady: (OffloadSource) -> Void = { _ in }
    /// Looks up what's been copied off a card before.
    @ObservationIgnored var recall: (OffloadSource, CardInventory) async -> CardMemory? = { _, _ in nil }
    /// A card was taken out or ejected.
    @ObservationIgnored var onCardRemoved: (OffloadSource) -> Void = { _ in }

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    /// Compares what's mounted with the cards already known. Looking at the whole list
    /// each time, rather than at what one notification says, means a card that was
    /// renamed or swapped quickly can't be missed.
    private func refresh() {
        let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeUUIDStringKey],
            options: [.skipHiddenVolumes]
        ) ?? []
        let found = mounted.filter(CardScanner.isCameraCard)
        for card in cards where !found.contains(where: { Self.isSame($0, card) }) {
            card.cancel()
            cards.removeAll { $0 === card }
            onCardRemoved(card)
        }
        for volume in found where !cards.contains(where: { Self.isSame(volume, $0) }) {
            let card = OffloadSource(url: volume, isCard: true)
            card.recall = { [weak self, weak card] inventory in
                guard let self, let card else { return nil }
                return await self.recall(card, inventory)
            }
            cards.append(card)
            card.read { [weak self, weak card] in
                guard let self, let card else { return }
                self.onCardReady(card)
            }
        }
    }

    /// Where a card is mounted now, if it's plugged in: it may have been taken out and
    /// put back since.
    func url(of card: OffloadSource) -> URL? {
        cards.first { isSameCard($0, card) }?.url
    }

    /// By the disk's own ID, or by where it's mounted for the few without one.
    func isSameCard(_ a: OffloadSource, _ b: OffloadSource) -> Bool {
        guard a.isCard, b.isCard else { return false }
        return a.volumeID == b.volumeID && (a.volumeID != nil || a.url == b.url)
    }

    private static func isSame(_ volume: URL, _ card: OffloadSource) -> Bool {
        let id = (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return volume.path == card.url.path && id == card.volumeID
    }
}
