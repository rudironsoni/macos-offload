#!/bin/bash
# Run the cable-pull test on a disposable disk image, with no hands: scripts/try-unplug.sh does the checks.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
export MACOS_OFFLOAD_BIN="${MACOS_OFFLOAD_BIN:-$here/../.build/debug/macos-offload}"
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/offload-pull.XXXXXXXX")
work=$(cd "$work" && pwd -P)
disk="$work/disk" image="$work/disk.sparseimage"
mkdir "$disk"
hdiutil create -quiet -size 10g -type SPARSE -fs APFS -volname OffloadPull "$image"
attach() { hdiutil attach -quiet -nobrowse -owners on -mountpoint "$disk" "$image"; }
attach
. "$here/release-image.sh"
cleanup() {
  result=$?
  trap - EXIT
  if [ "$result" = 0 ] && release "$image"; then
    # The test removed its own folder, so only the empty disk and its image are left.
    rm -f "$image" && rmdir "$disk" "$work"
  else
    echo "Kept $work. If a disk is still attached there, eject it in Disk Utility first." >&2
    result=1
  fi
  exit "$result"
}
trap cleanup EXIT
export disk image
export here
PULL='"$here/unannounced-pull.sh" "$agent" "$disk" "$writer"' \
PLUG='hdiutil attach -quiet -nobrowse -owners on -mountpoint "$disk" "$image"' \
MOST_LOST=4 \
  bash "$here/try-unplug.sh" "$disk"
