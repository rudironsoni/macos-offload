#!/bin/bash
# Print the section of CHANGELOG.md for a release tag such as v1.0.0, or nothing.
set -euo pipefail
tag=${1:?usage: release-notes.sh TAG}
awk -v start="## [${tag#v}](" '/^## / { on = index($0, start) == 1; next } on' CHANGELOG.md | sed '/./,$!d'
