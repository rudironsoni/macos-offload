#!/bin/bash
# TEMPORARY. Finds out what Xcode needs before it builds for a runtime in the home folder.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
cd "$RUNNER_TEMP"; W=$PWD
say() { echo "=== $* (${SECONDS} s)"; }
lim() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }
sudo xcode-select -s "$(ls -d /Applications/Xcode_26*.app | sort -V | tail -1)" ; xcodebuild -version
mkdir -p P/Sources/Lab
printf '// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: "Lab", platforms: [.iOS(.v15)], products: [.library(name: "Lab", targets: ["Lab"])], targets: [.target(name: "Lab")])\n' >P/Package.swift
echo 'import UIKit; public let lab = UIDevice.current.name' >P/Sources/Lab/Lab.swift
dest() { (cd P && lim 100 xcodebuild -scheme Lab -showdestinations 2>&1 | grep -E 'platform:iOS|not installed' | cut -c1-200 | sort | uniq | head -4); }
say "SDK and matching"; xcodebuild -showsdks | grep -i iphone; xcrun simctl runtime match list | grep -A8 -i iphoneos
say "destinations before"; dest
say "which download starts"
for v in "-buildVersion 26.5" "-buildVersion 23F77" "-buildVersion 26.5 -architectureVariant universal" "-buildVersion 26.5 -architectureVariant arm64" ""; do
  mkdir -p "$W/dl"; echo "--- [$v]"; lim 25 xcodebuild -downloadPlatform iOS -exportPath "$W/dl" $v 2>&1 | tr '\r' '\n' | grep -v '^$' | cut -c1-160 | (head -3; tail -1); ls "$W/dl"
done
pkill -x xcodebuild; sleep 2
xcrun simctl runtime list -j >r.json
python3 - <<'P' >pick
import json
d=json.load(open('r.json')); ios=[r for r in d.values() if 'iOS-26' in r['runtimeIdentifier'] ]
new=max(ios,key=lambda r:[int(x) for x in r['version'].split('.')])
print(new['path']); print(new['identifier']); print(new['runtimeIdentifier']); print(' '.join(r['identifier'] for r in ios if r is not new))
P
image=$(sed -n 1p pick) id=$(sed -n 2p pick) name=$(sed -n 3p pick)
say "copy $image"; cp "$image" Apple.dmg
say "delete only the runtime that matches the SDK"; xcrun simctl runtime delete "$id"
for i in $(seq 60); do xcrun simctl runtime list | grep -q "$id" || break; sleep 2; done
say "destinations without it"; dest
R=$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes; mkdir -p "$R" M
link() { hdiutil attach -quiet -readonly -nobrowse -owners off -mountpoint "$W/M" Apple.dmg; B=$(ls -d M/Library/Developer/CoreSimulator/Profiles/Runtimes/*.simruntime); ln -sfn "$W/$B" "$R/$(basename "$B")"; }
link
say "linked"; for i in 1 2 3 4 5 6; do xcrun simctl list runtimes | grep "iOS"; echo "-- $(dest)"; sleep 20; done
xcrun simctl runtime match list | grep -A8 -i iphoneos
say "restart the service"; launchctl kickstart -k "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService" || launchctl kickstart -k "gui/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService"; launchctl list | grep -i CoreSimulator
for i in 1 2 3; do xcrun simctl list runtimes | grep "iOS"; echo "-- $(dest)"; sleep 15; done
u=$(xcrun simctl create probe "iPhone 17" "$name") || u=$(xcrun simctl create probe "iPhone 11" "$name")
build() { (cd P && lim 240 xcodebuild -quiet -scheme Lab -destination "$1" -derivedDataPath "$W/DD" ${2:-} clean build 2>&1 | grep -vE 'platform:' | tail -5; echo "build [$1 ${2:-}] ${PIPESTATUS[0]}"); }
say "builds"; build "platform=iOS Simulator,id=$u"; build "generic/platform=iOS Simulator"
(cd P && lim 200 xcodebuild -quiet -scheme Lab -sdk iphonesimulator -derivedDataPath "$W/DD2" build 2>&1 | grep -v platform: | tail -4; echo "sdk ${PIPESTATUS[0]}")
say "log"; log show --last 6m --style compact --predicate 'process == "xcodebuild" AND (eventMessage CONTAINS[c] "platform" OR eventMessage CONTAINS[c] "runtime")' 2>/dev/null | cut -c1-300 | sort -u -k5 | head -40
say "boot"; lim 400 xcrun simctl bootstatus "$u" -b | tail -2; xcrun simctl shutdown "$u"
say "who keeps the image"; rm "$R"/*; for i in 1 2 3 4 5 6; do hdiutil detach M 2>&1 && break; sleep 3; done
sudo lsof +fg "$W/M" 2>/dev/null | awk '{print $1,$2,$NF}' | sort | uniq | head; ps -axo pid,comm | grep -i SimLaunchHost
if mount | grep -q "$W/M"; then pkill -TERM -f SimLaunchHost; sleep 1; hdiutil detach M; fi
say "after deleting all iOS runtimes"; for o in $(sed -n 4p pick); do xcrun simctl runtime delete "$o"; done; sleep 20; link
for i in 1 2 3 4; do xcrun simctl list runtimes | grep "iOS"; echo "-- $(dest)"; sleep 20; done
say "after a restart"; pkill -f CoreSimulatorService; sleep 3; for i in 1 2; do echo "-- $(dest)"; sleep 10; done; build "platform=iOS Simulator,id=$u"
say end
