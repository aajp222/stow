# Stow: plan

Stow is a personal macOS drag-and-drop shelf that lives in the menu bar. It's an original app and doesn't use Yoink's name, icon or assets.

## Tech decisions

- Swift. AppKit handles windows and drag-and-drop; SwiftUI draws each shelf item.
- macOS 26+ (changed from 14+ so the shelf can use Liquid Glass).
- App Sandbox **off** for the app (changed back on 2026-11-21: Stow ships only as GitHub releases now, not on the App Store, and Download Audio has to run yt-dlp and ffmpeg). Hardened runtime stays on for notarization. The Share extension is still sandboxed, as macOS requires. Security-scoped bookmarks and the App Group shared with the extension come from `Stow.entitlements`. `SandboxMigration` moves settings and the shelf out of the old sandbox container once. Menu bar only: `LSUIElement = YES`, so there's no Dock icon.
- No third-party dependencies unless approved. Approved: yt-dlp, ffmpeg/ffprobe and Deno for Download Audio, downloaded on first use rather than bundled (see `MediaTools`).
- `ShelfViewModel` is the single source of truth for the shelf's items.
- No permissions. Global *mouse* monitors don't need Accessibility access, and the hotkey uses Carbon `RegisterEventHotKey`, which doesn't need it either.
- Commit after each phase. CI (`.github/workflows/build.yml`) runs `xcodebuild` on every push.

## Behaviour decisions

