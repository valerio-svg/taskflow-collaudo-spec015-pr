#!/usr/bin/env bash
# Mappa dei client agente (SPEC-014 RF-3), letta da task-herdr.sh, da avvia.sh --ruolo e da task.sh check (team.tsv).
# Si carica con "source": non esegue nulla da sola.
#
# Ogni voce si dichiara con:
#   client_define <nome> <comando> <flag-modello> <modo-prompt> [<comando-di-ripiego>]
#   nome          come si scrive in team.tsv e in --agente (minuscolo: lettere, cifre, - e _)
#   comando       eseguibile nel PATH per l'avvio diretto (es. cursor-agent)
#   flag-modello  opzione con cui si passa il modello (es. --model, -m)
#   modo-prompt   come si passa il brief nell'avvio diretto: "arg" (argomento dopo --). È l'unico valore ammesso.
#   ripiego       comando alternativo se il primo manca nel PATH (es. agent per cursor)
# Una voce successiva con lo stesso nome sostituisce la precedente.
# I client del progetto vanno in tools/clients.local.sh: install.sh --update non lo tocca mai.

CLIENT_KINDS=(); CLIENT_CMDS=(); CLIENT_MODEL_FLAGS=(); CLIENT_PROMPT_MODES=(); CLIENT_FALLBACKS=()

client_define() {
  local name="${1:-}" cmd="${2:-}" flag="${3:-}" mode="${4:-}" fallback="${5:-}"
  [[ "$name" =~ ^[a-z][a-z0-9_-]*$ ]] || { echo "client_define: nome non valido '$name' (minuscolo: lettere, cifre, - e _)" >&2; return 1; }
  [ -n "$cmd" ] && [ -n "$flag" ] || { echo "client_define $name: servono comando e flag del modello" >&2; return 1; }
  [ "$mode" = arg ] || { echo "client_define $name: modo del prompt '$mode' non supportato (usa arg)" >&2; return 1; }
  CLIENT_KINDS+=("$name"); CLIENT_CMDS+=("$cmd"); CLIENT_MODEL_FLAGS+=("$flag")
  CLIENT_PROMPT_MODES+=("$mode"); CLIENT_FALLBACKS+=("$fallback")
}

# Cerca un client (l'ultima voce vince). Imposta CLIENT_CMD, CLIENT_MODEL_FLAG, CLIENT_PROMPT_MODE, CLIENT_FALLBACK.
client_lookup() {
  local i
  CLIENT_CMD=""; CLIENT_MODEL_FLAG=""; CLIENT_PROMPT_MODE=""; CLIENT_FALLBACK=""
  for ((i = ${#CLIENT_KINDS[@]} - 1; i >= 0; i--)); do
    if [ "${CLIENT_KINDS[$i]}" = "$1" ]; then
      CLIENT_CMD="${CLIENT_CMDS[$i]}"; CLIENT_MODEL_FLAG="${CLIENT_MODEL_FLAGS[$i]}"
      CLIENT_PROMPT_MODE="${CLIENT_PROMPT_MODES[$i]}"; CLIENT_FALLBACK="${CLIENT_FALLBACKS[$i]}"
      return 0
    fi
  done
  return 1
}

client_known() { client_lookup "$1"; }

# Nomi di tutti i client della mappa, separati da spazi (senza duplicati).
client_names() {
  local i out=" "
  for ((i = 0; i < ${#CLIENT_KINDS[@]}; i++)); do
    case "$out" in *" ${CLIENT_KINDS[$i]} "*) ;; *) out="$out${CLIENT_KINDS[$i]} " ;; esac
  done
  out="${out# }"; printf '%s\n' "${out% }"
}

# Client noti di base.
client_define claude claude --model arg
client_define codex codex --model arg
client_define cursor cursor-agent --model arg agent
client_define grok grok -m arg

# Client del progetto. Il file è opzionale e non viene mai sovrascritto dagli aggiornamenti.
TASKFLOW_CLIENTS_LOCAL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/clients.local.sh"
if [ -f "$TASKFLOW_CLIENTS_LOCAL" ]; then . "$TASKFLOW_CLIENTS_LOCAL"; fi
