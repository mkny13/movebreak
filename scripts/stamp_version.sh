#!/bin/bash
#
# Validates a release tag and stamps its version into an Info.plist. Shared by
# release.yml (on Resources/Info.plist) and build_app.sh (on a temporary copy).
#
# Usage: scripts/stamp_version.sh <tag> <build-number> <plist>

set -euo pipefail

if [ "$#" -ne 3 ]; then
    echo "Usage: scripts/stamp_version.sh <tag> <build-number> <plist>" >&2
    exit 2
fi

TAG="$1"
BUILD_NUMBER="$2"
PLIST="$3"

if [[ ! "$TAG" =~ ^v[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "Release tag must match vMAJOR.MINOR or vMAJOR.MINOR.PATCH" >&2
    exit 1
fi

plutil -replace CFBundleShortVersionString -string "${TAG#v}" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$PLIST"
plutil -lint "$PLIST"
