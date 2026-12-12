# Firestorm macOS Launcher

An independent native launcher for **Firestorm Midnight / Silvermoon**, targeting **World of Warcraft 12.0.7.68974** on **Intel and Apple Silicon** and **macOS 14 or later**.

> [!IMPORTANT]
> After extracting the ZIP, drag **Firestorm Launcher.app** to **Applications** in Finder, then open it from there.
> Keep `World of Warcraft.app` inside `_midnight_` in your game folder so WoW can find its `Data` folder.
>
> Version **1.1.18** simplifies the launcher into **Game**, **Add-ons**, **News** and **Help**. Advanced client actions are in **Manage…**. A starter client can offer a full-data download before playing, with Later and Don’t ask again choices. Built-in help covers sign-in, first launch and external drives.
>
> Version **1.1.17** adds Firestorm's featured announcements above the ordinary news cards, including announcements omitted from the latest-news feed. The carousel supports English/Russian, previous/next controls and automatic rotation that pauses on hover.
>
> Version **1.1.16** adds optional full game-data downloads with pause/resume, parallel verification and persistent diagnostics. External drives can use an automatically created APFS game image. **Remove client…** also removes that image and its launcher metadata, and accepts changed game files.
>
> Version **1.1.15** adds the **Add-ons** tab for Midnight. Search Firestorm's catalog, install complete packages, see which add-ons are installed, and move their folders to the Trash from the launcher.
>
> Version **1.1.14** adds **Copy diagnostics** and **Remove client…**. Version **1.1.13** adds automatic GitHub release checks and an update-and-restart action. Version **1.1.12** makes Wowhead references in the fixes panel clickable and preserves bold headings and class names. Version **1.1.11** adds the latest Midnight fixes and Silvermoon's live player count and realm status. Version **1.1.10** adds official Firestorm news with pictures, dates, and English/Russian titles. Version **1.1.9** adds interface language selection. Version **1.1.8** fixes `../Data: Read-only file system` after downloading the launcher and the subsequent macOS privacy-check crash during voice-chat initialization. Quit WoW and the older launcher, replace **Firestorm Launcher.app**, and click **Play** for your existing installation.

This repository contains launcher and compatibility-patch source code, build metadata, and development checks. It does **not** contain the World of Warcraft application, game Data, compiled patch libraries, or release archives. The full binary release is a separate download and includes the prepared macOS game application and compatibility patch.

## Download

