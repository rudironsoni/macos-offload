#!/bin/bash
# Use real simulators from the external disk: move the existing ones, install an app, run tests,
# unplug the disk while a simulator runs, reconnect and restore.
#
# It changes the home folder of the machine it runs on, so it only runs on GitHub's own machines.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "This changes the real home folder and only runs on a GitHub-hosted runner" >&2
  exit 64
fi
bin="$PWD/.build/debug/macos-offload"
work=$(cd "$(mktemp -d "$RUNNER_TEMP/offload-simulator.XXXXXXXX")" && pwd -P)
disk="$work/disk.sparseimage"
ssd="$work/SSD"
devices="$HOME/Library/Developer/CoreSimulator/Devices"
bundle=io.github.example.offload-check
root="$ssd/offload"
export PATH="$HOME/.local/bin:$PATH"
mkdir -p "$ssd"

step() { echo "==> $* (${SECONDS}s)"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
wait_for() { # seconds, description, command
  local start=$SECONDS end=$((SECONDS + $1)) what=$2; shift 2
  until "$@"; do [ $SECONDS -lt $end ] || fail "$what"; sleep 1; done
  echo "    waited $((SECONDS - start)) s, or else: $what"
}
mounted() { mount | grep -Fq " on $devices ("; }
unmounted() { ! mounted; }
# Seen once on macOS 15: this took 14 minutes and failed. Normal is a second.
connect() {
  local code=0 watcher
  (sleep 60; stuck) >&2 & watcher=$!
  hdiutil attach -nobrowse -owners on -mountpoint "$ssd" "$disk" || code=$?
  pkill -P "$watcher" 2>/dev/null || true
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  [ $code = 0 ] || { echo "hdiutil attach answered $code" >&2; return $code; }
}
# Who is in the way of an attach: the disk services of macOS, or our agent.
stuck() {
  local name pid
  echo "    the attach takes longer than 60 s"
  hdiutil info & sleep 10; kill $! 2>/dev/null || echo "    hdiutil info answered"
  for name in hdiutil diskimages-helper diskimagesiod diskarbitrationd macos-offload; do
    for pid in $(pgrep -x "$name"); do
      echo "--- $name $pid"
      sudo sample "$pid" 1 -mayDie 2>/dev/null | sed -n '/Call graph/,/Total number/p' | head -60 || true
    done
  done
  sudo log show --last 3m --style compact --info --predicate 'process == "diskarbitrationd" OR process == "diskimages-helper" OR process == "diskimagesiod" OR subsystem == "io.github.rudironsoni.macos-offload"' | cut -c1-240 | tail -80 || true
}
agent_log() { log show --last 10m --style compact --info --predicate 'subsystem == "io.github.rudironsoni.macos-offload"' | tail -n 60 || true; }
# What the agent did in this step, and whether the machine itself is slow.
explain() { # how far back
  uptime
  ps -Aceo %cpu,etime,comm -r | sed -n 1,6p
  log show --last "$1" --style compact --info --predicate 'subsystem == "io.github.rudironsoni.macos-offload"' | cut -c1-300 | tail -n 40 || true
}
report() {
  result=$?
  trap - EXIT
  if [ $result != 0 ]; then
    { "$bin" mounts status --verbose || true; mount; xcrun simctl list devices || true
      agent_log; tail -n 25 "$HOME/Library/Logs/CoreSimulator/CoreSimulator.log" | cut -c1-300 || true; } >&2 2>&1
  fi
  exit $result
}
trap report EXIT

step "find a runtime and an iPhone"
read -r runtime type < <(xcrun simctl list -j runtimes | python3 -c '
import json, sys
found = [r for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"] and r.get("platform", "iOS") == "iOS"]
r = max(found, key=lambda r: [int(x) for x in r["version"].split(".")])
print(r["identifier"], [d for d in r["supportedDeviceTypes"] if d["productFamily"] == "iPhone"][-1]["identifier"])')
echo "$runtime $type"

step "make a simulator with data on the internal disk"
kept=$(xcrun simctl create "Made before" "$type" "$runtime")
mkdir -p "$devices/$kept/data/Documents"
echo kept >"$devices/$kept/data/Documents/marker"
xcrun simctl list devices | grep -c "(" || true
du -sh "$devices"

step "set up as the README says"
hdiutil create -quiet -size 60g -type SPARSE -fs APFS -volname OffloadSimulator "$disk"
connect
mkdir "$root"
"$bin" setup --root "$root" --yes --shell
mounted || fail "the simulator folder is not on the disk"
# From here on the tool has to remember the disk.
"$bin" doctor --require-shims --strict | grep -v "^PASS"
[ "$(zsh -ic 'command -v simctl' 2>/dev/null)" = "$HOME/.local/bin/simctl" ] || fail "a new terminal does not use the simctl shim"
[ "$(command -v simctl)" = "$HOME/.local/bin/simctl" ] || fail "the simctl shim is not first on PATH"

step "the simulator that was moved is still there and starts"
grep -Fxq kept "$devices/$kept/data/Documents/marker" || fail "data of the moved simulator is gone"
xcrun simctl list devices | grep -F "$kept" || fail "CoreSimulator does not list the moved simulator"
xcrun simctl bootstatus "$kept" -b
xcrun simctl shutdown "$kept"

step "install and start an app in a new simulator"
udid=$(xcrun simctl create "Made on the disk" "$type" "$runtime")
[ -d "$devices/$udid" ] || fail "the new simulator is not on the disk"
app="$work/Check.app"
mkdir "$app"
cat >"$work/App.swift" <<'SWIFT'
import UIKit
@main final class App: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("launches")
        let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        try! (old + "launched\n").write(to: file, atomically: true, encoding: .utf8)
        return true
    }
}
SWIFT
xcrun --sdk iphonesimulator swiftc -parse-as-library -target "$(uname -m)-apple-ios17.0-simulator" "$work/App.swift" -o "$app/Check"
plutil -create xml1 "$app/Info.plist"
for pair in CFBundleIdentifier=$bundle CFBundleExecutable=Check CFBundleName=Check CFBundlePackageType=APPL \
  CFBundleVersion=1 CFBundleShortVersionString=1.0 MinimumOSVersion=17.0; do
  plutil -insert "${pair%%=*}" -string "${pair#*=}" "$app/Info.plist"
done
codesign --force --sign - "$app"
launches() { # number of starts recorded by the app
  local data; data=$(xcrun simctl get_app_container "$udid" "$bundle" data) || return 1
  [ "$(wc -l <"$data/Documents/launches" 2>/dev/null | tr -d ' ')" = "$1" ]
}
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$app"
xcrun simctl launch "$udid" "$bundle"
wait_for 60 "the app did not write its file" launches 1
xcrun simctl io "$udid" screenshot "$work/screen.png"
[ -s "$work/screen.png" ] || fail "no screenshot"

step "build and test a project with xcodebuild"
mkdir -p "$work/Package/Sources/Lib" "$work/Package/Tests/LibTests"
cat >"$work/Package/Package.swift" <<'SWIFT'
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "Lib", platforms: [.iOS(.v16)], products: [.library(name: "Lib", targets: ["Lib"])],
                      targets: [.target(name: "Lib"), .testTarget(name: "LibTests", dependencies: ["Lib"])])
