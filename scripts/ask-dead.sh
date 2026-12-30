#!/bin/bash
# Temporary: ask-dead.sh LOAD(none|both) PULL(volume|disk) OPENER(diskutil|hdiutil)
set -euo pipefail
. scripts/release-image.sh
load=$1; how=$2; opener=$3; w=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/dead.XXXXXX")" && pwd -P); mkdir "$w/first" "$w/SSD" "$w/in"
hdiutil create -quiet -size 6g -type SPARSE -fs APFS -volname "Dead$load" "$w/d.sparseimage"
hdiutil attach -quiet -nobrowse -owners on -mountpoint "$w/first" "$w/d.sparseimage"
pids=
trap 'r=$?; for p in $pids; do kill -9 $p 2>/dev/null || true; done; release "$w/SSD/i.sparsebundle" -force || true; release "$w/d.sparseimage" -force || true; echo "[$load] exit $r $w"' EXIT
c=$(diskutil info -plist "$w/first" | plutil -extract APFSContainerReference raw -)
dev=$(diskutil apfs addVolume "$c" APFS "SSD$load" -nomount | sed -n 's/.*Created new APFS Volume \(disk[0-9s]*\).*/\1/p')
diskutil mount -mountPoint "$w/SSD" "$dev" >/dev/null
hdiutil create -quiet -size 4g -type SPARSEBUNDLE -fs APFS -volname "In$load" "$w/SSD/i.sparsebundle"
if [ $opener = diskutil ]; then diskutil image attach --nobrowse --mountPoint "$w/in" "$w/SSD/i.sparsebundle" >/dev/null
else hdiutil attach -quiet -nobrowse -mountpoint "$w/in" "$w/SSD/i.sparsebundle"; fi
whole=$(device_of "$w/SSD/i.sparsebundle"); python3 scripts/ask-dead.py "$w/in" $whole 1
cp /usr/bin/yes "$w/in/yes"; codesign -s - -f "$w/in/yes" 2>/dev/null; mkfile 600m "$w/in/big"; sync
"$w/in/yes" >/dev/null & pids="$pids $!"
case $load in read|both) for i in 1 2 3; do (while :; do dd if="$w/in/big" of=/dev/null bs=1m 2>/dev/null || sleep .1; done) & pids="$pids $!"; done;; esac
case $load in write|both) (n=0; while :; do n=$((n+1)); echo $n >"$w/in/f$((n%200))" || sleep .1; done) 2>/dev/null & pids="$pids $!";; esac
sleep 3
if [ $how = volume ]; then diskutil unmount force "$w/SSD" >/dev/null; else hdiutil detach -quiet -force "$(device_of "$w/d.sparseimage")" || true; fi; echo "[$*] pulled"
perl -e 'alarm shift; exec @ARGV' 30 python3 scripts/ask-dead.py "$w/in" $whole 12 || echo "[$load] probe hung or died $?"
