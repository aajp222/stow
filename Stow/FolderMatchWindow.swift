import AppKit
import SwiftUI

/// Picks how shoots are organised: a ready-made style, or one copied from a shoot
/// that's already filed. Used in Settings and in the project panel.
struct FolderStyleMenu: View {
    let settings: AppSettings

    var body: some View {
        Menu(current) {
            ForEach(FolderTemplate.presets, id: \.name) { preset in
                Button(preset.name) { settings.folderTemplate = preset.template }
            }
            Divider()
            Button("Match a Shoot I Already Have…") {
                FolderMatchWindow.shared.begin(settings: settings)
            }
        }
        .help("How each shoot's folders are named and arranged")
    }

    private var current: String {
        FolderTemplate.presets.first { $0.template == settings.folderTemplate }?.name ?? "My Own Folders"
    }
}

/// "Match a Shoot I Already Have…": pick a finished shoot, check what Stow made of
/// it, and use it from then on. The shoot itself is only looked at.
final class FolderMatchWindow {
    static let shared = FolderMatchWindow()
    private var window: NSWindow?

    func begin(settings: AppSettings) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder of one shoot that's organized the way you like. Stow only looks at the folder names."
        guard Dialog.run({ panel.runModal() }) == .OK, let shoot = panel.url else { return }
        guard !FolderMatch.possibleRoots(for: shoot).isEmpty else {
            Dialog.showProblem("Choose a single shoot", details: "That's a whole disk. Choose the folder of one shoot on it.")
            return
        }

        // If shoots already go somewhere that holds this one, that's where they're kept.
        let destination = settings.offloadDestinationBookmark.flatMap { OffloadDestination(bookmark: $0) }?.url
        let known = FolderMatch.possibleRoots(for: shoot).first { $0.path == destination?.standardizedFileURL.path }
        show(FolderMatchModel(shoot: shoot, root: known), settings: settings)
    }

    func show(_ model: FolderMatchModel, settings: AppSettings) {
        window?.close()
        let view = FolderMatchView(model: model) { [weak self] in
            self?.window?.close()
        } onUse: { [weak self] in
            settings.folderTemplate = model.match.template
            if let bookmark = ScreenshotWatcher.bookmark(for: model.match.root) {
                settings.offloadDestinationBookmark = bookmark
            }
            Verses.shared.happened(.foldersMatched)
            self?.window?.close()
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Match Your Folders"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        // Above the project panel, which floats.
        window.level = .floating
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

@Observable
final class FolderMatchModel {
    let shoot: URL
    let roots: [URL]
    var match: FolderMatch

    init(shoot: URL, root: URL?) {
        self.shoot = shoot
        roots = FolderMatch.possibleRoots(for: shoot)
        match = FolderMatch.reading(shoot, root: root)
    }

    var root: URL {
        get { match.root }
        set { match = FolderMatch.reading(shoot, root: newValue) }
    }

    /// Where the next shoot would go.
    var example: [FolderTreeLine] {
        let template = match.template
        let (client, project, date) = ("Next Client", "Next Shoot", Date())
        return FolderTreeLine.lines(
            destination: match.root.lastPathComponent,
            project: template.projectPath(client: client, project: project, date: date),
            subfolders: template.subfolderPaths(client: client, project: project, date: date)
        )
    }
}

struct FolderMatchView: View {
    @Bindable var model: FolderMatchModel
    let onCancel: () -> Void
    let onUse: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Shoots are kept in", selection: $model.root) {
                        ForEach(model.roots, id: \.self) { root in
                            Text(root.lastPathComponent).tag(root)
                        }
                    }
                    ForEach(model.match.levels.indices, id: \.self) { index in
                        level(index)
                    }
                } header: {
                    Text("What each folder means")
                } footer: {
                    Text("This is how Stow read “\(model.shoot.lastPathComponent)”. Change anything it got wrong.")
                }

                Section {
                    FolderTreeView(lines: model.example)
                    if let problem = model.match.template.problem {
                        Text(problem)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Your next shoot")
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Use These Folders", action: onUse)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.match.template.problem != nil)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 460, height: 560)
    }

    @ViewBuilder
    private func level(_ index: Int) -> some View {
        let level = model.match.levels[index]
        if level.choices.count > 1 {
            Picker(level.name, selection: $model.match.levels[index].role) {
                ForEach(level.choices, id: \.self) { role in
                    Text(title(of: role, name: level.name)).tag(role)
                }
            }
        } else if let role = level.choices.first {
            LabeledContent(level.name, value: title(of: role, name: level.name))
        }
    }

    private func title(of role: FolderMatch.Role, name: String) -> String {
        switch role {
        case .fixed: "Always “\(name)”"
        case .client: "The client"
        case .shoot: "The shoot's name"
        case .dated(let template): template.contains("{project}") ? "Date and shoot's name" : "Date"
        }
    }
}

/// Folders as an indented list, for previews.
struct FolderTreeView: View {
    let lines: [FolderTreeLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(spacing: 5) {
                    Image(systemName: line.depth == 0 ? "externaldrive.fill" : "folder.fill")
                        .foregroundStyle(line.depth == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    Text(line.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.caption)
                .padding(.leading, CGFloat(line.depth) * 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
