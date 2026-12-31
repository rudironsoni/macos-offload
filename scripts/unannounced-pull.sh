#!/bin/bash
# Take a test disk away as a pulled cable does: unannounced-pull.sh AGENT MOUNT_POINT [WRITER]
# AGENT is a process ID, or launchd for the agent that launchd runs.
#
# macOS asks the agent before it detaches a disk, also with -force, and the agent then closes its
# images. Nobody asks before a cable is pulled, so the agent sleeps until the disk is gone.
# macOS waits about 10 seconds for it. WRITER is a process that writes to the disk: it sleeps too,
# because with a real cable there is no such time in which programs write and the agent cannot save.
# TAKE_AWAY is another command than hdiutil, for a disk that is no image.
set -euo pipefail
agent=$1 disk=$2 writer=${3:-}
if [ "$agent" = launchd ]; then
  agent=$(launchctl print "gui/$(id -u)/io.github.rudironsoni.macos-offload.mounts-user" | awk '$1 == "pid" { print $3; exit }')
fi
# Without quotes the empty one disappears.
kill -STOP "$agent" $writer
trap 'kill -CONT "$agent" $writer' EXIT
# macOS can answer "busy" although the disk is gone. What counts is that it is gone.
${TAKE_AWAY:-hdiutil detach -quiet -force} "$disk" || echo "    the command answered $?"
end=$((SECONDS + 60))
while mount | grep -Fq " on $disk ("; do
  [ $SECONDS -lt $end ] || { echo "FAILED: the disk is still there after the unplug" >&2; exit 1; }
  sleep 0.2
done
echo "    the disk was gone after $SECONDS s"
