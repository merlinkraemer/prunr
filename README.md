<p align="center">
  <img width="369" height="144" alt="prunr-wordmark-white" src="https://github.com/user-attachments/assets/5824496a-9942-4cad-a769-2f834498f23d" />
</p>


# Prunr

A macOS menu bar app that shows what ate your storage and when.

Prunr keeps a simple list of what grew on your disk, grouped by day and by app: "Google Chrome +6.5 GB", "Steam +12.4 GB". Click a row to see which folders it was, and again to see what is inside. Click a file to show it in Finder. On day one it rebuilds recent history from file dates, so the list isn't empty. There is no account, and the names and contents of your files never leave your Mac (see [Privacy](#privacy)).

Early beta: expect rough edges. Download the latest build from https://merlinkraemer.github.io/prunr/download.html or from [Releases](https://github.com/merlinkraemer/prunr/releases/latest). Prunr tells you when an update is ready.

<p align="center">
  <img width="368" alt="Prunr main list: what grew, grouped by day and app" src="website/screenshots/reddit/prunr-1-main-dark.png" />
  <img width="368" alt="Prunr drilldown: the places Google Chrome grew in" src="website/screenshots/reddit/prunr-2-app-places-dark.png" />
</p>
<p align="center">
  <img width="368" alt="Prunr place contents: the files inside the Spotify cache" src="website/screenshots/reddit/prunr-3-place-contents-dark.png" />
  <img width="368" alt="Prunr main list in light mode" src="website/screenshots/reddit/prunr-4-main-light.png" />
</p>

## Privacy

Prunr reads the names, sizes and dates of your files and keeps its history in a database on your Mac. It goes online for two things only:

- **Updates:** it looks for a new version on GitHub. You can switch the automatic checks off in Settings.
- **Feedback you send:** your message, your email address if you enter one, the app and macOS version, a random ID for your installation, and a diagnostics report. The report has disk sizes, counts and timings, but no file or folder names. You can read it first: Settings > Feedback > Show Diagnostics Report in Finder.

## Uninstall

1. If "Launch Prunr at login" is on, switch it off in Settings.
2. Right-click Prunr in the menu bar and choose Quit Prunr.
3. Move Prunr from Applications to the Trash. With Homebrew: `brew uninstall --cask prunr`.
4. Your history stays on the Mac until you delete it. In Finder, choose Go > Go to Folder and delete these:
   - `~/Library/Application Support/Prunr` (history)
   - `~/Library/Logs/Prunr` (diagnostics log)
   - `~/Library/Preferences/com.prunr.app.plist` (settings)

Open source under the [MIT License](LICENSE). Build it yourself for free, or grab the signed DMG. Docs index: [docs/README.md](docs/README.md).
