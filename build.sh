#!/usr/bin/env bash
# Build an Android app in a DISPOSABLE container from the baked android-builder image.
#
# This is the "compile" front door that lives in /services/android alongside the emulator.
# Any app project on this box builds the same way, without installing a JDK/SDK/Gradle
# toolchain on the host: point this at the project dir and it spins a throwaway
# container, runs Gradle inside it, and drops the APK back in the project's build/ tree.
#
# Usage:
#   ./build.sh <project-dir> [gradle-task ...]
#   ./build.sh /path/to/project                    # default: :app:assembleDebug
#   ./build.sh /path/to/project :app:assembleRelease
#   ./build.sh --stop /path/to/project             # drop this project's builder container
#
# Successful APK-producing builds are published into the in-repo BAM Store at
# `store/` (override with `directories.bam-store` in config.yaml). Set
# BAM_STORE_PUBLISH=0 to build only, BAM_STORE_CHANGELOG="..." for the changelog.
# The full list of build/publish env knobs lives in README.md
# ("Environment knobs (build + publish)") — that table is authoritative.
#
# The mount contract (see Dockerfile.builder):
#   <project-parent>         -> /workspace     (source in, APK out)
#   <project-dir>/.gradle-cache -> /gradle-cache (this project's OWN persistent cache)
#   /services/android/gradle     -> /gradle-init:ro (init scripts applied to every build)
# The SDK is baked into the image, private per container — nothing shared, no collisions.
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${BUILDER_IMAGE:-android-builder:local}"
BAM_STORE_PUBLISH="${BAM_STORE_PUBLISH:-1}"
BAM_STORE_CHANGELOG="${BAM_STORE_CHANGELOG:-Built by /services/android/build.sh}"
FDROID_PUBLISH="${FDROID_PUBLISH:-1}"

STOP_ONLY=0
if [ "${1:-}" = "--stop" ]; then
  STOP_ONLY=1
  shift
fi

PROJECT="${1:-}"
if [ -z "$PROJECT" ]; then
  echo "usage: $0 [--stop] <project-dir> [gradle-task ...]" >&2
  exit 2
fi
shift || true
PROJECT="$(cd "$PROJECT" && pwd)"   # normalize to absolute
PROJECT_PARENT="$(cd "$PROJECT/.." && pwd)"
PROJECT_NAME="$(basename "$PROJECT")"
WORKDIR="/workspace/$PROJECT_NAME"

if [ ! -x "$PROJECT/gradlew" ] && [ "$STOP_ONLY" = "0" ]; then
  echo "!! no ./gradlew in $PROJECT — is that the Android project root?" >&2
  exit 1
fi

# Default task if none given.
if [ "$#" -eq 0 ]; then
  set -- :app:assembleDebug
fi

# Monotonic versionCode for every app, computed here rather than in each project's
# build file. F-Droid/Android only offer an update when the versionCode goes UP, so a
# hardcoded `versionCode = 1` means rebuilds silently overwrite the same release slot
# and no client ever sees them. gradle/version-code.init.gradle stamps this onto every
# Android application variant. Counting commits needs a real repo, so it happens on the
# host (which always has git and owns the checkout) and rides in as an env var.
#   BAM_VERSION_CODE=<n>  pin it explicitly     BAM_VERSION_CODE=0  leave the project's own value
if [ -z "${BAM_VERSION_CODE:-}" ]; then
  GIT_ROOT="$(git -C "$PROJECT" rev-parse --show-toplevel 2>/dev/null || true)"
  if [ -n "$GIT_ROOT" ]; then
    BAM_VERSION_CODE="$(git -C "$GIT_ROOT" rev-list --count HEAD 2>/dev/null || true)"
  fi
fi
export BAM_VERSION_CODE="${BAM_VERSION_CODE:-}"
if [ -n "$BAM_VERSION_CODE" ] && [ "$BAM_VERSION_CODE" != "0" ]; then
  echo ">> versionCode=$BAM_VERSION_CODE (git commit count)"
else
  echo ">> versionCode: using each project's own value (not a git repo, or BAM_VERSION_CODE=0)"
fi

# Per-project Gradle cache lives alongside the project (git-ignore it there).
CACHE="$PROJECT/.gradle-cache"
mkdir -p "$CACHE"
STAMP="$(mktemp)"
trap 'rm -f "$STAMP"' EXIT
touch "$STAMP"

