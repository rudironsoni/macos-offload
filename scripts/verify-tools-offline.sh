#!/bin/bash
# Use the real tools of this Mac with their storage on a disposable disk: with the disk, after an
# unplug by force, and after a reconnect. The home is temporary, and a server on this Mac stands in
# for the package registries. Tools that are not installed are skipped.
#
# NETWORK=1 also lets uv download a Python, which has no offline source, and Homebrew download a package.
# NEEDED names tools that must be there.
set -euo pipefail
bin="$PWD/.build/debug/macos-offload"
here=$(cd "$(dirname "$0")" && pwd -P)
[ -x "$bin" ] || { echo "run swift build first" >&2; exit 66; }
network=${NETWORK:-0}
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/offload-tools.XXXXXXXX")
work=$(cd "$work" && pwd -P)
disk="$work/disk.sparseimage"
ssd="$work/SSD"
root="$ssd/offload"
home="$work/home"
real="$work/bin"
projects="$work/projects"
mkdir -p "$ssd" "$home" "$real" "$projects" "$work/tmp" "$work/registry"
# Without the disk nobody can write there, as in /Volumes.
chmod 555 "$ssd"

# The real programs, never a launcher of an install on this Mac.
have=" "
for name in brew cargo rustc rustup go uv pip3 python3 bun npm node pnpm mise git gradle; do
  while read -r path; do
    [ "$(basename "$(readlink "$path" || true)")" != macos-offload ] || continue
    ln -s "$path" "$real/$name"
    have="$have$name "
    break
  done < <(type -aP "$name")
done
has() { case "$have" in *" $1 "*) return 0;; esac; return 1; }
for name in go uv bun cargo rustup pip3 brew npm pnpm mise gradle; do has "$name" || echo "SKIP $name is not installed"; done
# A tool that is missing by accident must not make this pass.
for name in ${NEEDED:-}; do has "$name" || { echo "$name is needed here and not installed" >&2; exit 69; }; done
has python3 && has git || { echo "python3 and git are needed" >&2; exit 69; }
sysroot=
if has rustup && has rustc; then sysroot=$(rustc --print sysroot 2>/dev/null) || sysroot=; fi

# Settings of this Mac must not reach the tools.
for name in $(compgen -e); do
  case "$name" in LANG|LC_ALL|USER|LOGNAME|SHELL|TERM|DEVELOPER_DIR|JAVA_HOME) ;; *) unset "$name" ;; esac
done
export HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$work/tmp/" PATH="$home/.local/bin:$real:/usr/bin:/bin:/usr/sbin:/sbin"
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 GOTOOLCHAIN=local MISE_OFFLINE=1 PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_BREAK_SYSTEM_PACKAGES=1

agent= server= building=
step() { echo "==> $*"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
wait_for() { # seconds, description, command
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@"; do
    [ $SECONDS -lt $end ] || fail "$what"
    sleep 0.2
  done
}
images() { mount | grep -F " on $home/" || true; }
none_mounted() { [ -z "$(images)" ]; }
all_mounted() { [ "$(images | wc -l)" -eq "$mounts" ]; }
connect() { hdiutil attach -quiet -nobrowse -owners on -mountpoint "$ssd" "$disk"; }
cleanup() {
  result=$?
  trap - EXIT
  [ -z "$server" ] || { kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; }
  [ -z "$agent" ] || { kill "$agent" 2>/dev/null || true; wait "$agent" 2>/dev/null || true; }
  [ -z "$building" ] || { kill "$building" 2>/dev/null || true; wait "$building" 2>/dev/null || true; }
  images | sed -E 's/^.* on (.*) \([^(]*$/\1/' | while read -r folder; do hdiutil detach -quiet "$folder" || true; done
  # An idle Gradle daemon keeps files open.
  if mount | grep -Fq " on $ssd ("; then hdiutil detach -quiet "$ssd" || hdiutil detach -quiet -force "$ssd" || result=1; fi
  if [ $result = 0 ]; then rm -f "$disk"; else echo "Kept $work" >&2; cat "$work/out" "$work/err" "$work/agent.log" >&2 2>/dev/null || true; fi
  exit $result
}
trap cleanup EXIT

# One small package for each registry.
python3 - "$work/registry" <<'PY' &
import base64, hashlib, http.server, io, json, os, sys, tarfile, zipfile
folder = sys.argv[1]
server = http.server.HTTPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler)
os.chdir(folder)
base = "http://127.0.0.1:%d" % server.server_port
def write(path, data):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    open(path, "wb").write(data)
package = json.dumps({"name": "offload-lab", "version": "1.0.0"}).encode()
archive = io.BytesIO()
with tarfile.open(fileobj=archive, mode="w:gz") as tar:
    entry = tarfile.TarInfo("package/package.json"); entry.size = len(package); tar.addfile(entry, io.BytesIO(package))