| Topic | Decision |
|---|---|
| Dragging out | The shelf holds the *original* files, so a plain drag copies. Hold ⌘ during the drag to move. After a move the item is always removed. |
| Remove after drag | Only when the drop succeeded; a cancelled or refused drag keeps the item. On by default; a setting. |
| Removing by hand | A ✕ appears in an item's top-left corner while the pointer is over it. Or "flick" items off: drag them more than 60 pt away from the shelf and let go where nothing takes them, and they vanish in a puff of smoke. Esc (button still down) cancels without removing, and items let go near the shelf slide back. Either way, Restore Last Removed Files brings them back. |
| Stacks | Two or more files dropped at once (file promises included) become one stack: a row showing up to three of them fanned out, with a count. Dragging the stack drags all its files (one dragging item per file). Clicking it fans it open: its items follow as tinted rows you can drag, open or remove one by one; an item dragged out of an open stack and dropped back on the shelf leaves the stack. Stack Items / Unstack in the right-click menu; a setting turns stacking off. A stack's members always sit together in `items`; `ShelfRow` turns the items into rows. |
| Reordering | Drag items within the shelf; an accent line shows where they'll land, and the list scrolls near its top and bottom. Items never land between an open stack's rows. The shelf starts its own drag session (`ShelfDragSource`) rather than NSCollectionView's, so stacks can carry several files. |
| Hiding a shelf with items | Use the hide button on the shelf, or the menu's Show/Hide Shelf toggle. The shelf comes back on the next file drag. |
| Hiding an empty shelf | When a drag ends, wait 0.3 s and for promised files to land (up to 10 s), then hide if the shelf is empty. |
| When it appears | Whenever something the shelf can take (a file, folder, file promise, link, text or image) is picked up in any app: the drag pasteboard's `changeCount` moved since the last mouse-up *and* the shelf can accept what's on it. Detection polls while the button is held and re-checks if the drag data changes mid-drag. The legacy `NSFilenamesPboardType` counts too. The monitor looks only at the drag's *types*, never its data: since macOS 26, reading another app's pasteboard data without the user pasting or dropping is blocked. Drags that start in Stow itself are ignored. |
| Where it sits | Drag the shelf by any empty part (header, labels, blank area) to put it anywhere. The spot is saved relative to the display, so it shows up in the same place on whichever display the pointer is on, and it survives relaunches. It grows downward, pushed up if it would run off the bottom. The menu's Reset Shelf Position goes back to automatic: the left or right edge nearest the pointer, vertically centred, clear of the Dock and menu bar. It grows with its items up to the "Items shown before scrolling" setting (default 4, never more than 70% of the screen), then scrolls; new items scroll into view. Settings can pin automatic docking to the left or right side. Optionally it waits until a drag reaches the side of the screen. |
| Promised files | `~/Library/Application Support/Stow/Promised/<one folder per drop>/`. Moved to the Trash when removed or cleared (10 minutes after a drag-out, so the receiving app can finish reading). Leftovers are trashed at launch. |
| Right-click menu | On items: Open, Open With ▸ (the default app, the others, and Other…), Share…, Rename… (renames the real file), Move…, Copy (to paste in Finder or Mail), Show in Finder, Stack Items / Stack in Groups… (asks for a size: 100 items in groups of 20 make 5 stacks) / Unstack, Remove, Restore Last Removed Files, Add Clipboard Contents to Stow. On empty space: just the last two. macOS adds Ask Siri (macOS 27) and Services ▸ itself; Services works because the list offers its selected files to services. Restore brings back the latest Remove, Clear or drag-out batch, pulling Stow copies back out of the Trash. Add Clipboard Contents works like a drop. Text items get Copy, Share and Remove; links get Open Link instead of Open. |
| Item model | `ShelfItem.Content` is `.file`, `.text` or `.link`. Images that aren't files yet (image data from a drag or the clipboard) are saved as PNGs in Stow's folder and become file items, so they drag out anywhere a file can. One reader (`PasteboardContents`) handles drops and the clipboard, preferring files/promises, then links, then an image, then text. |
| Keyboard | Clicking an item, or showing the shelf with the shortcut, makes the shelf the key window (it's non-activating, so your app stays active). Then: ↑/↓ move the selection (⇧ extends), → / ← open and close stacks, Return opens (or opens/closes a selected stack), Space toggles Quick Look (Stow activates while it's open, then hands back), ⌘C copies, ⌘A selects all, Delete removes. Typing letters filters by name (the header shows the filter; Delete takes a letter back, Esc clears it, hiding the shelf resets it). Clicks work like Finder: ⌘-click toggles, ⇧-click selects a range, double-click opens. The show/hide shortcut is ⌃⌥S by default; Settings can record another (at least one of ⌘⌃⌥, or an F-key) or turn it off. |
| Menu bar | The icon is `tray` when the shelf is empty and `tray.full` with the item count next to it when it isn't. The count is a setting. |
| Pins | Pinned items (right-click → Pin) show a pin and stay through Clear Shelf and after being dragged out. A ⌘-drag (move) still removes them, since the file is no longer where the item points; removing by hand (✕, Remove, Delete, flicking) removes them too. |
| Stack names | Rename Stack… (on a whole stack) names it; every member carries the name, so it survives removals. The name replaces "N items", VoiceOver reads it, and typing to filter matches it. Taking an item out of a stack drops its name. |
| Quick actions | Right-click → Quick Actions (files only): Compress (Finder-style zip made with `NSFileCoordinator`'s `.forUploading`, no subprocess), Convert to JPEG/PNG/HEIC (ImageIO; transparency goes on white for JPEG), Make Smaller (longest side 2048 px), Combine into PDF (images and PDF pages, in order), Convert Video ▸ (HEVC 1080p, H.264 1080p, H.264 720p, audio-only M4A; `AVAssetExportSession`, so only formats QuickTime can read, never scaled up) Convert Audio ▸ (any number of sound files to AAC, Apple Lossless, FLAC, WAV or AIFF, keeping sample rate, channels and bit depth; macOS has no MP3 or Ogg encoder) and Trim Video… (QuickTime's trim bar in a window, saved with the passthrough preset so nothing is re-encoded). Video and audio jobs run one at a time behind a small progress window with Cancel. Work runs off the main thread; results are Stow copies inserted after the source (after the whole stack if it's in one). |
| Download Audio | Right-click a YouTube link (watch page, Short, live or youtu.be) → Quick Actions ▸ Download Audio ▸ MP3 (LAME V0) or M4A (AAC, copied when YouTube already has it). The first time, Stow asks, then downloads yt-dlp (latest release, checked against its SHA2-256SUMS), ffmpeg/ffprobe 9.1 and Deno 2.9.8 (both pinned with checksums), about 150 MB, into `Application Support/Stow/Tools/`. yt-dlp updates itself with `-U` at most once a day before a download. Album art: the video's thumbnail is embedded. Progress shows as a Liquid Glass bubble (`ShelfProgressBubble`) that wells out of the shelf's edge, above it, or below when there's more room there, floats with the thumbnail and a ring (point at it for Cancel), then pours into the new file's row, which fades in under it. If the shelf is hidden, the floating progress card is used instead. Every long job (downloads, Convert Video and Audio, Trim, Make GIF) uses it. Results are Stow copies after the link. Downloading from YouTube is against its terms; the first-use dialog says so. |
| More quick actions (3.2) | **Files:** Remove Background (Vision foreground mask, transparent PNG), Copy Text (on-device OCR of images and PDFs: copied to the clipboard and added as a text item), Convert Audio adds MP3 (LAME V0) and Ogg Vorbis (q8) through ffmpeg, keeping tags and cover art, Convert Video also takes MKV/WebM/AVI and other formats QuickTime can't open (ffmpeg, x265 CRF 22 / x264 CRF 18, Apple AAC 256k, long side fitted, never scaled up), Make GIF… (trim window to pick the part, then a per-clip 256-colour palette with sierra dithering; long clips get a lower frame rate and size). Rename in Order… for two or more files (BatchRename: numbered names, live preview, never overwrites, rolls back on failure). **Links:** Download Video ▸ Best (up to 4K) / 1080p / 720p: H.264 preferred at each resolution, VP9/AV1 turned into HEVC with the hardware encoder, always an MP4 that plays everywhere. Download Audio and Download Video also work for SoundCloud, Vimeo, Bandcamp, X, Reddit, TikTok, Twitch, Dailymotion, Mixcloud, Instagram, Facebook, Bilibili, Rumble, Streamable and archive.org; the bubble shows each site's thumbnail. **Links and text:** Make QR Code. Actions that need ffmpeg ask to download the tools first if they're missing. |
| Clipboard history | Setting (off by default): everything copied goes into a "Clipboard" stack, newest first, keeping 15 (pinned entries don't count). `ClipboardWatcher` checks the change count twice a second and only reads when it moves; it never reads nspasteboard.org concealed/transient/auto-generated items (password managers) or what Stow copied itself (marked with its own type). macOS asks once to allow pasting from other apps. |
| Card offload (3.3) | **Stage 1, detection:** `CardWatcher` compares the mounted disks with the cards it knows on every mount, unmount and rename. A card is a disk with a top-level DCIM folder that isn't APFS or HFS+ (cameras only write FAT and exFAT, so backups holding a DCIM folder are left out). Other disks only get an "is there a DCIM folder" check, which never triggers a permission prompt. `CardScanner` lists every file except hidden system ones, and throws rather than return a partial list. The camera comes from folder and file names (Fujifilm, Nikon, Insta360). The notice (`CardNoticePanel`) is the progress card's glass, and stays until closed or the card is removed. Setting: "Tell me when a camera card is plugged in". Menu: Offload Card… (a submenu when several are in) and Offload from Folder… **Stage 2, project setup:** Offload… opens a panel (`OffloadSetupController`, a non-activating glass panel that takes the keyboard) for the client, shoot name, date and destination, with a live folder preview. The date is the EXIF date of a photo from the card's latest day, or the file date without one. Recent clients (20 kept) appear as buttons under the field. Settings hold the destination (a bookmark) and `FolderTemplate`: the project folder with {year} {client} {date} {project}, and the folders inside it. Typed names can't add or climb out of folders and are safe on exFAT. `ProjectFolders` never replaces anything and never recreates a missing destination. A destination on the card itself, or without room, is refused. **Stage 3, verified copy:** `OffloadCopier` streams each file in 4 MB pieces (uncached) while hashing it with SHA-256, writes to a hidden `.name.stow-partial`, flushes with F_FULLFSYNC, reads the copy back, and only renames it to its real name (never replacing) if the checksums match. A same-named file that's identical counts as copied; a different one makes "DSCF0001 2.RAF". `OffloadJob` runs the files in turn: a missing card or drive, a full or locked drive pauses it to be resumed; a problem with one file is listed and the rest carry on. `isComplete` (every file verified) is the only success. Progress is the liquid bubble with a caption (`showDetail`); a second bubble floats on the shelf's other side. The menu bar icon shows the percentage or a warning, and quitting mid-copy asks. RAW, JPEG and video are sorted into folders (setting), using the template's own folder names where it has them. **Folder styles:** presets, or Match a Shoot I Already Have…, where `FolderMatch` reads the date format, client, shoot name and inner folders from an existing shoot for you to check. Tokens also include {month}, {day} and {date:FORMAT}. **Stage 4, safe to format, memory, history:** after the last file the card is listed again, and anything new or changed is copied too, before the green "Safe to format". Green needs every file verified; it goes away when the card is taken out. Eject only runs from its button and is never forced. `OffloadHistory` (`Application Support/Stow/Offloads/`) keeps each offload and its files (path, size, time, checksum). A card is recognised by volume ID; a file counts as copied only if its path, size and time match and its copy is still there. Known copies are read again and checked against their saved checksum rather than copied; a lost or damaged one is copied afresh. **Stage 5, second copy:** an optional second destination gets its own `OffloadJob`, run after the first and straight from the card. `OffloadController.isComplete` (both copies verified, with the same files) is what turns green; a photo that turns up during the second copy sends the first round again. A second drive that's missing can be skipped. Copies on the second destination are remembered apart from the first. |
| Haptics | On a Force Touch trackpad: a tap when items land on the shelf, as a reorder crosses rows, and as a drag reaches the flick-off distance. |
| Shake to summon | "Show the shelf" setting: as soon as you drag (default), when the drag reaches the side of the screen, or when you shake the pointer (3 direction changes of ≥25 pt within a second, sampled at 60 Hz). A shaken shelf appears just right of the pointer (left if no room), until it hides or is dragged. |
| Screenshots | "Add new screenshots to the shelf" asks for the screenshots folder (Desktop by default) and keeps a security-scoped bookmark to it. A dispatch source on the folder notices new entries; a file counts if it has the `kMDItemIsScreenCapture` extended attribute (language-independent). Screenshots stay where they are (references, not copies). |
| Share menu | The StowShare app extension (`com.apple.share-services`) copies shared files, images, text and links into the App Group container `2MUHC6TNGW.com.aaryanjigarpanchal.Stow` (`Inbox/<share>/` + `items.json`, assembled under a hidden name and renamed when complete), then opens `stow://inbox` to launch Stow if needed. Stow watches the inbox, moves the files into its Promised folder (so they're Stow copies) and adds everything like a drop. |
| Tour and verses | The first time Stow opens, a short poem (`TourController`) teaches it: each verse asks for something, and doing it turns the page (`Moment`, reported through `Verses.shared.happened`). Skip, Back and Next are always there; the last page lists everything else and has Open at login. "How to Use Stow" in the menu replays it. After that, the first use of some features shows a couplet once, at the bottom of the screen, for 8 seconds (setting, on by default). People who had Stow before the tour existed don't get it by itself, and only get couplets for card offload. |
| Updates | Copies without an App Store receipt (`Contents/_MASReceipt`) check GitHub's latest release at most daily (setting, on by default) and via Check for Updates…. A newer version is announced once, then offered in the menu as "Download Stow x.y…", which opens its release page. Needs the outgoing-connections sandbox entitlement. |
| Accessibility | VoiceOver reads each row as one button: "name, kind" (Finder's kind, such as "PDF document"), "Stack of 3 items, closed", or "…, in a stack". Press opens (or opens/closes a stack); a Remove action removes. Reduce Motion turns off the shelf's slide (it only fades), the puff of smoke, and slide-back after a flick. |
| Saving | `Shelf.plist` in Stow's sandbox container (`~/Library/Containers/com.aaryanjigarpanchal.Stow/…/Application Support/Stow/`), rewritten on every change. Files are stored as security-scoped bookmarks, so renamed or moved files are still found and the sandbox lets Stow reopen them; missing or trashed files are dropped at launch. Stow copies still on the shelf survive the launch cleanup. A shelf that had items reappears at launch. |
| Sandbox and files | Dropping a file gives Stow access to that file only. Rename… and Move… also change the folder the file is in, so the first time the sandbox refuses, Stow shows an Open panel asking you to allow that folder. It keeps the access for the session. Removed Stow copies stay put while they can still be restored (the sandbox can't take files back out of the Trash) and go to the Trash when a newer removal replaces them, at least 10 minutes after removal. |

## Phases

### Phase 1: Skeleton ✅ working
Menu bar icon (`tray`) with Show Shelf, Clear Shelf and Quit. No Dock icon, no window.

### Phase 2: The shelf ✅ working
- Non-activating floating `NSPanel` on every Space and over full-screen apps. It never takes focus.
- Rounded background, 120 pt wide (Liquid Glass since Phase 5).
- `NSCollectionView` with a SwiftUI item view in each cell.
- Drop files and folders (stored as references) or file promises (screenshot thumbnails, Photos, Mail).
- Quick Look thumbnails and filenames.
- Drag one or several items out.
- Right-click menu (now the full menu in the table above).

### Phase 3: Auto-appear on drag ✅ working
Global and local mouse monitors plus the drag pasteboard check above. The shelf slides in on the pointer's display.

### Phase 3.5: Free placement, more reliable pop-up ✅ working
Drag the shelf anywhere, with the spot remembered and a Reset Shelf Position menu item. Detection hardening for "every file pick-up in any app" (see When it appears).

### Phase 4: Polish ✅ built
- Persist items across relaunches with bookmark data; drop items whose files are gone. Promised files still on the shelf survive the launch cleanup.
- Spacebar opens Quick Look on the selected item. The panel becomes key for this, without activating Stow.
- Global hotkey ⌃⌥S toggles the shelf, via Carbon `RegisterEventHotKey`. Don't switch to an Option-only shortcut, because macOS 15+ rejects those.
- Accept text, URLs and images as items. The drag monitor shows the shelf for those drags too.
- Settings window (menu bar → Settings…, ⌘,): an AppKit window with SwiftUI inside. Options:
  - Open Stow when you log in (`SMAppService`). Test it from /Applications.
  - Remove items after dragging them out.
  - Items shown before scrolling (1–12, default 4).
  - Dock to: side nearest the pointer, left side or right side. Dragging the shelf anywhere still works.
  - Only show when a drag reaches the side of the screen.
  - About: the app icon, version and "Made by Aaryan Panchal".

### Phase 5: Liquid Glass look ✅ built (done ahead of Phase 4)
The shelf's background is an `NSGlassEffectView` (`ShelfViewController.configureGlassBackground()`), with 20 pt corners. Everything visible sits inside the glass view's `contentView`. While files hover over the shelf, the glass takes an accent tint.

### Phase 6: Stacks, reordering, keyboard ✅ built
Stacks, reordering, the hover ✕ and flicking off, the menu bar count, full keyboard control with type-to-filter, a custom shortcut, and VoiceOver/Reduce Motion support (see the table above). New settings: Stack files dropped together, Show the number of items in the menu bar, and the shortcut recorder.

### Phase 7: Pins, quick actions, shake, screenshots, Share menu, welcome, updates, tests ✅ built
Everything in the rows above from Pins to Updates, plus unit tests (`StowTests`, Swift Testing) for rows and stacks, reordering, pins and Clear, the archive, settings, version comparison, shake detection and the quick actions. They run on CI (`build.yml`) and with ⌘U in Xcode (shared `Stow` scheme).

## App Store and TestFlight

Everything the App Store checks is in the project: sandbox, app icon (`Stow/Assets.xcassets/AppIcon.appiconset`, original artwork), `LSApplicationCategoryType` (Productivity), `ITSAppUsesNonExemptEncryption = NO` (`Stow-Info.plist`), a privacy manifest (`Stow/PrivacyInfo.xcprivacy`) and a privacy policy (`PRIVACY.md`). `APPSTORE.md` has the steps (create the app in App Store Connect, Archive → Distribute in Xcode, TestFlight groups) and the texts to paste.

## Releases

`.github/workflows/release.yml` builds a Release version of Stow for Apple Silicon and Intel, zips it, and publishes it as a GitHub Release with install steps. To publish, go to Actions → Release → Run workflow and enter a version such as `1.1`; pushing a `v1.1` tag also works. Friends download from https://github.com/aajp222/stow/releases/latest.

- **With the five Developer ID secrets set** (repo Settings → Secrets and variables → Actions; the names are listed at the top of `release.yml`), the app is signed with the Developer ID certificate. It uses the hardened runtime and a secure timestamp, is notarized with `notarytool`, and has the approval stapled to it. It then opens on any Mac with just macOS's normal "downloaded from the internet" prompt.
- **Without them**, it's signed ad hoc and macOS warns that it can't check it for malware. The release notes then tell people to run `xattr -dr com.apple.quarantine /Applications/Stow.app` once, or to use Privacy & Security → Open Anyway.

Bundle ID: `com.aaryanjigarpanchal.Stow`.

## Code map

| File | Role |
|---|---|
| `AppDelegate.swift` | Entry point, menu bar item, wires everything together |
| `ShelfPanel.swift` | The `NSPanel` subclass and its window configuration |
| `ShelfPanelController.swift` | Show/hide, slide animation, docking, reacting to drags |
| `ShelfViewController.swift` | Shelf contents: header, list, empty state, filter, stacks opening and closing, drags out, reordering, flicking off |
| `ShelfCollectionView.swift` | The list: Finder-style clicks and selection, the ✕, keyboard, Quick Look, Services, and the cell hosting SwiftUI (hover, VoiceOver) |
| `ShelfItemView.swift` | SwiftUI row: preview (thumbnail, text card, link badge or fanned stack) + name, and the ✕ |
| `ShelfRow.swift` | Turns items into rows: items, stacks, and the members of open stacks; filtering |
| `ShelfDragSource.swift` | The drag source for items dragged off the shelf (copy vs ⌘-move) |
| `ShelfDropView.swift` | Drop target, for new items and for reordering |
| `PasteboardContents.swift` | Reads files, promises, links, text and images from a drop or the clipboard |
| `ShelfContextMenu.swift` | The right-click menus and their commands |
| `ShelfArchive.swift` | Saves and loads the shelf (bookmarks), autosave |
| `AppSettings.swift` | Settings, stored in UserDefaults; open at login |
| `SettingsWindow.swift` | The Settings window and its SwiftUI form |
| `HotKey.swift` | The global show/hide shortcut |
| `ShortcutRecorder.swift` | The Settings control that records a new shortcut |
| `QuickActions.swift` | Compress, convert, make smaller, combine into PDF |
| `VideoActions.swift`, `VideoWindows.swift` | Convert Video, Convert Audio and Trim Video: the exports, the trim window and the progress window |
| `ScreenshotWatcher.swift` | `FolderWatcher` (a dispatch source on a folder) and the screenshots watcher |
| `CardScanner.swift`, `CardWatcher.swift`, `CardNotice.swift` | Card offload: what's on a card and which camera made it, noticing cards, and the notice |
| `OffloadCopier.swift`, `OffloadJob.swift`, `OffloadStatus.swift` | Card offload: copying and checking one file, running a whole card, and the status card |
| `OffloadHistory.swift`, `OffloadHistoryWindow.swift` | Card offload: remembering offloads and cards, and the history window |
| `FolderMatch.swift`, `FolderMatchWindow.swift` | Card offload: working out a folder template from an existing shoot, the style menu and the review window |
| `OffloadProject.swift`, `OffloadSetup.swift` | Card offload: folder template, folder creation, shoot date and destination; the project panel and the shared glass card window |
| `ShareInbox.swift` | Picks up what the Share extension leaves in the App Group inbox |
| `StowShare/ShareViewController.swift`, `StowShare-Info.plist`, `StowShare.entitlements` | The Share menu extension |
| `Tour.swift`, `Verses.swift` | The tour poem, and the couplets shown the first time you use something |
| `UpdateChecker.swift` | Check for Updates via GitHub releases (downloaded copies only) |
| `Dialog.swift` | Alerts and Open panels for a menu bar app (activate, then hand focus back) |
| `StowTests/` | Unit tests |
| `Stow.entitlements`, `Stow-Info.plist`, `Stow/PrivacyInfo.xcprivacy` | Bookmarks and App Group entitlements, extra Info.plist keys (encryption answer, `stow:` URL scheme), privacy manifest |
| `ShelfViewModel.swift` | The items; adding, removing, receiving promises, reordering, stacking |
| `ShelfItem.swift` | The item model |
| `PromisedFileStore.swift` | The Promised folder: create, trash, clean up |
| `DragMonitor.swift` | Notices drags anywhere on the Mac |
| `ThumbnailProvider.swift` | Finder icons and QuickLookThumbnailing previews |
