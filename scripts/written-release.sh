#!/bin/bash
# Release the version that a person wrote at the top of CHANGELOG.md as "## X.Y.Z (unreleased)".
# Dates that heading, saves the section below it as NOTES_FILE and prints the tag. Prints nothing
# when there is no such heading, so that the version can come from the commits instead.
set -euo pipefail
repository=${1:?usage: written-release.sh OWNER/REPO NOTES_FILE}
notes=${2:?usage: written-release.sh OWNER/REPO NOTES_FILE}
version=$(sed -nE '1s/^## ([0-9]+\.[0-9]+\.[0-9]+) \(unreleased\)$/\1/p' CHANGELOG.md)
[ -n "$version" ] || exit 0
tag="v$version"
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  echo "$tag already exists. Update the heading in CHANGELOG.md." >&2
  exit 1
fi
previous=$(git describe --tags --abbrev=0 --match 'v*')
newest=$(printf '%s\n%s\n' "${previous#v}" "$version" | sort -V | tail -1)
if [ "$newest" != "$version" ]; then
  echo "$tag is older than $previous" >&2
  exit 1
fi
awk 'NR == 1 { next } /^## / { exit } { print }' CHANGELOG.md | sed '/./,$!d' >"$notes"
[ -s "$notes" ] || { echo "the section for $tag is empty" >&2; exit 1; }
heading="## [$version](https://github.com/$repository/compare/$previous...$tag) ($(date -u +%Y-%m-%d))"
{ echo "$heading"; tail -n +2 CHANGELOG.md; } >"$notes.changelog"
mv "$notes.changelog" CHANGELOG.md
echo "$tag"