data = archive.getvalue()
write("offload-lab.tgz", data)
dist = {"tarball": base + "/offload-lab.tgz", "shasum": hashlib.sha1(data).hexdigest(),
        "integrity": "sha512-" + base64.b64encode(hashlib.sha512(data).digest()).decode()}
write("offload-lab", json.dumps({"name": "offload-lab", "dist-tags": {"latest": "1.0.0"},
      "versions": {"1.0.0": {"name": "offload-lab", "version": "1.0.0", "dist": dist}}}).encode())
wheel = io.BytesIO()
with zipfile.ZipFile(wheel, "w") as z:
    z.writestr("offload_lab.py", "")
    z.writestr("offload_lab-1.0.0.dist-info/METADATA", "Metadata-Version: 2.1\nName: offload-lab\nVersion: 1.0.0\n")
    z.writestr("offload_lab-1.0.0.dist-info/WHEEL", "Wheel-Version: 1.0\nGenerator: lab\nRoot-Is-Purelib: true\nTag: py3-none-any\n")
    z.writestr("offload_lab-1.0.0.dist-info/RECORD", "")
name = "offload_lab-1.0.0-py3-none-any.whl"
write("wheels/" + name, wheel.getvalue())
write("simple/offload-lab/index.html", ('<a href="/wheels/%s">%s</a>' % (name, name)).encode())
write("port", str(server.server_port).encode())
http.server.SimpleHTTPRequestHandler.log_message = lambda *a: None
server.serve_forever()
PY
server=$!
wait_for 20 "the local registry did not start" test -s "$work/registry/port"
registry="http://127.0.0.1:$(cat "$work/registry/port")"

# go, a crate with a git dependency, and an empty project for each package manager.
mkdir -p "$projects/go" "$projects/crate/src" "$work/dep/src" "$work/lab-node/bin"
printf 'module lab\ngo 1.20\n' >"$projects/go/go.mod"
printf 'package main\nimport "fmt"\nfunc main() { fmt.Println("lab") }\n' >"$projects/go/main.go"
printf '[package]\nname = "dep"\nversion = "1.0.0"\nedition = "2021"\n' >"$work/dep/Cargo.toml"
: >"$work/dep/src/lib.rs"
git -C "$work/dep" init -q
git -C "$work/dep" add .
git -C "$work/dep" -c user.name=lab -c user.email=lab@example.invalid commit -qm lab
printf '[package]\nname = "lab"\nversion = "1.0.0"\nedition = "2021"\n[dependencies]\ndep = { git = "file://%s" }\n' "$work/dep" >"$projects/crate/Cargo.toml"
printf 'fn main() {}\n' >"$projects/crate/src/main.rs"
# A Java program, and a task that is still running when the disk goes away.
mkdir -p "$projects/gradle/src/main/java"
: >"$projects/gradle/settings.gradle"
printf 'class Lab { }\n' >"$projects/gradle/src/main/java/Lab.java"
# The daemon outlives each build, also the disk, but not this script for long.
mkdir -p "$home/.gradle"
echo org.gradle.daemon.idletimeout=60000 >"$home/.gradle/gradle.properties"
cat >"$projects/gradle/build.gradle" <<'GRADLE'
plugins { id 'java' }
tasks.register('slow') {
    def flag = file('running')
    def isGone = file('gone')
    doLast { flag.text = 'x'; for (int i = 0; i < 1200 && !isGone.exists(); i++) Thread.sleep(100) }
}
tasks.register('late', JavaCompile) {
    dependsOn 'slow'
    source = sourceSets.main.java; classpath = files(); destinationDirectory = file('build/late')
}
GRADLE
printf '#!/bin/sh\necho lab-node\n' >"$work/lab-node/bin/node"
chmod +x "$work/lab-node/bin/node"

