import AppKit
import SwiftUI

/// Things you can do in Stow that the poem knows about: the tour's page turns when you
/// do what its verse says, and some have a couplet of their own the first time.
enum Moment: String, CaseIterable {
    case stowed, draggedOut, usedShortcut, openedMenu, stacked
    case pinned, madeSomething, downloaded, flickedOff, copiedToHistory, renamedInOrder, screenshotLanded
    case cardIsSafe, foldersMatched

    /// Two lines, shown once, the first time it happens.
    var couplet: [String]? {
        switch self {
        case .stowed, .draggedOut, .usedShortcut, .openedMenu:
            nil
        case .stacked:
            ["Two became one, neatly fanned in a pile.", "A click spreads them open. They'll wait there a while."]
        case .pinned:
            ["Pinned, like a star to the dark overhead:", "clear all the rest, and this stays here instead."]
        case .madeSomething:
            ["Something new, from something old,", "and the first is still yours to hold."]
        case .downloaded:
            ["It came down the wire, and it's yours now to keep,", "right next to the link that it woke from its sleep."]
        case .flickedOff:
            ["Gone in a puff, with a flick of the wrist.", "Right-click and Restore, if it's something you've missed."]
        case .copiedToHistory:
            ["Whatever you copy now leaves you a trace:", "the last things you gathered, in one quiet place."]
        case .renamedInOrder:
            ["Once they were noise, every name out of tune.", "Now they keep time, like the tides and the moon."]
        case .screenshotLanded:
            ["You caught what was there before it could fade.", "It's here on the shelf now, the moment it's made."]
        case .cardIsSafe:
            ["Your card is home, each frame accounted for.", "Now wipe it clean, and go and shoot some more."]
        case .foldersMatched:
            ["Your order, your names, and your way, learned by heart.", "The next shoot will know where to go from the start."]
        }
    }

    /// New with card offload. Everyone who already had Stow knows the rest.
    static let newInOffload: Set<Moment> = [.cardIsSafe, .foldersMatched]
}

/// Shows each couplet once, in a small glass card at the bottom of the screen that
/// leaves by itself.
final class Verses {
    static let shared = Verses()

    /// The tour, while it's playing, hears about everything first.
    var tour: ((Moment) -> Void)?
    /// Nil until Stow has started (and in the unit tests), so nothing is shown.
    private var settings: AppSettings?
    private var panel: GlassCardPanel?
    private var leaving: Task<Void, Never>?

    func start(settings: AppSettings) {
        self.settings = settings
    }

    func happened(_ moment: Moment) {
        if let tour {
            tour(moment)
            return
        }
        // One at a time: the other waits for the next time it happens.
        guard let settings, panel == nil, let lines = settings.takeCouplet(for: moment) else { return }
        leaving = Task {
            // Let what just happened finish first.
            try? await Task.sleep(for: .seconds(0.9))
            show(lines)
            try? await Task.sleep(for: .seconds(8))
            await fadeOut()
        }
        panel = GlassCardPanel(width: 100, edge: .bottom)
    }

    private func show(_ lines: [String]) {
        panel?.present(CoupletView(lines: lines) { [weak self] in
            self?.leaving?.cancel()
            Task { await self?.fadeOut() }
        })
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: lines.joined(separator: " "),
            .priority: NSAccessibilityPriorityLevel.low.rawValue,
        ])
    }

    private func fadeOut() async {
        guard let panel else { return }
        await NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.4
            panel.animator().alphaValue = 0
        }
        panel.close()
        if self.panel === panel { self.panel = nil }
    }
}

struct CoupletView: View {
    let lines: [String]
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onDismiss) {
            VerseText(lines: lines, font: .system(.body, design: .serif))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 26)
                .padding(.vertical, 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Click to dismiss")
    }
}

/// Lines of verse that arrive one after another.
struct VerseText: View {
    let lines: [String]
    var font = Font.system(.title3, design: .serif)

    @State private var shown = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(font)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(index < shown ? 1 : 0)
                    .offset(y: index < shown || reduceMotion ? 0 : 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(lines.joined(separator: " "))
        .task(id: lines) {
            if reduceMotion {
                shown = lines.count
                return
            }
            shown = 0
            for index in lines.indices {
                withAnimation(.easeOut(duration: 0.5)) { shown = index + 1 }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }
}
