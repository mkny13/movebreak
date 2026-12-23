#!/bin/bash
#
# Builds MoveBreak.app.
#
# Compiles with swiftc directly rather than SwiftPM: the SwiftPM manifest API shipped in
# this machine's CommandLineTools is broken (libPackageDescription.dylib is out of sync
# with its .swiftmodule and exports none of the expected symbols), so `swift build` cannot
# even parse a Package.swift. swiftc itself is fine.
#
# Usage:
#   ./scripts/build_app.sh                        # ad-hoc signature
#   ./scripts/build_app.sh "MoveBreak Signing"    # stable self-signed identity
#
# Pass an identity if you want the Automation (Apple Events) permission to survive
# rebuilds. TCC keys the grant to the code signature, and an ad-hoc signature changes
# every time the binary changes, so Chrome re-prompts after each build. See README.

set -euo pipefail

cd "$(dirname "$0")/.."

IDENTITY="${1:--}"
APP="MoveBreak.app"
DEPLOY_TARGET="arm64-apple-macosx14.4"

echo "==> Checking security surface"
./scripts/check_security_surface.sh --self-test

echo "==> Checking repository agent context"
./scripts/check_agent_context.sh

echo "==> Checking architecture documentation"
./scripts/check_architecture_docs.sh

echo "==> Checking version stamping"
# The same script release.yml runs, exercised on a temporary copy only.
STAMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/movebreak-stamp.XXXXXX")"
trap 'rm -rf "$STAMP_DIR"' EXIT
STAMP_PLIST="$STAMP_DIR/Info.plist"
for TAG in v1.2 v1.2.3; do
    cp Resources/Info.plist "$STAMP_PLIST"
    ./scripts/stamp_version.sh "$TAG" 4242 "$STAMP_PLIST"
    plutil -lint "$STAMP_PLIST"
    SHORT_VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$STAMP_PLIST")"
    BUILD_VERSION="$(plutil -extract CFBundleVersion raw -o - "$STAMP_PLIST")"
    if [ "$SHORT_VERSION" != "${TAG#v}" ] || [ "$BUILD_VERSION" != "4242" ]; then
        echo "version stamp FAILED for $TAG: got '$SHORT_VERSION' build '$BUILD_VERSION'" >&2
        exit 1
    fi
done
cp Resources/Info.plist "$STAMP_PLIST"
for TAG in v1 v1.2.3.4 vabc; do
    if ./scripts/stamp_version.sh "$TAG" 4242 "$STAMP_PLIST" >/dev/null 2>&1; then
        echo "version stamp FAILED: accepted malformed tag $TAG" >&2
        exit 1
    fi
    if ! cmp -s Resources/Info.plist "$STAMP_PLIST"; then
        echo "version stamp FAILED: rejected tag $TAG still modified the plist" >&2
        exit 1
    fi
done

# NUL-delimited tracked inputs only; the gates reject missing, untracked, symlinked,
# or undocumented sources before this list reaches swiftc.
SOURCES=()
while IFS= read -r -d '' source; do
    SOURCES+=("$source")
done < <(git ls-files -z 'Sources/MoveBreak/*.swift')

echo "==> Compiling"
mkdir -p build
swiftc -O \
    -sdk "$(xcrun --show-sdk-path)" \
    -target "$DEPLOY_TARGET" \
    -framework AppKit \
    -framework SwiftUI \
    -framework CoreAudio \
    -framework Security \
    -o build/MoveBreak \
    "${SOURCES[@]}"

echo "==> Checking documentation links and CLI coverage"
./scripts/check_documentation.sh ./build/MoveBreak

echo "==> Running self-test"
if SELF_TEST_OUTPUT=$(./build/MoveBreak --self-test 2>&1); then
    :
else
    SELF_TEST_STATUS=$?
    printf '%s\n' "$SELF_TEST_OUTPUT" >&2
    echo "self-test FAILED — run ./build/MoveBreak --self-test to see which cases" >&2
    exit "$SELF_TEST_STATUS"
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/MoveBreak "$APP/Contents/MacOS/MoveBreak"
cp Resources/Info.plist "$APP/Contents/Info.plist"

echo "==> Signing (identity: $IDENTITY)"
codesign --force --sign "$IDENTITY" "$APP"

echo "==> Verifying archive round trip"
# Same packaging script release.yml runs; the archive lives only in a temporary directory.
ARCHIVE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/movebreak-archive.XXXXXX")"
trap 'rm -rf "$ARCHIVE_DIR" ${STAMP_DIR:+"$STAMP_DIR"}' EXIT
./scripts/package_app.sh "$APP" "$ARCHIVE_DIR/MoveBreak.app.zip"
ditto -x -k "$ARCHIVE_DIR/MoveBreak.app.zip" "$ARCHIVE_DIR/extracted"
codesign --verify --strict "$ARCHIVE_DIR/extracted/MoveBreak.app"
"$ARCHIVE_DIR/extracted/MoveBreak.app/Contents/MacOS/MoveBreak" --help >/dev/null
echo "==> Archive round trip passed"

echo "==> Checking login item installer"
./scripts/check_login_item.sh --self-test
echo "==> Login item installer check passed"

if [ "$IDENTITY" = "-" ]; then
    echo
    echo "    Note: ad-hoc signed. Chrome will re-ask for Automation permission after"
    echo "    every rebuild. See README for the one-time stable-identity setup."
fi

echo
echo "Built $APP"
echo "  open ./$APP                     launch it"
echo "  ./build/MoveBreak --diagnose    watch detection live"
