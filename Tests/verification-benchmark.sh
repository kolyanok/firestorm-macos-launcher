#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
architecture="${FIRESTORM_TEST_ARCH:-$(uname -m)}"
case "$architecture" in
  arm64|x86_64) ;;
  *) echo "Unsupported benchmark architecture: $architecture" >&2; exit 1 ;;
esac
build="$(mktemp -d "${TMPDIR:-/tmp}/firestorm-verification-benchmark-build.XXXXXX")"
trap 'rm -rf "$build"' EXIT
cache="${TMPDIR:-/tmp}/firestorm-full-stress-cache"
mkdir -p "$cache"
xcrun swiftc -O -parse-as-library -swift-version 5 -target "$architecture-apple-macos14.0" \
  -module-cache-path "$cache" \
  "$project/Sources/Localization.swift" "$project/Sources/InterfaceTranslations.swift" "$project/Sources/CoreTranslations.swift" \
  "$project/Sources/LauncherCore.swift" "$project/Sources/CASCStorage.swift" \
  "$project/Sources/CleanInstaller.swift" "$project/Sources/GameDataRevision.swift" "$project/Sources/GameDataUpdate.swift" "$project/Sources/GameProcessDetector.swift" "$project/Sources/HTTPDownload.swift" "$project/Sources/DownloadPreferences.swift" "$project/Sources/FirestormRouting.swift" \
  "$project/Sources/CPatchArchive.swift" "$project/Sources/VolumeCapacity.swift" "$project/Sources/FullDownloadTrace.swift" \
  "$project/Sources/FullArchiveVerifier.swift" "$project/Sources/FullClientDownloader.swift" \
  "$project/Tests/FullVerificationBenchmark.swift" -o "$build/FullVerificationBenchmark"
/usr/bin/arch "-$architecture" "$build/FullVerificationBenchmark"
