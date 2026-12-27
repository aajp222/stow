import Foundation
import Testing
@testable import Stow

@MainActor struct TourTests {
    private func freshSettings() -> AppSettings {
        AppSettings(defaults: UserDefaults(suiteName: "StowTests-\(UUID().uuidString)")!)
    }

    @Test func doingWhatTheVerseSaysTurnsThePage() async throws {
        let model = TourModel(verses: TourVerse.all(shortcut: "⌃⌥S"), pause: .zero)
        model.next()
        #expect(model.verse.moment == .stowed)
        model.happened(.stacked)
        #expect(!model.isDone)
        model.happened(.stowed)
        #expect(model.isDone)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.verse.moment == .draggedOut)
        #expect(!model.isDone)
    }

    @Test func clickingNextWhileThePageTurnsSkipsNothing() async throws {
        let model = TourModel(verses: TourVerse.all(shortcut: "⌃⌥S"), pause: .milliseconds(50))
        model.next()
        model.happened(.stowed)
        model.next()
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.index == 2)
    }

    @Test func itEndsAndGoesBack() {
        let model = TourModel(verses: TourVerse.all(shortcut: nil))
        model.back()
        #expect(model.index == 0)
        for _ in 0..<20 { model.next() }
        #expect(model.isLast)
    }

    @Test func withoutAShortcutItsVerseIsLeftOut() {
        #expect(TourVerse.all(shortcut: nil).allSatisfy { $0.moment != .usedShortcut })
        #expect(TourVerse.all(shortcut: "⌘1").contains { $0.task?.contains("⌘1") == true })
    }

    @Test func eachCoupletIsShownOnce() {
        let settings = freshSettings()
        #expect(settings.takeCouplet(for: .pinned)?.count == 2)
        #expect(settings.takeCouplet(for: .pinned) == nil)
        #expect(settings.takeCouplet(for: .stacked) != nil)
        #expect(settings.takeCouplet(for: .stowed) == nil)
    }

    @Test func turnedOffMeansNone() {
        let settings = freshSettings()
        settings.showVerses = false
        #expect(settings.takeCouplet(for: .pinned) == nil)
    }

    @Test func existingUsersOnlySeeVersesForNewFeatures() {
        let settings = freshSettings()
        settings.hasSeenWelcome = true
        settings.skipVersesForExistingUsers()
        #expect(settings.takeCouplet(for: .pinned) == nil)
        #expect(settings.takeCouplet(for: .cardIsSafe) != nil)
        // Again at the next launch changes nothing.
        settings.skipVersesForExistingUsers()
        #expect(settings.takeCouplet(for: .foldersMatched) != nil)
    }

    @Test func newUsersSeeThemAll() {
        let settings = freshSettings()
        settings.skipVersesForExistingUsers()
        #expect(settings.takeCouplet(for: .pinned) != nil)
    }
}
