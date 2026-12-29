#!/bin/zsh
# The section of one version out of CHANGELOG.md, as Markdown, for the update window (Sparkle)
# and the release page on GitHub.
#
#   Scripts/release-notes.sh 0.4.0
#
# Links into the repository are relative in the changelog. Neither place can follow those, so
# they become links to the file as it was in this version.
set -euo pipefail
cd "${0:A:h}/.."
VERSION_ARG="${1:?Version fehlt, z. B. 0.4.0}"

NOTES=$(awk -v head="## [$VERSION_ARG]" 'index($0, head) == 1 {f=1; next} /^## \[/ {f=0} f' CHANGELOG.md \
  | BASE="https://github.com/tietjen/mailkeeper/blob/v$VERSION_ARG/" perl -pe 's{\]\((?![a-z]+:|#)}{]($ENV{BASE}}g')
[[ -n "${NOTES//[[:space:]]/}" ]] || { echo "CHANGELOG.md hat keinen Text zu $VERSION_ARG" >&2; exit 1 }
# It stands in a CDATA section, which these three characters would end.
[[ "$NOTES" != *"]]>"* ]] || { echo "CHANGELOG.md: „]]>“ im Text zu $VERSION_ARG" >&2; exit 1 }
print -r -- "$NOTES"
