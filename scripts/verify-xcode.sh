#!/bin/bash
# Use a real Xcode (app) or a real Apple simulator runtime (runtime) from the external disk: copy it
# there, build or start a simulator with it, pull the disk meanwhile, reconnect and use it again.
#
# VOLUME=1: the pretend SSD is a second volume of the internal disk, not a disk image. The image with the
# runtime then lies on a disk directly, as on a real SSD, and not inside another image.
#
# It changes the home folder of the machine it runs on, so it only runs on GitHub's own machines.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "This changes the real home folder and only runs on a GitHub-hosted runner" >&2
  exit 64
fi
part=${1:-}
case "$part" in app|runtime) ;; *) echo "usage: verify-xcode.sh app|runtime" >&2; exit 64 ;; esac
bin="$PWD/.build/debug/macos-offload"
work=$(cd "$(mktemp -d "$RUNNER_TEMP/offload-xcode.XXXXXXXX")" && pwd -P)
disk="$work/disk.sparseimage" ssd="$work/SSD" root="$work/SSD/offload"
mkdir -p "$ssd"
# Goes on to show the rest too. The job fails at the end.
problems=0
problem() { problems=$((problems + 1)); echo "PROBLEM $problems: $*"; }
step() { echo "==> $* (${SECONDS}s)"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
wait_for() { # seconds, description, command
  local start=$SECONDS end=$((SECONDS + $1)) what=$2; shift 2
  until "$@"; do [ $SECONDS -lt $end ] || fail "$what"; sleep 1; done
  echo "    waited $((SECONDS - start)) s, or else: $what"
}
# Ends a command that hangs, and says so with 142.
limited() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }
# Not with hdiutil: on macOS 26 and 27 its images answer one read at a time, unlike any SSD.
connect() {
  if [ -n "${VOLUME:-}" ]; then sudo diskutil mount -mountPoint "$ssd" "$disk"
  else diskutil image attach --nobrowse --mountOptions owners --mountPoint "$ssd" "$disk" >/dev/null; fi
}
connected() { mount | grep -Fq " on $ssd ("; }
unplugged() { ! connected; }
pull() {
  if [ -n "${VOLUME:-}" ]; then export TAKE_AWAY="sudo diskutil unmount force"; fi
  scripts/unannounced-pull.sh launchd "$ssd"
}
# Slow, or stuck: every minute the busiest programs, the memory, and whether macOS makes the library cache.
# Nothing heavier: a slow machine that also has to search its log loses the connection to GitHub.
record_start() {
  while sleep 60; do
    uptime; ps -Aceo %cpu,etime,comm -r | sed -n 2,6p; sysctl vm.swapusage; memory_pressure -Q | tail -1
    pgrep -lf update_dyld_sim_shared_cache | cut -c1-200 || echo "    macOS makes no library cache now"
  done
}
library_caches() {
  local caches=/Library/Developer/CoreSimulator/Caches/dyld
  echo "    library caches:"
  sudo find "$caches" -mindepth 2 -maxdepth 2 -exec du -sh {} + 2>/dev/null | sed 's/^/    /' || true
  # What macOS said when it made them.
  sudo find "$caches" -name '*-stderr.txt' -size +0 -exec sh -c 'echo "    $1:"; tail -c 600 "$1"; echo' - {} \; 2>/dev/null || true
}
# Since Xcode 27 a runtime may come with its cache.
own_cache() { # runtime
  echo "    library cache in $1:"
  find "$1" -name '*dyld*shared_cache*' -exec ls -ld {} + 2>/dev/null | head -8 | cut -c1-250 || true
}
start_simulator() { # udid
  local watcher code=0 began=$SECONDS
  record_start & watcher=$!
  limited 1200 xcrun simctl bootstatus "$1" -b || code=$?
  pkill -P "$watcher" || true; kill "$watcher" || true; wait "$watcher" 2>/dev/null || true
  [ $code = 0 ] || return $code
  echo "    started after $((SECONDS - began)) s"
}
report() {
  result=$?
  trap - EXIT
  if [ $result != 0 ]; then
    { df -h / || true; "$bin" mounts status --verbose || true; mount; hdiutil info || true; limited 60 xcrun simctl list runtimes || true
      log show --last 10m --style compact --info --predicate 'subsystem == "io.github.rudironsoni.macos-offload"' | tail -n 60 || true
      tail -n 60 "$HOME/Library/Logs/CoreSimulator/CoreSimulator.log" 2>/dev/null | cut -c1-900 || true; } >&2 2>&1
  fi
  exit $result
}
trap report EXIT

