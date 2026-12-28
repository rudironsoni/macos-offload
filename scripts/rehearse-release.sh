#!/bin/bash
# Do everything the release job does, up to publishing: date the changelog, tag, build the archive,
# then upgrade from the published Homebrew version to this one and use it. Nothing is pushed.
#
# It installs with Homebrew, so it only runs on GitHub's own machines.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "This installs with Homebrew and only runs on a GitHub-hosted runner" >&2
  exit 64
fi
work=$(cd "$(mktemp -d "$RUNNER_TEMP/offload-release.XXXXXXXX")" && pwd -P)
name=rudironsoni/tap/macos-offload
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1
step() { echo "==> $* (${SECONDS}s)"; }
fail() { echo "FAILED: $*" >&2; exit 1; }

step "write the release"
tag=$(bash scripts/written-release.sh "$GITHUB_REPOSITORY" "$work/notes.md")
[ -n "$tag" ] || { echo "No version is written in CHANGELOG.md, so there is nothing to rehearse"; exit 0; }
git -c user.name=rehearsal -c user.email=rehearsal@example.invalid commit -qm "docs: update changelog for $tag" -- CHANGELOG.md
git -c user.name=rehearsal -c user.email=rehearsal@example.invalid tag -a "$tag" -m "$tag"
head -5 "$work/notes.md"

step "build the archive"
archive=$(MACOS_OFFLOAD_RELEASE_TAG="$tag" MACOS_OFFLOAD_KEEP_GENERATED_VERSION=1 make --no-print-directory build-release)
(cd "$(dirname "$archive")" && shasum -a 256 -c "$(basename "$archive").sha256")

step "install the published version"
brew tap rudironsoni/tap
brew install "$name"
old=$(macos-offload version)
echo "$old"

step "upgrade to $tag"
source="$work/$tag.tar.gz"
git archive --format=tar.gz --prefix="macos-offload-${tag#v}/" -o "$source" "$tag"
formula="$(brew --repository rudironsoni/tap)/Formula/macos-offload.rb"
sed -i '' -E "s|^  url .*|  url \"file://$source\"|; s|^  sha256 .*|  sha256 \"$(shasum -a 256 "$source" | cut -d' ' -f1)\"|" "$formula"
grep -E '^  (url|sha256)' "$formula"
brew upgrade "$name"
brew test "$name"
[[ "$(macos-offload version)" == "macos-offload ${tag#v}"* ]] || fail "wrong version: $(macos-offload version)"

step "set up with the installed tool"
root="$work/ssd"; home="$work/home"
mkdir -p "$root" "$home"
macos-offload setup --yes --no-load --root "$root" --home "$home"
pip="$home/.local/bin/pip3"
HOME="$home" "$pip" cache dir | grep -F "$root" || fail "pip does not use the disk"

step "the launchers survive another upgrade"
brew reinstall "$name"
HOME="$home" "$pip" cache dir | grep -F "$root" || fail "the launcher broke"
macos-offload mounts restore --home "$home"
[ ! -e "$pip" ] || fail "a launcher is left after restore"
step "release rehearsal passed for $tag"
