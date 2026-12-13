# Add-on updates

Choose your client, close World of Warcraft and open **Add-ons**. Switch to **Installed** to see recognized add-ons, then use **Check for updates**. Checks read Firestorm's Midnight catalog; they do not install anything.

- **Update add-on** installs the newer catalog package for the selected add-on.
- **Update all** processes confirmed updates one at a time. A failed add-on is reported without discarding successful updates.
- **Install catalog version…** is available when an installed version cannot be compared reliably. Confirm it only if you want Firestorm's version; your copy could be newer or locally modified. These add-ons are excluded from batch updates.
- A known newer local version is kept. Packages missing from the catalog or failed checks are not treated as up to date.

Only add-ons with an unambiguous Firestorm or CurseForge project ID in their TOC files can be matched automatically. Other manually installed folders remain untouched. Version checks use the selected client's installation, not a global add-on library.

## Files and settings

Updates replace the complete set of folders belonging to that package, including modules added or removed by its publisher. They leave unrelated add-ons and **WTF**, including **SavedVariables**, in place. Any local edits inside the replaced add-on folders are kept in the backup rather than merged into the new code.

Old module folders are retained under:

```text
_midnight_/Interface/.firestorm-addon-backups/update-<identifier>/original/
```

Backups use additional disk space and are not automatically cleared. To undo an update, close WoW, select the add-on under **Installed add-ons**, and choose **Restore add-on…**. The latest eligible saved version is shown for confirmation. Current files become another backup, and WTF stays in place. Restoration also works if the add-on was removed and only its backup remains. Use **Manage… → Storage details…** to inspect backup sizes.

For manual recovery of an older backup, close WoW and the launcher, keep a copy of the current module folders, and inspect the transaction's `journal.json` before restoring its original folders. Do not copy `journal.json` into AddOns. Ask for help through **Report a problem** if the folder set is unclear.

## Interrupted updates

The launcher unpacks and validates a new package before replacing installed folders. A persistent transaction journal records the old and new module identities. Handled failures roll back the old package; an interrupted transaction is recovered before the next add-on operation or game launch, and when the installed list is read while WoW is closed. If recovery finds changed or conflicting folders, it stops and retains the backup for inspection rather than overwriting them.

Keep an external drive connected until the operation finishes. If something fails, open **Manage… → Logs**, copy diagnostics and include the add-on name in your issue. Review raw logs before sharing local paths.
