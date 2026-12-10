# Funzioni comuni alle sonde (SPEC-003 RF-2). Ogni sonda: una riga su stdout, exit 0 (ok) o 1 (manca).
# Nessun effetto collaterale: le sonde leggono, non installano, non avviano emulatori né server.
ok() { echo "ok: $*"; exit 0; }
manca() { echo "manca: $1 — $2"; exit 1; }   # manca <cosa> <come procurarsela>
has() { command -v "$1" >/dev/null 2>&1 || return 1; macos_stub "$1" && return 1; return 0; }
# Su macOS senza Command Line Tools, /usr/bin/git, python3, xcodebuild, xcrun aprono il dialogo di installazione,
# e /usr/bin/java quello di Java: non sono strumenti veri e la sonda non deve eseguirli.
macos_stub() {
  is_mac || return 1
  case "$(command -v "$1")" in
    /usr/bin/git|/usr/bin/python3|/usr/bin/xcodebuild|/usr/bin/xcrun) ! xcode-select -p >/dev/null 2>&1 ;;
    /usr/bin/java|/usr/bin/javac) ! /usr/libexec/java_home >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}
is_mac() { [ "$(uname -s)" = Darwin ]; }
# Cartella dell'Android SDK: variabili standard, poi le posizioni predefinite di Android Studio.
android_sdk() {
  local d
  for d in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
    [ -n "$d" ] && [ -d "$d" ] && { echo "$d"; return 0; }
  done
  return 1
}
# Primo eseguibile trovato tra PATH e i percorsi indicati.
find_bin() { # find_bin <nome> [percorso...]
  local n="$1" p; shift
  if has "$n"; then command -v "$n"; return 0; fi
  for p in "$@"; do [ -x "$p" ] && { echo "$p"; return 0; }; done
  return 1
}
