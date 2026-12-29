#!/bin/bash
# TEMPORARY. Why a simulator cannot be created right after the internal runtime was replaced by one in the user's folder.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
cd "$RUNNER_TEMP"; W=$PWD; sudo xcode-select -s /Applications/Xcode_27.2.app
say() { echo "=== $* (${SECONDS} s)"; }
log=$HOME/Library/Logs/CoreSimulator/CoreSimulator.log
id=com.apple.CoreSimulator.SimRuntime.iOS-27-2; folder=$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes
service() { pgrep -lx com.apple.CoreSimulator.CoreSimulatorService || pgrep -lf CoreSimulatorService; }
known() { xcrun simctl list runtimes -j | python3 -c 'import json,sys; [print(" ", r["bundlePath"], r["buildversion"], r["isAvailable"]) for r in json.load(sys.stdin)["runtimes"] if r["identifier"]==sys.argv[1]]' "$id"; }
create() { # how long until it works
  local start=$SECONDS n=0 last=; while :; do n=$((n + 1)); if out=$(xcrun simctl create "try" com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$id" 2>&1); then echo "$1: created after $((SECONDS - start)) s, try $n"; made=$out; return; fi
    [ "$out" = "$last" ] || echo "$out" | sed 's/^/    /'; last=$out; known; [ $((SECONDS - start)) -lt ${2:-120} ] || { echo "$1: NEVER in ${2:-120} s"; return 1; }; sleep 3; done; }
uuid() { xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[i for i, r in json.load(sys.stdin).items() if r["build"]=="24B8117"])'; }
say start; service; known
image=$(xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[r["path"] for r in json.load(sys.stdin).values() if r["build"]=="24B8117"])')
[ ! -d "$image" ] || image=$(find "$image" -name '*.dmg' | head -1)
cp "$image" "$W/Apple.dmg"; ls -l "$W/Apple.dmg"
mkdir -p "$W/m" "$folder"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$W/m" "$W/Apple.dmg"
real=$(find "$W/m/Library/Developer/CoreSimulator/Profiles/Runtimes" -maxdepth 1 -name '*.simruntime' | head -1); echo "$real"
if [ "$1" = delete ]; then say "delete the internal one"; xcrun simctl runtime delete "$(uuid)"; while [ -n "$(uuid)" ]; do sleep 1; done; fi
say known; known; lines=$(wc -l <"$log")
say link; ln -s "$real" "$folder/iOS 27.2.simruntime"
until known | grep -q "$folder"; do sleep 1; done; say listed; known
create first 60 || { say "restart the service"; launchctl kill SIGTERM "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService"; sleep 3; service; known; create restarted 60 || true; }
[ -z "${made:-}" ] || { say boot; perl -e 'alarm shift; exec @ARGV' 400 xcrun simctl bootstatus "$made" -b | tail -3; echo "boot $?"; }
say log; tail -n +"$lines" "$log" | grep -iE '27.2|liblaunch|not avail|path not|error|warn' | grep -v '91016' | cut -c1-900 | head -60
say end
