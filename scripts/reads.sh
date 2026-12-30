#!/bin/bash
# Throwaway images only. $1 = a folder on the disk to measure.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); base=$(cd "$1" && pwd -P)
w=$(mktemp -d "$base/bench.XXXXXX"); m=$(mktemp -d "${TMPDIR:-/tmp}/bm.XXXXXX"); m=$(cd "$m" && pwd -P)
r="$w/reads"; clang -O2 -o "$r" "$here/reads.c"
release() { local n
  for n in 1 2 3; do hdiutil detach -quiet "$m" && return; sleep 2; done
  hdiutil detach "$m" 2>&1 | tail -1; lsof +f -- "$m" 2>/dev/null | head -5 || true
  hdiutil detach -force "$m" 2>&1 | tail -1 || true
  if mount | grep -Fq " on $m ("; then echo "still open"; fi; }
trap 'hdiutil detach -quiet -force "$m" 2>/dev/null || true; rm -rf "$w"; rmdir "$m"' EXIT
gb=1
measure() { # name, file, backing files...
  local n=$1 f=$2 t; shift 2
  for t in 1 16 1 4; do "$r" evict "$f" "$@"; echo "$n $("$r" run "$f" $t 2)"; done; }
head -c $((gb * 1024 * 1024 * 1024)) /dev/urandom > "$w/plain"; sync
measure "plain file        " "$w/plain"
image() { # name, path, attach words
  local n=$1 p=$2; shift 2
  "$@" >/dev/null
  cp "$w/plain" "$m/data"; sync
  release; "$@" >/dev/null
  sync; sleep 5
  if [ -d "$p" ]; then measure "$n" "$m/data" "$p"/bands/* "$p"/mapped/*; else measure "$n" "$m/data" "$p"; fi
  release; rm -rf "$p"; }
shopt -s nullglob
diskutil image 2>&1 | sed -n 1,20p || true
if diskutil image attach --help 2>&1 | grep -q -- --mountPoint; then
  hdiutil create -quiet -size 6g -type SPARSEBUNDLE -fs APFS -volname B "$w/b.sparsebundle"
  image "sparsebundle disku" "$w/b.sparsebundle" diskutil image attach --nobrowse --mountPoint "$m" "$w/b.sparsebundle"
  if diskutil image create blank --format ASIF --size 6g --volumeName B "$w/c.asif" >/dev/null 2>&1; then
    image "asif              " "$w/c.asif" diskutil image attach --nobrowse --mountPoint "$m" "$w/c.asif"; fi
fi
hdiutil create -quiet -size 6g -type SPARSEBUNDLE -fs APFS -volname B "$w/a.sparsebundle"
image "sparsebundle hdi  " "$w/a.sparsebundle" hdiutil attach -nobrowse -owners on -mountpoint "$m" "$w/a.sparsebundle"
measure "plain file again  " "$w/plain"
