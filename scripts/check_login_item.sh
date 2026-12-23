#!/bin/bash
# Exercise the login installer without touching the user's launchd session.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

validate_plist() {
    local plist="$1" expected="$2"
    plutil -lint "$plist" || return 1
    python3 - "$plist" "$expected" <<'PY'
import plistlib
import sys

with open(sys.argv[1], 'rb') as f:
    plist = plistlib.load(f)
if plist.get('Label') != 'com.mike.movebreak':
    sys.exit('login item check failed: unexpected Label')
if plist.get('ProgramArguments') != [sys.argv[2]]:
    sys.exit('login item check failed: unexpected ProgramArguments')
PY
}

if [ "${1:-}" = "--validate-plist" ] && [ "$#" -eq 3 ]; then
    validate_plist "$2" "$3"
    exit
fi
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--self-test" ]; }; then
    echo "Usage: scripts/check_login_item.sh [--self-test]" >&2
    exit 1
fi

TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/movebreak-login-check.XXXXXX")"
trap 'rm -rf "$TEMP_ROOT"' EXIT
mkdir -p "$TEMP_ROOT/bin"
cat > "$TEMP_ROOT/bin/launchctl" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" >> "$LAUNCHCTL_LOG"
STUB
chmod +x "$TEMP_ROOT/bin/launchctl"
export PATH="$TEMP_ROOT/bin:$PATH"
if [ "$(command -v launchctl)" != "$TEMP_ROOT/bin/launchctl" ]; then
    echo "login item check failed: launchctl stub not resolved" >&2
    exit 1
fi

for name in 'plain checkout' 'checkout & special <test>'; do
    checkout="$TEMP_ROOT/$name"
    export HOME="$TEMP_ROOT/home-$name"
    export LAUNCHCTL_LOG="$TEMP_ROOT/launchctl-log"
    mkdir -p "$checkout/scripts" "$checkout/MoveBreak.app/Contents/MacOS" "$HOME"
    cp "$ROOT/scripts/install_login_item.sh" "$checkout/scripts/"
    printf '#!/bin/bash\nexit 0\n' > "$checkout/MoveBreak.app/Contents/MacOS/MoveBreak"
    chmod +x "$checkout/MoveBreak.app/Contents/MacOS/MoveBreak"
    : > "$LAUNCHCTL_LOG"
    app_binary="$(cd "$checkout" && pwd)/MoveBreak.app/Contents/MacOS/MoveBreak"
    plist="$HOME/Library/LaunchAgents/com.mike.movebreak.plist"
    domain="gui/$(id -u)"

    "$checkout/scripts/install_login_item.sh"
    printf 'bootout\n%s/com.mike.movebreak\nbootstrap\n%s\n%s\n' \
        "$domain" "$domain" "$plist" > "$TEMP_ROOT/expected-log"
    cmp "$TEMP_ROOT/expected-log" "$LAUNCHCTL_LOG"
    validate_plist "$plist" "$app_binary"

    "$checkout/scripts/install_login_item.sh" --uninstall
    printf 'bootout\n%s/com.mike.movebreak\n' "$domain" >> "$TEMP_ROOT/expected-log"
    cmp "$TEMP_ROOT/expected-log" "$LAUNCHCTL_LOG"
    if [ -e "$plist" ]; then
        echo "login item check failed: uninstall left $plist" >&2
        exit 1
    fi
done

bad_plist="$TEMP_ROOT/bad.plist"
cat > "$bad_plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.mike.movebreak</string>
<key>ProgramArguments</key><array><string>/checkout & bad/MoveBreak</string></array>
</dict></plist>
PLIST
if validate_plist "$bad_plist" '/checkout & bad/MoveBreak' > "$TEMP_ROOT/bad-output" 2>&1; then
    echo "login item check failed: accepted unescaped ampersand" >&2
    exit 1
fi
echo "Login item check passed, including invalid plist rejection."
