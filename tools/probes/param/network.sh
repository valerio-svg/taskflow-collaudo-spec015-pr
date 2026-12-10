#!/usr/bin/env bash
# network:<host>[:porta] — raggiungibilità, con limite di tempo. Nessun dato inviato oltre la connessione.
. "$(dirname "$0")/../_lib.sh"
target="${1:-}"; [ -n "$target" ] || manca "host non indicato" "usa network:<host>, es. network:maven.google.com"
host="${target%%:*}"; port="${target#*:}"; [ "$port" != "$target" ] || port=443
case "$port" in ''|*[!0-9]*) manca "porta non valida in $target" "usa network:<host>:<porta>" ;; esac
if has curl; then
  # Raggiungibile solo se arriva una risposta HTTP, o se la connessione si apre e fallisce poi il TLS
  # (porta non HTTPS, certificato). Dietro un proxy un host negato dà 56 senza risposta: manca.
  rc=0; code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 8 "https://$host:$port/" 2>/dev/null)" || rc=$?
  case "$code" in ''|000) ;; *) ok "$host:$port raggiungibile (HTTP $code)" ;; esac
  case "$rc" in 35|51|58|59|60) ok "$host:$port raggiungibile (connessione aperta, TLS non concluso)" ;; esac
  manca "$host:$port non raggiungibile (curl $rc)" "controlla rete, proxy o VPN (HTTPS_PROXY) e la lista di accesso"
fi
if has nc; then nc -z -w 5 "$host" "$port" >/dev/null 2>&1 && ok "$host:$port raggiungibile"
  manca "$host:$port non raggiungibile" "controlla rete, proxy o VPN"; fi
manca "né curl né nc" "installa curl per verificare la rete"
