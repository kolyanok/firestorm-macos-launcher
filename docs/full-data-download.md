# Full data preload

WoW **12.0.7.68974** supports Firestorm data revisions D and E. The launcher verifies the SHA-256 of each bundled manifest and checks that the revisions form a continuous chain.

| Data | Pinned manifest | Build configuration |
| --- | --- | --- |
| Base A | [Full](https://midnight-1207.launcher-cdn.firestorm-servers.com/68974/full/midnight-68974.json) | `69a0188874d19c016527bb127d596040` |
| A → D | [Delta](https://midnight-1207.launcher-cdn.firestorm-servers.com/68974/casc-a-to-d/midnight-68974a-68974d.json) | `c11d132e14cdbb1ae632620aa3e61aef` |
| D → E | [Delta](https://midnight-1207.launcher-cdn.firestorm-servers.com/68974/casc-d-to-e/midnight-68974d-68974e.json) | `ac493f49389d81dd0baef76d24d01098` |

A paused D download keeps its original part order and checkpoints. Finish it before applying the [D → E update](launcher-updates.md#firestorm-game-data). Full downloads on E append the D → E common archive. Its language archives are empty.

For the base and A → D manifests, select `common` plus `text` and `speech` matching the game language. `enGB` uses `enUS` packages because the official manifest has no enGB assets. Each part provides a filename, byte size, MD5, BLTE object count and BLTE content byte total. Names cannot contain traversal or separators. Both servers use validated byte ranges. Resumable `.part` files are bounded by the manifest's exact size. A complete part is verified with MD5 before parsing or storage writes.

## Archive servers

With [Game → RU proxy](convenience-tools.md#connection-and-downloads) off, the launcher uses the primary HTTPS server above. With it on, pinned `.cpatch` files use Firestorm's `http://midnight-1207.launcher-cdn-proxy.firestorm-servers.com` mirror, with the same build and paths. HTTP is unencrypted. The mirror gets no stored credentials or cookies, and redirects are rejected. The launcher always takes file sizes and checksums from the bundled manifests.

A mirror timeout, interrupted transfer or invalid range switches the current run to the primary server at the saved offset. A failed checksum discards that part and retries it from byte zero. Each part has a total budget of three attempts. Pausing and local file errors stop the transfer without switching servers.

## Container layout

The format was checked against the official FirestormPatcher 2.0.37 reader and writer. All integers are little endian.

| Header offset | Value |
| --- | --- |
| 0 | `CASCPTCH` (8 bytes) |
| 8 | Version 1 (u32) |
| 12 | Header size 64 (u32) |
| 16 | TOC offset (u64) |
| 24 | TOC byte length (u64) |
| 32 | Total TOC entry count (u64) |
| 40 | MD5 of TOC (16 bytes) |
| 56 | Reserved (8 bytes) |

TOC: a u32 metadata count; repeated length-prefixed UTF-8 key/value strings; a u64 entry count; then records `(kind:u8, ekey:16 bytes, offset:u64, length:u64, name:length-prefixed UTF-8)`. Records own non-overlapping payload slices before the TOC.

Kind 1 is encoded BLTE game data. Kinds 2/3/4 are config/CDN indices/extra files and are ignored: Windows binaries and configuration must not replace the native macOS installation. Manifest `files`/`content` totals refer only to kind 1, while the header counts every kind. Bounds, TOC digest, record counts and data totals are checked.

## Storage transaction

An installation lock is shared with other client mutations. The game must be closed. The downloader prepares `.firestorm-full-download` under the selected installation and clones existing Data using APFS independent clones. Existing native indices are snapshotted, including guarded KMT updates, preserving already streamed macOS assets.

Each converted part writes a separate CASC archive with native 30-byte span headers. A receipt containing SHA-256 of the archive, a digest of its mapping records and object bounds is published last. Incomplete or corrupted archives are rebuilt; completed receipts permit resuming after a pause or restart. Containers are deleted after conversion, keeping at most one downloaded container on disk. A preflight requires the full plan plus one part and headroom; snapshots preserve old archives, and duplicates are not compacted.

Finalization merges existing mappings and the new archive receipts; later delta mappings take precedence. New native mapping tables are built entirely in staging. `renameatx_np(RENAME_SWAP)` exchanges the complete Data folders atomically. A failed exchange leaves the old Data active. Cleanup happens after commitment and cannot turn success into a failed download. Game application, WTF, Interface and `.fsbuild` are outside this transaction.

## Verification and limits

Tests cover real pinned manifest selection and chain checks, malformed containers, corrupt payload hashes, pause/cancellation checks, local CASC archive creation, native mapping preservation, receipts and atomic directory exchange. Container layout is derived from the official executable; test containers are synthetic. Full live CDN download and subsequent gameplay must also be tested before treating the feature as production validated.

The official full manifest is filtered for Windows/x86_64. It supplies the shared world data but is not proof that every macOS-specific payload is available locally. Missing platform assets may still stream. The feature does not claim an offline installation.


## Investigating an interrupted download

Use **Manage… → Download log** to locate the full download journal in the launcher’s local logs. If the local copy is missing, the launcher looks for `_midnight_/Logs/full-download.log` in the selected installation. This newline-delimited JSON journal is separate from the HTTP transfer log in `.firestorm-full-download/downloads/download.log`, and survives staging cleanup. The active journal rotates at 8 MiB to `full-download.log.previous`. Event details are capped. `full-download-state.json` is an atomic last-state snapshot, updated on phase changes, periodic progress and completion.

The journal identifies the session, launcher version, architecture, PID, OS, game build and locale. Each phase records its archive and part number; checksum events include expected/actual MD5. CASC conversion reports object and byte progress, and finalization reports its current archive/index step. A five-second heartbeat records resident memory, its observed peak, physical footprint, free volume space and elapsed time even while a long verification is still running. Phase boundaries and terminal outcomes flush the journal to disk. An uncompleted prior session is linked to the next session; it is evidence of an interrupted operation, not proof of an out-of-memory termination.

**Copy diagnostics** includes a compact last-download summary after relaunch and remains available during downloads. This summary excludes raw filesystem paths and error descriptions. Local journals may include paths in operating-system errors; inspect these files before sharing them. A clean pause, handled failure and completed download have distinct recorded outcomes. A process killed by macOS cannot write its own final error; its last heartbeat/phase and PID allow correlation with system reports.

Repeated Foundation file reads in one long background task previously retained autoreleased buffers. Reads, hashing, parser entries, CASC object conversion and archive finalization now drain bounded autorelease pools. Verification retains MD5/SHA-256 checks and committed resume receipts. A bounded regression probe of 100 repeated 4 MiB checks stabilized around 15 MB RSS after the fix; the previous implementation reached approximately 424 MB. This identifies a real memory-growth bug but does not establish the termination reason on another computer.


### Optional large archive smoke test

Run `bash Tests/stress-test.sh` on macOS to exercise a synthetic part with the reported common.100 scale: 6252 unique BLTE objects and 1,046,199,199 content bytes. It requires at least 3.5 GB of temporary free space, writes approximately 2.1 GB temporarily and removes its fixtures on exit. A 256 MiB RSS watchdog stops an unexpected runaway before it grows without bound. The test verifies the full container MD5, parser totals, interrupted CASC write cleanup, committed SHA-256 receipts, cancellation without losing a committed archive, resume verification and all 16 final mapping tables. It does not contact Firestorm or modify installed game data.


## External SSDs and disk-space checks

Free-space checks sample the selected installation volume using the ordinary available-capacity value, the important-usage estimate and `statfs` user-available blocks. Zero from the important-usage API no longer masks a positive ordinary or filesystem value. Negative/unavailable measurements remain unknown; known full volumes still fail the preflight. This same helper supplies the starter installer, full-download preflight and diagnostic heartbeat. On the reported exFAT SSD the important-usage API returned zero while the ordinary value and `statfs` both reported approximately 178 GB free.

Full data staging requires APFS file cloning. The launcher now reports an unsupported volume before beginning full staging. An external exFAT SSD can hold a writable APFS sparse bundle; mount it and choose a game folder inside the mounted APFS volume. The outer SSD does not need reformatting. The sparse bundle grows with stored data: both its virtual capacity and the actual free space on its backing SSD must accommodate the download.

### Automatic image setup

Choose a new installation destination on the external drive and click **Install game**. On a volume without file cloning, the launcher creates `<destination name>.sparsebundle` beside the requested folder, mounts its APFS volume and installs into the returned mount point. The image has a 160 GiB virtual limit and grows with stored data. The original drive is not formatted. A pre-existing foreign image or game folder is never replaced.

An ownership sidecar reserves a unique identity before image creation. A matching marker and volume UUID bind later mounts to this image. The launcher saves its managed-image record and pending installation state before downloading starter data. On restart it remounts that image before inspecting the selected client; a missing SSD preserves the record and presents **Retry volume**, rather than selecting a different client. Creation and attachment run off the main thread; Pause is disabled during filesystem preparation and becomes available for game-data downloads. Cancelling or failing leaves owned images and completed downloads available for recovery. Images are never deleted automatically. A failed mount can trigger the guarded, one-cycle reconnection described below; ordinary mounted images stay connected.

An unfinished reservation can retry creation if no image was ever created. A missing previously completed image is reported as missing and is never silently replaced with a blank one. Symlink paths, mismatched ownership, changed UUIDs, relative/root mount paths and ambiguous multi-volume outputs are rejected.

Starter setup checks backing-drive free space. Full preload checks both virtual and backing capacities, and its diagnostic heartbeat records both. Keep the sparse bundle and its ownership sidecar at their saved location. Moving an existing exFAT client into an image is not automatic; choose a new installation destination to keep the original client in place.

The injected-runner tests cover command arguments, APFS no-op, image ownership, mount parsing, cancellation, pending-creation recovery and disconnected drives. A live 512 MiB image creation attempt in the development sandbox returned `hdiutil: create failed - Device not configured`, so system-level image creation/attachment and external-SSD gameplay require a live app test outside that sandbox.

### Manual fallback

For the reported SSD with about 166 GiB free, a 160 GiB image can also be created and mounted manually with macOS's built-in utility:

```sh
hdiutil create -size 160g -fs APFS -type SPARSEBUNDLE -volname FirestormGames -attach "/Volumes/Untitled/mid/FirestormGames.sparsebundle"
```

This creates a new image file without overwriting an existing image or formatting the SSD. Select `/Volumes/FirestormGames/Firestorm Midnight` as the installation folder. Mount the image again before later launches. If another volume already uses the name, use the actual mount point printed by `hdiutil`.


## An attached image without a mounted volume

An image listed by `hdiutil info -plist` can remain attached while its APFS filesystem has no mount point. The launcher now distinguishes that state from a missing attachment. It selects exactly one APFS volume device from the exact owned image, requests `hdiutil mountvol`, re-reads the observed mount state and validates the saved UUID and ownership marker. If the volume still fails to mount, it can perform one normal detach/reattach cycle for an already-created launcher-owned image with a saved UUID. Recovery requires an explicitly writable attachment, no mounted entities, no shadow overlay, a valid image/ownership identity, exact whole-image and APFS-leaf device bindings, and no running WoW process. The same nonblocking per-image lock serializes all launcher mount operations; status, cached mount UUID/marker and running-game state are checked again before detachment. Detach never uses force. A failure to detach stops the cycle; cancellation preserves the original image, and a failed reattachment never falls back to recreation or repair. Automatic attachment explicitly disables automatic filesystem checks. A read-only diagnostic mount is rejected before game operations or metadata writes.

Image command starts/ends, exit codes, clipped stdout/stderr and operation failures persist in `~/Library/Logs/Firestorm Launcher/volume-operations.log` (1 MiB active plus one bounded previous file). **Manage… → APFS volume log** can reveal this file while the game volume is unavailable. Copy diagnostics includes fixed stage names and numeric status codes; raw paths and command output remain in the local log.

During the reported failure, the exact image was attached but unmounted. Normal read-only mounting and a filesystem verification initially failed; verification reported that it could not read the container superblock. Bounded backing-band reads found valid GPT and container/checkpoint checksums, whereas the attached physical-store device returned an I/O error. After a normal detach of the confirmed unmounted image and a fresh read-only attachment with automatic checks disabled, it mounted successfully. Its client passed the launcher's check, 77 completed-part receipts were visible, and the last completed archive passed its saved SHA-256. A later normal read/write attachment also succeeded. No filesystem repair or image recreation was performed. This supports an image I/O/attachment failure; it does not establish a particular macOS/FSKit defect or validate every stored archive.

Starter and full-download operations now hold a scoped idle-system-sleep assertion, released on completion, pause or failure. This avoids idle system sleep during active transfers; the original I/O failure's trigger is still unknown.


Automatic reconnect regression tests cover the exact whole-image device and source path, writable/readonly/shadow/ownership guards, mounted-state and game-activity races, cancellation, failed detach/reattach, one-cycle limits and the operation lock. Tests use injected commands; the observed live recovery was performed manually with the same normal detach/attach primitives, without filesystem repair or image recreation.

## Resume verification performance

Saved archive checksum checks run in a bounded read-only worker pool: two workers on external or unclassified volumes, up to four on internal volumes, limited by available CPUs and archive count. The workers join before any download, archive replacement or index publication begins. Pause stops queued checks and waits for active reads to exit safely. Each worker uses bounded read buffers and scoped autorelease pools.

The verification phase shows checked bytes, completed archive count, worker count and aggregate throughput. Its byte total is the existing local CASC archives, rather than the entire network-download plan. Diagnostics record the parallel phase and aggregate progress. Device/read errors stop the operation and preserve stored archives; fully read archives with invalid receipts or checksums can be rebuilt.

A verified archive produces a small in-memory token binding its directory, archive number and both archive/receipt identities (device, inode, size, modification and change timestamps with nanosecond precision). Finalization reparses the compact receipt but skips a second payload hash only if both identities still match before and after that parsing. Any change falls back to a full checksum pass. Tokens contain no retained object-entry arrays and are never saved across launches: restarting still verifies every saved archive. Newly written archives are checked before their downloaded container is removed, and their same-session tokens can also be reused at finalization.

Parallel hashing cannot exceed the backing SSD's sustained throughput; an image over an external filesystem may remain limited by storage I/O. The optional `Tests/verification-benchmark.sh` uses synthetic temporary archives to compare one, two and four workers and token reuse. Cached local results do not establish external-drive performance.

## Disconnecting an external drive during a transfer

A transfer or verification failure now probes the actual managed mount and UUID in the background. If the game volume is lost, the UI shows **Game volume unavailable** and keeps the image mapping and paused download root. **Resume full data download** can reconnect the saved image even without a selected mounted client. When any WoW copy is running, its tooltip explains why preload is blocked; the restriction refreshes after that copy exits.

Download diagnostics are now stored primarily under `~/Library/Logs/Firestorm Launcher/FullDownloads/<installation identity>/`, with an 8 MiB active log, one bounded previous log and an atomic state file. They are initialized before client inspection, so an early file-opening failure is recorded even when the game volume is inaccessible. Existing game log folders may receive a best-effort mirror while their original device/inode remains available. Logging and the Logs action never create directories under a stale game mount point.

Copy diagnostics checks the current volume state and includes the launcher build number, last download stage and a bounded chain of numeric system error codes, such as Cocoa 256 with an underlying POSIX error. Raw paths and error descriptions remain in the private local journal. An I/O failure identifies the archive being verified. Reconnecting preserves committed archives and partial transfers, which are validated again on resume. An interrupted write may need rebuilding; the launcher does not claim that unplugging a drive leaves every file intact.

Regression tests simulate the game folder disappearing while a trace is active and verify that the final error remains locally readable, stale mount directories are not recreated, and summaries exclude private paths. Physical hot unplugging and gameplay after preload require live validation separate from these automated tests.

## Removing an installation

For a launcher-managed image, **Remove client…** confirms the sparsebundle path and moves the complete image plus its owned metadata and lock sidecars to the backing volume's Trash. It validates the ownership record and image identity, locks both image and installation, detaches only that exact image without force, and confirms the image is no longer attached before moving files. Mounted images also require the saved APFS UUID and ownership marker. An unattached owned image can be removed without mounting it. Foreign images, replaced paths, shadow overlays and unexpected layouts are refused. A busy detach preserves the files; partial Trash moves attempt an exclusive rollback and retain the saved mapping on failure.

Ordinary client removal moves the selected dedicated game folder to the Trash. Game data, settings, application files and added files may change without blocking removal; the confirmed root's device/inode and safe path scope must remain the same. Volume roots, system folders, standard home containers and replaced/symlink roots remain protected. Additional files inside the confirmed folder or image are included. Trash must be emptied separately to reclaim space. Regression tests use temporary fixtures and injected Trash moves, never a real installed client.
