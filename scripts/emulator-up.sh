#!/usr/bin/env bash
# Boot the emulator and wait until Android says it is actually up.
#
# This exists to be the build's [project].setup_command: infrastructure an
# unattended run should find already present, paid once per run rather than
# once per session by a model that cannot afford it.
#
# `docker compose up -d` returns when the *container* starts, which is a couple
# of minutes before sys.boot_completed. Without the wait, every device verb in
# the first task or two reports "no emulator" and the worker spends its budget
# on that instead of the task. Idempotent: an already-booted emulator returns
# immediately, and the entrypoint's -wipe-data means a boot is always cold.
set -euo pipefail

DIR=/services/android
CONTAINER=android-emulator
TIMEOUT="${EMULATOR_BOOT_TIMEOUT:-600}"

cd "$DIR"
docker compose up -d android

started=$(date +%s)
deadline=$(( started + TIMEOUT ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  if docker exec "$CONTAINER" sh -lc '$ANDROID_SDK_ROOT/platform-tools/adb shell getprop sys.boot_completed' 2>/dev/null \
     | tr -d '\r' | grep -qx 1; then
    echo "emulator booted after $(( $(date +%s) - started ))s"
    exit 0
  fi
  sleep 5
done

echo "emulator did not report sys.boot_completed within ${TIMEOUT}s" >&2
exit 1
