# Sourced. Closes a disk image of a check, and waits up to 20 seconds while macOS is busy with it.
# By device: hdiutil can unmount the volume and still answer "Resource busy" for the disk under it.
device_of() { hdiutil info | awk -v image="$1" '/^image-path/ { own = index($0, image) > 0 } own && !found && /^\/dev\/disk[0-9]+[ \t]/ { print $1; found = 1 }'; }
release() { # image, then options of hdiutil detach. Every device of this image: a pulled disk leaves one behind.
  local image=$1 device said= end=$((SECONDS + 20)); shift
  while device=$(device_of "$image"); [ -n "$device" ]; do
    [ $SECONDS -lt $end ] || { echo "cannot release $image: $said" >&2; return 1; }
    said=$(hdiutil detach "$@" "$device" 2>&1) || sleep 0.5
  done
}
