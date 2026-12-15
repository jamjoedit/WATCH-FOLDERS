# Watch Folders

Watches folders for new files and copies each one to several destinations. Set up as many workflows as you like (one watch folder → any number of destinations each). They all run at the same time.

- **Workflows**: one for each job, listed on the left. Duplicate one (⌘D) to use it as a template for a new job. **Export / Import** (⇧⌘E / ⇧⌘I) saves workflows to a .json file, to back them up or move them to another Mac.
- **Check every**: how often the watch folder is checked, in seconds, minutes or hours.
- **Only copies finished files**: a file is copied once its size and date are unchanged across two checks in a row, so files still being written are left alone. Hidden files and partial downloads (.part, .tmp, .crdownload…) are skipped.
- **Changes are kept in sync**: new files, new folders and files that change in the watch folder are copied or updated on every destination. Nothing is ever deleted from a destination.
- **Files already at a destination**: if a different file with the same name is already there, Watch Folders asks what to do: **Overwrite**, **Ignore** (leave it) or **Keep Both** (the new one gets " (1)" added). You can answer each one, apply one choice to all, or tick **Always do this** to set it for the workflow (also under Options). Files Watch Folders copied itself are updated without asking. Identical files are skipped.
- **Safe copies**: each copy is written under a hidden temporary name, checked (size, plus MD5 checksum if **Verify** is on), and only then put in place, so an overwrite never leaves a half-written file.
- **Disconnected drives**: workflows stay active while a destination or the watch folder's drive is unplugged. Each drive is tracked on its own, so when one is plugged back in, Watch Folders catches that drive up with everything it missed, including the latest version of changed files. It checks straight away when a drive mounts. It never creates the folder of a drive that isn't connected.
- **Remembers what it copied** to each drive, so quitting and reopening doesn't copy everything again, and files added while it was closed are picked up.
- **Resync** (while running) copies anything in the watch folder that is missing from the destinations, e.g. after adding a new destination.
- **Include subfolders** keeps the folder structure at each destination. **Only these file types** limits it to extensions like `mov, mxf, wav`.
- **Progress**: while a workflow copies, the top of the Activity panel shows the percentage done, time left, an estimated finish time, the amount copied, the speed and the current file. With **Verify** on, checking the copies counts as part of the work, so it doesn't sit at 100% while checksums run.
- Closing the window keeps it running; click the Dock icon to bring it back. Activity is also written to `~/Library/Logs/Watch Folders/activity.log`.

## Menu bar

The folder icon in the menu bar opens a drop-down with:

- **Every workflow** with **Start / Pause / Stop** buttons, its status, its watch folder drive and each destination drive (connected or not, files waiting, or ✓ up to date). Click a name to open it in the main window. A button appears when files need a decision.
- **Start All / Pause All / Stop All**, and ↻ to check every watch folder now.
- **Drives**: every connected drive with free space, a fill bar (orange over 75%, red over 90%), which workflows use it as a watch folder or destination, and an **Eject** button (warns you if a workflow is copying to it). Drives that workflows use but aren't plugged in are listed as Not connected.
- **Recent activity**, **Open at Login**, the log file and Quit.

The icon changes with the state: a plain folder when nothing is running, a folder with a gear while watching, a pause symbol when everything is paused, and a warning triangle when files need a decision.

**Pause** keeps a workflow's place without stopping it: nothing is checked or copied (a copy in progress finishes first) until you resume, then it carries on from where it left off.

Settings are locked while a workflow runs. Stop it to edit.

## Updates

Watch Folders checks this repo's latest GitHub release at launch, once a day, and when the window or menu opens (at most hourly). **Watch Folders → Check for Updates…** checks straight away. When a newer version is out, **Install and Relaunch** appears in the main window and the menu bar. It downloads the release, checks that it's Watch Folders, a newer version, signed with Joe Jamieson's Developer ID and accepted by macOS (notarized), then swaps it in and relaunches. Workflows that were running start again on their own, and paused ones stay paused. If the app can't replace itself (run from the disk image, or from a folder it can't write to), **Download** opens the release in the browser instead.

GitHub only answers installed copies if this repo is public; while it's private, they don't see updates.

### Publishing a release

1. Bump `CFBundleShortVersionString` (e.g. 1.2) and `CFBundleVersion` (+1) in `Info.plist`.
2. `./build.sh dmg`. It signs with the Developer ID certificate, notarizes with the notarytool login saved as `watchfolders-notary`, and staples. The last lines must show `accepted` and `source=Notarized Developer ID`. If it says **NOT NOTARIZED**, don't publish: installed copies would refuse it. To save the login once: `xcrun notarytool store-credentials watchfolders-notary --apple-id <Apple ID> --team-id JB9DT624CU`.
3. Commit, push, then `gh release create v1.2 .build/WatchFolders.dmg --title "Watch Folders 1.2" --notes "…"`. Not a draft or prerelease, a numeric tag, and the asset name ending in `.dmg`.

Rebuild (this also runs the tests):

```bash
./build.sh
```

It's signed with the Developer ID certificate when the keychain has one, ad hoc otherwise. The first time it reads Desktop, Documents, external or network drives, macOS asks for permission; after a rebuild it may ask again.