ids=
add() { ids="$ids${ids:+,}$1"; }
for pair in brew:homebrew cargo:cargo uv:uv uv:uv-python go:go pip3:pip bun:bun npm:npm rustup:rustup pnpm:pnpm mise:mise gradle:gradle; do
  has "${pair%%:*}" && add "${pair#*:}"
done
mounts=0
for id in rustup uv-python pnpm mise; do case ",$ids," in *",$id,"*) mounts=$((mounts + 1));; esac; done

step "components: $ids"
hdiutil create -quiet -size 20g -type SPARSE -fs APFS -volname OffloadTools "$disk"
connect
mkdir "$root"
"$bin" mounts install --profile yolo --only "$ids" --root "$root" --home "$home" >"$work/out" 2>"$work/err" || fail "install"
all_mounted || fail "not every tool folder is mounted"
start_agent() {
  "$bin" mounts agent --root "$root" --home "$home" >>"$work/agent.log" 2>&1 &
  agent=$!
}
start_agent

# try EXIT NAME COMMAND: the output is in out and err.
try() {
  local want=$1 name=$2 code=0; shift 2
  "$@" >"$work/out" 2>"$work/err" </dev/null || code=$?
  if [ "$want" = fails ]; then [ $code != 0 ] || fail "$name should fail"
  else [ "$code" = "$want" ] || fail "$name ended with $code, expected $want"; fi
}
says() { grep -Fq "$1" "$work/out" "$work/err" || fail "$2 does not say: $1"; }
quiet() { ! grep -q macos-offload "$work/err" || fail "$1 warned with the disk connected"; }
filled() { [ -n "$(find "$1" -type f -print -quit 2>/dev/null)" ] || fail "nothing was stored in $1"; }
store() { local folder="$root/Tools/$1"; [ -d "$folder" ] || folder="$folder.noindex"; echo "$folder"; }
# The tools print the disk without /private.
place() { local folder; folder=$(store "$1"); echo "${folder#"$work"}"; }
fresh() { mkdir -p "$projects/$1"; [ ! -f "$2" ] || cp "$2" "$projects/$1/"; cd "$projects/$1"; }
printf '{"name":"lab","version":"1.0.0"}\n' >"$work/package.json"
new_project() { rm -rf "${projects:?}/$1"; fresh "$1" "$work/package.json"; }

online() { # a word for the projects of this pass
  step "with the disk ($1)"
  cd "$projects/go"
  if has go; then try 0 go go build -o /dev/null .; quiet go; filled "$(store go)/build"; fi
  if [ -n "$sysroot" ]; then
    try 0 "rustup toolchain" rustup toolchain link lab "$sysroot"; quiet rustup
    try 0 "rustup default" rustup default lab
    cd "$projects/crate"
    if has cargo; then try 0 cargo cargo build; quiet cargo; filled "$(store cargo)/git"; fi
  fi
  if has uv; then
    new_project "uv-$1"
    try 0 "uv venv" uv venv --no-managed-python env
    try 0 uv env VIRTUAL_ENV="$PWD/env" uv pip install --index-url "$registry/simple" offload-lab; quiet uv; filled "$(store uv)"
    if [ "$network" = 1 ]; then
      try 0 "uv python" uv python install --no-bin 3.12; filled "$home/.local/share/uv/python"
      try 0 "uv run" uv run --no-project --managed-python --python 3.12 python -c 'print("lab")'; says lab "uv run"
    fi
  fi
  if has pip3; then
    new_project "pip-$1"
    try 0 pip3 pip3 install --index-url "$registry/simple" --target out offload-lab; quiet pip3
    try 0 "pip3 cache" pip3 cache dir; says "$(place pip)" "pip3 cache"
  fi
  if has bun; then new_project "bun-$1"; try 0 bun bun add --registry "$registry" offload-lab; quiet bun; filled "$(store bun)"; fi
  if has brew; then
    cd "$projects"
    try 0 brew brew --cache; quiet brew; says "$(place homebrew)" brew
    # Another program starts Homebrew with its full path, so no launcher is asked.
    wait_for 30 "Homebrew does not know the disk" brew_uses "$(place homebrew)"
    [ "$network" = 0 ] || { try 0 "brew fetch" "$real/brew" fetch --force hello; filled "$(store homebrew)/downloads"; }
  fi
  if has gradle; then cd "$projects/gradle"; try 0 gradle gradle --offline --console=plain clean build; quiet gradle; filled "$(store gradle)/caches"; fi
  if has npm; then new_project "npm-$1"; try 0 npm npm install --no-audit --no-fund --registry "$registry" offload-lab; quiet npm; filled "$(store npm)"; fi
  if has pnpm; then new_project "pnpm-$1"; try 0 pnpm pnpm add --registry "$registry" offload-lab; quiet pnpm; filled "$home/Library/pnpm/store"; fi
  if has mise; then
    [ -e "$home/.local/share/mise/installs/node/99.0.0" ] || try 0 "mise link" mise link node@99.0.0 "$work/lab-node"
    try 0 mise mise exec node@99.0.0 -- node; says lab-node mise
  fi
  cd "$work"
}

