#!/usr/bin/env bash
# Stop the emulator once nobody has used it for EMU_IDLE_MINUTES (default 60; 0 = never),
# so a forgotten emulator doesn't sit burning a CPU core for days.
#
# "Used" means either of:
#  - an adb client talked to the adb server (port 5037) within about the last minute: every
#    adb command, from emulator.sh or a bare `docker exec android-emulator adb ...`, leaves
#    its connection in TIME_WAIT for 60 s, so a sub-second command is still seen by a poll
#    every POLL seconds (polling for the command itself missed them);
#  - a `docker exec` session is open (a shell, a long logcat): the only processes whose
#    parent is outside the container (ppid 0).
#
#   idle-stop.sh <emulator-pid>
set -uo pipefail

EMU_PID="${1:?usage: idle-stop.sh <emulator-pid>}"
IDLE_MIN="${EMU_IDLE_MINUTES:-60}"
POLL="${EMU_IDLE_POLL:-2}"
[ "$IDLE_MIN" -gt 0 ] 2>/dev/null || exit 0

# True when some process other than PID 1 has a parent outside the container.
exec_open() {
    local s rest
    for s in /proc/[0-9]*/stat; do
        [ "$s" = /proc/1/stat ] && continue
        read -r s 2>/dev/null < "$s" || continue
        rest="${s##*) }"              # past "pid (comm) ": state ppid ...
        set -- $rest
        [ "${2:-}" = 0 ] && return 0
    done
    return 1
}

# True when a connection to the adb server (5037 = 0x13AD) is open or just closed: any
# state but LISTEN (0A).
adb_recent() {
    awk '$2 ~ /:13AD$/ && $4 != "0A" { found = 1 } END { exit !found }' \
        /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

last=$(date +%s)
while kill -0 "$EMU_PID" 2>/dev/null; do
    now=$(date +%s)
    if adb_recent || exec_open; then
        last=$now
    elif [ $((now - last)) -ge $((IDLE_MIN * 60)) ]; then
        echo ">> idle-stop: no adb use for ${IDLE_MIN} min; stopping the emulator."
        kill -TERM "$EMU_PID" 2>/dev/null
        for _ in $(seq 30); do kill -0 "$EMU_PID" 2>/dev/null || exit 0; sleep 1; done
        kill -KILL "$EMU_PID" 2>/dev/null
        exit 0
    fi
    sleep "$POLL"
done
