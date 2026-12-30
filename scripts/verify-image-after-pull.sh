#!/bin/bash
# Pull a disposable disk by force while an image on it is being written, again and again.
# After each pull the image must attach, and fsck must find no damage.
set -euo pipefail
# diskutil waits as long as macOS shows a password window for any disk image.
diskutil() { perl -e 'alarm shift; exec @ARGV or die' 120 /usr/sbin/diskutil "$@"; }
rounds=${ROUNDS:-10}
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/offload-pull.XXXXXXXX")
work=$(cd "$work" && pwd -P)
disk="$work/disk.sparseimage" ssd="$work/SSD" image="$work/SSD/image.sparsebundle" inner="$work/inner"
mkdir "$ssd" "$inner"
writer=
. "$(dirname "$0")/release-image.sh"
cleanup() {
  result=$? line=$1
  trap - EXIT
  [ -z "$writer" ] || kill "$writer" 2>/dev/null || true
  release "$image" -force || result=1
  release "$disk" -force || result=1
  if [ $result = 0 ]; then rm -f "$disk"; else echo "stopped near line $line. Kept $work" >&2; hdiutil info >&2; fi
  exit $result
}
trap 'cleanup $LINENO' EXIT

hdiutil create -quiet -size 10g -type SPARSE -fs APFS -volname OffloadPull "$disk"
hdiutil attach -quiet -nobrowse -owners on -mountpoint "$ssd" "$disk"
hdiutil create -quiet -size 5g -type SPARSEBUNDLE -fs APFS -volname OffloadInner "$image"
damaged=0
for round in $(seq "$rounds"); do
  if ! hdiutil attach -nobrowse -owners on -mountpoint "$inner" "$image" >"$work/attach" 2>&1; then
    echo "round $round: the image does not attach: $(grep -v WARNING "$work/attach" | tail -1)"
    damaged=$((damaged + 1)); break
  fi
  # Small files, renames and deletes change the metadata of the image all the time.
  (
    n=0
    while :; do
      n=$((n + 1))
      mkdir -p "$inner/$((n % 50))" && head -c $((n % 40 * 4096 + 1)) /dev/urandom >"$inner/$((n % 50))/new" \
        && mv "$inner/$((n % 50))/new" "$inner/$((n % 50))/$n" && rm -f "$inner/$((n % 50))/$((n - 100))" || exit 0
    done
  ) 2>/dev/null &
  writer=$!
  sleep "1.$((round * 7 % 10))"
  hdiutil detach -quiet -force "$ssd"
  kill "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true; writer=
  release "$image" -force; release "$disk" -force
  hdiutil attach -quiet -nobrowse -owners on -mountpoint "$ssd" "$disk"
  hdiutil attach -nomount "$image" >/dev/null 2>&1
  device=$(device_of "$image")
  container=$(diskutil list "$device" | awk '/Apple_APFS/ && !found { print $NF; found = 1 }')
  if fsck_apfs -n "/dev/r$container" >"$work/fsck" 2>&1; then echo "round $round: no damage"; else
    echo "round $round: DAMAGED"; tail -5 "$work/fsck"; damaged=$((damaged + 1))
  fi
  release "$image" -force
done
[ $damaged = 0 ] || { echo "FAILED: $damaged damaged" >&2; exit 1; }
echo "==> no damage after $rounds pulls"
