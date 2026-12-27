import AppKit
import SwiftUI

/// The tour: a short poem that teaches Stow by having you use it. Doing what a verse
/// says turns the page. It plays by itself once, the first time Stow is opened, and
/// again from "How to Use Stow" in the menu bar.
final class TourController {
    private let settings: AppSettings
    private let shelfIsEmpty: () -> Bool
    private var panel: GlassCardPanel?

    init(settings: AppSettings, shelfIsEmpty: @escaping () -> Bool) {
        self.settings = settings
        self.shelfIsEmpty = shelfIsEmpty
    }

    func show() {
        close()
        settings.hasSeenWelcome = true
        settings.refreshLoginItemStatus()
        let model = TourModel(verses: TourVerse.all(shortcut: settings.shortcut?.display))
        // What the tour has taught doesn't need a couplet later.
        model.onLearned = { [settings] moment in _ = settings.takeCouplet(for: moment) }
        Verses.shared.tour = { [weak model] moment in model?.happened(moment) }

        // At the bottom, out of the way of the shelf and of what you're dragging.
        let panel = GlassCardPanel(width: TourView.width, edge: .bottom)
        self.panel = panel
        panel.present(TourView(
            model: model,
            settings: settings,
            shelfIsEmpty: shelfIsEmpty,
            onResize: { [weak panel] in panel?.fitToContent() },
            onClose: { [weak self] in self?.close() }
        ))
    }

    private func close() {
        Verses.shared.tour = nil
        panel?.close()
        panel = nil
    }
}

/// One page of the poem.
struct TourVerse: Equatable {
    var lines: [String]
    /// What to do, in plain words.
    var task: String?
    /// The same when there has to be something on the shelf first and there isn't.
    var taskWhenEmpty: String?
    /// Doing it turns the page.
    var moment: Moment?
    var symbol: String

    static func all(shortcut: String?) -> [TourVerse] {
        var verses = [
            TourVerse(
                lines: [
                    "A small, quiet shelf lives just out of sight,",
                    "to hold what you're holding, and hold it just right.",
                    "A few little verses will show how it's played.",
                    "Come, lend me your hands. There's no test, and no grade.",
                ],
                symbol: "tray"
            ),
            TourVerse(
                lines: [
                    "Pick something up: a photo, a line.",
                    "Carry it nowhere. Just give it a sign.",
                    "The edge of your screen has been waiting to hold",
                    "whatever you're holding, until it is told.",
                ],
                task: "Drag any file, and drop it on the shelf that slides in.",
                moment: .stowed,
                symbol: "tray.and.arrow.down"
            ),
            TourVerse(
                lines: [
                    "Now wander. Switch windows. Let other things call.",
                    "What waits on the shelf doesn't mind it at all.",
                    "And when you have found where it's meant to belong,",
                    "just lift it back out. It was yours all along.",
                ],
                task: "Drag it off the shelf, into any folder or app.",
                moment: .draggedOut,
                symbol: "arrow.up.forward.app"
            ),
        ]
        if let shortcut {
            verses.append(TourVerse(
                lines: [
                    "A few keys together make one little chord:",
                    "a door that swings open on just the right word.",
                    "Press once, and it's here. Press again, it's away.",
                    "It answers from anywhere, all through the day.",
                ],
                task: "Press \(shortcut) to show or hide the shelf.",
                moment: .usedShortcut,
                symbol: "keyboard"
            ))
        }
        verses += [
            TourVerse(
                lines: [
                    "Bring two things at once, and they'll travel as one:",
                    "a stack, neatly fanned, till the journey is done.",
                    "A click spreads it open, a click folds it tight.",
                    "A pin keeps a favorite from slipping from sight.",
                ],
                task: "Select two files or more, and drag them on together.",
                moment: .stacked,
                symbol: "square.stack"
            ),
            TourVerse(
                lines: [
                    "Right-click, and the quiet things wake:",
                    "a background dissolves, a GIF starts to take,",
                    "a song leaves its video, light as a feather,",
                    "and ten scattered pages are bound up together.",
                ],
                task: "Right-click anything on the shelf, and look in Quick Actions.",
                taskWhenEmpty: "Drop something on the shelf, right-click it, and look in Quick Actions.",
                moment: .openedMenu,
                symbol: "wand.and.stars"
            ),
            TourVerse(
                lines: [
                    "And you with the camera, home late from the game:",
                    "slide in your card, give the evening a name.",
                    "Each frame will be copied, then checked, every one.",
                    "A green light will tell you it's safe, and it's done.",
                ],
                task: "Plug in a camera card whenever you like. Nothing to do now.",
                symbol: "sdcard"
            ),
            TourVerse(
                lines: [
                    "The rest is for finding, a little each day,",
                    "in menus and corners you pass on the way.",
                    "So pick something up. You know now where it goes.",
                    "The shelf will be here when you need it. It knows.",
                ],
                symbol: "sparkles"
            ),
        ]
        return verses
    }
}