step "the machine"
sw_vers -productVersion
df -h / | tail -1
if [ -n "${VOLUME:-}" ]; then
  container=$(diskutil info -plist /System/Volumes/Data | plutil -extract APFSContainerReference raw -)
  disk=$(sudo diskutil apfs addVolume "$container" APFS OffloadXcode -nomount | sed -n 's/.*Created new APFS Volume \(disk[0-9s]*\).*/\1/p')
  [ -n "$disk" ] || fail "no second volume"
  connect
  sudo diskutil enableOwnership "$ssd"
  sudo chown "$(id -u)" "$ssd"
else
  hdiutil create -quiet -size 200g -type SPARSE -fs APFS -volname OffloadXcode "$disk"
  connect
fi
mount | grep -F " on $ssd ("
mkdir "$root"

if [ "$part" = app ]; then
  mounts="$HOME/Library/Developer/Offload/Xcodes"
  mounted() { mount | grep -Fq " on $mounts ("; }
  # The selected one stays for everything else, as the Command Line Tools do on a real Mac.
  selected=$(cd "$(xcode-select -p)/../.." && pwd -P)
  original=
  for app in /Applications/Xcode*.app; do
    [ ! -L "$app" ] && [ "$(cd "$app" && pwd -P)" != "$selected" ] && original="$app"
  done
  [ -n "$original" ] || original="$selected"
  name=$(basename "$original")
  step "copy $original to the disk ($(du -sh "$original" | cut -f1))"
  "$bin" mounts install --profile yolo --only xcode-apps --load --root "$root"
  mounted || fail "the Xcode folder is not on the disk"
  "$bin" xcodes adopt "$original" --root "$root" </dev/null
  df -h / | tail -1

  step "build with the Xcode on the disk"
  use() { "$bin" xcodes run "$name" --root "$root" -- "$@"; }
  use xcodebuild -version
  use xcrun --find swiftc | grep -F "$mounts/$name/" || fail "swiftc does not come from the disk"
  mkdir -p "$work/Package/Sources/lab"
  printf '// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: "lab", targets: [.executableTarget(name: "lab")])\n' >"$work/Package/Package.swift"
  echo 'import Foundation; print("lab", Date().timeIntervalSince1970 > 0)' >"$work/Package/Sources/lab/main.swift"
  (cd "$work/Package" && use xcrun swift run) | grep -F "lab true" || fail "the program does not run"

  step "pull the disk during builds"
  (cd "$work/Package"; n=0
    while n=$((n + 1)); [ $n -lt 100 ]; do
      rm -rf .build; echo "build $n"
      DEVELOPER_DIR="$mounts/$name/Contents/Developer" xcrun swift build || exit 1
    done) >"$work/builds" 2>&1 </dev/null &
  builds=$!
  second() { grep -q "build 2" "$work/builds"; }
  wait_for 180 "the builds do not run" second
  sleep 2
  kill -0 "$builds" 2>/dev/null || fail "the builds ended before the unplug: $(tail -5 "$work/builds")"
  pull
  ended() { ! kill -0 "$builds" 2>/dev/null; }
  wait_for 120 "a build hangs after the unplug" ended
  code=0; wait "$builds" || code=$?
  [ $code != 0 ] || fail "the builds went on without the disk"
  echo "    the build ended with $code: $(tail -1 "$work/builds" | cut -c1-200)"
  released() { ! mounted; }
  wait_for 120 "the dead Xcode folder was not released" released
  if (echo stray >"$mounts/stray") 2>/dev/null; then fail "a write reached the internal disk"; fi

  step "without the disk"
  limited 60 xcrun swift --version | head -1 || fail "the internal tools do not work"
  code=0; limited 60 "$bin" xcodes run "$name" --root "$root" -- xcodebuild -version >"$work/out" 2>&1 || code=$?
  [ $code != 0 ] && [ $code != 142 ] || fail "xcodes run ended with $code"
  sed 's/^/    /' "$work/out"

  step "reconnect"
  connect
  wait_for 120 "the Xcode folder did not come back" mounted
  wait_for 60 "status is not ready" "$bin" mounts status
  codesign --verify --strict "$mounts/$name" || fail "the Xcode is damaged"
  rm -rf "$work/Package/.build"
  (cd "$work/Package" && use xcrun swift run) | grep -F "lab true" || fail "the program does not build again"