# macOS keeps folders at the top of a volume that find may not read.
snapshot() { (cd "$work" && find home projects \( -name .fseventsd -o -name .Spotlight-V100 -o -name .Trashes \) -prune -o -not -type d -print | LC_ALL=C sort); }

brew_uses() { "$real/brew" --cache 2>/dev/null | grep -Fq "$1"; }

online first
if has gradle; then
  cd "$projects/gradle"
  gradle --offline --console=plain late >"$work/gradle" 2>&1 </dev/null &
  building=$!
  wait_for 60 "the slow Gradle build did not start" test -e running
  cd "$work"
fi
snapshot >"$work/before"

step "unplug by force"
"$bin" mounts flush --root "$root" --home "$home" >/dev/null
"$here/unannounced-pull.sh" "$agent" "$ssd"
unplugged() { ! mount | grep -Fq " on $ssd ("; }
wait_for 30 "the disk is still there after the unplug" unplugged
if has gradle; then
  kill -0 "$building" 2>/dev/null || fail "the Gradle build ended before the unplug: $(cat "$work/gradle")"
  : >"$projects/gradle/gone"
fi
wait_for 60 "dead mounts were not released" none_mounted

if has gradle; then
  step "the Gradle build that was running ends"
  wait_for 120 "Gradle hangs after the unplug" eval '! kill -0 "$building" 2>/dev/null'
  code=0; wait "$building" || code=$?
  echo "    it ended with $code: $(grep -A1 -E 'BUILD|What went wrong' "$work/gradle" | head -2 | tr '\n' ' ')"
fi

step "without the disk"
fallback() { says "SSD offline" "$1"; says "using normal cache" "$1"; }
cd "$projects/go"
if has go; then try 0 go go build -o /dev/null .; fallback go; fi
if [ -n "$sysroot" ]; then
  cd "$projects/crate"
  try 69 rustup rustup show; says "Rust toolchains are on the SSD" rustup
  if has cargo; then try 69 cargo cargo build; says "Rust toolchains are on the SSD" cargo; fi
fi
if has uv; then
  cd "$projects/uv-first"
  try 0 uv env VIRTUAL_ENV="$PWD/env" uv pip install --reinstall --index-url "$registry/simple" offload-lab; fallback uv
  if [ "$network" = 1 ]; then
    try fails "uv python" uv python install --no-bin 3.12
    try fails "uv run" uv run --no-project --managed-python --python 3.12 python -c 'print("lab")'
  fi
fi
if has pip3; then cd "$projects/pip-first"; try 0 pip3 pip3 install --upgrade --index-url "$registry/simple" --target out offload-lab; fallback pip3; fi
if has bun; then cd "$projects/bun-first"; try 0 bun bun install --force --registry "$registry"; fallback bun; fi
if has brew; then
  cd "$projects"
  # Before the launcher runs, because that one also takes the setting away.
  wait_for 30 "Homebrew still looks for the disk" brew_uses "$home/Library/Caches/Homebrew"
  try 0 brew brew --cache; fallback brew; says "$home/Library/Caches/Homebrew" brew
  [ "$network" = 0 ] || try 0 "brew fetch without the disk" "$real/brew" fetch --force hello
