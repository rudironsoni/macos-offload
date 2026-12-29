#!/bin/bash
# TEMPORARY. How long the simulator service does not know a runtime that appears in the mounted folder, and what helps.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
xcode=$1 build=$2 id=com.apple.CoreSimulator.SimRuntime.$3
say() { echo "=== $* (${SECONDS} s)"; }
lim() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }
sudo xcode-select -s "$xcode"; swift build 2>&1 | tail -1
bin=$PWD/.build/debug/macos-offload; W=$(cd "$RUNNER_TEMP" && pwd -P); log=$HOME/Library/Logs/CoreSimulator/CoreSimulator.log
folder=$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes
uuid() { lim 60 xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[i for i, r in json.load(sys.stdin).items() if r["build"]==sys.argv[1]])' "$build"; }
listed() { lim 60 xcrun simctl list runtimes -j | python3 -c 'import json,sys; sys.exit(not [r for r in json.load(sys.stdin)["runtimes"] if r["identifier"]==sys.argv[1] and r["isAvailable"]])' "$id"; }
until_listed() { local s=$SECONDS; until listed; do [ $((SECONDS - s)) -lt 120 ] || { echo "NOT LISTED"; return 1; }; sleep 0.2; done; echo "listed after $((SECONDS - s)) s"; }
mark() { wc -l <"$log" | tr -d ' '; }
since() { tail -n +"$1" "$log" | grep -iE 'liblaunch|resync|not avail|path not|profile not|runtime' | tail -n 25 | cut -c1-700; }
service() { pgrep -f 'CoreSimulatorService' | tr '\n' ' '; echo; }
try() { # name, seconds, command: how long until it works
  local s=$SECONDS n=0 last= out; while :; do n=$((n + 1)); if out=$(lim 100 "${@:3}" 2>&1); then echo "$1: OK after $((SECONDS - s)) s, try $n"; result=$out; return 0; fi
    [ "$out" = "$last" ] || echo "$out" | cut -c1-300 | head -5 | sed 's/^/    /'; last=$out; [ $((SECONDS - s)) -lt "$2" ] || { echo "$1: NO after $((SECONDS - s)) s, $n tries"; return 1; }; sleep 1; done; }
ladder() { # what, command
  local what=$1; shift
  try "$what as it is" 60 "$@" && return
  say "touch"; touch "$folder"; try "$what after touch" 15 "$@" && return
  say "scan"; lim 60 xcrun simctl runtime scan 2>&1 | head -3; try "$what after scan" 15 "$@" && return
  say "restart"; service; launchctl kill SIGTERM "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService"; echo "kill $?"; sleep 1; service
  try "$what after restart" 60 "$@" && return
  say "killall"; killall -9 com.apple.CoreSimulator.CoreSimulatorService; try "$what after killall" 60 "$@"
}
say start; one=$(uuid); echo "$one"
image=$(xcrun simctl runtime list -j | python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]]["path"])' "$one"); [ ! -d "$image" ] || image=$(find "$image" -name '*.dmg' | head -1)
cp "$image" "$W/Apple.dmg"; mkdir -p "$W/m" "$W/SSD"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$W/m" "$W/Apple.dmg"
real=$(find "$W/m/Library/Developer/CoreSimulator/Profiles/Runtimes" -maxdepth 1 -name '*.simruntime' | head -1); echo "$real"
hdiutil create -quiet -size 60g -type SPARSE -fs APFS -volname Probe "$W/disk.sparseimage"
connect() { hdiutil attach -quiet -nobrowse -owners on -mountpoint "$W/SSD" "$W/disk.sparseimage"; }
connect; mkdir "$W/SSD/offload"
"$bin" mounts install --profile yolo --only runtimes --load --root "$W/SSD/offload" | tail -3
say delete; xcrun simctl runtime delete "$one"; s=$SECONDS; while [ -n "$(uuid)" ] && [ $((SECONDS - s)) -lt 120 ]; do sleep 1; done
say "a runtime appears"; from=$(mark); ln -s "$real" "$folder/.new"; mv "$folder/.new" "$folder/$(basename "$real")"
until_listed; result=; ladder create xcrun simctl create Try com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$id"; udid=$result; since "$from"
[ -n "$udid" ] || { say "no device"; exit 0; }
say boot; try boot 1 lim 400 xcrun simctl bootstatus "$udid" -b; lim 100 xcrun simctl shutdown "$udid"; sleep 5
say pull; scripts/unannounced-pull.sh launchd "$W/SSD"; sleep 10; mount | grep -c "$folder"; listed && echo "still listed"
say reconnect; from=$(mark); connect; s=$SECONDS; until mount | grep -q " on $folder "; do [ $((SECONDS - s)) -lt 100 ] || break; sleep 0.2; done; echo "mounted after $((SECONDS - s)) s"
until_listed; ladder "boot after reconnect" xcrun simctl boot "$udid"; since "$from"
xcrun simctl list devices | grep "$udid"; say end