SWIFT
echo 'public let answer = 42' >"$work/Package/Sources/Lib/Lib.swift"
cat >"$work/Package/Tests/LibTests/LibTests.swift" <<'SWIFT'
import XCTest
import Lib
final class LibTests: XCTestCase { func testAnswer() { XCTAssertEqual(answer, 42) } }
SWIFT
(cd "$work/Package" && xcodebuild test -quiet -scheme Lib -destination "id=$udid")
find "$HOME/Library/Developer/Xcode/DerivedData" -maxdepth 1 -name 'Package-*' -o -maxdepth 1 -name 'Lib-*' | grep . || fail "no build data on the disk"

step "unplug the disk while the simulator runs"
xcrun simctl bootstatus "$udid" -b
"$bin" mounts flush >/dev/null
sleep 6
scripts/unannounced-pull.sh launchd "$ssd"
unplugged() { ! mount | grep -Fq " on $ssd ("; }
wait_for 30 "the disk is still there after the unplug" unplugged
wait_for 180 "the dead simulator folder was not released" unmounted
explain 4m
if (echo stray >"$devices/stray") 2>/dev/null; then fail "a write reached the internal disk"; fi
if xcrun simctl boot "$udid" 2>"$work/absent"; then fail "a simulator started without the disk"; fi
cat "$work/absent"

step "reconnect and use the same simulator again"
start=$SECONDS
connect
echo "    attached the disk in $((SECONDS - start)) s"
wait_for 180 "the simulator folder did not come back" mounted
listed() { xcrun simctl list devices 2>/dev/null | grep -Fq "$udid"; }
wait_for 60 "the simulator is not listed after reconnecting" listed
wait_for 60 "status is not ready" "$bin" mounts status
# macOS 26 keeps the simulator running on the dead disk, where its data is lost. The agent stops it.
stopped() { xcrun simctl list devices 2>/dev/null | grep -F "$udid" | grep -Fq "(Shutdown)"; }
wait_for 90 "the simulator from before the unplug still runs" stopped
explain 8m
xcrun simctl bootstatus "$udid" -b
xcrun simctl launch "$udid" "$bundle"
wait_for 60 "the app lost its data" launches 2

step "eject the disk while the simulator runs"
"$bin" eject
unmounted || fail "still mounted after eject"
mount | grep -F " on $ssd (" && fail "the disk is still there after eject"
connect
wait_for 180 "the simulator folder did not come back after eject" mounted

step "restore to the internal disk"
"$bin" mounts restore --unload
# This shell still remembers the wrappers that are gone now.
hash -r
grep -q macos-offload "$HOME/.zshrc" && fail "restore left lines in .zshrc"
unmounted || fail "still mounted after restore"
grep -Fxq kept "$devices/$kept/data/Documents/marker" || fail "restore lost data"
wait_for 60 "the simulator is not listed after restore" listed
hdiutil detach -quiet "$ssd"
xcrun simctl bootstatus "$udid" -b
xcrun simctl launch "$udid" "$bundle"
wait_for 60 "the app lost its data after restore" launches 3
xcrun simctl shutdown "$udid"
step "simulator verification passed"
