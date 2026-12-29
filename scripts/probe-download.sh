#!/bin/bash
# TEMPORARY. Our own download on a Mac without any runtime of that version, and again right after it.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
swift build 2>&1 | tail -1
bin="$PWD/.build/debug/macos-offload"; cd "$RUNNER_TEMP"; mkdir root home; version=$2
sudo xcode-select -s "$1"; xcodebuild -version
drop() { xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[i for i, r in json.load(sys.stdin).items() if r["version"]==sys.argv[1] and "iphonesim" in r["platformIdentifier"] and (len(sys.argv) < 3 or r["build"] != sys.argv[2])])' "$@" | tr ' ' '\n' | while read -r id; do [ -z "$id" ] || xcrun simctl runtime delete "$id"; done; sleep 30; xcrun simctl runtime list | grep '^iOS'; }
get() { echo "=== $* (${SECONDS} s)"; "$bin" xcodes runtime-download "$1" --root "$PWD/root" --home "$PWD/home" >out 2>&1; echo "exit $?"; tr '\r' '\n' <out | grep -vE '[0-9]%|^$' | cut -c1-500; rm -rf root/Xcode/RuntimeInstallers; }
xcrun simctl runtime list | grep '^iOS'
get "iOS $version"
echo "=== none left"; drop "$version"
get "iOS $version"
xcrun simctl runtime list | grep '^iOS'
get "iOS $version"
echo "=== end (${SECONDS} s)"
