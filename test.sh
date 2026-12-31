#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")" && pwd)"
build="$project/.test-build"
architecture="${FIRESTORM_TEST_ARCH:-$(uname -m)}"
case "$architecture" in
  arm64|x86_64) ;;
  *) echo "Unsupported test architecture: $architecture" >&2; exit 1 ;;
esac
mkdir -p "$build" "${TMPDIR:-/tmp}/firestorm-launcher-test-cache"
xcrun swiftc -parse-as-library -swift-version 5 -target "$architecture-apple-macos14.0" \
  -module-cache-path "${TMPDIR:-/tmp}/firestorm-launcher-test-cache" \
  "$project/Sources/Localization.swift" "$project/Sources/InterfaceTranslations.swift" "$project/Sources/CoreTranslations.swift" \
  "$project/Sources/CleanInstaller.swift" "$project/Sources/GameDataRevision.swift" "$project/Sources/GameDataUpdate.swift" "$project/Sources/HTTPDownload.swift" "$project/Sources/DownloadPreferences.swift" "$project/Sources/FirestormRouting.swift" \
  "$project/Sources/APFSGameVolume.swift" "$project/Sources/APFSVolumeDiagnostics.swift" "$project/Sources/VolumeCapacity.swift" "$project/Sources/FullDownloadTrace.swift" "$project/Sources/FullArchiveVerifier.swift" "$project/Sources/CPatchArchive.swift" "$project/Sources/FullClientDownloader.swift" \
  "$project/Sources/LauncherGuidance.swift" "$project/Sources/LauncherCore.swift" "$project/Sources/CASCStorage.swift" "$project/Sources/FirestormAPI.swift" \
  "$project/Sources/GameProcessDetector.swift" \
  "$project/Sources/FirestormNews.swift" "$project/Sources/FirestormPromos.swift" "$project/Sources/FirestormRealm.swift" "$project/Sources/FirestormFixes.swift" \
  "$project/Sources/FirestormAddons.swift" "$project/Sources/FirestormAddonInstaller.swift" \
  "$project/Sources/FirestormInstalledAddons.swift" "$project/Sources/FirestormAddonUpdates.swift" "$project/Sources/FirestormAddonRemoval.swift" \
  "$project/Sources/LauncherUpdates.swift" "$project/Sources/LauncherUpdatesView.swift" "$project/Sources/LauncherUpdateInstaller.swift" "$project/Sources/LauncherDiagnostics.swift" \
  "$project/Sources/FirestormAddonBackups.swift" "$project/Sources/AddonUpdateMonitor.swift" \
  "$project/Sources/LauncherStorage.swift" "$project/Sources/LauncherClientTransfer.swift" "$project/Sources/LauncherDiagnosticExport.swift" \
  "$project/Tests/CASCFullTests.swift" "$project/Tests/CPatchTests.swift" "$project/Tests/FullDownloadTests.swift" "$project/Tests/FullArchiveVerifierTests.swift" "$project/Tests/FullDownloadTraceTests.swift" "$project/Tests/VolumeCapacityTests.swift" "$project/Tests/APFSGameVolumeTests.swift" "$project/Tests/APFSVolumeDiagnosticsTests.swift" \
  "$project/Tests/HTTPDownloadTests.swift" "$project/Tests/LauncherGuidanceTests.swift" "$project/Tests/CoreTests.swift" "$project/Tests/NewsTests.swift" "$project/Tests/FirestormPromosTests.swift" "$project/Tests/RealmFixesTests.swift" \
  "$project/Tests/GameProcessDetectorTests.swift" \
  "$project/Tests/WowheadLinksTests.swift" "$project/Tests/LauncherUpdateTests.swift" "$project/Tests/LauncherUpdatePanelTests.swift" \
  "$project/Tests/FirestormAddonCatalogTests.swift" "$project/Tests/FirestormAddonInstallerTests.swift" \
  "$project/Tests/FirestormInstalledAddonsTests.swift" "$project/Tests/FirestormAddonUpdatesTests.swift" \
  "$project/Tests/FirestormAddonUpdateInstallerTests.swift" "$project/Tests/FirestormAddonRemovalTests.swift" \
  "$project/Tests/FirestormAddonBackupsTests.swift" "$project/Tests/AddonUpdateMonitorTests.swift" \
  "$project/Tests/DownloadPreferencesTests.swift" "$project/Tests/LauncherStorageTests.swift" \
  "$project/Tests/LauncherClientTransferTests.swift" "$project/Tests/LauncherDiagnosticExportTests.swift" \
  -o "$build/CoreTests-$architecture"
/usr/bin/arch "-$architecture" "$build/CoreTests-$architecture"
