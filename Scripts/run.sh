#!/bin/bash
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ ! -d "$DIR/.appbuild/AI Usages.app" ]; then
    echo "==> Building app first..."
    "$DIR/Scripts/build_app.sh"
fi

APP="$DIR/.appbuild/AI Usages.app"

echo "==> Starting AI Usages menu bar app..."
open "$APP"

# LaunchServices registers the dev bundle even though it lives in a hidden
# directory, which can make it appear as a second app in Launchpad. Unregister
# it after launch; the running process keeps working.
sleep 2
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREG" -u "$APP" >/dev/null 2>&1 || true

echo "==> AI Usages is now running in your macOS menu bar!"
