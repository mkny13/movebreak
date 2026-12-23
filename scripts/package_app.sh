#!/bin/bash
#
# Archives MoveBreak.app into the release asset. build_app.sh (round-trip gate) and
# release.yml both call this, so the tested and published archive commands cannot drift.
#
# Usage: ./scripts/package_app.sh [APP_PATH] [ZIP_PATH]

set -euo pipefail

APP_PATH="${1:-MoveBreak.app}"
ZIP_PATH="${2:-MoveBreak.app.zip}"

ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"
