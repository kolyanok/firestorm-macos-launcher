# Convenience tools

## Add-on checks and rollback

The launcher checks recognized installed add-ons after startup and periodically while open. A small **Add-ons · N** sidebar count shows confirmed updates without a popup. Open **Add-ons → Installed add-ons → Check for updates** for a manual check. Unknown versions and failed requests are shown separately; updates never install automatically.

To undo an update, close WoW, select the add-on and choose **Restore add-on…**. Confirm the saved version. Current module files become a new backup; settings in WTF and unrelated add-ons stay in place. The restore button also works when a package has been removed but its backup remains. See [add-on updates](addon-updates.md).

## Connection and downloads

**Game → RU proxy** is beside the login status and works before you select a game folder. It starts **off** in 1.1.22 even if you used a proxy or mirror in a preview. The launcher remembers your choice. Close WoW and pause downloads to change it, then click **Play** or resume with the same folder and game language.

| Connection | Off (default) | On |
| --- | --- | --- |
| Game login | `eu.mnight.fstorm.eu:1119` | `212.41.10.248:1119` |
| Starter files and in-game streaming | `57.129.6.7:105` | `212.41.10.248:93` |
| Full game data | Primary HTTPS server | [Russian HTTP mirror](full-data-download.md#archive-servers) with fallback to the primary server |

In a mobile hotspot test, the launcher reached `212.41.10.248:1119` and downloaded files from the Russian mirror. The green indicator confirms that the login endpoint is reachable. WoW handles sign-in and the realm connection.

**Play** and **Repair client** update recognized server entries in `.fsbuild` and preserve custom servers. **Verify** leaves the file unchanged. News, add-ons and launcher updates keep their usual services.

### Speed and remaining time

**Manage… → Game download speed…** offers unlimited speed or limits of 1, 5, 10 or 25 MB/s. The setting is remembered and can change during starter/full game-data downloads. It does not throttle the game's own streaming or small catalog/update requests.

The displayed network speed uses the most recent 2.5 seconds, excluding resumed bytes and time spent checking files. A stalled transfer falls to zero. Remaining time is approximate and covers downloading only; verification, archive conversion and installation can take more time. Those phases do not display disk-reading throughput as network speed.

## Storage

**Manage… → Storage details…** measures the selected client, its add-on backups, and a launcher-managed APFS image when present. It separately shows free space on the game volume and the image's backing drive.

Logical file size and allocated file bytes are different. Shared APFS clone blocks may be counted more than once in allocated totals, so they are not an exact measure of exclusive disk usage. Add-on backups are already included in the client, and the client is inside its image; do not add those totals. Free-space figures exclude the purgeable-space estimate. Limited or interrupted scans are labelled as partial lower bounds. Refresh or cancel the scan without changing files.

## Move the client

Close WoW and pause downloads, then choose **Manage… → Move client…** and a new destination folder. The launcher copies the complete selected client, including WTF, add-ons, backups and paused full-download files. It verifies copied bytes before selecting the destination. A drive without APFS cloning support can use a new launcher-managed APFS image; enough room is required for a complete copy.

The original stays available during copying. An interrupted transfer can resume from the saved destination. Selecting another destination keeps the old partial copy, so inspect it before deleting it manually.

For an ordinary source folder, the completion dialog offers **Keep original** or **Move original to Trash**. Cleanup rechecks both copies and refuses removal if either changed or became unavailable. Empty the Trash separately to reclaim space.

An original managed APFS image is kept, because it can contain files outside the selected game folder. The completion dialog can reveal it in Finder for inspection and later removal. Only the selected client's contents are transferred. For a new managed image, the current virtual capacity is 160 GiB; a client with larger logical contents needs a larger APFS destination or fewer backups.

## Export diagnostics

Use **Manage… → Export diagnostics…** and choose a local ZIP file. The archive contains a bounded diagnostic summary and filtered structured download/volume events. It excludes game account files, WTF settings, chat logs, arbitrary error text and raw command output. Nothing is uploaded automatically; attach the saved ZIP to a GitHub issue yourself.

Exports and storage details remain available during downloads. **Copy diagnostics** and **Logs** remain useful for a quick report or local inspection. Review raw logs before sharing them.
