#!/bin/bash
# Install the published 0.3.3, keep its agent running under launchd and replace the program below it, as
# `brew upgrade` does. Then go on in the two ways a user can: repair at once, or never repair and log in
# again. Files in use must stay in use, nothing may be lost, and the new agent must take over.
#
# It changes the login session and runs an old release, so it only runs on GitHub's own machines.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "This installs an old release and only runs on a GitHub-hosted runner" >&2
  exit 64
fi
# diskutil waits as long as macOS shows a password window for any disk image.
diskutil() { perl -e 'alarm shift; exec @ARGV or die' 120 /usr/sbin/diskutil "$@"; }
new="$PWD/.build/debug/macos-offload"
[ -x "$new" ] || { echo "run swift build first" >&2; exit 66; }
version=0.3.3
label=io.github.rudironsoni.macos-offload.mounts-user
work=$(cd "$(mktemp -d "$RUNNER_TEMP/offload-upgrade.XXXXXXXX")" && pwd -P)
mkdir "$work/tmp"
export TMPDIR="$work/tmp/"
unset MACOS_OFFLOAD_ROOT
writer= asleep= home="$work/none" ssd="$work/none"
step() { echo "==> $* (${SECONDS} s)"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
wait_for() { # seconds, description, command
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@"; do
    [ $SECONDS -lt $end ] || fail "$what"
    sleep 0.2
  done
}
images() { mount | grep -F " on $home/" || true; }
all_mounted() { [ "$(images | wc -l | tr -d ' ')" = 3 ]; }
none_mounted() { [ -z "$(images)" ]; }
connected() { mount | grep -Fq " on $ssd ("; }
gone() { ! connected; }
connect() { hdiutil attach -quiet -nobrowse -owners on -mountpoint "$ssd" "$disk"; }
agent_pid() { launchctl print "gui/$(id -u)/$label" 2>/dev/null | awk '$1 == "pid" { print $3; exit }'; }
running() { [ -n "$(agent_pid)" ]; }
stop_writer() { [ -z "$writer" ] || { kill "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true; writer=; }; }
cleanup() {
  result=$?
  trap - EXIT
  stop_writer
  [ -z "$asleep" ] || kill -CONT "$asleep" 2>/dev/null || true
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  images | sed -E 's/^.* on (.*) \([^(]*$/\1/' | while read -r folder; do hdiutil detach -quiet "$folder" || true; done
  if connected; then hdiutil detach -quiet "$ssd" || result=1; fi
  if [ $result != 0 ]; then
    cat "$work/out" "$home/Library/Logs/"macos-offload-mounts-user.* >&2 2>/dev/null || true
    log show --last 3m --style compact --info --predicate 'subsystem == "io.github.rudironsoni.macos-offload"' | cut -c1-300 | tail -40 >&2 || true
  fi
  exit $result
}
trap cleanup EXIT

step "get the published $version"
name="macos-offload-$version-macos-arm64.tar.gz"
page="https://github.com/rudironsoni/macos-offload/releases/download/v$version"
curl -fsSL --retry 3 -o "$work/$name" "$page/$name"
curl -fsSL --retry 3 -o "$work/$name.sha256" "$page/$name.sha256"
(cd "$work" && shasum -a 256 -c "$name.sha256")
mkdir "$work/old"
tar -xzf "$work/$name" -C "$work/old"
old=$(find "$work/old" -type f -name macos-offload -perm +111 | head -1)
[ -n "$old" ] || fail "no program in the archive"

for way in "repair at once" "log in again"; do
  step "a running $version, then $way"
  place="$work/${way// /-}"
  # 0.3.3 only knew the top of a disk. In a folder below it, it finds no volume ID and stops.
  disk="$place/disk.sparseimage" ssd="$place/SSD" home="$place/home" root="$place/SSD"
  tool="$place/bin/macos-offload"
  mkdir -p "$ssd" "$home" "$place/bin" "$place/Cellar/old" "$place/Cellar/new"
  export HOME="$home" CFFIXED_USER_HOME="$home"
  cp "$old" "$place/Cellar/old/macos-offload"
  cp "$new" "$place/Cellar/new/macos-offload"
  ln -s ../Cellar/old/macos-offload "$tool"
  hdiutil create -quiet -size 3900m -type SPARSE -fs APFS -volname OffloadUpgrade "$disk"
  connect
  offload() { "$tool" "$@" --root "$root" --home "$home" >"$work/out" 2>&1; }
  [ "$("$tool" version | grep -c "$version")" -gt 0 ] || fail "this is not $version"
  offload mounts install --scope user --load || fail "$version does not install"
  wait_for 30 "the agent of $version does not run" running
  all_mounted || fail "$version did not mount its three folders"
  echo "    launchd starts $(plutil -extract ProgramArguments.0 raw "$home/Library/LaunchAgents/$label.plist" | sed "s|$place/||")"
  archives="$home/Library/Developer/Xcode/Archives"
  devices="$home/Library/Developer/CoreSimulator/Devices"
  derived="$home/Library/Developer/Xcode/DerivedData"
  for folder in "$archives" "$devices" "$derived"; do echo kept >"$folder/marker"; done
  intact() { for folder in "$archives" "$devices" "$derived"; do [ "$(cat "$folder/marker" 2>/dev/null)" = kept ] || return 1; done; }
  before=$(images | sort)
  # A program that writes during the whole upgrade. It ends at the first write that fails.
  (exec 3>"$archives/log"; n=0; while n=$((n + 1)); echo $n >&3; do sleep 0.05; done) 2>/dev/null &
  writer=$!
  # A program that hangs is still there, so its writes count.
  written() { wc -l <"$archives/log" | tr -d ' '; }
  more() { [ "$(written)" -gt "$count" ]; }
  still_writes() { count=$(written); wait_for 10 "$1" more; }
  still_writes "the program does not write"

  first=$(agent_pid)
  ln -sfn ../Cellar/new/macos-offload "$tool"
  rm -r "$place/Cellar/old"
  offload mounts status || echo "    status before the repair: $(grep -E 'FAIL|WARN' "$work/out" | head -2 | tr '\n' ' ')"
  [ "$(agent_pid)" = "$first" ] || fail "the old agent ended by itself"

  if [ "$way" = "repair at once" ]; then offload mounts repair --load || fail "repair"
  else launchctl kickstart -k "gui/$(id -u)/$label"; fi
  replaced() { local now; now=$(agent_pid); [ -n "$now" ] && [ "$now" != "$first" ]; }
  wait_for 30 "the new agent does not run" replaced
  # Only the new agent marks an image that is in use.
  # macOS keeps folders at the top of a volume that find may not read.
  image=$(find "$root/Xcode" -maxdepth 3 -name '*.sparsebundle' -type d | grep -i archives | head -1) || true
  [ -n "$image" ] || fail "no archives image on the disk"
  marked() { xattr -p io.github.rudironsoni.macos-offload.in-use "$image" >/dev/null 2>&1; }
  wait_for 30 "the new agent did not take over" marked
  ready() { offload mounts status; }
  [ "$way" != "repair at once" ] || wait_for 30 "status is not ready after the repair" ready
  [ "$(images | sort)" = "$before" ] || fail "a folder was mounted again during the upgrade"
  still_writes "the upgrade stopped a program that was writing"
  intact || fail "files are missing after the upgrade"
  stop_writer

  step "pull the disk and connect it again"
  since=$(date '+%F %T')
  # macOS asks the agent before it detaches, and the agent then closes the images. Nobody asks before a
  # cable is pulled, so the agent must not be able to answer here.
  asleep=$(agent_pid)
  kill -STOP "$asleep"
  hdiutil detach -quiet -force "$ssd" || echo "    hdiutil answered $?"
  wait_for 60 "the disk is still there" gone
  kill -CONT "$asleep"
  asleep=
  wait_for 30 "dead folders were not released" none_mounted
  connect
  wait_for 60 "the folders did not come back" all_mounted
  intact || fail "files are missing after the pull"
  checked() { log show --start "$since" --style compact --predicate 'subsystem == "io.github.rudironsoni.macos-offload"' | grep -Fq "archives was checked, no damage"; }
  wait_for 30 "the new agent did not check the image that was cut off" checked

  step "eject it as Finder does"
  # After a refusal the agent goes on and ejects the disk itself.
  diskutil eject "$ssd" >"$work/out" 2>&1 || wait_for 70 "the disk was not ejected" gone
  connect
  wait_for 60 "the folders did not come back after the eject" all_mounted
  intact || fail "files are missing after the eject"

  if [ "$way" = "log in again" ]; then
    step "repair later"
    offload mounts repair --load || fail "repair"
    wait_for 30 "status is not ready after the repair" ready
    intact || fail "files are missing after the repair"
  fi

  step "uninstall"
  offload mounts uninstall --scope user --unload || fail "uninstall"
  none_mounted || fail "still mounted: $(images)"
  ! running || fail "the agent still runs"
  hdiutil detach -quiet "$ssd"
  rm "$disk"
done
step "upgrade verification passed"
