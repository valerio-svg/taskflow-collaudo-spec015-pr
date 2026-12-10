#!/usr/bin/env bash
# Un simulatore iOS disponibile. Non lo avvia.
. "$(dirname "$0")/_lib.sh"
is_mac || manca "simulatore iOS (serve macOS)" "assegna il task a un membro con un Mac"
has xcrun || manca "xcrun" "installa Xcode dall'App Store"
n="$(xcrun simctl list devices available 2>/dev/null | grep -E '^ +[^ ].*\([0-9A-F-]{36}\)' | grep -c .)"
[ "$n" -gt 0 ] || manca "nessun simulatore iOS disponibile" "Xcode → Settings → Platforms: scarica iOS, oppure xcodebuild -downloadPlatform iOS"
ok "$n simulatori iOS disponibili"
