#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
is_mac || manca "Xcode (serve macOS)" "assegna il task a un membro con un Mac"
has xcodebuild || manca "xcodebuild" "installa Xcode dall'App Store, poi: sudo xcode-select -s /Applications/Xcode.app"
v="$(xcodebuild -version 2>/dev/null | head -1)"
[ -n "$v" ] || manca "Xcode completo (ci sono solo i Command Line Tools)" "installa Xcode e: sudo xcode-select -s /Applications/Xcode.app; sudo xcodebuild -license accept"
ok "$v"
