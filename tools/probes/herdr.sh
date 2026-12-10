#!/usr/bin/env bash
. "$(dirname "$0")/_lib.sh"
has herdr || manca "herdr" "installa Herdr: https://herdr.dev/"
# Il server si avvia solo con `herdr`; la sonda chiede e basta.
out="$(herdr agent list 2>&1 || true)"
case "$out" in *server_not_running*) manca "server herdr non avviato" "lancia herdr in un terminale" ;; esac
ok "herdr con server attivo"
