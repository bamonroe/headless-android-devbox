#!/usr/bin/env bash
# Copy the BAM Store's APK binaries into the F-Droid repo's repo/ directory.
#
# The store keeps its binaries at directories.bam-store-apks as
# <package>-<versionCode>.apk; fdroidserver wants them under
# <fdroid-repo>/repo/ and derives everything else by scanning them. This is a
# one-way MIRROR (store -> fdroid) and is safe to re-run: unchanged files are
# skipped, files the store no longer has are removed here too, and nothing in the
# store is modified.
#
# The removal half matters because the store keeps only the newest few builds of
# each package (storelib.KEEP_VERSIONS): a copy-only sync would leave every
# superseded APK here forever, so F-Droid would go on offering versions the store
# has dropped and the disk saving would be undone.
#
# androidTest APKs (<package>.test-*.apk) are never published — they are test
# harnesses, not apps. They are neither copied nor removed; this script only
# manages the APKs it would publish.
#
# Usage: scripts/fdroid-sync-apks.sh
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=../config.sh
source "$ROOT/config.sh"

REPO_DIR="${FDROID_REPO:-$(cfg_get directories fdroid-repo || true)}"
APK_DIR="${BAM_STORE_APKS:-$(cfg_get directories bam-store-apks || true)}"

if [ -z "$REPO_DIR" ] || [ -z "$APK_DIR" ]; then
  echo "!! directories.fdroid-repo and directories.bam-store-apks must be set in config.yaml" >&2
  exit 1
fi
if [ ! -d "$APK_DIR" ]; then
  echo "!! no such APK directory: $APK_DIR" >&2
  exit 1
fi

DEST="$REPO_DIR/repo"
mkdir -p "$DEST"

copied=0 skipped=0 tests=0
shopt -s nullglob
for apk in "$APK_DIR"/*.apk; do
  base="$(basename "$apk")"
  case "$base" in
    *.test-*.apk) tests=$((tests + 1)); continue ;;
  esac
  if [ -f "$DEST/$base" ] && cmp -s "$apk" "$DEST/$base"; then
    skipped=$((skipped + 1))
    continue
  fi
  cp -p "$apk" "$DEST/$base"
  copied=$((copied + 1))
done

# Drop APKs the store no longer carries. Guarded on having actually seen APKs in
# the store: an empty or wrong source directory is a misconfiguration, and must
# never be read as an instruction to empty the F-Droid repo.
removed=0
if [ $((copied + skipped)) -gt 0 ]; then
  for apk in "$DEST"/*.apk; do
    base="$(basename "$apk")"
    case "$base" in
      *.test-*.apk) continue ;;
    esac
    [ -f "$APK_DIR/$base" ] && continue
    rm -f "$apk"
    removed=$((removed + 1))
  done
fi

echo "synced $DEST: $copied copied, $skipped unchanged, $removed removed, $tests androidTest APKs skipped"
echo "next: scripts/fdroid.sh update -c"
