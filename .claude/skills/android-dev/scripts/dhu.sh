#!/usr/bin/env bash
# Android Auto Desktop Head Unit (DHU): a simulated car screen for a real phone,
# run in a container. See README.md -> "Android Auto simulator (DHU)".
#
#   dhu.sh up [--tv] [--screen S] [adb-serial]
#                                   start it (default serial: config.yaml devices.akita)
#                                   --tv draws it on the TV instead of a hidden screen
#                                   --screen picks the car screen: a dhu-screens/<S>.ini
#                                   here (e.g. ioniq5) or a DHU stock config name
#                                   (default_720p, the default; default = 800x480)
#   dhu.sh shot [file.png]          screenshot the car screen, prints the path
#   dhu.sh tap X Y                  tap at X,Y inside the car screen (1280x720)
#   dhu.sh log [N]                  last N lines of the DHU's output
#   dhu.sh down                     stop it
#
# Phone side, once: Android Auto settings -> tap Version 10x (developer mode) ->
# ⋮ -> Developer settings: "Unknown sources" and "Enable CAL beta features" on;
# then ⋮ -> "Start head unit server" (again after every phone reboot).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
NAME=android-dhu
IMAGE=android-dhu:local
URL=https://dl.google.com/android/repository/desktop-head-unit-linux-x64_r02.0.zip
STORAGE="$("$REPO/config.sh" get directories storage)"
DHU_DIR="${DHU_DIR:-$STORAGE/android/dhu}"
HIDDEN_SCREEN=":50"
TV_DISPLAY="${DHU_TV_DISPLAY:-:1}"   # the TV desktop's Xwayland

fetch() {
  [ -x "$DHU_DIR/desktop-head-unit" ] && return
  echo ">> downloading the DHU into $DHU_DIR"
  mkdir -p "$DHU_DIR"
  local zip; zip="$(mktemp -d)/dhu.zip"
  curl -sSfo "$zip" "$URL"
  unzip -qo "$zip" -d "$DHU_DIR"
  chmod +x "$DHU_DIR/desktop-head-unit"
}

image() {
  docker image inspect "$IMAGE" >/dev/null 2>&1 || docker build -q -t "$IMAGE" -f "$REPO/Dockerfile.dhu" "$REPO" >/dev/null
}

default_serial() {
  local ip; ip="$("$REPO/config.sh" get devices akita 2>/dev/null || true)"
  [ -n "$ip" ] && echo "$ip:5555"
}

up() {
  local tv=0 serial="" screen=default_720p
  while [ $# -gt 0 ]; do
    case "$1" in --tv) tv=1 ;; --screen) screen="$2"; shift ;; *) serial="$1" ;; esac
    shift
  done
  local ini="/dhu/config/$screen.ini"
  if [ -f "$REPO/dhu-screens/$screen.ini" ]; then ini="/screens/$screen.ini"
  elif [ ! -f "$DHU_DIR/config/$screen.ini" ]; then echo "dhu.sh: no screen '$screen'" >&2; return 2; fi
  serial="${serial:-$(default_serial)}"
  fetch; image
  adb -s "$serial" forward tcp:5277 tcp:5277 >/dev/null
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  local display="$HIDDEN_SCREEN" xserver="Xvfb $HIDDEN_SCREEN -screen 0 1400x900x24 -nolisten tcp & sleep 1;"
  local mounts=(-v "$DHU_DIR:/dhu:ro" -v "$REPO/dhu-screens:/screens:ro")
  if [ "$tv" = 1 ]; then
    display="$TV_DISPLAY" xserver=""
    # The TV Xwayland admits only its own user (no auth file), so run as that user.
    mounts+=(-v /tmp/.X11-unix:/tmp/.X11-unix --device /dev/dri --user "$(id -u):$(id -g)" -e HOME=/tmp)
  fi
  # The DHU reads console commands from stdin and quits at EOF: feed it a silent, open pipe.
  docker run -d --name "$NAME" --network host "${mounts[@]}" "$IMAGE" bash -c "
    $xserver export DISPLAY=$display LD_LIBRARY_PATH=/dhu LIBGL_ALWAYS_SOFTWARE=1
    sleep infinity | /dhu/desktop-head-unit -c $ini" >/dev/null
  echo ">> DHU ($screen) up on $([ "$tv" = 1 ] && echo "the TV ($display)" || echo "a hidden screen ($display)") for $serial"
}

# Runs xdotool/import against the DHU window on whichever display it is on.
in_dhu() {
  docker exec "$NAME" bash -c "export DISPLAY=\$(tr '\0' '\n' </proc/\$(pgrep -f '^/dhu/desktop-head-unit' | head -1)/environ | sed -n 's/^DISPLAY=//p')
    W=\$(xdotool search --name 'Desktop Head Unit' | head -1); $1"
}

shot() {
  local out="${1:-/tmp/dhu-$(date +%Y%m%d_%H%M%S).png}"
  in_dhu 'import -window "$W" png:-' >"$out"
  echo "$out"
}

case "${1:-}" in
  up) shift; up "$@" ;;
  shot) shot "${2:-}" ;;
  tap) in_dhu "xdotool mousemove --window \$W $2 $3 click 1" ;;
  log) docker logs --tail "${2:-40}" "$NAME" 2>&1 | grep -v '^ALSA' ;;
  down) docker rm -f "$NAME" >/dev/null 2>&1 && echo stopped || echo "not running" ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
