#!/usr/bin/env bash
# Un dispositivo o emulatore collegato e autorizzato. Nota: adb avvia il proprio server se non c'è.
. "$(dirname "$0")/_lib.sh"
sdk="$(android_sdk 2>/dev/null || true)"
adb="$(find_bin adb "$sdk/platform-tools/adb")" || manca "adb" "sdkmanager \"platform-tools\""
n="$("$adb" devices 2>/dev/null | awk -F'\t' 'NR > 1 && $2 == "device"' | grep -c .)"
[ "$n" -gt 0 ] || manca "nessun dispositivo adb pronto" "avvia un emulatore (emulator -avd <nome>) o collega un telefono con il debug USB autorizzato"
ok "$n dispositivi adb"