**Current release:** [v1.1.18](https://github.com/kolyanok/firestorm-macos-launcher/releases/tag/v1.1.18) adds a quieter interface, beginner help and an optional full-data suggestion for starter clients. It retains featured announcements, full game-data downloads and external-drive management. Stable automatic updates offer this release to older launcher versions.

**[Download the latest Firestorm Launcher for Intel & Apple Silicon](https://github.com/kolyanok/firestorm-macos-launcher/releases/latest)**

One **Universal 2** package contains the launcher and prepared game client for **Intel (`x86_64`) and Apple Silicon (`arm64`)**. Requires macOS 14 or later.

The Universal ZIP and its SHA-256 checksum are available under **Assets** on the [release page](https://github.com/kolyanok/firestorm-macos-launcher/releases/latest).

Choose **Interface language** in the launcher to switch between **English**, **Русский**, and the system language. The interface updates immediately and remembers your choice.

### Updating the launcher

Open **About launcher → Check for updates…** for a manual check. If the update check reports **HTTP 403**, GitHub may be limiting unauthenticated API requests from your connection. Quit the launcher, download the latest ZIP from **Assets**, and replace **Firestorm Launcher.app** in Applications. The game folder and its add-ons remain in place.

Use the same manual replacement if you installed the **1.1.15 preview**. The preview and the stable release share a version number, and the updater only offers newer versions.

## Screenshot

![Firestorm macOS Launcher 1.1.13 with official news and Silvermoon realm status](docs/images/launcher.png)

## Features

- Universal 2 support for Intel and Apple Silicon, including their matching game compatibility patches.
- Launches WoW from its installation directory so it can locate the adjacent game data after a browser download.
- Native macOS interface in English and Russian, with automatic system-language selection and a saved interface-language preference. Game text and voice language have their own selector.
- Official Firestorm news and featured announcements from the original launcher's APIs, with thumbnails, dates, English/Russian text, and browser links. Announcements appear above the three latest-news cards, with previous/next controls. The News section follows the interface language, refreshes every 30 minutes while visible, and can be refreshed manually. The Play button and installation status remain visible while browsing.
- Latest Midnight fixes in English/Russian, with bold section headings and class names, readable paragraphs and lists, a scrollable full-text panel, and a link to the complete changelog. Fixes refresh every five minutes while visible.
- Clickable Wowhead references inside fixes, preserving the original localized destinations. Links are highlighted and open in the default browser.
- Automatic checks for stable GitHub releases at startup and every six hours, with a manual check and an update-and-restart action. Updates replace only the launcher application; installed games and their settings stay in place.
- Silvermoon realm status and player count from Firestorm's API, refreshed every two minutes while visible. Realm availability uses the server heartbeat; a failed request is shown as unavailable rather than zero players.
- Starter Data downloads from Firestorm with pause and resume support.
- Installation into a new folder or selection of an existing compatible client.
- Search Firestorm's Midnight add-on catalog, install complete packages, see installed status, and remove add-ons from the selected client.
- Independent APFS cloning of existing game Data on the same volume.
- Client verification, application backups, restoration, and legacy starter-index repair.
- A first-launch notice explaining that startup can take around ten minutes while more data downloads.
- Logs and cache reset controls. Account credentials are entered only in the game.

The launcher is pinned to build **12.0.7.68974**. It does not automatically upgrade to newer game builds.

News, fixes and realm status load independently of installation and game login. Unavailable feeds do not prevent playing. They do not require a Firestorm account or send account credentials. The protocols recovered from the official launcher are documented in [docs/official-news-api.md](docs/official-news-api.md). GitHub update behavior and verification are described in [docs/launcher-updates.md](docs/launcher-updates.md).

## Install and play

1. Download the full macOS launcher archive from the [**Releases** page](https://github.com/kolyanok/firestorm-macos-launcher/releases/latest) and extract it.
2. In Finder, drag **Firestorm Launcher.app** to **Applications**, then open it from there.
3. Choose a game language and click **Install**. The default location is `~/Games/Firestorm Midnight`; use **Install location…** to change it.
4. When installation finishes, click **Play** and sign in from the game window.

The full binary release includes the macOS game application. Installation downloads approximately **297 MB** of starter Data, then the game streams additional world assets from Firestorm as needed. This is a streaming installation, not a preload of all game content. Allow at least **3 GB** free for installation staging, plus space for further game downloads.

**Cold first launch:** with only starter Data installed, the first start can take around **ten minutes** before a window appears. The WoW icon may keep bouncing in the Dock during this time. Keep the game open and wait; slower connections may take longer. This is an estimate, not a timeout.

**Pause** saves downloaded parts. Use **Resume install** or **Install game** with the same destination and language to continue.

If macOS blocks the initial opening, use **System Settings → Privacy & Security → Open Anyway**. The current release is ad hoc signed and is not notarized by Apple.

The [getting-started guide](docs/getting-started.md) explains the simplified interface, optional preload suggestion and common sign-in/startup issues.

## Existing installations and repair

Use **Locate game…** on the Game screen (or in **Manage…**) to select a client folder containing `.fsbuild`, `Data`, and `_midnight_`, or the `World of Warcraft.app` inside it. The game build must match **12.0.7.68974**.

**Repair client** repairs older launcher-generated starter indices when necessary, prepares the bundled game application, and updates the Firestorm connection profile. It preserves Data archive contents. **Restore backup** restores the previously saved application and `WTF/Firestorm.wtf` settings. Close World of Warcraft before either operation.

**Create separate copy…** uses APFS clones on the same volume. It does not copy account data, saved logins, add-ons, cache, or logs from the source installation.

**Verify** checks the game application against the payload manifest and validates the installation structure. It does not scan all world-data archives. A reachable login endpoint does not guarantee that the game realm is available or that an account login will succeed.

**Copy diagnostics** copies the launcher and game build, macOS version, launcher architecture, realm and login endpoint status, and recent launcher error categories and codes. The report contains no account details, local paths, or raw logs.

**Remove client…** shows the selected path and asks for confirmation before moving it to the macOS Trash. Close all copies of WoW first. For a launcher-created APFS image, the entire sparsebundle and its ownership/lock sidecars go to the Trash after a normal image detach. The backing drive stays connected. Other installations move only the selected game folder. All files inside the selected folder or image are included, even if the game files changed or additional files were added. The launcher checks the selected directory/image identity rather than validating game contents. Empty the Trash to reclaim disk space.

If an older version shows `CASInitialize() failed to create folder ../Data: Read-only file system`, update the launcher to 1.1.8 or later and click **Play**. The corrected launcher starts the existing client executable from `_midnight_`. Launch diagnostics are written to `_midnight_/Logs/GameLaunch.log`.

macOS may request microphone access for WoW's optional in-game voice chat. Choose your preferred access setting in that system prompt.

## Full game data download

After installing the starter client, close World of Warcraft and click **Download full game data** in the Game client card. The launcher downloads Firestorm's official full Midnight data plus the A→D content update for the pinned build. It selects shared assets and the chosen text/voice language; English (UK) uses Firestorm's English (US) asset package.

Allow approximately **130 GB of downloads and 132 GB of additional free space**, depending on language. This optional operation requires **APFS**, including an APFS sparse bundle on an external drive. Existing game data is cloned into a separate staging folder, retained in the final index, and exchanged atomically only after every downloaded part passes its checksum. The macOS application, settings and add-ons are preserved. Existing and newly downloaded archives can contain duplicate assets, so final disk usage can exceed a clean full installation.

The progress bar shows bytes and transfer rate. **Pause** keeps converted archives and the current partial download. Click **Download full game data** again to resume, including after restarting the launcher; keep the original language until completion. Close the game during the operation. The launcher stays open while downloading; pause before quitting.

The official preload primarily covers shared world assets. Small macOS-specific or otherwise missing assets may still stream when the game runs. This does not guarantee a completely offline client.

**Manage… → Logs** reveals the full-download journal, and **Manage… → Copy diagnostics** includes the last recorded phase, archive, memory and free-space measurements. Both remain available while downloading. If the launcher closes, reopen it and copy diagnostics before resuming; converted parts remain available for resume.

**External exFAT SSD:** choose a new game folder with **Install location…**, then click **Install game**. The launcher creates a growing APFS sparse bundle beside that location, mounts it and installs inside it. Its virtual limit is 160 GiB; starting the image needs at least 3 GB of free space, and full preload also checks actual backing-drive capacity. The launcher remounts its image after restart and retains paused installation state. If the SSD is unplugged, reconnect it and click **Retry volume**. Existing folders and disk images are preserved.

The manifests, container format, transactional storage and verification limits are described in [docs/full-data-download.md](docs/full-data-download.md).

## Add-ons

Select your Midnight client in **Game**, close World of Warcraft, and open **Add-ons**. Search Firestorm's catalog for **Midnight 12.0.7**, select an add-on, and click **Install add-on**. The launcher downloads the ZIP from Firestorm and installs all of its folders in `_midnight_/Interface/AddOns`. If any destination folder is already in use, the launcher leaves it in place and reports the conflict.

The catalog shows **Installed** for add-ons identified by their Firestorm or CurseForge IDs in the selected client's `.toc` files. It refreshes after installation or removal. A manually installed add-on needs a recognized project ID to appear as installed.

**Remove add-on…** shows the matching folders and asks for confirmation before moving them to the macOS Trash. SavedVariables and other settings in `WTF` stay in place.

## Build from source

Build requirements:

- macOS with Command Line Tools providing Swift.
- A local payload directory containing the matching `Client.zip` and `client-manifest.json`.

The client payload is intentionally absent from Git. The JSON in `Resources/client-manifest.json` contains only file names and checksums. The existing installer expects a prepared payload; removing that requirement would require additional implementation.

If a full release archive has been extracted, the payload is under `Firestorm Launcher.app/Contents/Resources`. Point the build script to that local directory:

```sh
FIRESTORM_CLIENT_PAYLOAD_DIR="/path/to/Firestorm Launcher.app/Contents/Resources" bash build.sh
```

Alternatively, place both payload files in the local `Resources` directory. `Client.zip` remains ignored by Git. A sibling `Firestorm Launcher.app/Contents/Resources` is also recognized when no payload directory is specified.

The default output directory is `dist` inside this repository. To choose another location:

```sh
FIRESTORM_CLIENT_PAYLOAD_DIR="/path/to/payload" bash build.sh "/path/to/output"
```

Outputs are `Firestorm-Launcher/Firestorm Launcher.app` and `Firestorm-Launcher-macOS.zip`. Building compiles both launcher architectures, combines them into a Universal 2 executable, signs the launcher, packages the local payload, and includes the source files in the release archive. The payload must already include the matching client libraries for both architectures. It does not launch the game or run the development checks.

`test.sh` runs the development checks, including the installer, add-ons, update verification, and localized feeds. Run it separately from the build.

The checks default to the host architecture. Use `FIRESTORM_TEST_ARCH=x86_64 bash test.sh` to run the Intel checks on an Intel Mac or through Rosetta on Apple Silicon.

## Compatibility patch

The supplied patch changes certificate-trust checks inside the prepared game process for Firestorm compatibility. It does not change the macOS system certificate store. Use a separate game copy for this server. Patch sources and signing entitlements are in `ProvidedPatch`.

The prepared game loads the supplied `libFirestormCertBypassX86.dylib` on Intel. The Intel patch source and installation scripts are under `ProvidedPatch/x86_64`. The Apple Silicon client loads its existing ARM libraries. macOS selects the executable architecture automatically.

## Project status and licensing

Game startup and server login have been reported working on Apple Silicon. The v1.1.15 release checks passed **1,110 assertions on each architecture** using native Apple Silicon and Intel runners. Coverage includes installation of all nine modules in a Firestorm DBM archive, installed add-on detection, add-on removal with a test Trash, update verification, and restoration after a failed launcher replacement. The Intel game client reached its login screen under Rosetta. Game startup and Silvermoon login on physical Intel hardware still require manual verification. [v1.1.15 release checks](https://github.com/kolyanok/firestorm-macos-launcher/actions/runs/46425017095)

The original project source code and documentation are licensed under **WTFPL version 2**; see [LICENSE](LICENSE). Third-party portions retain their existing license terms and notices, including the CascLib MIT notice; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The WTFPL grant does not cover Blizzard's game application, game Data, trademarks, or other third-party materials, including those in binary releases.

This is an unofficial community project. It is not affiliated with or endorsed by Blizzard Entertainment or the Firestorm administration. World of Warcraft and associated names and assets belong to their respective owners.
