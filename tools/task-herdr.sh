#!/usr/bin/env bash
# Avvia una nuova sessione in un checkout già preparato da Taskflow o Git.
set -euo pipefail

die() { printf '✗ %s\n' "$*" >&2; exit 1; }
usage() {
  printf '%s\n' 'Uso: task-herdr.sh <checkout> <nome-sessione> {<client> [--model <modello>] | --member <membro>} [prompt | --brief <file>] [--direct] [--no-board]'
  printf '%s\n' "Client: $(client_names) (mappa in tools/clients.sh; i propri in tools/clients.local.sh)"
}
# Mappa dei client (SPEC-014 RF-3): client_lookup dà comando, flag del modello e ripiego.
CLIENTS_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/clients.sh"
[ -r "$CLIENTS_LIB" ] || die "Manca clients.sh accanto al launcher: aggiorna con install.sh --update."
. "$CLIENTS_LIB"
if [ "${1:-}" = --help ]; then usage; exit 0; fi
if [ "$#" -lt 3 ]; then usage >&2; exit 1; fi

CHECKOUT="$(cd -- "$1" && pwd -P)" || die "Checkout non disponibile: $1"
NAME="$2"; KIND=""; shift 2
if [[ "$1" != --* ]]; then KIND="$1"; shift; fi
[[ "$NAME" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || die 'Usa un nome minuscolo di 1–32 caratteri, iniziando con una lettera.'
[ "$(git -C "$CHECKOUT" rev-parse --is-inside-work-tree 2>/dev/null)" = true ] || die "Serve un checkout Git: $CHECKOUT"

member_settings() {
  local team="$1"
  [ -r "$team" ] || return 1
  TASKFLOW_MEMBER="$MEMBER" awk -F'\t' '
    { sub(/\r$/, "") }
    /^#[[:space:]]*confermato:[[:space:]]*[^[:space:]]/ { confirmed = 1 }
    /^#/ || /^[[:space:]]*$/ { next }
    !header {
      header = NF
      for (i = 1; i <= NF; i++) {
        key = tolower($i); gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
        col[key] = i
      }
      if (!col["membro"] || !col["client"] || !col["modello"]) exit 1
      next
    }
    NF == header && $(col["membro"]) == ENVIRON["TASKFLOW_MEMBER"] {
      client = $(col["client"]); model = $(col["modello"]); matches++
    }
    END {
      if (!confirmed || matches != 1 || client == "" || model !~ /^[^[:space:]-][^[:cntrl:]]*$/) exit 1
      printf "%s\t%s\n", client, model
    }
  ' "$team"
}

BOARD=1; MODE=herdr; MODEL=""; MEMBER=""; PROMPT=""; PROMPT_SET=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --direct) MODE=direct; shift ;;
    --no-board) BOARD=0; shift ;;
    --member)
      [ "$#" -ge 2 ] && [ -n "$2" ] && [[ "$2" != --* ]] || die 'Indica un membro dopo --member.'
      [ -z "$MEMBER" ] || die 'Indica un solo membro.'
      MEMBER="$2"; shift 2 ;;
    --model)
      [ -n "${2:-}" ] && [[ "$2" != --* ]] || die 'Indica un modello dopo --model.'
      [ -z "$MODEL" ] || die 'Indica un solo modello.'
      MODEL="$2"; shift 2 ;;
    --brief)
      [ "$PROMPT_SET" = 0 ] || die 'Indica un solo brief o prompt.'
      [ -f "${2:-}" ] && [ -r "$2" ] || die "Brief non leggibile: ${2:-}"
      # Il suffisso temporaneo conserva anche le righe finali del brief.
      PROMPT="$(cat -- "$2" && printf .)" || die "Impossibile leggere il brief: $2"
      PROMPT="${PROMPT%.}"; PROMPT_SET=1; shift 2 ;;
    --*) die "Opzione sconosciuta: $1" ;;
    *)
      [ "$PROMPT_SET" = 0 ] || die 'Indica un solo brief o prompt.'
      PROMPT="$1"; PROMPT_SET=1; shift ;;
  esac
done

