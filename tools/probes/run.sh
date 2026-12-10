#!/usr/bin/env bash
# Esegue la sonda di una capacità: tools/probes/run.sh <capacità>  (es. android-emulator, jdk17, network:host:443)
# Una sonda in tools/probes.local/ ha la precedenza su quella di base con lo stesso nome.
# Le sonde con parametro (network:<host>, jdk<N>) stanno in param/, così jdk o network da soli non risultano capacità.
# Massimo 10 secondi (PROBE_TIMEOUT); oltre, la capacità risulta mancante.
cap="${1:-}"; [ -n "$cap" ] || { echo "Uso: tools/probes/run.sh <capacità>" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"; local_dir="$here/../probes.local"
base_dir="$here"
case "$cap" in
  network:*) name=network; arg="${cap#network:}"; base_dir="$here/param" ;;
  jdk[0-9]*) name=jdk; arg="${cap#jdk}"; base_dir="$here/param" ;;
  *:*) name="${cap%%:*}"; arg="${cap#*:}" ;;
  *) name="$cap"; arg="" ;;
esac
case "$name" in ''|_*|*/*|*..*) echo "manca: nome di capacità non valido '$cap' — usa un nome del catalogo"; exit 1 ;; esac
# jdk17 o network:host si possono sostituire anche per intero: tools/probes.local/jdk17.sh
if [ -f "$local_dir/$cap.sh" ]; then probe="$local_dir/$cap.sh"; arg=""
elif [ -f "$local_dir/$name.sh" ]; then probe="$local_dir/$name.sh"
elif [ -f "$base_dir/$name.sh" ]; then probe="$base_dir/$name.sh"
else echo "manca: nessuna sonda per '$cap' — aggiungi tools/probes.local/$name.sh"; exit 1; fi
limit="${PROBE_TIMEOUT:-10}"
case "$limit" in ''|*[!0-9]*|0) echo "manca: PROBE_TIMEOUT deve essere un numero di secondi > 0 — es. PROBE_TIMEOUT=10"; exit 1 ;; esac
out="$(mktemp "${TMPDIR:-/tmp}/probe.XXXXXX")"
# Gruppo di processi proprio (set -m): al timeout si fermano anche i comandi lanciati dalla sonda.
set -m
bash "$probe" ${arg:+"$arg"} >"$out" 2>/dev/null </dev/null &
pid=$!; waited=0; set +m
while kill -0 "$pid" 2>/dev/null; do
  if [ "$waited" -ge $((limit * 10)) ]; then
    kill -TERM -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null; sleep 0.2
    kill -KILL -- "-$pid" 2>/dev/null || kill -9 "$pid" 2>/dev/null
    rm -f "$out"; echo "manca: la sonda $name non ha risposto entro ${limit}s — controlla l'installazione a mano"; exit 1
  fi
  sleep 0.1; waited=$((waited + 1))
done
wait "$pid"; rc=$?
line="$(head -1 "$out")"; rm -f "$out"
[ -n "$line" ] || { [ "$rc" = 0 ] && line="ok: $cap" || line="manca: $cap — la sonda non ha spiegato il motivo"; }
echo "$line"; [ "$rc" = 0 ]
