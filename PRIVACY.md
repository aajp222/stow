# Stow Privacy Policy

_Last updated: December 27, 2026_

Stow is a Mac app that holds files, photos, text and links while you drag them between apps.

## The short version

Stow doesn't collect any information about you, and nothing you put on it leaves your Mac.

## Details

- **No data collection.** Stow has no accounts, analytics, ads or tracking. It doesn't collect, sell or share personal information, and it doesn't send anything to its developer.
- **Update checks (downloaded copies only).** If you downloaded Stow from GitHub, it asks GitHub's public release list whether a newer version exists, at most once a day. You can turn this off in Settings. The request carries nothing about you or your shelf, only what any web request does (such as your IP address), and it's handled under [GitHub's privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement). Copies from the App Store never do this.
- **Downloads.** When you choose Download Video or Download Audio, Stow contacts the site the link points to. The first time, it also downloads the tools it needs (yt-dlp, ffmpeg and Deno) from their own sites. Otherwise Stow doesn't connect to the internet: links you save only open if you open them, in your own browser.
- **Your shelf stays on your Mac.** So your items survive a restart, Stow saves the shelf inside its own private folder on your Mac. For files, it saves a reference to where the file lives; it doesn't copy the file. Screenshots, photos and images that arrive without a file of their own are saved in that private folder too. When you remove them from the shelf, they're moved to the Trash.
- **Drags.** Stow slides in when you pick something up because it checks the *kind* of thing being dragged, for example "a file" or "some text". It doesn't look at the content itself unless you drop it on the shelf.
- **Clipboard.** Stow reads the clipboard only when you choose "Add Clipboard Contents to Stow", or while clipboard history is on (it's off unless you turn it on in Settings). History stays on your Mac with the rest of your shelf, and skips passwords copied from password managers.
- **Camera cards.** Stow notices camera cards by their DCIM folder and leaves other disks alone. When you offload a card, the copies go only to the drives you choose. So it can recognize a card later, Stow keeps a history on your Mac: the names you typed, and each file's name, size, date and checksum.
- **Screenshots.** If you turn on "Add new screenshots to the shelf", Stow watches the folder you choose for new screenshots, and nothing else in it.
- **Share menu.** When you choose Stow in a Share menu, what you share is copied into a private folder that only Stow and its Share extension can use, then added to the shelf.
- **Sharing.** If you use Share… on an item, macOS's own sharing services send it wherever you choose. Stow isn't involved in that transfer.

## Questions

Open an issue at https://github.com/aajp222/stow/issues.

## Changes

If this policy changes, the updated version will be posted here with a new date.
