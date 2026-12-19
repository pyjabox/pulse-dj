#!/bin/zsh
# Builds Pulse and installs it as /Applications/Pulse.app (Launchpad, Spotlight, Dock).
# The music folder is remembered (from /Applications the app can't find it next to itself).
# Usage: scripts/install-app.sh [--open]
set -euo pipefail
cd "$(dirname "$0")/.."

if pgrep -f '/Applications/Pulse.app/Contents/MacOS/Pulse' >/dev/null; then
    echo "Pulse is running from /Applications: quit it first" >&2
    exit 1
fi
scripts/build-app.sh >/dev/null
rm -rf /Applications/Pulse.app
ditto build/Pulse.app /Applications/Pulse.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Pulse.app >/dev/null 2>&1 || true

MUSIC="$(cd .. && pwd)/music"
if ! defaults read local.pulse.dj musicFolder >/dev/null 2>&1 && [[ -d "$MUSIC/.pulse" ]]; then
    defaults write local.pulse.dj musicFolder "$MUSIC"
    echo "music folder: $MUSIC"
fi
[[ -x "$HOME/Library/Application Support/Pulse/mlx/bin/python3" ]] || echo "note: stems for new tracks need scripts/setup-stems.sh (or the app's SET UP STEMS button)"
echo "installed /Applications/Pulse.app ($(defaults read /Applications/Pulse.app/Contents/Info CFBundleVersion))"
[[ "${1:-}" == "--open" ]] && open /Applications/Pulse.app
exit 0
