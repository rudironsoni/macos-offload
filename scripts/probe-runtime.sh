#!/bin/bash
# TEMPORARY. Finds out what Xcode needs before it builds for a runtime in the home folder.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
xcode=$1 version=$2
cd "$RUNNER_TEMP"; W=$PWD; mkdir -p out P/Sources/Lab M
say() { echo "=== $* (${SECONDS} s)"; }
lim() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }
sudo xcode-select -s "$xcode"; xcodebuild -version; sw_vers -productVersion
defaults read /Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/Info CFBundleVersion
printf '// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: "Lab", platforms: [.iOS(.v15)], products: [.library(name: "Lab", targets: ["Lab"])], targets: [.target(name: "Lab")])\n' >P/Package.swift
echo 'import UIKit; public let lab = UIDevice.current.name' >P/Sources/Lab/Lab.swift
n=0
dest() { n=$((n + 1)); local t=$SECONDS; (cd P && lim 200 xcodebuild -scheme Lab -showdestinations ${1:-} ${2:-}) >out/dest$n.txt 2>&1; echo "dest$n exit $? after $((SECONDS - t)) s"; grep -E 'platform:iOS|not installed|imeout|neligible' out/dest$n.txt | sed -E 's/, id:[^,]*//' | sort | uniq -c | cut -c1-330 | head -30; }
build() { n=$((n + 1)); local t=$SECONDS; (cd P && lim 400 xcodebuild -quiet -scheme Lab -destination "$1" ${2:-} ${3:-} -derivedDataPath "$W/DD" clean build) >out/build$n.txt 2>&1; echo "build$n [$*] exit $? after $((SECONDS - t)) s"; tail -n 14 out/build$n.txt | cut -c1-330; }
xcrun simctl runtime list -j >r.json
python3 - "$version" <<'P' >pick
import json,sys
d=json.load(open('r.json')); ios=[r for r in d.values() if r['version'].startswith(sys.argv[1]) and '.iOS-' in r['runtimeIdentifier']]
ios.sort(key=lambda r: r['runtimeIdentifier'].count('-')); print(ios[0]['path']); print(ios[0]['runtimeIdentifier']); print(' '.join(r['identifier'] for r in ios if r['build']==ios[0]['build'])); print(ios[0]['build'])
P
cat pick; image=$(sed -n 1p pick) name=$(sed -n 2p pick) ids=$(sed -n 3p pick) number=$(sed -n 4p pick)
say "baseline with the internal runtime"
kind=$(xcrun simctl list runtimes -j | python3 -c 'import json,sys; print([[t["identifier"] for t in r["supportedDeviceTypes"] if t["productFamily"]=="iPhone"][0] for r in json.load(sys.stdin)["runtimes"] if r["identifier"]==sys.argv[1]][0])' "$name")
u=$(xcrun simctl create probe "$kind" "$name"); echo "$kind $u"
dest; build "platform=iOS Simulator,id=$u"
say "copy and delete"; [ ! -d "$image" ] || { find "$image" -maxdepth 4 -exec ls -ld {} +; image=$(find "$image" -name '*.dmg' -type f | head -1); }; ls -l "$image"; cp "$image" Apple.dmg; hdiutil imageinfo Apple.dmg | grep -E "Format:|Total Bytes"
for id in $ids; do xcrun simctl runtime delete "$id"; done
for i in $(seq 60); do xcrun simctl runtime list | grep -qF "($number)" || break; sleep 2; done
xcrun simctl runtime list | head -20
R=$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes; mkdir -p "$R"
hdiutil attach -quiet -readonly -nobrowse -owners off -mountpoint "$W/M" Apple.dmg
B=$(ls -d M/Library/Developer/CoreSimulator/Profiles/Runtimes/*.simruntime); ln -sfn "$W/$B" "$R/$(basename "$B")"
for i in $(seq 30); do xcrun simctl list runtimes | grep -F "$name" && break; sleep 1; done
xcrun simctl list devices | grep "$u"
say "linked"; dest
build "platform=iOS Simulator,id=$u" -destination-timeout 180
log show --last 4m --style compact --info --debug --predicate 'process == "xcodebuild"' >out/log1.txt 2>&1
build "generic/platform=iOS Simulator"
say "restart the service"; launchctl kickstart -k "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService" || pkill -x com.apple.CoreSimulator.CoreSimulatorService
sleep 5; xcrun simctl list runtimes | grep -F "$name"; dest; build "platform=iOS Simulator,id=$u"
say "match the SDK with this build"; sdk=$(xcrun --sdk iphoneos --show-sdk-version | cut -d. -f1,2); xcrun simctl runtime match set "iphoneos$sdk" "$number"; xcrun simctl runtime match list | grep -A8 iphoneos
dest; build "platform=iOS Simulator,id=$u"
say "first launch"; xcodebuild -checkFirstLaunchStatus; echo "status $?"; xcodebuild -showComponent iOS 2>&1 | head
say "boot"; lim 500 xcrun simctl bootstatus "$u" -b | tail -2; dest; build "platform=iOS Simulator,id=$u"
xcrun simctl shutdown "$u"; sleep 5
cp "$HOME/Library/Logs/CoreSimulator/CoreSimulator.log" out/ 2>/dev/null
say "who keeps the image"; ps -axo pid,ppid,user,comm | grep -iE 'SimLaunchHost|update_dyld|CoreSimulator' | tee out/ps.txt
sudo lsof +f -- "$W/M" 2>/dev/null | awk '{print $1,$2,$3}' | sort | uniq -c
for i in $(seq 60); do diskutil eject "$W/M" >out/eject.txt 2>&1 && { echo "ejected after $((i * 3)) s"; break; }; sleep 3; done; cat out/eject.txt
say end
