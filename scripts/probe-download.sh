#!/bin/bash
# TEMPORARY. What Apple's download command takes and writes, and what goes back to the internal disk.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
xcode=$1 version=$2
cd "$RUNNER_TEMP"; W=$PWD
say() { echo "=== $* (${SECONDS} s)"; }
lim() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }
get() { local d; d=$W/$1; shift; mkdir -p "$d"; echo "--- $*"; lim "${T:-20}" xcodebuild -downloadPlatform iOS -exportPath "$d" "$@" 2>&1 | tr '\r' '\n' | grep -v '^$' | cut -c1-200 | awk '{ last = $0 } NR <= 3 { print } END { print "last: " last }'; }
sudo xcode-select -s "$xcode"; xcodebuild -version
xcrun simctl runtime list | head -30
say "which versions start"
for v in 18.6 26.0 26.2 26.4 26.5 27.0 27.1 27.2 27.3; do get start -buildVersion $v; get start -buildVersion $v -architectureVariant arm64; done
pkill -x xcodebuild; sleep 3
say "a whole arm64 download"; df -h / | tail -1
T=1200 get whole -buildVersion "$version" -architectureVariant arm64
find "$W/whole" -maxdepth 6 -exec ls -ld {} + | cut -c1-260
xcrun simctl runtime list | head -30; df -h / | tail -1
bundle=$(find "$W/whole" -name '*.exportedBundle' | head -1); image=$(find "$W/whole" -name '*.dmg' | head -1)
[ -n "$bundle" ] && find "$bundle" -name '*.plist' -size -20k -exec sh -c 'echo "$1"; plutil -p "$1" | head -40' _ {} \;
hdiutil imageinfo "$image" | grep -E "Format:|Total Bytes"
say "back to the internal disk"
number=$(basename "$bundle" .exportedBundle | awk -F_ '{print $NF}'); echo "number $number"
drop() { xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[r["identifier"] for r in json.load(sys.stdin).values() if r["build"]==sys.argv[1]])' "$number" | tr ' ' '\n' | while read -r id; do [ -z "$id" ] || xcrun simctl runtime delete "$id"; done; sleep 20; xcrun simctl runtime list | grep -F "($number)"; }
for what in "$image" "$bundle"; do drop; echo "--- import $what"; lim 600 xcodebuild -importPlatform "$what" 2>&1 | tail -3; echo "exit ${PIPESTATUS[0]}"; xcrun simctl runtime list | grep -F "($number)"; done
say end
