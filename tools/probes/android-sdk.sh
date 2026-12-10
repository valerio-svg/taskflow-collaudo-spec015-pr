#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
sdk="$(android_sdk)" || manca "Android SDK" "installa Android Studio (https://developer.android.com/studio) o le command-line tools, poi imposta ANDROID_HOME"
[ -d "$sdk/platform-tools" ] || manca "platform-tools in $sdk" "sdkmanager \"platform-tools\""
[ -d "$sdk/platforms" ] && [ -n "$(ls "$sdk/platforms" 2>/dev/null)" ] || manca "nessuna piattaforma in $sdk/platforms" "sdkmanager \"platforms;android-35\""
ok "Android SDK in $sdk"
