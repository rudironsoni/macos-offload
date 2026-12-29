#!/bin/bash
# TEMPORARY. When the simulator service uses a runtime in the user's folder, and what helps when it does not.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
xcode=$1 build=$2 id=com.apple.CoreSimulator.SimRuntime.$3 mode=$4
say() { echo "=== $* (${SECONDS} s)"; }
lim() { perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$@"; }
sudo xcode-select -s "$xcode"; swift build 2>&1 | tail -1
bin=$PWD/.build/debug/macos-offload; W=$(cd "$RUNNER_TEMP" && pwd -P); log=$HOME/Library/Logs/CoreSimulator/CoreSimulator.log
folder=$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes
uuid() { lim 60 xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[i for i, r in json.load(sys.stdin).items() if r["build"]==sys.argv[1]])' "$build"; }
listed() { lim 60 xcrun simctl list runtimes -j | python3 -c 'import json,sys; sys.exit(not [r for r in json.load(sys.stdin)["runtimes"] if r["identifier"]==sys.argv[1] and r["isAvailable"]])' "$id"; }
until_listed() { local s=$SECONDS; until listed; do [ $((SECONDS - s)) -lt 120 ] || { echo "NOT LISTED"; return 1; }; sleep 0.2; done; echo "listed after $((SECONDS - s)) s"; }
mark() { wc -l <"$log" | tr -d ' '; }
since() { say "service log"; tail -n +"$1" "$log" | grep -v "Sending load request\|simctl\[" | cut -d' ' -f3,5- | tail -n 40 | cut -c1-1500; }
service() { pgrep -fl CoreSimulatorService || echo "no service"; }
try() { # name, seconds, command: how long until it works
  local s=$SECONDS n=0 last= out; while :; do n=$((n + 1)); if out=$(lim 100 "${@:3}" 2>&1); then echo "$1: OK after $((SECONDS - s)) s, try $n"; result=$out; return 0; fi
    [ "$out" = "$last" ] || echo "$out" | cut -c1-300 | head -5 | sed 's/^/    /'; last=$out; [ $((SECONDS - s)) -lt "$2" ] || { echo "$1: NO after $((SECONDS - s)) s, $n tries"; return 1; }; sleep 1; done; }
ladder() { # what, command
  local what=$1; shift
  service; try "$what as it is" 90 "$@" && return
  say "touch"; touch "$folder"; try "$what after touch" 15 "$@" && return
  say "restart"; launchctl kill SIGTERM "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService"; echo "kill $?"; sleep 1; service
  try "$what after restart" 60 "$@" && return
  say "killall"; killall -9 com.apple.CoreSimulator.CoreSimulatorService; echo "killall $?"; sleep 1; service; try "$what after killall" 60 "$@"
}
start() { result=; from=$(mark); say "$1"; ladder "$1" "${@:2}"; since "$from"; }
on() { mount | grep -q " on $folder "; }
say start; one=$(uuid); echo "$one"
image=$(xcrun simctl runtime list -j | python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]]["path"])' "$one"); [ ! -d "$image" ] || image=$(find "$image" -name '*.dmg' | head -1)
mkdir -p "$W/SSD"; hdiutil create -quiet -size 90g -type SPARSE -fs APFS -volname Probe "$W/disk.sparseimage"
hdiutil attach -quiet -nobrowse -owners on -mountpoint "$W/SSD" "$W/disk.sparseimage"
cp "$image" "$W/SSD/Apple.dmg"
say delete; xcrun simctl runtime delete "$one"; s=$SECONDS; while [ -n "$(uuid)" ] && [ $((SECONDS - s)) -lt 120 ]; do sleep 1; done
if [ "$mode" = import ]; then
  connect() { hdiutil attach -quiet -nobrowse -owners on -mountpoint "$W/SSD" "$W/disk.sparseimage"; }
  pull() { scripts/unannounced-pull.sh launchd "$W/SSD"; }
  mkdir "$W/SSD/offload"
  "$bin" mounts install --profile yolo --only runtimes --load --root "$W/SSD/offload" | tail -1
  say import; "$bin" xcodes runtime-import "$W/SSD/Apple.dmg" --root "$W/SSD/offload" | grep Copied
else
  mkdir -p "$folder"
  connect() { hdiutil attach -nobrowse -owners on -shadow "$W/shadow" -mountpoint "$folder" "$W/SSD/Apple.dmg"; }
  pull() { hdiutil detach -force "$folder"; }
  connect; mount | grep " on $folder "; mv "$folder"/Library/Developer/CoreSimulator/Profiles/Runtimes/*.simruntime "$folder/" || { say "cannot move"; exit 0; }
fi
ls -la "$folder"; until_listed
lib=$(find "$folder" -path '*host/liblaunch_sim.dylib' | head -1); ls -lO@ "$lib"; file "$lib"; codesign -dv "$lib" 2>&1 | head -4
start create xcrun simctl create Try com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$id"; udid=$result
[ -n "$udid" ] || { say "no device"; exit 0; }
say boot; lim 900 xcrun simctl bootstatus "$udid" -b | tail -2; say booted
say pull; pull; s=$SECONDS; while on && [ $((SECONDS - s)) -lt 60 ]; do sleep 0.2; done; echo "gone after $((SECONDS - s)) s"
lim 100 xcrun simctl shutdown "$udid"; sleep 5; xcrun simctl list devices | grep "$udid"; service
say reconnect; from=$(mark); connect >/dev/null; s=$SECONDS; until on; do [ $((SECONDS - s)) -lt 100 ] || break; sleep 0.2; done; echo "mounted after $((SECONDS - s)) s"
until_listed; lim 100 xcrun simctl shutdown "$udid" 2>/dev/null
start "boot after reconnect" xcrun simctl boot "$udid"
lim 600 xcrun simctl bootstatus "$udid" | tail -1; xcrun simctl list devices | grep "$udid"; say end
