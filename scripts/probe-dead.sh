#!/bin/bash
# TEMPORARY. What macOS answers on a mount whose disk is gone: probe-dead.sh synthetic|simulator
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
lim() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }
if [ "$1" = watch ]; then # DIRECTORY_OF_THE_PROBES FOLDER IMAGE
  for s in 5 30 60 60; do
    sleep $s; mount | grep -c " on $3 " >/dev/null || { echo "watch: gone within $SECONDS s"; exit 0; }
    { echo "== watch +$SECONDS"
      echo "   $(lim 20 "$2/probe" "$3" || echo "probe $?")"
      lim 60 "$2/tool" "$3" "$4" || echo "tool $?"
      hdiutil info | grep -A25 "image-path.*$4" | grep -E "process ID|/dev/disk"
      lim 30 lsof -w "$3" | head -40 || echo "lsof $?"
      ps -axo pid,stat,etime,comm | grep -E "launchd_sim|SimLaunchHost|diskimages|macos-offload|simctl" | head -20
      agent=$(launchctl print "gui/$(id -u)/io.github.rudironsoni.macos-offload.mounts-user" | awk '$1 == "pid" { print $3; exit }')
      lsof -w -p "$agent" | grep -vE " (txt|cwd) " | tail -15
      lim 30 sample "$agent" 1 -mayDie 2>/dev/null | sed -n '/Call graph/,/Total number/p' | head -70
      log show --last 4m --style compact --predicate 'process == "diskarbitrationd"' | tail -40 | cut -c1-260; } 2>&1 | sed 's/^/W /'
  done
  exit 0
fi
W=$(cd "$(mktemp -d "$RUNNER_TEMP/probe-dead.XXXXXX")" && pwd -P); P=$W/probe; mkdir -p "$W/SSD"
cc -o "$P" scripts/probe-dead.c && swiftc -o "$W/regid" scripts/probe-regid.swift || exit 1
cp scripts/probe-dead.swift "$W/main.swift"; swiftc -swift-version 6 -o "$W/tool" $(find Sources/MacOSOffloadCore -name "*.swift") "$W/main.swift" || exit 1
sw_vers -productVersion
[ "$1" != agent ] || { PROBE_TOOL=$W exec bash scripts/verify-xcode.sh runtime; }
attach() { hdiutil attach -quiet -nobrowse -owners on -mountpoint "$1" "$2"; }
folder=$W/in; [ "$1" = synthetic ] || folder=$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes
mkdir -p "$folder"
# As the tool does it: the new disk image driver.
inside() { diskutil image attach --mountPoint "$folder" --nobrowse --mountOptions owners "$W/SSD/in.sparsebundle" >/dev/null; }
make_inside() {
  diskutil image create blank --format UDSB --size "$1" --fs None "$W/SSD/in.sparsebundle" >/dev/null || return 1
  local dev; dev=$(diskutil image attach --noMount "$W/SSD/in.sparsebundle" | grep -oE '/dev/disk[0-9]+' | head -1)
  newfs_apfs -U "$(id -u)" -G "$(id -g)" -v ProbeIn "$dev" >/dev/null && diskutil eject "$dev" >/dev/null
}
look() {
  echo "$1: info=$(hdiutil info | grep -c "image-path.*$W/SSD/in") mounted=$(mount | grep -c " on $folder ")"
  echo "   $(lim 20 "$P" "$folder" || echo "probe $?")"
  lim 60 "$W/tool" "$folder" "$W/SSD/in.sparsebundle" 2>&1 | sed 's/^/   /'
  "$W/regid" | grep -E " ($disks)" | sed 's/^/   /'
}
hdiutil create -quiet -size 60g -type SPARSE -fs APFS -volname ProbeDisk "$W/disk.sparseimage"; attach "$W/SSD" "$W/disk.sparseimage"
make_inside 40g && inside || exit 1
for f in cold hot dirty; do dd if=/dev/urandom of="$folder/$f" bs=1m count=30 2>/dev/null; done; cp "$P" "$folder/run"
if [ "$1" = simulator ]; then
  xcode=/Applications/Xcode_26.6.app; sudo xcode-select -s $xcode
  IFS=$'\t' read -r bundle id < <(xcrun simctl list runtimes -j | python3 -c 'import json,sys; r=[r for r in json.load(sys.stdin)["runtimes"] if ".iOS-" in r["identifier"]][0]; print(r["bundlePath"], r["identifier"], sep="\t")')
  uuid=$(xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[i for i, r in json.load(sys.stdin).items() if r["runtimeIdentifier"]==sys.argv[1]])' "$id")
  echo "$bundle | $id | $uuid"; [ -d "$bundle" ] && [ -n "$uuid" ] || exit 1
  time sudo ditto "$bundle" "$folder/$(basename "$bundle")" || exit 1
  xcrun simctl runtime delete "$uuid"; sleep 15
  launchctl kill SIGTERM "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService"; sleep 5
  udid=$(xcrun simctl create Try com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$id") || exit 1
  lim 900 xcrun simctl bootstatus "$udid" -b | tail -1
fi
for round in 1 2 3; do
  disks="$(mount | grep -E " on ($folder|$W/SSD) " | sed -E 's|^/dev/(disk[0-9]+)s.*|\1|' | tr '\n' '|')none"
  pids=
  [ "$1" = simulator ] || { "$folder/run" read "$folder/hot" & pids="$pids $!"; "$P" write "$folder/dirty" & pids="$pids $!"; sleep 2; }
  echo "== round $round"; look live
  hdiutil detach -quiet -force "$W/SSD" || echo "detach $?"
  for s in 0 1 2 5 10 20 $([ "$1" = synthetic ] || echo 60); do sleep $s; look "+$s"; done
  if [ "$1" = simulator ]; then
    ps -axo pid,etime,comm | grep -E "launchd_sim|SimLaunchHost" | head -5
    s=$SECONDS; dev=$(mount | grep " on $folder " | cut -d' ' -f1); [ -z "$dev" ] || { lim 100 hdiutil detach -force "$dev"; echo "forced while gone: $? after $((SECONDS - s)) s"; look "after force"; }
    s=$SECONDS; lim 200 xcrun simctl shutdown "$udid" 2>&1 | grep -v Malformed | cut -c1-200; echo "shutdown: $((SECONDS - s)) s"; look "after shutdown"
  fi
  attach "$W/SSD" "$W/disk.sparseimage"; look back
  [ -z "$pids" ] || kill -9 $pids
  s=$SECONDS; dev=$(mount | grep " on $folder " | cut -d' ' -f1); [ -z "$dev" ] || { hdiutil detach -force "$dev"; echo "forced: $? after $((SECONDS - s)) s"; }
  [ "$1" = synthetic ] || break
  inside || { echo "attach failed"; break; }
done