# --- builder container ------------------------------------------------------
#
# Starting a container on this box costs 10-20s of dockerd time. That is measured,
# not assumed: `docker run --rm alpine true` on a warm 8MB image takes 11-28s while
# `docker exec` into a live container takes 80ms, and five parallel runs took 47s
# against 11s for one, so container creation is very nearly serialized. A build that
# compiles in 40s was spending a third of its wall clock before Gradle started, and
# --no-daemon then threw away the warm JVM as well.
#
# So by default keep ONE container alive per project and exec into it. The mounts are
# fixed at creation time, which is why the container is per project rather than global.
#
#   BUILDER_PERSIST=0                 disposable container per build (the old behaviour)
#   BUILDER_FRESH=1                   recreate this project's builder before building
#   ./build.sh --stop <project-dir>   drop it again (todo-loop's teardown_command)
BUILDER_PERSIST="${BUILDER_PERSIST:-1}"
BUILDER_FRESH="${BUILDER_FRESH:-0}"

builder_name() {
  # The mounts are baked in at creation, so the name has to pin the exact project path:
  # two projects with the same basename must not share a container.
  printf 'android-builder-%s-%s' "$PROJECT_NAME" "$(printf '%s' "$PROJECT" | cksum | cut -d' ' -f1)"
}

# A container left over from an earlier layout would build the wrong tree, silently.
builder_matches() {
  local name="$1" mounts
  [ "$(docker inspect -f '{{.Config.Image}}' "$name" 2>/dev/null || true)" = "$IMAGE" ] || return 1
  mounts="$(docker inspect -f '{{range .Mounts}}{{.Source}}:{{.Destination}} {{end}}' "$name" 2>/dev/null || true)"
  case "$mounts" in *"$PROJECT_PARENT:/workspace"*) ;; *) return 1 ;; esac
  case "$mounts" in *"$CACHE:/gradle-cache"*) ;; *) return 1 ;; esac
  return 0
}

builder_up() {
  local name="$1"
  if [ "$BUILDER_FRESH" != "1" ] \
     && [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || true)" = "true" ] \
     && builder_matches "$name"; then
    echo ">> builder: reusing $name"
    return 0
  fi
  docker rm -f "$name" >/dev/null 2>&1 || true
  echo ">> builder: starting $name (one-time container cost)"
  # Keep the image's own entrypoint: it installs the CA certs the JDK trusts.
  docker run -d --name "$name" \
    --user "$(id -u):$(id -g)" \
    -e HOME=/gradle-cache \
    -v "$PROJECT_PARENT":/workspace \
    -v "$CACHE":/gradle-cache \
    -v "$SCRIPT_DIR/gradle":/gradle-init:ro \
    -w "$WORKDIR" \
    "$IMAGE" \
    sleep infinity >/dev/null
}

builder_stop() {
  local name; name="$(builder_name)"
  if docker rm -f "$name" >/dev/null 2>&1; then
    echo ">> builder: removed $name"
  else
    echo ">> builder: nothing to remove ($name)"
  fi
}

run_gradle() {
  if [ "$BUILDER_PERSIST" = "0" ]; then
    docker run --rm \
      --user "$(id -u):$(id -g)" \
      -e HOME=/gradle-cache \
      -e BAM_VERSION_CODE \
      -v "$PROJECT_PARENT":/workspace \
      -v "$CACHE":/gradle-cache \
      -v "$SCRIPT_DIR/gradle":/gradle-init:ro \
      -w "$WORKDIR" \
      "$IMAGE" \
      ./gradlew --no-daemon -I /gradle-init/version-code.init.gradle "$@"
    return
  fi

  local name; name="$(builder_name)"
  builder_up "$name"
  # The Gradle daemon is the point of a persistent container: it is what makes the
  # second build cheap. It lives and dies with the container.
  # Capture the status with `|| status=$?`, never by reading $? after an `if`: an `if`
  # whose condition fails and which has no else branch resets $? to 0, which silently
  # turned every failed build into a success here until a bogus-task test caught it.
  local status=0
  docker exec -e BAM_VERSION_CODE -w "$WORKDIR" "$name" \
    ./gradlew -I /gradle-init/version-code.init.gradle "$@" || status=$?
  if [ "$status" -eq 0 ]; then
    return 0
  fi
  # 126/127 mean the exec itself could not run (container died under us, or the
  # working directory went away) — that is worth one clean retry. A Gradle failure
  # is a real failure and must not be retried, or every broken build costs double.
  if [ "$status" -ne 126 ] && [ "$status" -ne 127 ]; then
    return "$status"
  fi
  echo ">> builder: exec failed ($status) — recreating $name and retrying once" >&2
  BUILDER_FRESH=1 builder_up "$name"
  docker exec -e BAM_VERSION_CODE -w "$WORKDIR" "$name" \
    ./gradlew -I /gradle-init/version-code.init.gradle "$@"
}