fi
if has gradle; then cd "$projects/gradle"; try 0 gradle gradle --offline --console=plain clean build; fallback gradle; fi
if has npm; then new_project npm-none; try 69 npm npm install --registry "$registry" offload-lab; says "npm offline" npm; fi
if has pnpm; then
  new_project pnpm-none; try 69 pnpm pnpm add --registry "$registry" offload-lab; says "pnpm store is on the SSD" pnpm
  try 0 "pnpm --version" pnpm --version
  # Also without the launcher the folder takes no files.
  try fails "the real pnpm" "$real/pnpm" add --registry "$registry" offload-lab
  rm -rf "$projects/pnpm-none"; new_project pnpm-none
fi
if has mise; then
  cd "$projects"
  try fails mise mise exec node@99.0.0 -- node
fi
cd "$work"
for folder in .rustup .local/share/uv/python Library/pnpm/store .local/share/mise; do
  [ -d "$home/$folder" ] || continue
  [ -z "$(ls -A "$home/$folder")" ] || fail "$folder has files on this Mac"
  if (echo stray >"$home/$folder/stray") 2>/dev/null; then fail "$folder takes files without the disk"; fi
done
# Only the normal caches of the tools that go on without the disk can grow, and one empty project each.
snapshot >"$work/after"
unexpected=$(LC_ALL=C comm -13 "$work/before" "$work/after" | grep -Ev \
  -e '^home/Library/Caches/(go-build|pip|Homebrew|mise)/' -e '^home/\.(cache/uv|bun/install/cache|gradle)/' -e '^projects/gradle/' \
  -e '^home/Library/Application Support/(go/telemetry|macos-offload)/' -e '^projects/(npm|pnpm)-none/package\.json$' \
  -e '^projects/(pip|bun|uv)-first/' || true)
[ -z "$unexpected" ] || fail "unexpected files: $unexpected"

step "reconnect"
connect
wait_for 60 "the tool folders did not come back" all_mounted
online again

if has brew; then
  settings="$home/.homebrew/brew.env"
  step "a cache that the user chose wins"
  try 0 "brew with an own cache" env HOMEBREW_CACHE="$work/mine" brew --cache; says "$work/mine" brew
  [ ! -e "$settings" ] || fail "the file still wins over the shell"
  # From a shell without that choice.
  "$bin" mounts repair --root "$root" --home "$home" >"$work/out" 2>"$work/err" || fail repair
  wait_for 45 "Homebrew does not know the disk again" test -e "$settings"
  step "Homebrew works without the agent"
  kill "$agent"; wait "$agent" 2>/dev/null || true
  [ ! -e "$settings" ] || fail "the agent left $settings"
  # Killed, it cannot clean up. launchd starts it again, and the disk can be gone by then.
  start_agent
  wait_for 30 "the agent did not set the cache" test -e "$settings"
  kill -9 "$agent"; wait "$agent" 2>/dev/null || true
  [ -e "$settings" ] || fail "nothing was left to clean up"
  hdiutil detach -quiet -force "$ssd" || echo "    hdiutil answered $?"
  wait_for 30 "the disk is still there" unplugged
  start_agent
  wait_for 60 "a new agent left the old cache" brew_uses "$home/Library/Caches/Homebrew"
  connect
  wait_for 60 "the tool folders did not come back" all_mounted
fi

step "uninstall"
kill "$agent"; wait "$agent" 2>/dev/null || true; agent=
launchers() { find "$home/.local/bin" -type l -lname '*/macos-offload' -exec basename {} \; | sort | tr '\n' ' '; }
case ",$ids," in *,rustup,*)
  "$bin" mounts uninstall --scope user --only rustup --root "$root" --home "$home" >"$work/out" 2>"$work/err" || fail "uninstall --only rustup"
  case " $(launchers)" in *" rustup "*) fail "the rustup launcher is still there";; esac ;;
esac
"$bin" mounts uninstall --scope user --root "$root" --home "$home" >"$work/out" 2>"$work/err" || fail uninstall
[ -z "$(launchers)" ] || fail "launchers left: $(launchers)"
none_mounted || fail "still mounted: $(images)"
step "tool verification passed"