@Observable
final class TourModel {
    let verses: [TourVerse]
    private(set) var index = 0
    /// The verse's task has just been done: a tick, then the page turns.
    private(set) var isDone = false
    @ObservationIgnored var onLearned: (Moment) -> Void = { _ in }
    @ObservationIgnored private let pause: Duration

    init(verses: [TourVerse], pause: Duration = .seconds(1.3)) {
        self.verses = verses
        self.pause = pause
    }

    var verse: TourVerse { verses[index] }
    var isLast: Bool { index == verses.count - 1 }

    func happened(_ moment: Moment) {
        onLearned(moment)
        guard moment == verse.moment, !isDone else { return }
        isDone = true
        let page = index
        Task {
            try? await Task.sleep(for: pause)
            // Unless Next was clicked meanwhile.
            if index == page { next() }
        }
    }

    func next() {
        guard !isLast else { return }
        isDone = false
        index += 1
    }

    func back() {
        guard index > 0 else { return }
        isDone = false
        index -= 1
    }
}

struct TourView: View {
    let model: TourModel
    @Bindable var settings: AppSettings
    let shelfIsEmpty: () -> Bool
    let onResize: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 520

    var body: some View {
        let verse = model.verse
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 18) {
                Image(systemName: model.isDone ? "checkmark.circle.fill" : verse.symbol)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(model.isDone ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .frame(width: 36)
                    .accessibilityHidden(true)
                VerseText(lines: verse.lines)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let task = verse.task {
                Text(shelfIsEmpty() ? verse.taskWhenEmpty ?? task : task)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 54)
            }
            if model.isLast {
                everythingElse
            }
            controls
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.isDone)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            if !model.isLast {
                Button("Skip the Tour", action: onClose)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 5) {
                ForEach(model.verses.indices, id: \.self) { index in
                    Circle()
                        .fill(index == model.index ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                        .frame(width: 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Verse \(model.index + 1) of \(model.verses.count)")
            Spacer()
            if model.index > 0 {
                Button("Back") { model.back() }
            }
            Button(model.index == 0 ? "Begin" : model.isLast ? "Done" : "Next") {
                if model.isLast { onClose() } else { model.next() }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    /// Everything the verses left out, in plain words.
    private var everythingElse: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 7) {
                tip("space", "Press Space to preview, or type a name to filter the shelf.")
                tip("wind", "Flick something off the shelf to remove it. Right-click to restore it.")
                tip("arrow.down.circle", "Right-click a link to download its video or audio.")
                tip("list.number", "Right-click several files to rename them in order.")
                tip("square.and.arrow.up", "Send things to the shelf from any app's Share menu.")
                tip("doc.on.clipboard", "In Settings: clipboard history, screenshots, and shaking to call the shelf.")
                tip("folder.badge.gearshape", "In Settings: match the way you already organize your shoots.")
            }
            Divider()
            Toggle("Open Stow when you log in", isOn: $settings.launchAtLogin)
        }
        .padding(.leading, 54)
    }

    private func tip(_ symbol: String, _ text: String) -> some View {
        GridRow {
            Image(systemName: symbol)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
