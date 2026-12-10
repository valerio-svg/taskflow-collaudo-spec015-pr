#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
g="$(find_bin godot4 "${TASKFLOW_GODOT_APP:-/Applications/Godot.app/Contents/MacOS/Godot}")" || g="$(find_bin godot)" ||
  manca "Godot 4" "scarica Godot 4 da https://godotengine.org/download (o brew install --cask godot) e mettilo nel PATH come godot"
v="$("$g" --version 2>/dev/null | head -1)"
case "$v" in 4.*) ok "Godot $v ($g)" ;; esac
manca "Godot 4 (trovato '${v:-versione illeggibile}' in $g)" "scarica Godot 4 da https://godotengine.org/download"
