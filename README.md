# Firestorm macOS Launcher

An unofficial native launcher for **Firestorm Midnight / Silvermoon**, supporting **WoW 12.0.7.68974** on **macOS 14+**, Intel and Apple Silicon.

**[Download the latest release](https://github.com/kolyanok/firestorm-macos-launcher/releases/latest)** — choose the `macOS-Universal.zip` file under **Assets**. One package includes the launcher and prepared macOS game application for both architectures.

![Firestorm macOS Launcher 1.1.18 — Game screen](docs/images/launcher.png)

## Install and play

1. Extract the ZIP and move **Firestorm Launcher.app** to **Applications**.
2. Open the launcher, choose the game language, and optionally change **Install location…**.
3. Click **Install**, then **Play** when the starter installation finishes.
4. Sign in inside WoW. **Type the password manually.** WoW can misread pasted passwords.

The starter download is about **297 MB** and needs at least **3 GB** of free space initially. More game data downloads during play. The first launch can take several minutes while the WoW icon bounces in the Dock. Wait for the game window.

Already installed? Use **Locate game…** to select the folder containing `Data` and `_midnight_`, or the `World of Warcraft.app` inside it. The game build must match **12.0.7.68974**. Keep the application inside `_midnight_` so it can find its Data folder.

If macOS blocks opening, use **System Settings → Privacy & Security → Open Anyway**. Releases are ad hoc signed and are not notarized by Apple.

## Update an existing game

Launcher **1.1.22** offers Firestorm’s **D → E** data patch on **Game** for eligible installations. Install it when prompted or choose **Later** and return to **Game**. If you paused a full download on D, finish it first.

The patch downloads about **402 MB** and needs **2 GB** of free space. It keeps your full download and leaves WoW at **12.0.7.68974**. No reinstall is needed. New installations start on E.

## Download game data in advance

The launcher offers an optional full download for starter clients. Choose **Download data**, or defer with **Later / Play with streaming**; you can also turn off future suggestions for that installation. The manual **Download full game data** button appears when a client is available.

- Allow about **130 GB** of downloads and **132 GB of additional free space**, depending on language.
- Full download requires **APFS**. Close WoW before starting.
- **Pause** keeps progress. Resume with the same installation and game language, including after restarting the launcher.
- Preloading reduces streaming pauses. Small platform-specific assets and later updates may still download.

If login or downloads stall, close WoW and pause any transfer. Turn on **Game → RU proxy**, then resume or launch the game. This [single switch](docs/convenience-tools.md#connection-and-downloads) covers login, streaming and game downloads. It defaults to **off** even after a preview build, so the launcher uses Firestorm’s regular servers. Adjust the limit under **Manage… → Game download speed…**.

**External SSD:** select a new installation location on the drive. If its filesystem does not support APFS cloning, the launcher creates a growing APFS image beside the chosen location. It does not format the SSD or move an existing client automatically. Both the image and its backing drive need enough free space.

Before unplugging the drive, close WoW, pause downloads, and eject it in Finder. If it disconnects, reconnect it and use **Retry volume**.

## Using the launcher

- **Game:** install, select a client, choose the game language, download data and play.
- **Add-ons:** search Firestorm's Midnight catalog, install packages, check versions, update one or all add-ons, restore a previous version, and remove them. A sidebar count shows available updates.
- **News:** official announcements, news and Midnight fixes.
- **Help:** sign-in, first launch, external drives and troubleshooting.
- **Manage…:** verify or repair, move the client, inspect storage, change download settings, restore backups, open logs, export diagnostics and remove the client.

The interface supports English and Russian; **Interface language** is separate from the game language. Account credentials are entered only in WoW.

Add-on updates keep settings in `WTF` and back up replaced files. Unrecognized versions require an explicit catalog reinstall and are excluded from **Update all**. See [add-on updates](docs/addon-updates.md).

**Remove client…** asks for confirmation and moves the selected game folder—or the entire launcher-created APFS image—to the Trash, including changed and added files. Empty the Trash to reclaim space.

## Known limitations

On macOS, you can buy Firestorm Points only on the [Firestorm website](https://firestorm-servers.com/account/points). In-game purchases of points are unavailable because FS Browser and the in-game shop patches have not been ported to macOS.

## Updates and support

Choose **About launcher → Check for updates…** from any tab to see progress and the result on **Game**. Background checks leave the selected tab alone. Updates replace the launcher app and preserve installed games, settings and add-ons. If the updater cannot connect to GitHub, quit the launcher and replace the app manually from the latest release.

**Manage… → Logs** opens the selected game's `_midnight_/Logs` folder. For installation or drive problems, choose **Download log** or **APFS volume log** in the same menu.

See [known limitations and planned improvements](TODO.md). Use **Report a problem ↗** in the launcher, or [open a GitHub issue](https://github.com/kolyanok/firestorm-macos-launcher/issues/new). Include what happened and copied diagnostics. Review raw logs before sharing; they may contain local paths.

Further details: [Getting started](docs/getting-started.md) · [Full downloads and external drives](docs/full-data-download.md) · [Launcher updates](docs/launcher-updates.md) · [News APIs](docs/official-news-api.md).

[Convenience tools](docs/convenience-tools.md) covers moving a client, storage figures, add-on rollback, download limits and diagnostic ZIPs.

## Build from source

Requires macOS and Xcode Command Line Tools with Swift. The repository contains launcher/patch source and manifests; game binaries and Data are not stored in Git.

Use the payload from an extracted release's `Firestorm Launcher.app/Contents/Resources` (containing `Client.zip` and `client-manifest.json`):

```sh
FIRESTORM_CLIENT_PAYLOAD_DIR="/path/to/Firestorm Launcher.app/Contents/Resources" bash build.sh
bash test.sh
```

The build produces `dist/Firestorm-Launcher/Firestorm Launcher.app` and `dist/Firestorm-Launcher-macOS.zip` for both architectures. Tests run separately on the host architecture; use `FIRESTORM_TEST_ARCH=x86_64 bash test.sh` for Intel checks, through Rosetta on Apple Silicon if installed.

Compatibility patch sources are in [ProvidedPatch](ProvidedPatch). The patch adjusts certificate-trust checks inside the game process for Firestorm; it does not alter the macOS certificate store. Use a separate game copy for this server.

## License

Original source and documentation: [WTFPL v2](LICENSE). Third-party code retains its own terms; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). This license does not cover game binaries, Data, trademarks or other third-party materials.

This community project is not affiliated with or endorsed by Blizzard Entertainment or the Firestorm administration.
