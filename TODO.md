# Firestorm macOS Launcher TODO

## Known issues in 1.1.21

- [ ] **Open the game’s log folder from Manage → Logs.**

  After a full download, launch WoW and choose **Manage → Logs**. If a saved `full-download.log` exists, Finder selects it even when the player needs logs from the current game session. This can leave the player looking at files from installation day.

  **Expected behavior** — With the game volume mounted, open the selected client’s `_midnight_/Logs` folder. Keep download and volume logs accessible separately.

  **Workaround** — Choose **Manage → Show folder**, then open `_midnight_/Logs`. [Player report](https://github.com/kolyanok/firestorm-macos-launcher/issues/9#issuecomment-7890639764)

- [ ] **Show manual launcher update results from every tab.**

  Open **Add-ons**, **News** or **Help**, then choose **About launcher → Check for updates…**. The launcher stays on the current tab while the progress and result appear only on **Game**. The check looks like it did nothing.

  **Expected behavior** — Show progress and the result on the active tab or automatically switch to **Game** and reveal the update panel. Test all three outcomes (update available, already up to date, check failed). Background checks should leave the selected tab alone.

  **Workaround** — Switch to **Game** to see the result.
