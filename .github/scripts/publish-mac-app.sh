#!/usr/bin/env bash
# Publishes the Mac app as the GitHub release "mac-app", run by CI after a
# push to main once the app passed its tests (.github/workflows/ci.yml, job
# mac-app-publish).
#
# The release always holds the newest build under the same name, so the
# download link stays the same:
#   https://github.com/SiggiJava/potion_zeitgeist/releases/download/mac-app/Potion-Zeitgeist-Mac.zip
#
# Usage: .github/scripts/publish-mac-app.sh ZIP   (needs GH_TOKEN)
set -euo pipefail

ZIP="${1:?usage: $0 ZIP}"
TAG=mac-app
TITLE="Potion Zeitgeist für Mac"
NOTES=macos/release-notes.md
SHA="${GITHUB_SHA:-$(git rev-parse HEAD)}"

# The tag follows main, so the release shows the commit the app was built from.
git tag -f "$TAG" "$SHA"
git push -f origin "refs/tags/$TAG"

if gh release view "$TAG" >/dev/null 2>&1; then
  gh release upload "$TAG" "$ZIP" --clobber
  gh release edit "$TAG" --title "$TITLE" --notes-file "$NOTES" --latest=false
else
  gh release create "$TAG" "$ZIP" --title "$TITLE" --notes-file "$NOTES" --latest=false
fi
gh release view "$TAG" --json url,assets --jq '.url, (.assets[] | .name + " " + (.size | tostring))'
