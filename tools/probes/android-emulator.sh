#!/usr/bin/env bash
# Un AVD elencato e il binario dell'emulatore. Non avvia l'emulatore.
. "$(dirname "$0")/_lib.sh"
sdk="$(android_sdk 2>/dev/null || true)"
emu="$(find_bin emulator "$sdk/emulator/emulator")" || manca "emulatore Android" "sdkmanager \"emulator\" (o da Android Studio: SDK Manager → SDK Tools → Android Emulator)"
avds="$("$emu" -list-avds 2>/dev/null | grep -v '^INFO' | grep -c .)"
[ "$avds" -gt 0 ] || manca "nessun AVD" "crea un dispositivo: avdmanager create avd -n test -k \"system-images;android-35;google_apis;$(uname -m | sed 's/x86_64/x86_64/;s/arm64/arm64-v8a/;s/aarch64/arm64-v8a/')\" (o Device Manager in Android Studio)"
ok "$avds AVD con $emu"
