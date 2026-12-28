#!/bin/bash
# Try a real cable pull, or a real sleep, with throwaway files. You pull the cable, this checks the result.
#
#   scripts/try-unplug.sh /Volumes/NAME            pull the cable during writes, then connect it again
#   scripts/try-unplug.sh --sleep /Volumes/NAME    let the Mac sleep, wake it, and check the storage
#
# It uses a new folder on that disk and a temporary home on the Mac. It changes no real folder, no login
# item and no setting.
#
# WARNING: pulling a cable can damage files that OTHER programs are writing to that disk. This script
# cannot protect them. Use a spare APFS disk or USB stick. If you must use your normal disk, make sure
# that you have a backup, and close everything that uses it.
# PULL and PLUG can name commands that replace your hands, and MOST_LOST a limit in seconds. The automatic checks use them.
set -euo pipefail
mode=pull
if [ "${1:-}" = --sleep ]; then mode=sleep; shift; fi
volume=${1:-}
case "$volume" in ""|-*) echo "Usage: $0 [--sleep] /Volumes/NAME" >&2; exit 64 ;; esac
[ -d "$volume" ] || { echo "$volume is not connected" >&2; exit 69; }
volume=$(cd "$volume" && pwd -P)
mount | grep -Fq " on $volume (apfs" || { echo "$volume is not an APFS disk" >&2; exit 64; }
built=${MACOS_OFFLOAD_BIN:-$(command -v macos-offload || true)}
[ -x "$built" ] || { echo "Set MACOS_OFFLOAD_BIN to the macos-offload program" >&2; exit 69; }
work=$(mktemp -d "${TMPDIR:-/tmp}/offload-unplug.XXXXXXXX")
work=$(cd "$work" && pwd -P)
[ "$(stat -f %d "$work")" != "$(stat -f %d "$volume")" ] || { echo "TMPDIR is on that disk" >&2; exit 64; }
# The program itself must stay readable without the disk.
cp "$built" "$work/macos-offload"
bin="$work/macos-offload"
home="$work/home"
folder="$home/Library/Developer/Xcode/Archives"
name="macos-offload-unplug-test.$$"
root="$volume/$name"
mkdir -p "$home" "$work/tmp"
export HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$work/tmp/"
unset MACOS_OFFLOAD_ROOT
agent= writer=
step() { echo "==> $*"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
wait_for() { # seconds, description, command
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@"; do [ $SECONDS -lt $end ] || fail "$what"; sleep 0.2; done
}
mounted() { mount | grep -Fq " on $folder ("; }
unmounted() { ! mounted; }
present() { mount | grep -Fq " on $volume ("; }
absent() { ! present; }
readable() { [ "$(cat "$folder/before" 2>/dev/null)" = kept ]; }
off() { "$bin" "$@" --root "$root" --home "$home"; }
stop() { [ -z "$1" ] || { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }; }
cleanup() {
  result=$?
  trap - EXIT
  stop "$writer"; stop "$agent"
  if [ $result != 0 ]; then
    echo "Kept $work and $root. Look at them, then detach the test image in Disk Utility and delete both." >&2
    tail -20 "$work/agent.log" >&2 2>/dev/null || true
  fi
  exit $result
}
trap cleanup EXIT

mkdir "$root"
step "Set up a throwaway folder on $volume"
off mounts install --only archives >/dev/null
echo kept >"$folder/before"
off mounts flush >/dev/null
# Not through off: then $! is the shell around the function, and the agent outlives it.
"$bin" mounts agent --root "$root" --home "$home" >"$work/agent.log" 2>&1 &
agent=$!
sleep 2
kill -0 "$agent" || fail "the agent ended"

if [ $mode = sleep ]; then
  started=$(date +%s)
  step "Now choose Apple menu > Sleep. Wait 30 seconds, then wake the Mac. Waiting up to 30 minutes."
  slept() { "$bin" mounts status --json --root "$root" --home "$home" 2>/dev/null | grep -q '"recoveredAt"'; }
  wait_for 1800 "the agent recorded no sleep and wake" slept
  wait_for 90 "the storage did not come back after sleep" readable
  step "The storage came back $(($(date +%s) - started)) seconds after the start of this test"
else
  # A new small file five times a second, so that the pull happens during writes.
  ( n=0; while { echo "$n" >"$folder/write-$n"; } 2>/dev/null; do n=$((n + 1)); echo "$n" >"$work/written"; sleep 0.2; done ) &
  writer=$!
  sleep 8
  if [ -n "${PULL:-}" ]; then eval "$PULL"; else
    echo "Programs that use $volume now:"
    lsof -w +f -- "$volume" 2>/dev/null | awk 'NR > 1 { print "  " $1 " (process " $2 ")" }' | sort -u || true
    step "Save your work in those programs. Then pull the cable. Waiting up to 10 minutes."
  fi
  wait_for 600 "the disk is still connected" absent
  step "Disk gone. Checking the Mac"
  wait_for 60 "macOS still shows the dead mount" unmounted
  stop "$writer"; writer=
  [ "$(find "$folder" -mindepth 1 | wc -l | tr -d ' ')" = 0 ] || fail "files landed on the internal disk"
  if (echo stray >"$folder/stray") 2>/dev/null; then fail "a write reached the internal disk"; fi
  step "The folder is locked, and nothing was written to the Mac"
  if [ -n "${PLUG:-}" ]; then eval "$PLUG"; else step "Connect the cable again. Waiting up to 10 minutes."; fi
  wait_for 600 "the disk did not return" present
  wait_for 90 "the storage did not come back" readable
  written=$(cat "$work/written")
  kept=0 damaged=0
  for file in "$folder"/write-*; do
    [ -e "$file" ] || continue
    if [ "$(cat "$file")" = "${file##*write-}" ]; then kept=$((kept + 1)); else damaged=$((damaged + 1)); fi
  done
  step "Reconnected without help. Of $written small files, $kept are whole, $damaged are damaged and $((written - kept - damaged)) are lost"
  tenths=$(((written - kept) * 2))
  echo "    The lost ones are the last $((tenths / 10)).$((tenths % 10)) seconds or so before the pull."
  # The agent flushes every second. Without that, everything since the start is lost.
  [ -z "${MOST_LOST:-}" ] || [ "$tenths" -le $((MOST_LOST * 10)) ] || fail "more than $MOST_LOST seconds are lost"
fi

step "Clean up"
stop "$agent"; agent=
! pgrep -f "$bin mounts agent" >/dev/null || fail "the test agent still runs"
off mounts uninstall --scope user >/dev/null
unmounted || fail "still mounted"
[ "$(basename "$root")" = "$name" ] && rm -rf "${volume:?}/${name:?}" "${work:?}"
step "Passed"