else
  mounts="$HOME/Library/Developer/CoreSimulator/Profiles/Runtimes"
  mounted() { mount | grep -Fq " on $mounts ("; }
  step "find Apple's runtime"
  xcrun simctl runtime list
  # The one that the SDK of the selected Xcode asks for. Some iPhones have a runtime of their own, with a longer name.
  sdk=$(xcrun --sdk iphoneos --show-sdk-version | cut -d. -f1,2)
  source=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
print(*[r["bundlePath"] for r in json.load(sys.stdin)["runtimes"] if r["identifier"].endswith(".iOS-" + sys.argv[1].replace(".", "-"))][:1])' "$sdk")
  [ -n "$source" ] || fail "no iOS $sdk runtime on this machine"
  identifier=$(plutil -extract CFBundleIdentifier raw "$source/Contents/Info.plist")
  # Before the import, so that the copy can never be in this list.
  ids() { python3 -c '
import json, sys
print(*[k for k, r in json.load(open(sys.argv[1])).items() if r.get("runtimeIdentifier") == sys.argv[2]])' "$work/runtimes.json" "$identifier"; }
  xcrun simctl runtime list -j >"$work/runtimes.json"
  internal=$(ids)
  [ -n "$internal" ] || fail "simctl does not list $identifier"
  version=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
print([r["version"] for r in json.load(sys.stdin)["runtimes"] if r["identifier"] == sys.argv[1]][0])' "$identifier")
  image=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]]["path"])' "$work/runtimes.json" "${internal%% *}")
  number=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]]["build"])' "$work/runtimes.json" "${internal%% *}")
  # Since Xcode 27 this is the folder around the image.
  [ ! -d "$image" ] || image=$(find "$image" -name '*.dmg' -type f | head -1)
  echo "    version $version ($number), image $image, CoreSimulator $(defaults read /Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/Info CFBundleVersion)"
  mount | grep CoreSimulator || true

  own_cache "$source"

  step "install the runtime folder on the disk"
  "$bin" mounts install --profile yolo --only runtimes --load --root "$root"
  mounted || fail "the runtime folder is not on the disk"
  if "$bin" xcodes runtime-import "$source" --root "$root" >"$work/out" 2>&1; then fail "a folder with protected parts was copied"; fi
  grep "cannot be copied completely" "$work/out" || fail "the refusal says something else: $(cat "$work/out")"

  step "download Apple's installer for iOS $version to the disk"
  download_failed=
  "$bin" xcodes runtime-download "iOS $version" --root "$root" || download_failed="the download ended with $?"
  mkdir -p "$root/Xcode/RuntimeInstallers"
  find "$root/Xcode/RuntimeInstallers" -maxdepth 4 -exec ls -ld {} + | cut -c1-250
  # The folder has the build number in its name. Another one is a runtime that nobody asked for.
  installer=$(find "$root/Xcode/RuntimeInstallers" -path "*_$number.exportedBundle/*" -name '*.dmg' -type f | head -1)
  if [ -z "$installer" ]; then
    # Go on with the image that macOS installed, to see the rest too. The job fails at the end.
    [ -n "$download_failed" ] || download_failed="the download has no .dmg of $number"
    echo "    $download_failed"
    find "$root/Xcode/RuntimeInstallers" -mindepth 1 -delete
    installer="$root/Apple.dmg"
    cp "$image" "$installer"
  fi
  hdiutil imageinfo "$installer" | grep -E "Format:|Total Bytes" || true
  df -h / | tail -1

  step "delete the runtime on the internal disk, so that only the copy is left"
  limited 60 xcrun simctl runtime list -j >"$work/runtimes.json"
  internal=$(ids)
  for id in $internal; do xcrun simctl runtime delete "$id"; done
  internal_gone() {
    local left id
    limited 60 xcrun simctl runtime list -j >"$work/runtimes.json" && left=$(ids) || return 1
    for id in $internal; do case " $left " in *" $id "*) return 1 ;; esac; done
  }
  wait_for 180 "the internal runtime is still there" internal_gone
  df -h / | tail -1

  step "import the runtime from the installer"
  library_caches
  "$bin" xcodes runtime-import "$installer" --root "$root" | tee "$work/out"
  if grep "could not prepare" "$work/out"; then problem "macOS did not prepare the runtime"; fi
  library_caches
  if hdiutil info | grep -F "$installer"; then fail "the installer is still open"; fi
  rm "$installer"
  du -sh "$root/Xcode/CoreSimulator/Runtimes.sparsebundle"
  df -h / | tail -1
  runtime() { limited 60 xcrun simctl list runtimes -j | python3 -c '
import json, sys
found = [r for r in json.load(sys.stdin)["runtimes"] if r["identifier"] == sys.argv[1] and r["isAvailable"] and r["bundlePath"].startswith(sys.argv[2] + "/")]
if not found: sys.exit(1)
print(found[0]["bundlePath"], [d for d in found[0]["supportedDeviceTypes"] if d["productFamily"] == "iPhone"][-1]["identifier"])' "$identifier" "$mounts"; }
  available() { runtime >/dev/null 2>&1; }
  wait_for 120 "macOS does not offer the runtime on the disk" available
  runtime
  own_cache "$mounts"

  step "build with Xcode for a simulator with the runtime on the disk"
  udid=$(xcrun simctl create "On the disk" "$(runtime | awk '{ print $NF }')" "$identifier")
  mkdir -p "$work/Package/Sources/Lab"
  printf '// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: "Lab", platforms: [.iOS(.v15)], products: [.library(name: "Lab", targets: ["Lab"])], targets: [.target(name: "Lab")])\n' >"$work/Package/Package.swift"
  echo 'import UIKit; public let lab = UIDevice.current.name' >"$work/Package/Sources/Lab/Lab.swift"
  # Xcode 26 builds for no simulator while the runtime of its SDK is only in the user's folder, and
  # says that it is not installed. That is documented. simctl works all the same.
  destination="platform=iOS Simulator,id=$udid"
  xcode=$(xcodebuild -version | awk 'NR == 1 { print $2 }')
  [ "${xcode%%.*}" -ge 27 ] || destination="generic/platform=iOS Simulator"
  echo "    Xcode $xcode, destination $destination"
  build() { (cd "$work/Package" && limited 600 xcodebuild -quiet -scheme Lab -destination "$destination" -derivedDataPath "$work/DerivedData" clean build); }
  can_build=1
  if ! build >"$work/build" 2>&1; then
    can_build=
    if [ "${xcode%%.*}" -lt 27 ] && grep -q "is not installed" "$work/build"; then
      echo "    Xcode $xcode does not build for a runtime that is only on the disk, as documented"
    else
      problem "Xcode does not build for the runtime on the disk"
      tail -c 6000 "$work/build"
      (cd "$work/Package" && limited 200 xcodebuild -scheme Lab -showdestinations) || true
    fi
  fi

  step "start a simulator with the runtime on the disk"
  start_simulator "$udid" || fail "the simulator does not start ($?)"
  xcrun simctl io "$udid" screenshot "$work/screen.png"
  [ -s "$work/screen.png" ] || fail "no screenshot"

  # Temporary: what the folder answers and what the agent does, when it stays.
  examine() {
    local device agent
    mount | grep -F " on $mounts ("
    device=$(mount | awk -v p="$mounts" 'index($0, " on " p " (") { print $1 }')
    for one in "${device%s*}" "$(hdiutil info | awk '/^image-path/ { own = /Runtimes.sparsebundle/ } own && /^\/dev\/disk[0-9]+[ \t]/ { print $1; exit }')"; do
      echo "    $one"; limited 40 python3 scripts/ask-dead.py "$mounts" "$one" 5 || echo "    no answer ($?)"
    done
    agent=$(launchctl print "gui/$(id -u)/io.github.rudironsoni.macos-offload.mounts-user" | awk '$1 == "pid" { print $3; exit }')
    limited 60 sudo sample "$agent" 2 -file "$work/sample" >/dev/null 2>&1 && sed -n '/^Call graph/,/^Total number/p' "$work/sample" | cut -c1-200 | head -120
    ps -axo pid,stat,etime,comm | grep -E "launchd_sim|diskimages|$mounts" | head -20
    limited 60 log show --last 3m --style compact --info --predicate 'subsystem == "io.github.rudironsoni.macos-offload"' | cut -c1-500 | tail -20
  }
  for round in $(seq "${ROUNDS:-1}"); do
    step "pull the disk while it runs, round $round"
    pull
    released() { ! mounted; }
    stays=
    for _ in $(seq 60); do mounted || break; sleep 1; done
    if mounted; then stays=1; problem "round $round: the dead runtime folder stays"; examine || true; fi
    if [ -z "$stays" ] && (echo stray >"$mounts/stray") 2>/dev/null; then fail "a write reached the internal disk"; fi
    limited 60 xcrun simctl list devices >/dev/null || fail "simctl hangs without the disk"
    # What macOS says about it does not matter here. It must end.
    code=0; limited 120 xcrun simctl shutdown "$udid" >"$work/out" 2>&1 || code=$?
    [ $code != 142 ] || fail "simctl shutdown hangs"

    step "reconnect"
    connect
    wait_for 180 "the runtime folder did not come back" mounted
    wait_for 120 "macOS does not offer the runtime again" available
    # Only a simulator that is off can prove that a start works.
    is_off() {
      limited 60 xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
      limited 60 xcrun simctl list devices -j | python3 -c '
import json, sys
sys.exit([d["state"] for all in json.load(sys.stdin)["devices"].values() for d in all if d["udid"] == sys.argv[1]] != ["Shutdown"])' "$udid"
    }
    wait_for 120 "the simulator from before the unplug does not stop" is_off
    # The agent restarts Apple's service once no simulator runs. The new one needs a moment to list the runtime.
    settled() { ! grep -q runtimesUnseen "$HOME/Library/Application Support/macos-offload/mount-state.json"; }
    wait_for 120 "the agent did not restart the simulator service" settled
    wait_for 120 "macOS does not offer the runtime after the restart of its service" available
    start_simulator "$udid" || fail "the simulator does not start again after the reconnect ($?)"
  done
  xcrun simctl shutdown "$udid"
  [ -z "$can_build" ] || build || problem "Xcode does not build again"
  [ -z "$download_failed" ] || problem "$download_failed"
fi

holders() {
  ps -axo pid,ppid,user,etime,comm | grep -iE "SimLaunchHost|dyld|launchd_sim|spindump|ReportCrash" || true
  sudo lsof -w +fg -- "$mounts" 2>/dev/null | awk '{ print $1, $2, $3, $4, $5, $6 }' | sort | uniq -c | sort -rn | head -20 || true
}
step "eject"
[ "$part" = app ] || holders
# Our eject command and the agent take a whole disk away. Here that is the one that macOS runs from, so
# uninstall ends the agent and closes the images. The check on macOS 26 uses eject.
eject() {
  if [ -z "${VOLUME:-}" ]; then "$bin" eject; return; fi
  "$bin" mounts uninstall --scope user --unload --root "$root" >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
  sudo diskutil unmount "$ssd"
}
began=$SECONDS
# Who macOS has at work there, if the eject has to wait.
(while sleep 5; do holders; done) & watcher=$!
code=0; eject || code=$?
kill "$watcher"; wait "$watcher" 2>/dev/null || true
if [ $code = 0 ]; then
  echo "    ejected after $((SECONDS - began)) s"
else
  problem "eject failed after $((SECONDS - began)) s"
  # How long macOS goes on to refuse, and who is there.
  freed=
  until diskutil unmount "$mounts" >/dev/null 2>&1 && freed=1; do
    [ $((SECONDS - began)) -lt 900 ] || break
    holders; sleep 60
  done
  if [ -n "$freed" ]; then echo "    macOS let go after $((SECONDS - began)) s"; else
    ls "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports >"$work/crashes" 2>/dev/null || true
    diskutil unmount force "$mounts" && sleep 5
    ls "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports 2>/dev/null | diff "$work/crashes" - || true
    echo "    forced after $((SECONDS - began)) s"
  fi
  eject || fail "eject"
fi
unplugged || fail "the disk is still there after eject"
[ $problems = 0 ] || fail "$problems problems, see above"
step "$part verification passed"
