# Getting started with the macOS launcher

The **Game** screen keeps installation, client selection, game language and Play together. **Add-ons**, **News** and **Help** have their own sections. Use **Manage…** for verification, repair, copies/backups, logs, diagnostics and removal.

## Install or select

For a new installation, choose the game language and optionally change **Install location…**, then click **Install**. The starter download is about 297 MB and includes revision E. For an existing installation, choose **Locate game…** and select its root containing `Data` and `_midnight_`.

If **Game** offers a [Firestorm data update](launcher-updates.md#firestorm-game-data), install it now or choose **Later**. Finish any paused full download on revision D first.

If you have trouble connecting, close WoW and pause any transfer. The **RU proxy** switch is beside the login status on **Game**, even before installation. Enable it and resume with the same folder and language, or launch WoW again. Turn it off to return to [Firestorm’s regular servers](convenience-tools.md#connection-and-downloads).

The full-data panel appears once a client is available. Resuming a paused download in a managed image can reconnect the image first.

## Download data before playing

After startup verification or starter installation, the launcher can offer an optional full download. It preloads about 130 GB for the selected game language and needs about 132 GB of additional free space for a fresh download. This reduces background streaming and related stalls; small assets or later server updates may still download.

- **Download data** starts only after the explicit choice and after the dialog closes.
- **Later** defers the suggestion for this launcher session. Before Play, the equivalent action is **Play with streaming**.
- **Don't ask again for this installation** saves that preference for the selected installation, build and game language. The download remains available manually.
- Pressing Return chooses Later/Play, rather than starting a large download accidentally.

Completed full-data metadata for the exact build and language suppresses the suggestion and the old starter-launch hint. An old starter-index marker alone must not override a matching full-data marker. Only small metadata is read off the UI thread; archives are never rescanned by the guidance observer.

Suggestions wait while the game runs, a download/update/mount is active, another dialog is open, the client is unavailable, or installation is incomplete. Client and language are checked again when the user responds. Selecting a new installation or language invalidates stale metadata callbacks.

## Sign in

Enter the password manually in World of Warcraft. Pasted passwords can be read incorrectly by the client and may cause a disconnect. The launcher does not ask for or store game credentials. The Help section links to Firestorm's account registration and password-reset pages.

The first starter launch may leave the WoW icon bouncing in the Dock for several minutes while more data is prepared. Wait for the game window instead of repeatedly launching copies.

The launcher checks live WoW executable processes, including copies that have no window yet. Paths mentioned in another program's arguments and exited processes do not block launch. If a real WoW process remains after its window closes, check Activity Monitor. The close-WoW warning clears when the process exits.

## External drive and troubleshooting

Keep the drive connected during downloads and gameplay. Before disconnecting it, close WoW, pause downloads and eject the drive in Finder. Reconnect it and use **Retry volume** or resume the saved download.

Use **Manage… → Verify** or **Repair client** when appropriate. **Manage… → Logs** and **Help → Logs** open the selected game's `_midnight_/Logs` folder. Run the game once if the folder is missing. Use **Manage… → Download log** during installation or a full download. Choose **Manage… → APFS volume log** for drive issues. **Copy diagnostics** remains available during downloads. **Report a problem ↗** opens a new issue in the launcher’s GitHub repository; attach copied diagnostics and describe what happened. No issue is submitted automatically.

The guidance tests use temporary metadata fixtures; UI checks use an isolated preview with synthetic client states. They do not download 130 GB, launch WoW or modify an actual game installation.
