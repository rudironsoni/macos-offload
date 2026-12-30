#!/bin/bash
# Exercise user mounts only, including the real disk image backend and cleanup.
set -euo pipefail
. "$(dirname "$0")/release-image.sh"
# diskutil waits as long as macOS shows a password window for any disk image.
diskutil() { perl -e 'alarm shift; exec @ARGV or die' 120 /usr/sbin/diskutil "$@"; }
bin="$PWD/.build/debug/macos-offload"
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/offload-ci.XXXXXXXX")
work=$(cd "$work" && pwd -P)
volume="$work/disk"
image="$work/verification.sparseimage"
mkdir "$volume" "$work/home" "$work/tmp"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
unset MACOS_OFFLOAD_ROOT MACOS_OFFLOAD_VERIFY_RUNTIME MACOS_OFFLOAD_VERIFY_DEVICE_TYPE
hdiutil create -quiet -size 10g -type SPARSE -fs APFS -volname OffloadCheck "$image"
hdiutil attach -nobrowse -owners on -mountpoint "$volume" "$image"
cleanup() {
  result=$?
  trap - EXIT
  if ! release "$image"; then
    echo "Temporary image is still attached at $volume" >&2
    exit 1
  fi
  if [ "$result" != 0 ]; then
    echo "Verification failed. Retained $image" >&2
  else
    # The scratch directory was empty and detach succeeded. Remove only our single image.
    rm -f "$image"
  fi
  exit "$result"
}
trap cleanup EXIT
diskutil info -plist "$volume" | plutil -extract MountPoint raw - | grep -Fx "$(cd "$volume" && pwd -P)"
mkdir "$volume/scratch"
"$bin" mounts verify --mode user --scratch-root "$volume/scratch" --home "$HOME"
remaining=$(ls -A "$volume/scratch")
test -z "$remaining"
