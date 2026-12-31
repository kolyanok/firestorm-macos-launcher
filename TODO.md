# Firestorm macOS Launcher TODO

## Changes in 1.1.22

- [x] **Open the selected game’s log folder.** Both **Manage → Logs** and **Help → Logs** open `_midnight_/Logs`. **Download log** and **APFS volume log** have separate entries in **Manage**. [Player report](https://github.com/kolyanok/firestorm-macos-launcher/issues/9#issuecomment-7890639764)
- [x] **Show manual launcher update results from every tab.** **About launcher → Check for updates…** switches to **Game**, reveals the update panel and shows the result, including when a check is already running. Automatic checks leave the selected tab alone.
- [x] **Offer the Firestorm D → E data patch on Game.** Keep completed downloads and let players finish a paused D download before updating. Fresh installations use E.
- [x] **Move RU proxy to Game.** One switch controls login, streaming and game downloads. It defaults to off, including after preview builds. The speed limit stays in **Manage**.
- [x] **Match native CASC span headers at all four byte alignments.** Applies when writing new archives during installation, preload and data updates.

## Known limitations

On macOS, you can buy Firestorm Points only on the [Firestorm website](https://firestorm-servers.com/account/points). In-game purchases of points are unavailable because FS Browser and the in-game shop patches have not been ported to macOS.

## Improvements

### Language packs

- [ ] Reuse verified common game data when adding a language. Show the download size for the missing text and audio packs before starting.
- [ ] Track all installed languages per client and switch between them without downloading the same files again. Share the English data between enUS and enGB.

For [build 68974](docs/full-data-download.md), adding Russian to a complete English installation should download about 5.5 GB and reuse about 124.3 GB of common data.

### Game data verification and repair

- [ ] Offer an optional deep scan of the installed `Data` archives alongside the existing quick check. Show progress and list missing or damaged parts.
- [ ] Download only the affected parts, rebuild the required indexes and verify the repair. Preserve valid data and allow an interrupted repair to resume.

### Background operation

- [ ] Let downloads continue in the macOS menu bar when the launcher window closes. Provide a way to reopen the window and access pause and resume controls.
- [ ] Show download progress on the Dock icon.
- [ ] Offer macOS notifications when a download finishes.
- [ ] Add an option to hide the launcher after WoW starts.
- [ ] Restore the launcher window when WoW exits if the launcher hid it automatically.

### Troubleshooting and diagnostics

- [ ] Check game logs locally for known error codes and suggest specific troubleshooting steps.
- [ ] Keep a local history of launches, crashes and disconnects with timestamps and time zones. Distinguish a return to character selection from an application exit when the logs provide enough evidence.
- [ ] Link directly to [Firestorm technical support](https://firestorm-servers.com/ru/support/technical/connect) from Help using the selected interface language. Keep launcher bug reports on GitHub.
- [ ] Export a redacted report for a selected game session. Let the player review it before sharing. Exclude credentials, account names, chat, personal paths and raw logs.

[Issue #9](https://github.com/kolyanok/firestorm-macos-launcher/issues/9) illustrates why game session details matter even when the launcher reports no errors.

### Disk space and cleanup

- [ ] Show the size and date of old client and add-on backups and let the player select which ones to remove.
- [ ] Remove unused language packs while keeping the active language and any files shared with other packs.
- [ ] Identify and clean up abandoned temporary files without losing paused downloads or transfers.
- [ ] Offer to compact a launcher-managed APFS sparse bundle after files are removed. Check that the image is idle, unmount it safely and report the space reclaimed on the backing drive.

### Add-on profiles and settings

- [ ] Save named sets of enabled add-ons for activities such as raiding, PvP and leveling. Let players choose a profile before launching WoW.
- [ ] Back up and restore the `WTF` folder separately so players can recover game and add-on settings without restoring the whole client.

### Interface and launcher updates

- [ ] Support native light and dark appearances and follow the macOS setting.
- [ ] Add French, Spanish, German and Portuguese interface translations. Keep the interface language independent of the game language.
- [ ] Add shortcuts to Firestorm’s bug tracker, Discord and shop in Help.
- [ ] Offer an opt-in beta update channel. Keep stable releases as the default and make it easy to switch back.
- [ ] Show release notes inside the launcher before the player decides whether to install an update.
