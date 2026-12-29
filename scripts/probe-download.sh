#!/bin/bash
# TEMPORARY. Which request gets the normal runtime when an iPhone has one of its own with the same version.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || exit 64
cd "$RUNNER_TEMP"; W=$PWD
get() {
  local d=$W/export; rm -rf "$d"; mkdir "$d"; echo "=== $* (${SECONDS} s)"
  perl -e 'alarm shift; exec @ARGV or die' 900 xcodebuild -downloadPlatform iOS -exportPath "$d" "$@" >"$W/out" 2>&1; echo "exit $?"
  tr '\r' '\n' <"$W/out" | grep -v '^$' | grep -vE '[0-9]%' | cut -c1-300 | tail -8
  find "$d" -maxdepth 3 \( -name '*.dmg' -o -name '*Bundle' \) -exec ls -ld {} + | awk '{ print $5, $NF }'
  find "$d" -name ExportedMetadata.plist -exec plutil -p {} \;
}
sudo xcode-select -s /Applications/Xcode_27.2.app; xcodebuild -version; df -h / | tail -1
xcrun simctl runtime list; xcrun simctl runtime match list
xcrun simctl runtime list -j | python3 -c 'import json,sys; [print({k: r.get(k) for k in ("build","version","runtimeIdentifier","platformIdentifier","supportedArchitectures")}) for r in json.load(sys.stdin).values()]'
get -buildVersion 24B8117 -architectureVariant arm64
get -buildVersion 24B8117
get -buildVersion 27.2 -architectureVariant arm64
get -buildVersion 27.2 -architectureVariant universal
get -architectureVariant arm64
echo "=== without the runtime of the one iPhone (${SECONDS} s)"
xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[r["identifier"] for r in json.load(sys.stdin).values() if r["build"]=="24B91016s"])' | xargs -n1 xcrun simctl runtime delete; sleep 30
get -buildVersion 27.2 -architectureVariant arm64
xcrun simctl runtime list; df -h / | tail -1
echo "=== without both, by build number"
xcrun simctl runtime list -j | python3 -c 'import json,sys; print(*[r["identifier"] for r in json.load(sys.stdin).values() if r["version"]=="27.2"])' | xargs -n1 xcrun simctl runtime delete; sleep 30
get -buildVersion 24B8117 -architectureVariant arm64
xcrun simctl runtime list; echo "=== end (${SECONDS} s)"
