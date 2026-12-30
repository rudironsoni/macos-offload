#!/bin/bash
# Temporary: what makes the first start of a copied Xcode 27 runtime slow? One variation for each machine.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "This changes the real home folder and only runs on a GitHub-hosted runner" >&2
  exit 64
fi
arm=${1:-}
[ "$arm" = nested ] || { echo "usage: compare-starts.sh nested" >&2; exit 64; }
work=$(cd "$(mktemp -d "$RUNNER_TEMP/compare.XXXXXXXX")" && pwd -P)
runtimes="$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes"
step() { echo "==> $* (${SECONDS}s)"; }
limited() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }

step "the machine"
sw_vers -productVersion; df -h / | tail -1
echo "CoreSimulator $(defaults read /Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/Info CFBundleVersion)"
sdk=$(xcrun --sdk iphoneos --show-sdk-version | cut -d. -f1,2)
identifier="com.apple.CoreSimulator.SimRuntime.iOS-${sdk/./-}"
xcrun simctl runtime list -j >"$work/list.json"
read -r id path < <(python3 -c '
import json, sys
print(*[(k + " " + r["path"]) for k, r in json.load(open(sys.argv[1])).items() if r.get("runtimeIdentifier") == sys.argv[2]][:1])' "$work/list.json" "$identifier")
[ ! -d "$path" ] || path=$(find "$path" -name '*.dmg' -type f | head -1)
echo "$identifier $id $path"

if true; then
  step "take the image and delete Apple's runtime"
  cp "$path" "$work/Apple.dmg"
  xcrun simctl runtime delete "$id"
  for _ in $(seq 60); do limited 60 xcrun simctl runtime list | grep -q "$id" || break; sleep 2; done
  mkdir -p "$runtimes"
  # The image on a pretend SSD, as in verify-xcode.sh, but without macos-offload.
  mkdir "$work/SSD"
  hdiutil create -quiet -size 200g -type SPARSE -fs APFS -volname Outer "$work/disk.sparseimage"
  diskutil image attach --nobrowse --mountOptions owners --mountPoint "$work/SSD" "$work/disk.sparseimage"
  image="$work/SSD/copy.sparsebundle"
  hdiutil create -quiet -size 100g -type SPARSEBUNDLE -fs APFS -volname Runtimes "$image"
  open_image() { diskutil image attach --nobrowse --mountOptions owners --mountPoint "$runtimes" "$image"; }
  if [ "$arm" != cold ]; then
    open_image
    sudo chown "$(id -u)" "$runtimes"
  fi
  step "copy the runtime"
  mkdir "$work/Apple"
  hdiutil attach -nobrowse -readonly -owners off -mountpoint "$work/Apple" "$work/Apple.dmg"
  for one in "$work/Apple/Library/Developer/CoreSimulator/Profiles/Runtimes/"*.simruntime; do ditto "$one" "$runtimes/$(basename "$one")"; done
  hdiutil detach "$work/Apple" -force
  rm "$work/Apple.dmg"
  # Nothing may come from the memory: after a restart or a reconnect nothing does.
  sync
  if [ "$arm" != cold ]; then
    pkill -TERM -f com.apple.CoreSimulator.CoreSimulatorService || true
    sleep 5
    diskutil eject "$runtimes" || diskutil eject force "$runtimes"
    open_image
  fi
  sudo purge
  sync
  pkill -TERM -f com.apple.CoreSimulator.CoreSimulatorService || true
  sleep 5
fi

step "what is there"
mount | grep -E "$work|Simulator" || true
xcrun simctl list runtimes -j | python3 -c '
import json, sys
[print(r["identifier"], r["isAvailable"], r["bundlePath"]) for r in json.load(sys.stdin)["runtimes"]]'
bundle=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
print(*[r["bundlePath"] for r in json.load(sys.stdin)["runtimes"] if r["identifier"] == sys.argv[1] and r["isAvailable"]][:1])' "$identifier")
[ -n "$bundle" ] || { echo "FAILED: the runtime is not offered"; tail -40 "$HOME/Library/Logs/CoreSimulator/CoreSimulator.log" | cut -c1-600; exit 1; }
inside="$bundle/Contents/Resources/RuntimeRoot"
ls -lnO "$inside/System/Library/Caches/com.apple.dyld/" || true
ls -l "$inside/usr/lib/libSystem.B.dylib" 2>&1 || true
codesign -dv "$inside/System/Library/Caches/com.apple.dyld/dyld_sim_shared_cache_arm64" 2>&1 | grep -E "Identifier|flags|Signature" || true
device=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
print([[d for d in r["supportedDeviceTypes"] if d["productFamily"] == "iPhone"][-1]["identifier"] for r in json.load(sys.stdin)["runtimes"] if r["identifier"] == sys.argv[1]][0])' "$identifier")
udid=$(xcrun simctl create Compare "$device" "$identifier")

look() {
  local pid
  echo "---- after $1 s"; uptime; memory_pressure -Q | tail -1
  iostat -d -c 2 -w 5 | tail -1
  pid=$(pgrep -n backboardd || pgrep -n SpringBoard || true)
  [ -n "$pid" ] || { echo "no backboardd"; return; }
  ps eww -p "$(pgrep -n launchd_sim)" | tr ' ' '\n' | grep -E "^DYLD|^SIMULATOR_ROOT|^IPHONE_SIMULATOR_ROOT" || true
  sudo vmmap "$pid" 2>/dev/null | grep -E "shared_cache|shared memory|PRV|SM=" | grep -E "shared_cache" | head -4 | cut -c1-220 || true
  sudo footprint "$pid" 2>/dev/null | grep -E "Footprint|DATA_CONST|mapped file|TOTAL" | head -8 || true
}
step "start"
began=$(date '+%Y-%m-%d %H:%M:%S') first=$SECONDS
(sleep 60; look 60; sleep 180; look 240) & watcher=$!
code=0; limited 900 xcrun simctl bootstatus "$udid" -b >"$work/boot" || code=$?
echo "RESULT $arm: ended with $code after $((SECONDS - first)) s"
kill "$watcher" 2>/dev/null || true
look end
if [ $code != 0 ]; then
  pid=$(ps -Aceo pid,%cpu,comm -r | awk 'NR == 2 { print $1 }')
  sudo sample "$pid" 3 -file "$work/sample" >/dev/null 2>&1 && head -90 "$work/sample" | cut -c1-200 || true
  sudo sample syspolicyd 2 -file "$work/policy" >/dev/null 2>&1 && head -50 "$work/policy" | cut -c1-200 || true
fi
ps -Aceo %cpu,time,comm -r | head -15 || true
echo "---- total time of the helpers of macOS"
ps -Aceo time,comm | grep -E "amfid|syspolicyd|trustd|diskimage|fseventsd|mds|XProtect|taskgated|CoreSimulator" || true
echo "---- messages"
limited 120 sudo log show --start "$began" --style compact --predicate '(process == "amfid" OR process == "kernel") AND (eventMessage CONTAINS "shared_cache" OR eventMessage CONTAINS "shared_region" OR eventMessage CONTAINS "map_with_linking" OR eventMessage CONTAINS "CODE SIGNING")' \
  | sed -E 's/^[^ ]+ [^ ]+ //; s/[0-9]+/N/g' | cut -c1-260 | sort | uniq -c | sort -rn | head -20 || true
step "start again"
limited 120 xcrun simctl shutdown "$udid" || true
sudo purge
first=$SECONDS code=0; limited 600 xcrun simctl bootstatus "$udid" -b >"$work/boot" || code=$?
echo "RESULT $arm again: ended with $code after $((SECONDS - first)) s"