if [ "$STOP_ONLY" = "1" ]; then
  builder_stop
  exit 0
fi

echo ">> Building $PROJECT  [tasks: $*]"
echo ">> image=$IMAGE  cache=$CACHE"
echo ">> mount=$PROJECT_PARENT:/workspace  workdir=$WORKDIR"

run_gradle "$@"

# Publishable APKs under the project. Instrumentation packages built by
# connectedAndroidTest land in build/outputs/apk/androidTest/** and are *not* apps —
# publishing them puts entries like com.bam.store.test in the store, so they're excluded.
find_apks() {
  find "$PROJECT" -path '*/build/outputs/apk/*.apk' \
    -not -path '*/build/outputs/apk/androidTest/*' \
    -type f "$@" -printf '%p\n' 2>/dev/null | sort
}

# APKs this build actually (re)wrote — the normal case.
mapfile -t APKS < <(find_apks -newer "$STAMP")
# Up-to-date build: Gradle rewrote nothing, so nothing is newer than the stamp. Fall back to
# the APKs already on disk so the BAM Store still gets (re)published without a clean rebuild.
# Publishing is idempotent — the store keys each release by the APK's versionCode and
# overwrites that slot, so republishing an unchanged build just re-writes the same entry.
if [ "${#APKS[@]}" -eq 0 ]; then
  mapfile -t APKS < <(find_apks)
fi

echo ">> Done. APK(s):"
if [ "${#APKS[@]}" -eq 0 ]; then
  echo "   (none found from this build)"
  exit 0
fi
printf '   %s\n' "${APKS[@]}"

if [ "$BAM_STORE_PUBLISH" = "0" ]; then
  echo ">> BAM Store publish skipped (BAM_STORE_PUBLISH=0)."
  exit 0
fi

# The store lives in this repo at store/; directories.bam-store is only an
# optional override for an out-of-tree checkout.
STORE="$("$SCRIPT_DIR/config.sh" get directories bam-store || true)"
STORE="${STORE:-$SCRIPT_DIR/store}"
if [ ! -x "$STORE/tools/publish" ]; then
  echo "!! BAM Store publish requested, but no publisher at $STORE/tools/publish" >&2
  exit 1
fi

# The APK binaries live on the big disk, not beside the tools — see
# directories.bam-store-apks in config.yaml.
BAM_STORE_APKS="${BAM_STORE_APKS:-$("$SCRIPT_DIR/config.sh" get directories bam-store-apks || true)}"
export BAM_STORE_APKS

echo ">> Publishing APK(s) to BAM Store: $STORE (payload: ${BAM_STORE_APKS:-in-repo})"
# tools/publish updates both indexes on its own, but a multi-APK build would then
# re-sign the F-Droid index once per APK. Suppress it in the loop and run the
# second indexer once, after every APK is in place.
for apk in "${APKS[@]}"; do
  FDROID_PUBLISH=0 "$STORE/tools/publish" "$apk" --changelog "$BAM_STORE_CHANGELOG"
done

# Second index: mirror the freshly published APKs into the F-Droid repo so both
# the custom index.json and the signed F-Droid index stay in sync during the
# transition. Non-fatal — a build must not fail because the repo isn't set up.
if [ "$FDROID_PUBLISH" = "0" ]; then
  echo ">> F-Droid publish skipped (FDROID_PUBLISH=0)."
  exit 0
fi
echo ">> Updating the F-Droid repo"
if ! "$SCRIPT_DIR/scripts/fdroid-publish.sh"; then
  echo "!! F-Droid repo update failed — the BAM Store publish above still succeeded." >&2
fi
