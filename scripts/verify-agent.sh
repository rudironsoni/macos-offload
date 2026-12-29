#!/bin/bash
# Run the real agent against a disposable disk: attach, unplug by force, reconnect elsewhere, and
# recover from an image that cannot attach at first. Then eject it the way Finder does, with programs
# and other listeners in the way. Everything is in temporary folders.
#
# By default the agent is a child of this script. With --load, launchd runs it, and the script also
# checks restarts and Ctrl-C during a repair. That is for disposable CI machines only.
set -euo pipefail
# diskutil waits as long as macOS shows a password window for any disk image.
diskutil() { perl -e 'alarm shift; exec @ARGV or die' 120 /usr/sbin/diskutil "$@"; }
load=0
if [ "${1:-}" = --load ]; then
  [ "${GITHUB_ACTIONS:-}" = true ] || { echo "--load changes the login session and runs in CI only" >&2; exit 64; }
  load=1
fi
bin="$PWD/.build/debug/macos-offload"
label=io.github.rudironsoni.macos-offload.mounts-user
broken_seconds=${BROKEN_SECONDS:-4}
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/offload-agent.XXXXXXXX")
work=$(cd "$work" && pwd -P)
disk="$work/disk.sparseimage"
first="$work/SSD"
second="$work/SSD 1"
root="$first/offload"
home="$work/home"
archives="$home/Library/Developer/Xcode/Archives"
parts=archives,derived-data,previews,device-support,device-support-watchos,device-support-tvos,device-support-visionos,test-devices
all=$(tr , '\n' <<<"$parts" | grep -c .)
mkdir -p "$first" "$second" "$home" "$work/tmp"
export HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$work/tmp/"
unset MACOS_OFFLOAD_ROOT
agent=
helper=
step() { echo "==> $* (${SECONDS} s)"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
wait_for() { # seconds, description, command
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@"; do
    [ $SECONDS -lt $end ] || fail "$what"
    sleep 0.2
  done
}
mounted() { mount | grep -Fq " on $archives ("; }
unmounted() { ! mounted; }
readable() { [ "$(cat "$archives/marker" 2>/dev/null)" = kept ]; }
count() { mount | grep -Fc " on $home/" || true; }
all_mounted() { [ "$(count)" = "$all" ] && readable; }
none_mounted() { [ "$(count)" = 0 ]; }
all_but_one_closed() { [ "$(count)" = 1 ]; }
connected() { mount | grep -Fq " on $first ("; }
gone() { ! connected; }
connect() { hdiutil attach -quiet -nobrowse -owners on -mountpoint "$1" "$disk"; }
# macOS can answer "busy" although the disk is gone. What counts is that it is gone.
pull() {
  hdiutil detach -quiet -force "$1" || echo "    hdiutil answered $?"
  absent() { ! mount | grep -Fq " on $1 ("; }
  wait_for 30 "the disk is still there after the unplug" absent "$1"
}
agent_pid() { launchctl print "gui/$(id -u)/$label" 2>/dev/null | awk '$1 == "pid" { print $3; exit }'; }
running() { [ -n "$(agent_pid)" ]; }
stopped() { ! running; }
start_agent() { # environment for the agent
  env "$@" "$bin" mounts agent --root "$root" --home "$home" >>"$work/agent.log" 2>&1 &
  agent=$!
}
# The agent logs how long macOS waited for each of its answers.
answers() { # since when, pid
  sleep 1
  log show --start "$1" --style compact --info --predicate "processID == $2 AND eventMessage BEGINSWITH 'eject answer'" | sed -n 's/.*eject answer: /    /p'
}
# Prints what diskutil says when it fails.
eject() { local start=$SECONDS; diskutil eject "$first" >"$work/eject" 2>&1 && return; sed 's/^/    /' "$work/eject"; echo "    after $((SECONDS - start)) s"; return 1; }
stop_helper() { [ -z "$helper" ] || { kill -9 "$helper" 2>/dev/null || true; wait "$helper" 2>/dev/null || true; helper=; }; }
stop_agent() {
  if [ $load = 1 ]; then launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  elif [ -n "$agent" ]; then kill "$agent" 2>/dev/null || true; kill -CONT "$agent" 2>/dev/null || true; wait "$agent" 2>/dev/null || true; agent=; fi
}
# After a failure: is the image damaged, or did macOS not let go of it?
examine() {
  echo "--- attached images"; hdiutil info
  local image device
  image=$(find "$first/offload" "$second/offload" "$work/edit/offload" -maxdepth 4 -name '*.sparsebundle' -type d 2>/dev/null | grep -i archives | head -1)
  [ -n "$image" ] || { echo "the disk is not mounted"; return; }
  echo "--- $image"; ls -la "$image"
  hdiutil attach -nomount "$image" || return 0
  device=$(hdiutil info | awk -v image="$image" '/^image-path/ { own = index($0, image) } own && !found && /^\/dev\/disk[0-9]+[ \t]/ { print $1; found = 1 }')
  diskutil list "$device" || true
  for container in $(diskutil list "$device" | awk '/Apple_APFS/ { print $NF }'); do fsck_apfs -n "/dev/r$container" || true; done
  hdiutil detach "$device" || true
}
cleanup() {
  result=$?
  trap - EXIT
  stop_agent
  stop_helper
  [ $result = 0 ] || examine >&2 || true
  mount | sed -n "s|^/dev/[^ ]* on \($home/.*\) (.*|\1|p" | while read -r folder; do hdiutil detach -quiet "$folder" || true; done
  for folder in "$first" "$second" "$work/edit" "$work/copy"; do
    if mount | grep -Fq " on $folder ("; then hdiutil detach -quiet "$folder" || result=1; fi
  done
  if [ $result = 0 ]; then rm -f "$disk" "$work/copy.sparseimage"; else
    echo "Kept $work" >&2
    log show --last 3m --style compact --info --predicate 'subsystem == "io.github.rudironsoni.macos-offload"' >&2 || true
    cat "$home/Library/Application Support/macos-offload/mount-state.json" >&2 || true
    cat "$work/agent.log" "$home/Library/Logs/"macos-offload-mounts-user.* 2>/dev/null >&2 || true
  fi
  exit $result
}
trap cleanup EXIT

# Too small for the free-space reserve, which would write 2 GB.
hdiutil create -quiet -size 3900m -type SPARSE -fs APFS -volname OffloadAgent "$disk"
connect "$first"
mkdir "$root"
"$bin" mounts install --only $parts --root "$root" --home "$home" >/dev/null
echo kept >"$archives/marker"
"$bin" mounts flush --root "$root" --home "$home" >/dev/null

if [ $load = 1 ]; then
  step "launchd runs the agent"
  "$bin" mounts repair --load --root "$root" --home "$home" >/dev/null
  wait_for 10 "agent did not start" running
  ready() { "$bin" mounts status --verbose --root "$root" --home "$home" >"$work/status" 2>&1 && grep -q "PASS Mount agent is running" "$work/status"; }
  wait_for 20 "status does not report a running agent" ready
  step "launchd restarts a killed agent"
  old=$(agent_pid); kill -9 "$old"
  restarted() { local new; new=$(agent_pid); [ -n "$new" ] && [ "$new" != "$old" ]; }
  wait_for 30 "agent did not restart" restarted
  step "Ctrl-C during a repair leaves the agent running"
  for delay in 0.2 0.5 1 1.5 2; do
    # A background job of a script ignores SIGINT, so start it from Python with the default action.
    python3 - "$delay" "$bin" mounts repair --load --root "$root" --home "$home" <<'PY'
import signal, subprocess, sys, time
child = subprocess.Popen(sys.argv[2:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
time.sleep(float(sys.argv[1])); child.send_signal(signal.SIGINT); child.wait(60)
PY
    wait_for 15 "agent is off after Ctrl-C at $delay s" running
  done
else
  step "the agent runs as a child process"
  start_agent
  sleep 1
  kill -0 "$agent" || fail "agent ended"
fi

step "a plain eject 10 times with $all components"
refused=0
since=$(date '+%Y-%m-%d %H:%M:%S')
for round in 1 2 3 4 5 6 7 8 9 10; do
  echo "$round" >"$archives/round"
  started=$SECONDS
  # After a refusal the agent goes on and ejects the disk itself.
  eject || { refused=$((refused + 1)); wait_for 70 "round $round: the disk was not ejected" gone; }
  gone || fail "round $round: still connected"
  [ "$(count)" = 0 ] || fail "round $round: images are still mounted"
  echo "    round $round: $((SECONDS - started)) s"
  [ "$round" != 10 ] || cp -c "$disk" "$work/copy.sparseimage" 2>/dev/null || cp "$disk" "$work/copy.sparseimage"
  connect "$first"
  wait_for 60 "round $round: not everything came back" all_mounted
  [ "$(cat "$archives/round")" = "$round" ] || fail "round $round: the last write is lost"
done
echo "    diskutil was refused $refused times"
answers "$since" "$([ $load = 1 ] && agent_pid || echo "$agent")"

step "the time of an answer as a Background process, to compare with the Standard one above"
restart_as() { # Standard or Background
  if [ $load = 0 ]; then
    stop_agent
    if [ "$1" = Standard ]; then start_agent; else start_agent taskpolicy -b; fi
    return
  fi
  local plist="$home/Library/LaunchAgents/$label.plist"
  stop_agent
  wait_for 30 "the agent does not end" stopped
  plutil -replace ProcessType -string "$1" "$plist"
  wait_for 30 "launchd does not take the agent" launchctl bootstrap "gui/$(id -u)" "$plist"
  wait_for 30 "the agent did not start" running
}
restart_as Background
wait_for 60 "not everything is mounted" all_mounted
sleep 2
since=$(date '+%Y-%m-%d %H:%M:%S')
for round in 1 2 3; do
  eject || wait_for 70 "round $round: the disk was not ejected" gone
  connect "$first"
  wait_for 60 "round $round: not everything came back" all_mounted
done
answers "$since" "$([ $load = 1 ] && agent_pid || echo "$agent")"
restart_as Standard
wait_for 60 "not everything is mounted" all_mounted

step "the eject command works 10 times next to the agent"
for round in 1 2 3 4 5 6 7 8 9 10; do
  "$bin" eject --root "$root" --home "$home" >"$work/eject" 2>&1 || { cat "$work/eject"; fail "round $round: the eject command failed"; }
  gone || fail "round $round: still connected"
  connect "$first"
  wait_for 60 "round $round: not everything came back" all_mounted
done

step "an ejected copy of the disk changes nothing"
mkdir "$work/copy"
before=$(mount | grep -F " on $home/" | sort)
hdiutil attach -quiet -nobrowse -owners on -mountpoint "$work/copy" "$work/copy.sparseimage"
sleep 3
diskutil eject "$work/copy"
sleep 2
[ "$(mount | grep -F " on $home/" | sort)" = "$before" ] || fail "the copy changed the mounts"
all_mounted || fail "the copy changed something"

step "a program with a file open"
sleep 300 <"$archives/marker" &
helper=$!
if eject; then fail "the disk was ejected under a program"; fi
all_mounted || fail "something was closed"
stop_helper
eject || wait_for 70 "not ejected after the program left" gone
connect "$first"
wait_for 60 "not everything came back" all_mounted

swiftc -o "$work/second-listener" scripts/second-listener.swift
listen() {
  : >"$work/listener"
  "$work/second-listener" "$(mount | sed -n "s|^/dev/\([^ ]*\) on $first (.*|\1|p")" "$1" >"$work/listener" 2>&1 &
  helper=$!
  wait_for 10 "the second listener did not start" grep -q ready "$work/listener"
}
step "a second listener that refuses"
listen refuse
if eject; then fail "the second listener was not asked"; fi
wait_for 40 "not everything came back" all_mounted
connected || fail "the disk is gone"

step "a plain eject right after an eject command that was refused"
if "$bin" eject --root "$root" --home "$home" >"$work/eject" 2>&1; then fail "the second listener was not asked"; fi
grep -q "Everything is mounted again" "$work/eject" || { cat "$work/eject"; fail "the command left something closed"; }
stop_helper
eject || wait_for 10 "not ejected after the command failed" gone
connect "$first"
wait_for 60 "not everything came back" all_mounted

step "a second listener that never answers"
listen hang
eject || wait_for 70 "not ejected next to a listener that hangs" gone
[ "$(count)" = 0 ] || fail "images came back before the disk was gone"
stop_helper
connect "$first"
wait_for 60 "not everything came back" all_mounted

if [ $load = 0 ]; then
  # Without the flush timer only the event itself can save the write.
  stop_agent
  start_agent MACOS_OFFLOAD_FLUSH_SECONDS=0
  wait_for 30 "not everything is mounted" all_mounted
  sleep 2
  step "a forced unmount saves the last write"
  device=$(mount | sed -n "s|^/dev/\([^ ]*\) on $first (.*|\1|p")
  echo forced >"$archives/last"
  diskutil unmount force "$first" || true
  wait_for 30 "still mounted" gone
  # A dead mount still shows its files.
  wait_for 30 "dead mounts were not released" none_mounted
  diskutil mount -mountPoint "$first" "$device" >/dev/null
  wait_for 60 "not everything came back" all_mounted
  [ "$(cat "$archives/last")" = forced ] || fail "the last write is lost"

  step "a forced unmount saves the last write also with a program in the way"
  sleep 300 <"$archives/marker" &
  helper=$!
  echo busy >"$archives/last"
  diskutil unmount force "$first" || true
  wait_for 30 "still mounted" gone
  # A dead mount still shows its files.
  wait_for 30 "dead mounts were not released" none_mounted
  stop_helper
  diskutil mount -mountPoint "$first" "$device" >/dev/null
  wait_for 60 "not everything came back" all_mounted
  [ "$(cat "$archives/last")" = busy ] || fail "the last write is lost"

  step "images that are attached and not mounted"
  stop_agent
  diskutil unmount "$archives" >/dev/null
  start_agent MACOS_OFFLOAD_FLUSH_SECONDS=0
  wait_for 60 "the image was not mounted again" all_mounted
  # The agent sees the request and the images at the same moment.
  kill -STOP "$agent"
  diskutil unmount "$archives" >/dev/null
  diskutil eject "$first" >"$work/eject" 2>&1 &
  ejecting=$!
  sleep 0.5
  kill -CONT "$agent"
  wait "$ejecting" || { sed 's/^/    /' "$work/eject"; wait_for 70 "not ejected" gone; }
  connect "$first"
  wait_for 60 "not everything came back" all_mounted

  step "SIGTERM saves the last write and detaches nothing"
  echo term >"$archives/last"
  kill -TERM "$agent"
  code=0; wait "$agent" || code=$?; agent=
  [ $code = 0 ] || fail "the agent ended with $code"
  [ "$(count)" = "$all" ] || fail "the agent detached images"
  pull "$first"
  connect "$first"
  start_agent
  wait_for 60 "not everything came back" all_mounted
  [ "$(cat "$archives/last")" = term ] || fail "the last write is lost"
fi

# The images close within a few milliseconds of each other. For the moment between, one image is kept
# open by a program with the name of this tool, which the agent does not count as in the way.
for moment in "before the images close" "with one image left" "after the images closed"; do
  step "an agent that is killed during an eject, $moment"
  [ $load = 0 ] || agent=$(agent_pid)
  if [ "$moment" = "with one image left" ]; then
    (exec -a macos-offload sleep 300) <"$archives/marker" &
    helper=$!
  fi
  diskutil eject "$first" >"$work/eject" 2>&1 &
  ejecting=$!
  if [ "$moment" = "before the images close" ]; then sleep 0.1
  elif [ "$moment" = "with one image left" ]; then wait_for 6 "the other images were not closed" all_but_one_closed
  else for _ in $(seq 1 500); do [ "$(count)" = "$all" ] || break; done; fi
  kill -STOP "$agent"
  left=$(count)
  kill -0 "$ejecting" 2>/dev/null || fail "the agent had already answered"
  kill -9 "$agent"
  echo "    killed with $left of $all mounted, before it answered"
  if [ "$moment" = "before the images close" ]; then [ "$left" = "$all" ] || fail "the images were closed already"
  elif [ "$moment" = "with one image left" ]; then [ "$left" = 1 ] || fail "not exactly one image was left"
  else [ "$left" -lt "$all" ] || fail "no image was closed"; fi
  wait "$ejecting" || sed 's/^/    /' "$work/eject"
  stop_helper
  if [ $load = 0 ]; then wait "$agent" 2>/dev/null || true; start_agent; else agent=; fi
  connected || connect "$first"
  wait_for 60 "not everything came back" all_mounted
  readable || fail "the data is gone"
  eject || wait_for 70 "not ejected after the restart" gone
  connect "$first"
  wait_for 60 "not everything came back" all_mounted
done

step "unplug without a word to the agent"
scripts/unannounced-pull.sh "$([ $load = 1 ] && echo launchd || echo "$agent")" "$first"
wait_for 30 "dead mount was not released" unmounted
if (echo stray >"$archives/stray") 2>/dev/null; then fail "a write reached the internal disk"; fi

step "reconnect at another mount point"
connect "$second"
wait_for 30 "agent did not reconnect" readable

step "reconnect with an image that cannot attach for $broken_seconds s"
pull "$second"
wait_for 30 "dead mount was not released" unmounted
# Break the image while the agent is paused, because it can attach the image from here too.
[ $load = 0 ] || agent=$(agent_pid)
kill -STOP "$agent"
mkdir "$work/edit"
hdiutil attach -quiet -nobrowse -owners on -mountpoint "$work/edit" "$disk"
# macOS keeps folders at the top of the volume that find may not read.
image=$(find "$work/edit/offload" -maxdepth 4 -name '*.sparsebundle' -type d | grep -i archives)
relative=${image#"$work/edit/"}
mv "$image/token" "$image/token.off" 2>/dev/null || true
mv "$image/Info.plist" "$image/Info.plist.off"
kill -CONT "$agent"
sleep "$broken_seconds"
mounted && fail "a broken image was mounted"
mv "$work/edit/$relative/Info.plist.off" "$work/edit/$relative/Info.plist"
[ ! -e "$work/edit/$relative/token.off" ] || mv "$work/edit/$relative/token.off" "$work/edit/$relative/token"
wait_for 45 "agent gave up on the image" readable

size=$(du -ch "$disk" "$work/copy.sparseimage" | tail -1 | cut -f1)
step "uninstall"
unload=
if [ $load = 1 ]; then unload=--unload; else stop_agent; fi
"$bin" mounts uninstall --scope user $unload --root "$root" --home "$home" >/dev/null
[ $load = 0 ] || ! running || fail "the agent still runs"
unmounted || fail "still mounted"
hdiutil detach -quiet "$work/edit"
echo "    test data: $size"
step "agent verification passed"