if [ -n "$MEMBER" ]; then
  [ -z "$KIND$MODEL" ] || die 'Con --member, client e modello vengono da team.tsv.'
  TEAM_ROOT="$(git -C "$CHECKOUT" rev-parse --show-toplevel)"
  SETTINGS="$(member_settings "$TEAM_ROOT/team.tsv")" ||
    die "Membro '$MEMBER' assente o ambiguo, team.tsv da confermare oppure client o modello non valido."
  IFS=$'\t' read -r KIND MODEL <<< "$SETTINGS"
  if [ "$PROMPT_SET" = 1 ]; then
    HEADER="$(printf 'Membro assegnato: %s\nClient scelto: %s\nModello richiesto: %s\n\n.' "$MEMBER" "$KIND" "$MODEL")"
    PROMPT="${HEADER%.}$PROMPT"
  fi
  if [ "$MODEL" = default ]; then MODEL=""; fi
fi
client_lookup "$KIND" ||
  die "Agente sconosciuto o mancante${KIND:+: $KIND}. Client noti: $(client_names). Per un client nuovo aggiungi client_define in tools/clients.local.sh."
CLIENT="$CLIENT_CMD"; MODEL_FLAG="$CLIENT_MODEL_FLAG"

# Apre la postazione se non è già attiva. Un problema qui non blocca l'agente.
if [ "$BOARD" = 1 ]; then
  HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  PROJECT="$(git -C "$CHECKOUT" rev-parse --show-toplevel)"
  COMMON="$(git -C "$CHECKOUT" rev-parse --path-format=absolute --git-common-dir)"
  if [ "$(basename "$COMMON")" = .git ]; then PROJECT="$(dirname "$COMMON")"; fi
  if [ -f "$HERE/avvia.sh" ]; then
    if ! (cd "$PROJECT" && bash "$HERE/avvia.sh" --port "${TASKFLOW_BOARD_PORT:-4790}" --stato) | grep -Fq 'Postazione attiva'; then
      (cd "$PROJECT" && bash "$HERE/avvia.sh" --port "${TASKFLOW_BOARD_PORT:-4790}" "$PROJECT") ||
        printf '%s\n' "Postazione non aperta: l'agente parte comunque. Usa --no-board per saltarla." >&2
    fi
  else
    printf '%s\n' 'Postazione non aperta: manca avvia.sh accanto al launcher.' >&2
  fi
fi

MODEL_ARGS=()
if [ -n "$MODEL" ]; then MODEL_ARGS=("$MODEL_FLAG" "$MODEL"); fi

if [ "$MODE" = direct ]; then
  if [ -n "$CLIENT_FALLBACK" ] && ! command -v "$CLIENT" >/dev/null; then CLIENT="$CLIENT_FALLBACK"; fi
  command -v "$CLIENT" >/dev/null || die "Il client $CLIENT non è disponibile nel PATH."
  cd -- "$CHECKOUT"
  if [ -n "$PROMPT" ]; then MODEL_ARGS+=(-- "$PROMPT"); fi
  exec "$CLIENT" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"}
fi

[ "${HERDR_ENV:-}" = 1 ] || die 'Esegui il launcher in un terminale gestito da Herdr, oppure usa --direct.'
command -v herdr >/dev/null || die 'Herdr non è disponibile nel PATH.'
command -v jq >/dev/null || die 'Il launcher Herdr richiede jq.'

ENV_ARGS=()
if [ -n "${TASKFLOW_ME:-}" ]; then ENV_ARGS=(--env "TASKFLOW_ME=$TASKFLOW_ME"); fi
WORKSPACE="$(herdr workspace create --cwd "$CHECKOUT" --label "$NAME" --no-focus ${ENV_ARGS[@]+"${ENV_ARGS[@]}"})"
PANE="$(printf '%s\n' "$WORKSPACE" | jq -er '.result.root_pane.pane_id | select(type == "string" and length > 0)')" ||
  die 'Herdr ha risposto senza ID del pane. Controlla il workspace creato.'
START_ARGS=(--kind "$KIND" --pane "$PANE")
if [ -n "$MODEL" ]; then START_ARGS+=(-- "${MODEL_ARGS[@]}"); fi
if ! herdr agent start "$NAME" "${START_ARGS[@]}"; then
  die "Avvio di $KIND fallito${MODEL:+ con il modello $MODEL}. Leggi il pane con: herdr pane read $PANE. Correggi la scelta prima di riprovare."
fi
if [ -n "$PROMPT" ]; then
  PROMPT_ARGS=()
  if [[ "$PROMPT" = -* ]]; then PROMPT_ARGS=(--); fi
  if ! herdr agent prompt "$NAME" ${PROMPT_ARGS[@]+"${PROMPT_ARGS[@]}"} "$PROMPT"; then
    die "Brief non inviato alla sessione $NAME. Controlla il pane $PANE prima di riprovare."
  fi
fi
