#!/usr/bin/env bash
# task.sh — flusso Spec → Freeze → Task con prenotazione via git.
# Funziona su macOS, Linux e Windows (Git Bash). Nessuna dipendenza oltre git/awk/sed.
#
# Il "lock" di un task è un commit pushato sul ramo di stato (STATE_BRANCH, di default BASE_BRANCH):
# se due persone prenotano lo stesso task, il secondo push viene rifiutato
# (non fast-forward), lo script riallinea, vede il task già preso e si ferma.
# Con STATE_BRANCH diverso da BASE_BRANCH lo stato (spec, task, referti) vive sul ramo di stato
# e il codice si integra in BASE_BRANCH: i due rami non si mescolano.
#
# Con PUSH=0 i commit su BASE_BRANCH restano locali e sono serializzati da un mutex nel Git comune.
# BRANCHES=0 usa un checkout condiviso. AGENTIC=1 BRANCHES=1 usa rami e worktree separati.
# Owner nel formato persona/agente@macchina: vedi me() e TASKFLOW_ME/PERSON/AGENT/MACHINE.
set -euo pipefail

CALLER_DIR="$PWD"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "✗ Non sei in un repository git" >&2; exit 1; }
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# Checkout in cui si lavora: di solito l'hub stesso. Repo fratelli (SPEC-015 RF-3): dalla worktree di un repo
# fratello, che non ha .taskflow, si lancia tools/task.sh dell'hub; stato e configurazione restano nell'hub.
WORK_DIR="$ROOT"
if [ ! -f "$ROOT/.taskflow" ] && [ -f "$SELF_DIR/../.taskflow" ] &&
   HUB_ROOT="$(git -C "$SELF_DIR/.." rev-parse --show-toplevel 2>/dev/null)" && [ -n "$HUB_ROOT" ] &&
   [ "$(cd "$HUB_ROOT" && pwd -P)" = "$(cd "$SELF_DIR/.." && pwd -P)" ]; then
  ROOT="$HUB_ROOT"
fi
cd "$ROOT"

BASE_BRANCH=develop; REMOTE=origin; BRANCH_PREFIX=task/; PUSH=1; BRANCHES=1; AGENTIC=0; MAX_WORKERS=2
ORCHESTRATOR_ID=""; HUMAN_ID=""
BRANCH_TEMPLATE=""; STATE_BRANCH=""; FINISH_MODE=""; REPOS=""
[ -f .taskflow ] && . ./.taskflow
# Ramo di stato (SPEC-015 RF-1): senza STATE_BRANCH lo stato resta su BASE_BRANCH, come sempre.
[ -n "$STATE_BRANCH" ] || STATE_BRANCH="$BASE_BRANCH"
# Finish (SPEC-015 RF-2): merge (default) integra in BASE_BRANCH con un push; pr apre una pull request.
[ -n "$FINISH_MODE" ] || FINISH_MODE=merge
# Con FINISH_MODE=pr il merge dello SHA approvato si pubblica su questo ramo, testa della PR.
INTEGRATION_PREFIX=integra/
# Nome dei rami: senza BRANCH_TEMPLATE vale {prefix}{id}-{slug}, cioè il nome di sempre.
[ -n "$BRANCH_TEMPLATE" ] || BRANCH_TEMPLATE="{prefix}{id}-{slug}"
FINISH_AS_ORCHESTRATOR=0
SPECS_DIR=specs; TASKS_DIR=tasks
SPEC_STATUSES="draft frozen ready done"
TASK_STATUSES="todo in-progress in-review integrating changes-requested suspended done"

# ---------- utilità ----------
die()  { echo "✗ $*" >&2; exit 1; }
info() { echo "→ $*"; }
ok()   { echo "✓ $*"; }
now()  { date -u +%Y-%m-%dT%H:%MZ; }
# Identità: persona/agente@macchina (es. andrea/claude@mac; andrea@dell per il lavoro a mano).
# TASKFLOW_ME la impone per intero; altrimenti TASKFLOW_PERSON (default git user.name),
# TASKFLOW_AGENT (default vuoto) e TASKFLOW_MACHINE (default hostname breve).
me_person() {
  if [ -n "${TASKFLOW_ME:-}" ]; then printf '%s\n' "${TASKFLOW_ME%%[/@]*}"; return; fi
  if [ -n "${TASKFLOW_PERSON:-}" ]; then printf '%s\n' "$TASKFLOW_PERSON"; return; fi
  local n; n="$(git config user.name || true)"; [ -n "$n" ] || n="$(git config user.email || true)"
  [ -n "$n" ] || die "Configura git user.name (o TASKFLOW_PERSON)"; printf '%s\n' "$n"
}
me() {
  if [ -n "${TASKFLOW_ME:-}" ]; then printf '%s\n' "$TASKFLOW_ME"; return; fi
  local p a m; p="$(me_person)"; a="${TASKFLOW_AGENT:-}"
  # Una persona che contiene già @ o / (es. una mail come git user.name) è un'identità completa.
  case "$p" in */*|*@*) printf '%s\n' "$p"; return ;; esac
  m="${TASKFLOW_MACHINE-}"; [ -n "${TASKFLOW_MACHINE+x}" ] || m="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
  m="$(printf '%s' "$m" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed 's/[^a-z0-9._-]/-/g')"
  printf '%s%s%s\n' "$p" "${a:+/$a}" "${m:+@$m}"
}
# Un task è mio se l'owner coincide con me(), o con il solo nome semplice (formato vecchio).
owner_is_me() {
  local o="$1"; [ -n "$o" ] || return 1
  [ "$o" = "$(me)" ] && return 0
  # Formato vecchio: l'owner era il solo nome (senza @ né /, che me() già restituisce per intero).
  case "$o" in */*|*@*) return 1 ;; esac
  [ "$o" = "$(me_person)" ]
}
slug() { echo "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//' | cut -c1-40; }
esc() { printf '%s' "$1" | sed 's/[\/&|]/\\&/g'; }
# Nome del ramo da BRANCH_TEMPLATE. Segnaposto: {prefix} {id} {slug} {spec} {date}.
# Il nome si calcola una volta sola, al claim, e si salva nel campo branch: del task.
# Da quel momento il task si ritrova dal campo, mai interpretando il nome del ramo.
_branch_render() {
  printf '%s' "$1" | sed -e "s/{prefix}/$(esc "$2")/g" -e "s/{id}/$(esc "$3")/g" -e "s/{slug}/$(esc "$4")/g" \
    -e "s/{spec}/$(esc "$5")/g" -e "s/{date}/$(esc "$6")/g" | sed 's/[-_./]*$//'
}
# Stampa il motivo e restituisce 0 se BRANCH_TEMPLATE non è valido; restituisce 1 (muto) se va bene.
branch_template_error() {
  local rest sample
  case "$BRANCH_TEMPLATE" in *"{id}"*|*"{slug}"*) ;;
    *) echo "BRANCH_TEMPLATE '$BRANCH_TEMPLATE' deve contenere {id} oppure {slug}"; return 0 ;; esac
  rest="$(printf '%s' "$BRANCH_TEMPLATE" | sed 's/{prefix}//g; s/{id}//g; s/{slug}//g; s/{spec}//g; s/{date}//g')"
  case "$rest" in *"{"*|*"}"*)
    echo "BRANCH_TEMPLATE '$BRANCH_TEMPLATE' ha un segnaposto sconosciuto (ammessi: {prefix} {id} {slug} {spec} {date})"; return 0 ;; esac
  sample="$(_branch_render "$BRANCH_TEMPLATE" "$BRANCH_PREFIX" T-000-00 esempio SPEC-000 20260101)"
  if [ -z "$sample" ] || ! git check-ref-format --branch "$sample" >/dev/null 2>&1; then
    echo "BRANCH_TEMPLATE '$BRANCH_TEMPLATE' produce un nome non valido per git (es. '$sample')"; return 0
  fi
  case "$sample" in "$BASE_BRANCH"|"$STATE_BRANCH"|main|master|lane/*)
    echo "BRANCH_TEMPLATE '$BRANCH_TEMPLATE' produce nomi riservati (es. '$sample'): evita $BASE_BRANCH, main, master e lane/"; return 0 ;; esac
  return 1
}
# Nome del ramo per il file del task $1, con la data di oggi (UTC, AAAAMMGG).
branch_name_for() {
  local tf="$1" id sp base slug_part name
  id="$(fm_get "$tf" id)"; sp="$(fm_get "$tf" spec)"; base="$(basename "$tf" .md)"
  slug_part="${base#"$id"}"; slug_part="${slug_part#-}"
  name="$(_branch_render "$BRANCH_TEMPLATE" "$BRANCH_PREFIX" "$id" "$slug_part" "$sp" "$(date -u +%Y%m%d)")"
  { [ -n "$name" ] && git check-ref-format --branch "$name" >/dev/null 2>&1; } || return 1
  printf '%s\n' "$name"
}
in_list() { local x="$1"; shift; for i in $*; do [ "$i" = "$x" ] && return 0; done; return 1; }

# front matter: blocco tra le prime due righe '---'
fm_get() { [ -f "${1:-}" ] || return 0; awk -v k="$2" '/^---[[:space:]]*$/{n++; if(n==2) exit; next} n==1 && index($0,k":")==1 {sub("^"k":[ ]*",""); sub(/[ \r]+$/,""); print; exit}' "$1"; }
fm_set() {
  [ -f "${1:-}" ] || return 1
  local tmp; tmp="$(mktemp)"
  awk -v k="$2" -v v="$3" '
    /^---[[:space:]]*$/ { if (++n == 2 && !found) print k": "v }
    n==1 && index($0,k":")==1 { print k": "v; found=1; next }
    {print}
  ' "$1" > "$tmp"
  cat "$tmp" > "$1"; rm -f "$tmp"
}
log_line() { local msg; msg="$(printf '%s' "$2" | tr '[:cntrl:]' ' ')"; printf -- '- %s — %s — %s\n' "$(now)" "$(me)" "$msg" >> "$1"; }

spec_file() { local f; f="$(find "$SPECS_DIR" -maxdepth 1 \( -name "$1-*.md" -o -name "$1.md" \) 2>/dev/null | head -1)"; [ -n "$f" ] || die "Spec $1 non trovata"; echo "$f"; }
task_file() { local f; f="$(find "$TASKS_DIR" -mindepth 2 -maxdepth 2 \( -name "$1-*.md" -o -name "$1.md" \) 2>/dev/null | head -1)"; [ -n "$f" ] || die "Task $1 non trovato"; echo "$f"; }
all_specs() { find "$SPECS_DIR" -maxdepth 1 -name 'SPEC-*.md' 2>/dev/null | sort; }
all_tasks() { find "$TASKS_DIR" -mindepth 2 -maxdepth 2 -name 'T-*.md' 2>/dev/null | sort; }

# ---------- ramo di stato (SPEC-015 RF-1) ----------
# Lo STATO (spec, task, referti, prenotazioni) vive su STATE_BRANCH; il CODICE si integra in BASE_BRANCH.
# Di default coincidono e tutto funziona come sempre.
state_split() { [ "$STATE_BRANCH" != "$BASE_BRANCH" ]; }
state_branch_error() {
  case "$STATE_BRANCH" in main|master|lane/*)
    echo "STATE_BRANCH '$STATE_BRANCH' è un nome riservato: evita main, master e lane/"; return 0 ;; esac
  git check-ref-format --branch "$STATE_BRANCH" >/dev/null 2>&1 ||
    { echo "STATE_BRANCH '$STATE_BRANCH' non è un nome di ramo valido"; return 0; }
  return 1
}
# Ref da cui leggere lo stato senza checkout: quella remota se PUSH=1, altrimenti la locale. Vuota se manca.
state_ref() {
  if [ "$PUSH" = 1 ] && git rev-parse -q --verify "refs/remotes/$REMOTE/$STATE_BRANCH^{commit}" >/dev/null; then
    echo "refs/remotes/$REMOTE/$STATE_BRANCH"
  elif git rev-parse -q --verify "refs/heads/$STATE_BRANCH^{commit}" >/dev/null; then
    echo "refs/heads/$STATE_BRANCH"
  fi
  return 0
}
# Punta del codice integrato. Con lo stato separato è BASE_BRANCH (remoto se PUSH=1), mai il checkout di stato.
code_tip() {
  if ! state_split; then git rev-parse HEAD; return; fi
  if [ "$PUSH" = 1 ]; then
    git fetch -q "$REMOTE" "refs/heads/$BASE_BRANCH:refs/remotes/$REMOTE/$BASE_BRANCH" ||
      die "Il ramo $BASE_BRANCH non è disponibile sul remoto."
    git rev-parse --verify "refs/remotes/$REMOTE/$BASE_BRANCH^{commit}"
  else
    git rev-parse --verify "refs/heads/$BASE_BRANCH^{commit}" || die "Il ramo $BASE_BRANCH non esiste."
  fi
}
# Primo uso: crea il ramo di stato dalla punta di BASE_BRANCH (STATE_CREATED=1). Se esiste non fa nulla.
STATE_CREATED=0
ensure_state_branch() {
  state_split || return 0
  local base rc=0
  if [ "$PUSH" = 1 ]; then
    git ls-remote --exit-code --heads "$REMOTE" "refs/heads/$STATE_BRANCH" >/dev/null 2>&1 || rc=$?
    if [ "$rc" != 0 ]; then
      [ "$rc" = 2 ] || die "Remoto non raggiungibile: non posso verificare il ramo di stato $STATE_BRANCH."
      if base="$(git rev-parse -q --verify "refs/heads/$STATE_BRANCH^{commit}")"; then
        # Un ramo di stato solo locale si pubblica così com'è: non si riparte dal base perdendone la storia.
        git push -q "$REMOTE" "$base:refs/heads/$STATE_BRANCH" 2>/dev/null ||
          die "Pubblicazione del ramo di stato locale $STATE_BRANCH non riuscita."
        info "Pubblicato il ramo di stato locale $STATE_BRANCH."
      else
        base="$(code_tip)" || exit 1
        if git push -q "$REMOTE" "$base:refs/heads/$STATE_BRANCH" 2>/dev/null; then STATE_CREATED=1
        else
          # Un collega può averlo creato un attimo prima: si usa il suo.
          git ls-remote --exit-code --heads "$REMOTE" "refs/heads/$STATE_BRANCH" >/dev/null 2>&1 ||
            die "Creazione del ramo di stato $STATE_BRANCH non riuscita."
        fi
      fi
    fi
    git fetch -q "$REMOTE" "refs/heads/$STATE_BRANCH:refs/remotes/$REMOTE/$STATE_BRANCH" ||
      die "Non riesco a leggere il ramo di stato $STATE_BRANCH."
  else
    git rev-parse -q --verify "refs/heads/$STATE_BRANCH" >/dev/null && return 0
    base="$(code_tip)" || exit 1
    git branch "$STATE_BRANCH" "$base" >/dev/null || die "Creazione del ramo di stato $STATE_BRANCH non riuscita."
    STATE_CREATED=1
  fi
  if [ "$STATE_CREATED" = 1 ]; then info "Creato il ramo di stato $STATE_BRANCH da $BASE_BRANCH (${base:0:12})."; fi
  return 0
}
# Fuori dal checkout di stato (worktree, ramo task, BASE_BRANCH) i comandi in lettura vedono spec e task
# del ramo di stato tramite una copia temporanea: SPECS_DIR e TASKS_DIR puntano lì.
STATE_VIEW=""
_exit_cleanup() {
  [ "$BASH_SUBSHELL" -eq 0 ] || return 0
  if [ "$LOCK_HELD" = 1 ]; then rmdir "$LOCKDIR" 2>/dev/null || true; fi
  if [ -n "$STATE_VIEW" ]; then rm -rf "$STATE_VIEW"; fi
  return 0
}
state_view() {
  state_split || return 0
  [ -z "$STATE_VIEW" ] || return 0
  [ "$(git rev-parse --abbrev-ref HEAD)" != "$STATE_BRANCH" ] || return 0
  local ref dir
  if [ "$PUSH" = 1 ]; then
    git fetch -q "$REMOTE" "refs/heads/$STATE_BRANCH:refs/remotes/$REMOTE/$STATE_BRANCH" 2>/dev/null || true
  fi
  ref="$(state_ref)"
  # Ramo di stato non ancora creato: lo stato è ancora quello del checkout.
  [ -n "$ref" ] || return 0
  STATE_VIEW="$(mktemp -d "${TMPDIR:-/tmp}/taskflow-state.XXXXXXXX")" || die "Copia del ramo di stato non riuscita."
  trap _exit_cleanup EXIT
  for dir in "$SPECS_DIR" "$TASKS_DIR"; do
    mkdir -p "$STATE_VIEW/$dir"
    if [ -n "$(git ls-tree --name-only "$ref" -- "$dir")" ]; then
      git archive --format=tar "$ref" -- "$dir" | tar -xf - -C "$STATE_VIEW" ||
        die "Lettura di $dir dal ramo di stato non riuscita."
    fi
  done
  SPECS_DIR="$STATE_VIEW/$SPECS_DIR"; TASKS_DIR="$STATE_VIEW/$TASKS_DIR"
}
state_view_off() {
  [ -n "$STATE_VIEW" ] || return 0
  rm -rf "$STATE_VIEW"; STATE_VIEW=""; SPECS_DIR=specs; TASKS_DIR=tasks
}
# Percorso di un file di stato nel repository (senza il prefisso della copia temporanea).
state_path() { if [ -n "$STATE_VIEW" ]; then printf '%s\n' "${1#"$STATE_VIEW"/}"; else printf '%s\n' "$1"; fi; }
# Corsie future e ramo di stato separato non sono ancora combinabili.
require_no_lane_split() {
  state_split || return 0
  die "Le corsie future non sono disponibili con STATE_BRANCH ($STATE_BRANCH): usa la corsia corrente."
}

require_base() {
  local cur; cur="$(git rev-parse --abbrev-ref HEAD)"
  if state_split && [ "$cur" != "$STATE_BRANCH" ]; then
    ensure_state_branch
    if [ "$cur" = "$BASE_BRANCH" ] && [ "$STATE_CREATED" = 1 ]; then
      if [ "$PUSH" = 1 ]; then git switch -q -c "$STATE_BRANCH" --track "$REMOTE/$STATE_BRANCH"
      else git switch -q "$STATE_BRANCH"; fi ||
        die "Ramo di stato creato: passa al suo checkout con git switch $STATE_BRANCH"
      cur="$STATE_BRANCH"
      ok "Sei sul ramo di stato $STATE_BRANCH: da qui si gestiscono spec e task."
    fi
  fi
  [ "$cur" = "$STATE_BRANCH" ] || die "Operazione da fare su '$STATE_BRANCH' (sei su '$cur').
  Committa/pusha il lavoro sul tuo ramo, poi: git switch $STATE_BRANCH"
  git diff --cached --quiet || die "Hai modifiche in stage: committale o toglile prima."
  # Modalità locale classica: un task file modificato da un altro agente (es. spunte) non deve
  # bloccare tutti. Ogni operazione committa solo i propri file (pathspec), quindi basta l'assenza di stage.
  [ "$PUSH:$AGENTIC" = 0:0 ] && return 0
  if [ "$AGENTIC" = 1 ]; then
    git ls-files --error-unmatch .taskflow >/dev/null 2>&1 && git diff --quiet -- .taskflow ||
      die "Committa .taskflow sul ramo $STATE_BRANCH prima di proseguire."
  fi
  git diff --quiet -- "$SPECS_DIR" "$TASKS_DIR" || die "Modifiche non committate in $SPECS_DIR/ o $TASKS_DIR/: sistemale prima."
  [ -z "$(git ls-files --others --exclude-standard -- "$SPECS_DIR" "$TASKS_DIR")" ] || die "File nuovi non committati in $SPECS_DIR/ o $TASKS_DIR/: committali prima."
}
sync_base() { [ "$PUSH" = 0 ] && return 0; git pull -q --rebase --autostash "$REMOTE" "$STATE_BRANCH" || die "Pull fallito: risolvi e riprova."; }
# Allinea il checkout di BASE_BRANCH (integrazione del codice). Senza STATE_BRANCH è sync_base.
sync_code() { [ "$PUSH" = 0 ] && return 0; git pull -q --rebase --autostash "$REMOTE" "$BASE_BRANCH" || die "Pull fallito: risolvi e riprova."; }

# Mutex di cartella: due task.sh nella stessa cartella non modificano spec/task insieme.
# I checkout collegati condividono il mutex con il clone principale.
LOCKDIR="$(git rev-parse --git-common-dir)/taskflow.lock"
LOCK_HELD=0
lock() {
  [ "$LOCK_HELD" = 0 ] || return 0
  local i
  for i in $(seq 1 50); do
    if mkdir "$LOCKDIR" 2>/dev/null; then
      LOCK_HELD=1
      # Il mutex resta alla shell principale anche quando l'operazione usa sostituzioni di comando.
      trap _exit_cleanup EXIT
      return 0
    fi
    sleep 0.2
  done
  die "Un'altra operazione task.sh è in corso ($LOCKDIR). Se è rimasta appesa: rmdir $LOCKDIR"
}

commit_transition() {
  local msg="$1"; shift
  if git add -- "$@" && git commit -q -m "$msg" -- "$@"; then return 0; fi
  if [ "$AGENTIC" = 1 ]; then
    git restore --source=HEAD --staged --worktree -- "$@" ||
      die "Commit fallito e ripristino dei metadati non riuscito."
  fi
  die "Commit dei metadati fallito."
}

# Esegue: sync → $apply (valida+modifica, stampa i file toccati) → commit → push. Ritenta se il push è rifiutato.
# Con PUSH=0: solo $apply → commit locale (il lock è il commit, serializzato dal mutex).
transact() {
  local msg="$1" apply="$2" try files
  TRANSACTION_CHANGED=0
  lock
  if [ "$PUSH" = 0 ]; then
    files="$($apply)" || exit 1
    [ -n "$files" ] || return 0
    # shellcheck disable=SC2086
    commit_transition "$msg" $files
    TRANSACTION_CHANGED=1
    return 0
  fi
  for try in 1 2 3; do
    sync_base
    files="$($apply)" || exit 1
    [ -n "$files" ] || return 0
    # shellcheck disable=SC2086
    # Evita la CI soltanto se il push contiene il solo commit di metadati.
    if [ "${SKIP_CI_META:-1}" = 1 ] && [ "$(git rev-list --count "$REMOTE/$STATE_BRANCH..HEAD" 2>/dev/null || echo 1)" = 0 ]; then
      commit_transition "$msg [skip ci]" $files
    else
      commit_transition "$msg" $files
    fi
    if git push -q "$REMOTE" "HEAD:$STATE_BRANCH" 2>/dev/null; then
      TRANSACTION_CHANGED=1
      return 0
    fi
    info "Push rifiutato (qualcuno ha pushato prima di te): riallineo e ricontrollo… ($try/3)"
    git reset -q --keep HEAD~1
  done
  die "Impossibile pushare dopo 3 tentativi."
}

# La prenotazione e l'esito sono commit di metadati. La build gira fuori dal
# mutex e su uno snapshot immutabile, così altri task possono avanzare.
block_check_inputs() {
  git -c core.quotePath=true ls-tree -r --full-tree "$1" |
    awk -F '\t' '$2 !~ /^(specs|tasks|reviews|docs\/retrospettive)\//' | git hash-object --stdin
}

block_check_context() {
  local dep deps spec_state lane
  BLOCK_TASK="$(task_file "$ID")" || return 1
  BLOCK_SPEC="$(spec_file "$(fm_get "$BLOCK_TASK" spec)")" || return 1
  BLOCK_PROFILE="$(fm_get "$BLOCK_TASK" block_profile)"
  [[ "$BLOCK_PROFILE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
    { echo "✗ $ID: manca un block_profile valido." >&2; return 1; }
  spec_state="$(fm_get "$BLOCK_SPEC" status)"
  in_list "$spec_state" "frozen ready done" ||
    { echo "✗ $ID: la spec deve essere congelata." >&2; return 1; }
  deps="$(fm_get "$BLOCK_TASK" depends_on | tr ',' ' ')"
  [ -n "$deps" ] || { echo "✗ $ID: indica le dipendenze del blocco." >&2; return 1; }
  for dep in $deps; do
    [ "$(fm_get "$(task_file "$dep")" status)" = done ] ||
      { echo "✗ $ID: dipendenza $dep non ancora integrata." >&2; return 1; }
  done
  lane="$(fm_get "$BLOCK_SPEC" lane_branch)"
  if is_lane_target "$(spec_target "$BLOCK_SPEC")"; then
    [ -n "$lane" ] && git check-ref-format --branch "$lane" >/dev/null ||
      { echo "✗ $ID: corsia di integrazione mancante." >&2; return 1; }
    if [ "$PUSH" = 1 ]; then lane="refs/remotes/$REMOTE/$lane"; else lane="refs/heads/$lane"; fi
  elif state_split; then
    # Il codice da verificare è quello integrato in BASE_BRANCH, non il ramo di stato.
    if [ "$PUSH" = 1 ]; then lane="refs/remotes/$REMOTE/$BASE_BRANCH"; else lane="refs/heads/$BASE_BRANCH"; fi
  else
    lane=HEAD
  fi
  BLOCK_COMMIT="$(git rev-parse --verify "$lane^{commit}")" || return 1
  BLOCK_INPUT="$(block_check_inputs "$BLOCK_COMMIT")" || return 1
  BLOCK_KEY="$(printf '%s\0' "$BLOCK_PROFILE" "$BLOCK_ENV" "$BLOCK_COMMAND" "$BLOCK_INPUT" | git hash-object --stdin)" || return 1
}

block_check_ready() {
  [ "$(fm_get "$BLOCK_TASK" block_check_status)" = passed ] &&
    [ "$(fm_get "$BLOCK_TASK" block_check_key)" = "$BLOCK_KEY" ]
}

_block_check_reserve() {
  require_operator orchestratore
  local state
  block_check_context || return 1
  if block_check_ready || [ "$(fm_get "$BLOCK_TASK" block_check_status)" = running ]; then return 0; fi
  state="$(fm_get "$BLOCK_TASK" status)"
  in_list "$state" "todo done" ||
    { echo "✗ $ID: stato incompatibile con una verifica di blocco ($state)." >&2; return 1; }
  [ "$state" != todo ] || fm_set "$BLOCK_TASK" status in-progress
  fm_set "$BLOCK_TASK" owner "$(me)"
  fm_set "$BLOCK_TASK" claimed_at "$(now)"
  fm_set "$BLOCK_TASK" block_check_status running
  fm_set "$BLOCK_TASK" block_check_run "$BLOCK_RUN"
  fm_set "$BLOCK_TASK" block_check_key "$BLOCK_KEY"
  fm_set "$BLOCK_TASK" block_check_commit "$BLOCK_COMMIT"
  fm_set "$BLOCK_TASK" block_check_input "$BLOCK_INPUT"
  fm_set "$BLOCK_TASK" block_check_command "$BLOCK_COMMAND"
  fm_set "$BLOCK_TASK" block_check_environment "$BLOCK_ENV"
  fm_set "$BLOCK_TASK" block_check_exit ""
  log_line "$BLOCK_TASK" "block-check avvio $BLOCK_RUN — $BLOCK_COMMIT — $BLOCK_PROFILE — $BLOCK_ENV — input $BLOCK_INPUT — $BLOCK_COMMAND_TEXT"
  echo "$BLOCK_TASK"
}

_block_check_record() {
  require_operator orchestratore
  local tf sf all=1 sibling result=failed
  tf="$(task_file "$ID")" || return 1
  [ "$(fm_get "$tf" block_check_run)" = "$BLOCK_RUN" ] &&
    [ "$(fm_get "$tf" block_check_status)" = running ] ||
    { echo "✗ $ID: la prenotazione della prova è cambiata." >&2; return 1; }
  if [ "$BLOCK_EXIT" = 0 ]; then
    result=passed
    fm_set "$tf" status done
  elif [ "$(fm_get "$tf" status)" = in-progress ]; then
    fm_set "$tf" status todo
  fi
  fm_set "$tf" block_check_status "$result"
  fm_set "$tf" block_check_exit "$BLOCK_EXIT"
  log_line "$tf" "block-check $result $BLOCK_RUN — $(fm_get "$tf" block_check_commit) — exit $BLOCK_EXIT"
  echo "$tf"
  if [ "$result" = passed ]; then
    sf="$(spec_file "$(fm_get "$tf" spec)")" || return 1
    for sibling in $(find "$TASKS_DIR/$(fm_get "$tf" spec)" -name 'T-*.md'); do
      [ "$(fm_get "$sibling" status)" = done ] || all=0
    done
    if [ "$all" = 1 ]; then
      if is_lane_target "$(spec_target "$sf")"; then fm_set "$sf" status ready; else fm_set "$sf" status done; fi
      echo "$sf"
    fi
  fi
  return 0
}

block_check_sync() {
  if [ "$PUSH" = 1 ]; then
    git fetch -q --prune "$REMOTE" "+refs/heads/*:refs/remotes/$REMOTE/*" ||
      die "Remoto non raggiungibile: non si può confermare la prova di blocco."
    [ "$1" != status ] || [ "$(git rev-parse HEAD)" = "$(git rev-parse "$REMOTE/$STATE_BRANCH")" ] ||
      die "Aggiorna il checkout del ramo base prima di verificare il blocco."
  fi
}

cmd_block_check() {
  require_agentic
  local ID="" mode=run BLOCK_ENV="" BLOCK_RUN BLOCK_EXIT BLOCK_COMMAND BLOCK_COMMAND_TEXT
  local BLOCK_TASK BLOCK_SPEC BLOCK_PROFILE BLOCK_COMMIT BLOCK_INPUT BLOCK_KEY build result executed
  if [ "$#" -gt 0 ]; then ID="$1"; shift; fi
  [[ "$ID" =~ ^T-[0-9]+-[0-9]+$ ]] || die "Indica il task di verifica T-NNN-NN."
  require_base; require_clean
  case "${1:-}" in
    --abandon)
      [ "$#" = 2 ] && is_commit_id "$2" || die "Uso: task.sh block-check T-NNN-NN --abandon <ID esecuzione>"
      BLOCK_RUN="$2"; BLOCK_EXIT=130
      transact "task($ID): abbandona prova di blocco" _block_check_record
      ok "$ID verifica interrotta. È possibile riprovare."
      return ;;
    --status) mode=status; shift ;;
  esac
  [ "$#" -ge 4 ] && [ "$1" = --env ] &&
    [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [ "$3" = -- ] ||
    die "Uso: task.sh block-check T-NNN-NN [--status] --env <ambiente> -- <comando> [argomenti]"
  BLOCK_ENV="$2"; shift 3
  BLOCK_COMMAND="$(printf '%s\0' "$@" | git hash-object --stdin)"
  BLOCK_COMMAND_TEXT="$(printf '%q ' "$@")"
  block_check_sync "$mode"
  if [ "$mode" = status ]; then
    block_check_context || return 1
    if block_check_ready; then
      ok "$ID prova valida: $(fm_get "$BLOCK_TASK" block_check_commit) — $BLOCK_PROFILE — $BLOCK_ENV — input $BLOCK_INPUT"
      return 0
    fi
    result="$(fm_get "$BLOCK_TASK" block_check_status)"
    if [ "$result" = passed ]; then result="superata: input, comando o ambiente cambiati"; fi
    die "$ID blocco non pronto (${result:-prova mancante})."
  fi
  require_operator orchestratore
  # Una dipendenza in integrating con la PR già unita si chiude prima di controllare il blocco.
  integration_sync
  BLOCK_RUN="$(printf '%s\0' "$(me)" "$(date +%s)" "$$" "$RANDOM" "$RANDOM" | git hash-object --stdin)"
  transact "task($ID): prenota verifica di blocco" _block_check_reserve
  BLOCK_TASK="$(task_file "$ID")"
  if [ "$TRANSACTION_CHANGED" = 0 ]; then
    if [ "$(fm_get "$BLOCK_TASK" block_check_status)" = running ]; then
      info "$ID verifica già in corso."
    else
      ok "$ID riuso prova di $(fm_get "$BLOCK_TASK" block_check_commit)."
    fi
    return 0
  fi
  executed="$(fm_get "$BLOCK_TASK" block_check_commit)"
  LOCK_HELD=0; rmdir "$LOCKDIR" || die "Impossibile rilasciare il mutex prima della prova."
  BLOCK_EXIT=125
  if build="$(mktemp -d "${TMPDIR:-/tmp}/taskflow-block.XXXXXXXX")"; then
    if git worktree add -q --detach "$build/source" "$executed"; then
      if (cd "$build/source" && "$@"); then BLOCK_EXIT=0; else BLOCK_EXIT=$?; fi
      git worktree remove --force "$build/source" || info "Worktree di verifica da ripulire: $build/source"
    fi
    rmdir "$build" 2>/dev/null || true
  fi
  lock; require_clean
  transact "task($ID): registra prova di blocco" _block_check_record
  [ "$BLOCK_EXIT" = 0 ] || die "$ID verifica fallita (exit $BLOCK_EXIT)."
  block_check_sync status
  block_check_context && block_check_ready ||
    die "$ID prova passata, ma il blocco corrente richiede una nuova verifica."
  ok "$ID prova passata sullo SHA $executed."
}

# ---------- comandi ----------
cmd_new_spec() {
  local title="${1:-}"; [ -n "$title" ] || die "Uso: task.sh new-spec \"Titolo\""
  local n last; last="$(all_specs | sed -n 's/.*SPEC-\([0-9]*\).*/\1/p' | sort -n | tail -1)"
  if [ -z "$last" ]; then n=000; else n="$(printf '%03d' $((10#$last + 1)))"; fi
  local f="$SPECS_DIR/SPEC-$n-$(slug "$title").md"
  sed -e "s/{{ID}}/SPEC-$n/g" -e "s/{{TITLE}}/$(esc "$title")/g" -e "s/{{AUTHOR}}/$(esc "$(me)")/g" -e "s/{{DATE}}/$(now)/g" "$SPECS_DIR/_TEMPLATE.md" > "$f"
  mkdir -p "$TASKS_DIR/SPEC-$n"
  ok "Creata $f — compilala, poi aggiungi i task con: task.sh new-task SPEC-$n \"Titolo\""
}

cmd_new_task() {
  local spec="${1:-}" title="${2:-}" deps=""; shift 2 2>/dev/null || die "Uso: task.sh new-task SPEC-NNN \"Titolo\" [--depends T-..,T-..]"
  [ "${1:-}" = "--depends" ] && deps="${2:-}"
  local sf; sf="$(spec_file "$spec")"
  local d; for d in $(echo "$deps" | tr ',' ' '); do task_file "$d" >/dev/null; done
  local st; st="$(fm_get "$sf" status)"
  [ "$st" = "done" ] && die "$spec è chiusa: apri una nuova spec (amends: $spec)."
  [ "$st" = "frozen" ] && info "Attenzione: $spec è congelata. Aggiungi solo task che non cambiano i requisiti."
  local num="${spec#SPEC-}" dir="$TASKS_DIR/$spec" last n
  mkdir -p "$dir"
  last="$(find "$dir" -name "T-$num-*.md" | sed -n "s/.*T-$num-\([0-9][0-9]*\).*/\1/p" | sort -n | tail -1)"
  n="$(printf '%02d' $((10#${last:-0} + 1)))"
  local id="T-$num-$n" f="$dir/T-$num-$n-$(slug "$title").md"
  sed -e "s/{{ID}}/$id/g" -e "s/{{SPEC}}/$spec/g" -e "s/{{TITLE}}/$(esc "$title")/g" -e "s/{{DEPS}}/$deps/g" -e "s/{{DATE}}/$(now)/g" "$TASKS_DIR/_TEMPLATE.md" > "$f"
  ok "Creato $f"
}

# Ambiente richiesto (SPEC-003): capacità che un task può dichiarare in requires:.
# Catalogo di base, più le sonde del progetto in tools/probes/ e tools/probes.local/ (<nome>.sh).
CAPABILITIES="git python3 node android-sdk android-emulator adb-device xcode ios-simulator godot4 gh glab herdr"
known_capability() {
  local c="$1" base
  in_list "$c" "$CAPABILITIES" && return 0
  case "$c" in
    network:*) printf '%s' "${c#network:}" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]+)?$' && return 0 ;;
    jdk*) printf '%s' "${c#jdk}" | grep -Eq '^[0-9]+$' && return 0 ;;
  esac
  base="${c%%:*}"
  printf '%s' "$base" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || return 1
  [ -f "tools/probes/$base.sh" ] || [ -f "tools/probes.local/$base.sh" ]
}

# Corsie (SPEC-002): target di una spec. Vuoto = corrente (spec scritte prima delle corsie).
valid_target() { case "$1" in ""|corrente|futura) return 0 ;; esac; printf '%s' "$1" | grep -Eq '^v?[0-9][0-9A-Za-z._-]*$'; }
is_lane_target() { [ -n "$1" ] && [ "$1" != corrente ]; }
spec_target() { local t; t="$(fm_get "$1" target)"; echo "${t:-corrente}"; }

spec_lane() {
  local lane
  if ! is_lane_target "$(spec_target "$1")"; then return 0; fi
  lane="$(fm_get "$1" lane_branch)"
  case "$lane" in lane/?*) ;; *) die "$(fm_get "$1" id): ramo di corsia non valido." ;; esac
  git check-ref-format --branch "$lane" >/dev/null || die "Ramo di corsia non valido: $lane"
  printf '%s\n' "$lane"
}

task_lane() {
  local spec
  spec="$(spec_file "$(fm_get "$1" spec)")" || return 1
  spec_lane "$spec"
}

integration_tip() {
  local lane="$1"
  # Repo fratello (SPEC-015 RF-3): il codice si integra nel suo ramo base; niente corsie.
  if [ -n "$CODE_REPO" ]; then repo_base_tip "$CODE_DIR" "$CODE_REPO"; return; fi
  if [ -z "$lane" ]; then code_tip; return; fi
  if [ "$PUSH" = 1 ]; then
    git fetch -q "$REMOTE" "refs/heads/$lane:refs/remotes/$REMOTE/$lane" ||
      die "Il ramo di corsia non è disponibile sul remoto: $lane"
    git rev-parse --verify "refs/remotes/$REMOTE/$lane^{commit}"
  else
    git rev-parse --verify "refs/heads/$lane^{commit}"
  fi
}

# La policy Git e il sandbox applicano i permessi reali, oltre al controllo operativo.
operator_identity() (
  if [ -f .taskflow ]; then . ./.taskflow; fi
  [ "$AGENTIC" = 1 ] || return 0
  case "$1" in
    orchestratore) printf '%s\n' "$ORCHESTRATOR_ID" ;;
    persona) printf '%s\n' "$HUMAN_ID" ;;
  esac
)
require_operator() {
  local expected
  expected="$(operator_identity "$1")" || return 1
  [ -z "$expected" ] || [ "$(me)" = "$expected" ] ||
    die "Operazione riservata al ruolo $1 ($expected)."
}

# Il merge vive in una worktree temporanea. Anche un conflitto o un hook
# fallito lascia intatti il checkout di controllo e il ramo di corsia.
_lane_sync_merge() (
  local lane="$1" previous="$2" source="$3"
  stage="$(mktemp -d "${TMPDIR:-/tmp}/taskflow-sync.XXXXXXXX")" || return 1
  trap '
    if [ -d "$stage/lane" ]; then git worktree remove --force "$stage/lane" >&2; fi
    rmdir "$stage" 2>/dev/null || true
  ' EXIT
  git worktree add -q --detach "$stage/lane" "$previous" >&2 || return 1
  git -C "$stage/lane" merge -q --ff --no-edit -m "lane-sync: integra $BASE_BRANCH in $lane" "$source" >&2 ||
    die "$lane: merge non riuscito. Risolvi i conflitti nella corsia e riprova."
  git -C "$stage/lane" rev-parse HEAD
)

cmd_lane_sync() {
  local id="${1:-}" spec lane source previous result
  [ "$#" = 1 ] && [[ "$id" =~ ^SPEC-[0-9]+$ ]] || die "Uso: task.sh lane-sync SPEC-NNN"
  require_no_lane_split
  lock; require_base; require_clean
  require_operator orchestratore
  source="$(git rev-parse HEAD)"
  if [ "$PUSH" = 1 ]; then
    git fetch -q "$REMOTE" "refs/heads/$BASE_BRANCH:refs/remotes/$REMOTE/$BASE_BRANCH" ||
      die "Il ramo $BASE_BRANCH non è disponibile sul remoto."
    source="$(git rev-parse "refs/remotes/$REMOTE/$BASE_BRANCH")"
    [ "$source" = "$(git rev-parse HEAD)" ] ||
      die "Aggiorna il checkout locale di $BASE_BRANCH prima di sincronizzare la corsia."
  fi
  spec="$(spec_file "$id")" || return 1
  lane="$(spec_lane "$spec")" || return 1
  [ -n "$lane" ] || die "$id appartiene alla corsia corrente."
  previous="$(integration_tip "$lane")" || return 1
  if git merge-base --is-ancestor "$source" "$previous"; then
    ok "$lane è già allineato a $BASE_BRANCH."
    return
  fi
  if [ "$PUSH" = 0 ] && git worktree list --porcelain | grep -Fxq "branch refs/heads/$lane"; then
    die "Libera il checkout della corsia prima di aggiornare $lane."
  fi
  result="$(_lane_sync_merge "$lane" "$previous" "$source")" || return 1
  if [ "$PUSH" = 1 ]; then
    git push -q --force-with-lease="refs/heads/$lane:$previous" "$REMOTE" "$result:refs/heads/$lane" ||
      die "$lane: pubblicazione rifiutata. Ricontrolla la corsia e riprova."
  else
    git update-ref "refs/heads/$lane" "$result" "$previous" ||
      die "$lane è cambiato durante il merge. Riprova."
  fi
  ok "$lane sincronizzato con $BASE_BRANCH a $result."
}

# Tutti i commit sono preparati in checkout temporanei prima di spostare riferimenti.
_promote_commit() {
  local checkout="$1" base="$2" lane_tip="$3" spec="$4" destination="$5"
  git worktree add -q --detach "$checkout" "$base" >&2 || return 1
  (
    cd "$checkout" || exit 1
    if [ -n "$lane_tip" ]; then
      git merge -q --no-ff --no-commit "$lane_tip" >&2 ||
        die "Conflitto nella promozione verso $destination."
      git rev-parse -q --verify MERGE_HEAD >/dev/null ||
        die "La corsia è già contenuta in $destination."
    fi
    [ "$(fm_get "$spec" status)" = ready ] ||
      die "I metadati della spec sul merge non consentono la promozione."
    fm_set "$spec" target corrente
    fm_set "$spec" status done
    {
      printf '\n## Promozione\n'
      printf -- '- %s — %s — promote %s verso %s\n' "$(now)" "$(me)" "$(fm_get "$spec" lane_branch)" "$destination"
    } >> "$spec"
    git add -- "$spec" && git commit -qm "promote $(fm_get "$spec" id) verso $destination" >&2 &&
      git rev-parse HEAD
  )
}

_promote_publish() (
  local spec="$1" lane="$2" lane_tip="$3" base_tip="$4" into="$5" into_tip="$6"
  local result control
  stage="$(mktemp -d "${TMPDIR:-/tmp}/taskflow-promote.XXXXXXXX")" || return 1
  trap '
    for checkout in "$stage/target" "$stage/control"; do
      if [ -d "$checkout" ]; then git worktree remove --force "$checkout" >&2; fi
    done
    rmdir "$stage" 2>/dev/null || true
  ' EXIT
  result="$(_promote_commit "$stage/target" "$into_tip" "$lane_tip" "$spec" "$into")" || return 1
  control="$result"
  if [ "$into" != "$BASE_BRANCH" ]; then
    control="$(_promote_commit "$stage/control" "$base_tip" "" "$spec" "$into")" || return 1
  fi
  if [ "$PUSH" = 1 ]; then
    [ "$(published_commit "$lane")" = "$lane_tip" ] ||
      die "$lane è cambiato durante la promozione. Riprova."
    local updates=("$control:refs/heads/$BASE_BRANCH")
    local leases=("--force-with-lease=refs/heads/$BASE_BRANCH:$base_tip")
    if [ "$into" != "$BASE_BRANCH" ]; then
      updates+=("$result:refs/heads/$into")
      leases+=("--force-with-lease=refs/heads/$into:$into_tip")
    fi
    git push -q --atomic "${leases[@]}" "$REMOTE" "${updates[@]}" ||
      die "Pubblicazione della promozione rifiutata. Controlla i rami e riprova."
    git merge -q --ff-only "$control" ||
      die "Promozione pubblicata. Riallinea il checkout locale di $BASE_BRANCH."
  else
    {
      printf 'verify refs/heads/%s %s\n' "$lane" "$lane_tip"
      printf 'update refs/heads/%s %s %s\n' "$BASE_BRANCH" "$control" "$base_tip"
      if [ "$into" != "$BASE_BRANCH" ]; then
        printf 'update refs/heads/%s %s %s\n' "$into" "$result" "$into_tip"
      fi
    } | git update-ref --stdin ||
      die "Un ramo è cambiato durante la promozione. Riprova."
    git read-tree -u -m "$base_tip" "$control" ||
      die "Promozione pubblicata nei riferimenti locali. Riallinea il checkout di $BASE_BRANCH."
  fi
  ok "$(fm_get "$spec" id) promossa in $into a $result."
)

cmd_promote() {
  local id="${1:-}" into="${3:-}" spec lane lane_tip base_tip into_tip actor task count=0
  [ "$#" = 3 ] && [[ "$id" =~ ^SPEC-[0-9]+$ ]] && [ "$2" = --into ] ||
    die "Uso: task.sh promote SPEC-NNN --into $BASE_BRANCH|release/<versione>"
  case "$into" in "$BASE_BRANCH"|release/?*) ;; *) die "Destinazione di promozione non valida: $into." ;; esac
  require_no_lane_split
  [ "$into" != main ] && git check-ref-format --branch "$into" >/dev/null ||
    die "Destinazione di promozione non valida: $into."
  lock; require_base; require_clean
  actor="$(me)"
  case "$actor" in ""|*/*|*[[:cntrl:]]*) die "La promozione richiede una persona senza /agente." ;; esac
  require_operator persona
  base_tip="$(git rev-parse HEAD)"
  if [ "$PUSH" = 1 ]; then
    [ "$(integration_tip "$BASE_BRANCH")" = "$base_tip" ] ||
      die "Aggiorna il checkout locale di $BASE_BRANCH prima della promozione."
  fi
  spec="$(spec_file "$id")" || return 1
  lane="$(spec_lane "$spec")" || return 1
  [ -n "$lane" ] || die "$id appartiene alla corsia corrente."
  for task in "$TASKS_DIR/$id"/T-*.md; do
    [ -f "$task" ] || continue
    count=$((count + 1))
    [ "$(fm_get "$task" status)" = done ] || die "$(fm_get "$task" id) deve essere done prima della promozione."
  done
  [ "$count" -gt 0 ] && [ "$(fm_get "$spec" status)" = ready ] ||
    die "$id deve avere tutti i task chiusi e lo stato ready."
  lane_tip="$(integration_tip "$lane")" || return 1
  git merge-base --is-ancestor "$base_tip" "$lane_tip" ||
    die "$lane è indietro rispetto a $BASE_BRANCH. Usa lane-sync $id."
  into_tip="$base_tip"
  if [ "$into" != "$BASE_BRANCH" ]; then
    if [ "$PUSH" = 0 ] && git worktree list --porcelain | grep -Fxq "branch refs/heads/$into"; then
      die "Libera il checkout di $into prima della promozione."
    fi
    into_tip="$(integration_tip "$into")" || return 1
  fi
  _promote_publish "$spec" "$lane" "$lane_tip" "$base_tip" "$into" "$into_tip"
}

_freeze_apply() {
  require_operator persona || return 1
  local sf tg; sf="$(spec_file "$ID")" || return 1
  [ "$(fm_get "$sf" status)" = "draft" ] || { echo "✗ $ID non è in draft (stato: $(fm_get "$sf" status))" >&2; return 1; }
  [ -n "$(find "$TASKS_DIR/$ID" -name 'T-*.md' 2>/dev/null)" ] || { echo "✗ $ID non ha task: scomponila prima di congelarla" >&2; return 1; }
  tg="${FREEZE_TARGET:-$(fm_get "$sf" target)}"
  valid_target "$tg" || { echo "✗ target '$tg' sconosciuto: corrente, futura o un nome di versione (es. 2.0)" >&2; return 1; }
  # Rifiuto prima di toccare la spec: nessuna modifica resta nel checkout.
  if is_lane_target "$tg" && state_split; then
    echo "✗ Le corsie future non sono disponibili con STATE_BRANCH ($STATE_BRANCH): usa la corsia corrente." >&2; return 1
  fi
  [ -z "$FREEZE_TARGET" ] || fm_set "$sf" target "$FREEZE_TARGET"
  # Il target si decide al freeze: una spec non corrente ha un ramo di integrazione proprio.
  if is_lane_target "$tg"; then fm_set "$sf" lane_branch "lane/$(basename "$sf" .md)"; fi
  fm_set "$sf" status frozen; fm_set "$sf" frozen_at "$(now)"
  echo "$sf"
}
cmd_freeze() {
  ID="${1:-}"; FREEZE_TARGET=""
  [ -n "$ID" ] || die "Uso: task.sh freeze SPEC-NNN [--target corrente|futura|<versione>]"
  case "${2:-}" in --target) FREEZE_TARGET="${3:-}"; [ -n "$FREEZE_TARGET" ] || die "Indica il target dopo --target." ;; "") ;; *) die "Uso: task.sh freeze SPEC-NNN [--target …]" ;; esac
  valid_target "$FREEZE_TARGET" || die "target '$FREEZE_TARGET' sconosciuto: corrente, futura o un nome di versione (es. 2.0)"
  require_base; transact "spec($ID): freeze" _freeze_apply
  local sf lb; sf="$(spec_file "$ID")"; lb="$(fm_get "$sf" lane_branch)"
  if [ -n "$lb" ]; then
    # Il ramo di corsia parte da develop (che ora contiene il freeze); se c'è già, si riusa.
    if [ "$PUSH" = 1 ]; then
      if git ls-remote --exit-code --heads "$REMOTE" "$lb" >/dev/null 2>&1; then info "Il ramo di corsia $lb esiste già su $REMOTE: lo riuso."
      else git push -q "$REMOTE" "HEAD:refs/heads/$lb" || die "$ID è congelata ma il ramo $lb non è stato pubblicato. Riprova: git push $REMOTE HEAD:refs/heads/$lb"
      fi
    else
      git rev-parse -q --verify "refs/heads/$lb" >/dev/null || git branch "$lb" HEAD
    fi
    ok "$ID congelata per la corsia $(spec_target "$sf"): il codice dei suoi task andrà in $lb, non in $BASE_BRANCH."
  else
    ok "$ID congelata: i task sono prenotabili."
  fi
}

validate_worker_cap() {
  case "$MAX_WORKERS" in
    [1-9]|[1-9][0-9]|100) ;;
    *) die "MAX_WORKERS deve essere un numero da 1 a 100 (valore: '$MAX_WORKERS')." ;;
  esac
}

require_worker_slot() (
  local f active=0
  # In remoto sync_base può aver aggiornato il cap prima di questo tentativo.
  MAX_WORKERS=2
  if [ -f .taskflow ]; then . ./.taskflow; fi
  validate_worker_cap
  for f in $(all_tasks); do
    if [ "$(fm_get "$f" status)" = in-progress ]; then
      active=$((active + 1))
    fi
  done
  [ "$active" -lt "$MAX_WORKERS" ] ||
    die "Nessuno slot worker libero ($active/$MAX_WORKERS)."
)

review_round_count() {
  local round
  round="$(fm_get "$1" review_round)"
  [[ "${round:-0}" =~ ^[0-9]{1,9}$ ]] || die "Contatore di revisione non valido."
  printf '%s\n' "$((10#${round:-0}))"
}

review_budget_allows() {
  local round
  round="$(review_round_count "$1")" || return 1
  [ "$round" -lt 2 ] || [ "$(fm_get "$1" authorized_review_round)" = "$((round + 1))" ]
}

review_delivery_is_stale() {
  local branch tip CODE_REPO="" CODE_DIR="" CODE_BASE=""
  branch="$(fm_get "$1" branch)"
  [ -n "$branch" ] || return 1
  task_code_context "$1" || return 1
  tip="$(published_commit "$branch")" || return 1
  [ -n "$tip" ] && [ "$tip" != "$(fm_get "$1" delivered_commit)" ]
}

_claim_apply() {
  local tf sf st owner dep; tf="$(task_file "$ID")" || return 1; sf="$(spec_file "$(fm_get "$tf" spec)")" || return 1
  [ "$(fm_get "$sf" status)" = "frozen" ] || { echo "✗ La spec $(fm_get "$tf" spec) non è congelata: niente sviluppo." >&2; return 1; }
  if [ -n "$(fm_get "$tf" block_profile)" ]; then
    echo "✗ $ID è un task di verifica: usa block-check dal ramo base." >&2; return 1
  fi
  st="$(fm_get "$tf" status)"; owner="$(fm_get "$tf" owner)"
  case "$st" in
    todo|suspended) ;;
    changes-requested)
      [ "$AGENTIC" = 1 ] || return 1
      ;;
    in-review)
      if [ "$AGENTIC" != 1 ] || ! review_delivery_is_stale "$tf"; then
        echo "✗ $ID ha una consegna in revisione ancora corrente." >&2; return 1
      fi
      if ! review_budget_allows "$tf"; then
        fm_set "$tf" status changes-requested
        fm_set "$tf" approved_commit ""
        log_line "$tf" "escalation: consegna superata e budget di revisione esaurito"
        echo "$tf"
        return 0
      fi
      ;;
    in-progress) echo "✗ $ID è già prenotato da: $owner (dal $(fm_get "$tf" claimed_at))" >&2; return 1 ;;
    *) echo "✗ $ID è in stato '$st'" >&2; return 1 ;;
  esac
  local lane
  lane="$(spec_lane "$sf")" || return 1
  if [ -n "$lane" ]; then
    [ "$AGENTIC" = 1 ] || { echo "✗ Le corsie future richiedono la modalità agentica." >&2; return 1; }
    integration_tip "$lane" >/dev/null || return 1
  fi
  for dep in $(fm_get "$tf" depends_on | tr ',' ' '); do
    [ "$(fm_get "$(task_file "$dep")" status)" = "done" ] || { echo "✗ Dipendenza $dep non completata" >&2; return 1; }
  done
  if [ "$AGENTIC" = 1 ]; then
    review_budget_allows "$tf" || { echo "✗ $ID: budget esaurito, serve authorize-review." >&2; return 1; }
    require_worker_slot || return 1
  fi
  # Un ramo collegato con adopt (o di un claim precedente) resta quello del task.
  local newbr="" other msg
  if [ -z "$(fm_get "$tf" branch)" ]; then
    if msg="$(branch_template_error)"; then echo "✗ $msg" >&2; return 1; fi
    newbr="$(branch_name_for "$tf")" || { echo "✗ $ID: BRANCH_TEMPLATE '$BRANCH_TEMPLATE' non produce un nome di ramo valido." >&2; return 1; }
    for other in $(all_tasks); do
      [ "$other" = "$tf" ] && continue
      if [ "$(fm_get "$other" status)" != done ] && [ "$(fm_get "$other" branch)" = "$newbr" ]; then
        echo "✗ $ID: il ramo $newbr è già di $(fm_get "$other" id): il template deve dare nomi distinti (usa {id})." >&2; return 1
      fi
    done
  fi
  fm_set "$tf" status in-progress; fm_set "$tf" owner "$(me)"; fm_set "$tf" claimed_at "$(now)"
  [ -z "$newbr" ] || fm_set "$tf" branch "$newbr"
  if [ "$AGENTIC" = 1 ]; then
    fm_set "$tf" approved_commit ""
    if [ -n "$(fm_get "$tf" delivered_commit)" ]; then fm_set "$tf" delivered_commit ""; fi
    # Una PR chiusa senza merge appartiene alla consegna precedente.
    if [ -n "$(fm_get "$tf" integration_commit)" ]; then fm_set "$tf" integration_commit ""; fm_set "$tf" pr_url ""; fi
  fi
  log_line "$tf" "claim${st:+ (era $st)}"
  echo "$tf"
}
cmd_claim() {
  ID="${1:-}"; [ -n "$ID" ] || die "Uso: task.sh claim T-NNN-NN [--no-branch]"
  # Anche il controllo dell'indice va serializzato con il commit del collega.
  lock
  # La modalità agentica non assegna task finché la squadra proposta non è confermata da una persona.
  if [ "$AGENTIC" = 1 ] && [ -f team.tsv ] && ! team_confirmed; then
    die "team.tsv non è confermato: rivedi la squadra e scrivi chi e quando dopo '# confermato:'. Fino ad allora niente assegnazioni."
  fi
  _claim_level_check
  require_base; transact "task($ID): claim by $(me)" _claim_apply
  local tf br; tf="$(task_file "$ID")"; br="$(fm_get "$tf" branch)"
  [ "$(fm_get "$tf" status)" = in-progress ] ||
    die "$ID: escalation registrata, serve authorize-review prima di prenotare."
  ok "$ID prenotato da $(me)."
  if [ "$BRANCHES" = 1 ] && [ "$AGENTIC" != 1 ] && [ "${2:-}" != "--no-branch" ]; then
    if git ls-remote --exit-code --heads "$REMOTE" "$br" >/dev/null 2>&1; then
      git fetch -q "$REMOTE" "$br" && git switch -q -c "$br" --track "$REMOTE/$br" 2>/dev/null || git switch -q "$br"
      ok "Ripreso il ramo esistente $br (task sospeso in precedenza)."
    else
      if state_split; then
        # Il ramo del task parte dal codice integrato, non dal ramo di stato.
        git switch -q -c "$br" "$(code_tip)" || die "Creazione del ramo $br non riuscita."
      else
        git switch -q -c "$br"
      fi
      ok "Sei sul ramo $br — buon lavoro."
    fi
  fi
}

_release_apply() {
  local tf owner state; tf="$(task_file "$ID")" || return 1; owner="$(fm_get "$tf" owner)"
  state="$(fm_get "$tf" status)"
  if [ "$state" != in-progress ] && [ "$AGENTIC:$state" != 1:in-review ]; then
    echo "✗ $ID non può essere rilasciato dallo stato $state." >&2
    return 1
  fi
  if [ "$FINISH_AS_ORCHESTRATOR:$AGENTIC:$MODE" != 1:1:done ]; then
    owner_is_me "$owner" || [ "${FORCE:-0}" = 1 ] ||
      { echo "✗ $ID è di $owner. Usa --force solo se concordato." >&2; return 1; }
  fi
  if [ "$MODE" = done ]; then
    fm_set "$tf" status done; log_line "$tf" "done"
  else
    fm_set "$tf" status suspended; log_line "$tf" "suspended: $REASON"
  fi
  echo "$tf"
  close_spec_if_done "$tf"
}
# Con tutti i task done la spec si chiude (o diventa ready se è di una corsia futura): stampa il file se cambia.
close_spec_if_done() {
  local tf="$1" sf all=1 t
  sf="$(spec_file "$(fm_get "$tf" spec)")" || return 1
  for t in $(find "$TASKS_DIR/$(fm_get "$tf" spec)" -name 'T-*.md'); do [ "$(fm_get "$t" status)" = done ] || all=0; done
  if [ "$all" = 1 ]; then
    if is_lane_target "$(spec_target "$sf")"; then fm_set "$sf" status ready; else fm_set "$sf" status done; fi
    echo "$sf"
  fi
}
cmd_release() {
  ID="${1:-}"; MODE=""; REASON=""; FORCE=0; shift || true
  while [ $# -gt 0 ]; do case "$1" in
    --done) MODE=done ;; --suspend) MODE=suspend; REASON="${2:-}"; shift ;; --force) FORCE=1 ;; esac; shift; done
  [ -n "$ID" ] && [ -n "$MODE" ] || die "Uso: task.sh release T-NNN-NN --done | --suspend \"motivo\" [--force]"
  [ "$AGENTIC" != 1 ] || die "In modalità agentica usa finish o pause dal checkout del ramo base."
  [ "$MODE" = suspend ] && [ -z "$REASON" ] && die "Indica il motivo della sospensione."
  if [ "$MODE" = suspend ] && [ "$BRANCHES" = 1 ] && [ "$PUSH" = 1 ]; then
    local tf0 br; tf0="$(task_file "$ID")"; br="$(fm_get "$tf0" branch)"
    git ls-remote --exit-code --heads "$REMOTE" "$br" >/dev/null 2>&1 || info "Attenzione: il ramo $br non è su $REMOTE. Pushalo, così chi riprende il task trova il lavoro."
  fi
  require_base; transact "task($ID): $MODE" _release_apply
  ok "$ID rilasciato ($MODE)."
}

cmd_list() {
  local filter="${1:-}" f st delivered approval round sp lane lvl profile check_state repo
  printf '%-10s %-8s %-10s %s\n' SPEC STATO CORSIA TITOLO
  for f in $(all_specs); do printf '%-10s %-8s %-10s %s\n' "$(fm_get "$f" id)" "$(fm_get "$f" status)" "$(spec_target "$f")" "$(fm_get "$f" title)"; done
  echo
  # In un hub con REPOS (SPEC-015 RF-4) la colonna REPO dice dove sta il codice del task: il fratello o l'hub.
  if [ -n "$REPOS" ]; then
    printf '%-10s %-12s %-18s %-10s %-8s %-10s %s\n' TASK STATO OWNER CORSIA LIVELLO REPO TITOLO
  else
    printf '%-10s %-12s %-18s %-10s %-8s %s\n' TASK STATO OWNER CORSIA LIVELLO TITOLO
  fi
  for f in $(all_tasks); do
    st="$(fm_get "$f" status)"
    [ -z "$filter" ] || [ "$filter" = "$st" ] || continue
    delivered="$(fm_get "$f" delivered_commit)"
    approval="$(fm_get "$f" approved_commit)"
    round="$(fm_get "$f" review_round)"
    sp="$(find "$SPECS_DIR" -maxdepth 1 -name "$(fm_get "$f" spec)-*.md" 2>/dev/null | head -1)"
    if [ -n "$sp" ]; then lane="$(spec_target "$sp")"; else lane="?"; fi
    lvl="$(fm_get "$f" level)"
    printf '%-10s %-12s %-18s %-10s %-8s ' "$(fm_get "$f" id)" "$st" "$(fm_get "$f" owner)" "$lane" "${lvl:-forte}"
    if [ -n "$REPOS" ]; then repo="$(fm_get "$f" repo)"; printf '%-10s ' "${repo:-$REPO_HUB}"; fi
    printf '%s' "$(fm_get "$f" title)"
    if [ -n "$delivered" ]; then printf ' [consegna=%s]' "$delivered"; fi
    if [ -n "$approval" ]; then printf ' [approvazione=%s]' "$approval"; fi
    if [ -n "$round" ]; then printf ' [giro=%s]' "$round"; fi
    profile="$(fm_get "$f" block_profile)"
    if [ -n "$profile" ]; then
      check_state="$(fm_get "$f" block_check_status)"
      printf ' [verifica=%s/%s]' "$profile" "${check_state:-mancante}"
    fi
    printf '\n'
  done
}
cmd_available() {
  # Di default solo la corsia corrente (RF-4 di SPEC-002): le evolutive per versioni future non intralciano la coda.
  local f st spec spec_path dep dep_path ready lane want=corrente profile
  case "${1:-}" in
    "") ;; --all) want="" ;;
    --lane) want="${2:-}"; [ -n "$want" ] || die "Uso: task.sh available [--lane corrente|futura|<versione> | --all]" ;;
    *) die "Uso: task.sh available [--lane corrente|futura|<versione> | --all]" ;;
  esac
  for f in $(all_tasks); do
    st="$(fm_get "$f" status)"
    if [ "$AGENTIC" = 1 ] && [ "$st" = changes-requested ]; then
      review_budget_allows "$f" || continue
    else
      in_list "$st" "todo suspended" || continue
    fi
    spec="$(fm_get "$f" spec)"
    spec_path="$(spec_file "$spec")" || return 1
    [ "$(fm_get "$spec_path" status)" = frozen ] || continue
    lane="$(spec_target "$spec_path")"
    [ -z "$want" ] || [ "$lane" = "$want" ] || continue
    ready=1
    for dep in $(fm_get "$f" depends_on | tr ',' ' '); do
      dep_path="$(task_file "$dep")" || return 1
      if [ "$(fm_get "$dep_path" status)" != done ]; then ready=0; fi
    done
    [ "$ready" = 1 ] || continue
    printf '%-10s %-10s %s' "$(fm_get "$f" id)" "$st" "$(fm_get "$f" title)"
    profile="$(fm_get "$f" block_profile)"
    if [ -n "$profile" ]; then printf '  [verifica di blocco: %s]' "$profile"; fi
    if [ "$lane" != corrente ]; then printf '  [corsia: %s]' "$lane"; fi
    printf '\n'
  done
}
cmd_mine() { local f; for f in $(all_tasks); do owner_is_me "$(fm_get "$f" owner)" && [ "$(fm_get "$f" status)" = in-progress ] && echo "$(fm_get "$f" id)  $(fm_get "$f" title)  [$(fm_get "$f" branch)]"; done; return 0; }

# Corpo della spec senza la riga 'status:' e 'frozen_at:' (che possono cambiare dopo il freeze)
spec_frozen_part() {
  awk -v promotion="${1:-0}" '
    /^---[[:space:]]*$/{n++}
    n==1 && (/^status:/ || /^frozen_at:/ || (promotion && /^target:/)) {next}
    {sub(/\r$/,""); print}
  '
}

spec_transition_field() {
  awk -v key="$1:" '/^---[[:space:]]*$/{n++;next} n==1 && $1==key {print $2;exit}'
}

valid_spec_promotion() {
  local old="$1" new="$2" old_target old_lane line prefix
  [ "$(printf '%s\n' "$old" | spec_transition_field status)" = ready ] &&
    [ "$(printf '%s\n' "$new" | spec_transition_field status)" = done ] &&
    [ "$(printf '%s\n' "$new" | spec_transition_field target)" = corrente ] || return 1
  old_target="$(printf '%s\n' "$old" | spec_transition_field target)"
  is_lane_target "$old_target" || return 1
  old_lane="$(printf '%s\n' "$old" | spec_transition_field lane_branch)"
  case "$old_lane" in lane/?*) ;; *) return 1 ;; esac
  line="${new##*$'\n'}"
  prefix="${new%$'\n'*}"
  case "$line" in "- "*" — promote $old_lane verso $BASE_BRANCH"|"- "*" — promote $old_lane verso release/"?*) ;; *) return 1 ;; esac
  case "$prefix" in
    *$'\n\n## Promozione') prefix="${prefix%$'\n\n## Promozione'}" ;;
    *) return 1 ;;
  esac
  prefix="$(printf '%s\n' "$prefix")"
  [ "$(printf '%s\n' "$old" | spec_frozen_part 1)" = "$(printf '%s\n' "$prefix" | spec_frozen_part 1)" ]
}

is_commit_id() { [[ "$1" =~ ^([[:xdigit:]]{40}|[[:xdigit:]]{64})$ ]]; }

check_review_metadata() {
  local f="$1" id="$2" st="$3" delivered approval round branch
  delivered="$(fm_get "$f" delivered_commit)"
  approval="$(fm_get "$f" approved_commit)"
  round="$(fm_get "$f" review_round)"

  case "$st" in
    in-progress|in-review|integrating|changes-requested)
      [ -n "$(fm_get "$f" owner)" ] && [ -n "$(fm_get "$f" claimed_at)" ] ||
        e "$id $st senza owner/claimed_at"
      ;;
  esac

  if [ -n "$delivered" ] && ! is_commit_id "$delivered"; then
    e "$id: delivered_commit deve essere uno SHA completo"
  fi
  if [ -n "$approval" ] && ! is_commit_id "$approval"; then
    e "$id: approved_commit deve essere uno SHA completo"
  fi
  if [ -n "$round" ] && ! [[ "$round" =~ ^[0-9]+$ ]]; then
    e "$id: review_round deve essere un intero non negativo"
  fi
  # Il flusso 0.1.0 registra le approvazioni senza il campo delivered_commit.
  if [ -n "$delivered" ] && [ -n "$approval" ] && [ "$delivered" != "$approval" ]; then
    e "$id: approved_commit non coincide con delivered_commit"
  fi

  case "$st" in
    todo)
      if [ -n "$delivered" ] || [ -n "$approval" ] || [[ "$round" =~ [1-9] ]]; then
        e "$id: todo con metadati di revisione"
      fi
      ;;
    in-review|changes-requested)
      branch="$(fm_get "$f" branch)"
      [ -n "$branch" ] && [ -n "$delivered" ] || e "$id $st senza branch/delivered_commit"
      if [ "$st" = changes-requested ]; then
        [[ "$round" =~ [1-9] ]] || e "$id: changes-requested richiede almeno un giro di revisione"
        [ -z "$approval" ] || e "$id: changes-requested con approved_commit"
      elif [ -n "$approval" ] && ! [[ "$round" =~ [1-9] ]]; then
        e "$id: l'approvazione richiede almeno un giro di revisione"
      fi
      ;;
    done)
      [ -z "$delivered" ] || [ -n "$approval" ] || e "$id: consegna chiusa senza approved_commit"
      ;;
    integrating)
      [ -n "$(fm_get "$f" branch)" ] && [ -n "$delivered" ] && [ -n "$approval" ] ||
        e "$id integrating senza branch/delivered_commit/approved_commit"
      is_commit_id "$(fm_get "$f" integration_commit)" ||
        e "$id: integrating richiede integration_commit (SHA completo)"
      ;;
  esac
  case "$(fm_get "$f" pr_url)" in
    ""|http://?*|https://?*) ;;
    *) e "$id: pr_url deve essere un indirizzo http(s)" ;;
  esac
}

check_criteria_ids() {
  local f="$1" id="$2" format
  format="$(fm_get "$f" criteria_format)"
  awk -v id="$id" -v format="$format" '
    function error(message) { print "✗ " id ": " message; failed=1 }
    { sub(/\r$/, "") }
    /^##[[:space:]]+Criteri di accettazione[[:space:]]*$/ { in_criteria=1; next }
    /^##[[:space:]]/ { in_criteria=0 }
    in_criteria && /^[[:space:]]*[-*+][[:space:]]+\[[ xX]\]/ {
      count++
      criterion=$0
      sub(/^[[:space:]]*[-*+][[:space:]]+\[[ xX]\][[:space:]]*/, "", criterion)
      split(criterion, parts, /[[:space:]:]+/)
      key=parts[1]
      if (key ~ /^AC-[0-9]+$/) {
        if (++seen[key] > 1) error("criterio duplicato " key)
      } else if (format == "ids") error("criterio senza ID AC-N")
    }
    END {
      if (format == "ids" && !count) error("mancano criteri di accettazione con ID")
      exit failed
    }
  ' "$f" >&2
}

# La tabella della spec può usare ID completi o il suffisso di un task della stessa spec.
spec_task_dependencies() {
  awk -F'|' -v task="$2" '
    function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
    /^##[[:space:]]+5\.[[:space:]]+Task([[:space:]]|$)/ { section=1; next }
    /^##[[:space:]]/ { section=0; column=0 }
    section && /^[[:space:]]*\|/ {
      id=trim($2); gsub(/\x60/, "", id)
      if (id == "ID" || id == "Task") {
        for (i=3; i<NF; i++) if (trim($i) == "Dipende da") column=i
      }
      if (!column || id != task) next
      prefix=task; sub(/-[0-9]+$/, "", prefix)
      deps=$column; gsub(/\x60/, "", deps)
      n=split(deps, ids, /[[:space:],]+/)
      for (i=1; i<=n; i++) {
        if (ids[i] ~ /^T-[0-9]+-[0-9]+$/) print ids[i]
        else if (ids[i] ~ /^[0-9]+$/) print prefix "-" ids[i]
      }
    }
  ' "$1"
}

# Spec e task si scrivono solo sul ramo di stato. BASE_BRANCH ne conserva la copia del momento in cui
# il ramo di stato è nato: è incoerente un file di spec/task cambiato su BASE_BRANCH dopo quel punto
# e diverso dalla versione del ramo di stato (stato scritto sul ramo sbagliato, o perso).
check_state_branch() {
  local msg sref bref mb f rc=0
  if msg="$(state_branch_error)"; then e "$msg"; return 0; fi
  [ "$BRANCHES" = 1 ] || e "STATE_BRANCH richiede BRANCHES=1: con un checkout condiviso stato e codice stanno sullo stesso ramo."
  sref="$(state_ref)"
  if [ -z "$sref" ] && [ "$PUSH" = 1 ]; then
    git ls-remote --exit-code --heads "$REMOTE" "refs/heads/$STATE_BRANCH" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) git fetch -q "$REMOTE" "refs/heads/$STATE_BRANCH:refs/remotes/$REMOTE/$STATE_BRANCH" 2>/dev/null || true
         sref="$(state_ref)" ;;
      2) ;;
      *) info "Remoto non raggiungibile: non verifico il ramo di stato $STATE_BRANCH."; return 0 ;;
    esac
  fi
  if [ -z "$sref" ]; then
    e "Ramo di stato $STATE_BRANCH mancante: lo crea dal ramo $BASE_BRANCH il primo comando di stato (es. claim) dal checkout di $BASE_BRANCH."
    return 0
  fi
  if [ "$PUSH" = 1 ] && git rev-parse -q --verify "refs/remotes/$REMOTE/$BASE_BRANCH^{commit}" >/dev/null; then bref="refs/remotes/$REMOTE/$BASE_BRANCH"
  elif git rev-parse -q --verify "refs/heads/$BASE_BRANCH^{commit}" >/dev/null; then bref="refs/heads/$BASE_BRANCH"
  else return 0; fi
  # Configurazione e squadra si leggono dal checkout di stato: se differiscono da BASE_BRANCH è solo un avviso.
  for f in .taskflow team.tsv; do
    git diff --quiet "$bref" "$sref" -- "$f" ||
      info "Avviso: $f è diverso tra $BASE_BRANCH e $STATE_BRANCH; i comandi di stato usano quello di $STATE_BRANCH."
  done
  # In un clone superficiale la base comune può mancare: il confronto non è affidabile e si salta.
  if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = true ]; then
    info "Clone superficiale: salto il controllo di divergenza tra $STATE_BRANCH e $BASE_BRANCH (serve la storia completa)."
    return 0
  fi
  mb="$(git merge-base "$bref" "$sref" 2>/dev/null)" ||
    { e "$STATE_BRANCH e $BASE_BRANCH non hanno una storia comune: il ramo di stato deve nascere da $BASE_BRANCH."; return 0; }
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    git diff --quiet "$bref" "$sref" -- "$f" ||
      e "$f: modificato su $BASE_BRANCH dopo la nascita di $STATE_BRANCH e diverso dal ramo di stato. Spec e task si scrivono solo su $STATE_BRANCH."
  done <<EOF
$(git diff --name-only "$mb" "$bref" -- "$SPECS_DIR" "$TASKS_DIR")
EOF
  return 0
}

cmd_check() {
  local err=0 f mode="${1:-}" ref="${2:-}"
  e() { echo "✗ $*" >&2; err=1; }
  local ids="" tplmsg
  # Nome dei rami (SPEC-014 RF-2): il template deve essere valido prima che qualcuno prenoti un task.
  if tplmsg="$(branch_template_error)"; then e "$tplmsg"; fi
  # Ramo di stato (SPEC-015 RF-1): deve esistere e spec/task non devono divergere da BASE_BRANCH in modo
  # incoerente. Il pre-commit (--staged) non lo ripete: serve la rete e riguarda i rami, non il commit.
  if state_split && [ "$mode" != --staged ]; then check_state_branch; fi
  # Repository fratelli (SPEC-015 RF-3): REPOS e le impostazioni per repo devono essere valide.
  local rmsg repo_names
  while IFS= read -r rmsg; do [ -z "$rmsg" ] || e "$rmsg"; done <<EOF
$(repos_errors)
EOF
  repo_names="$(repos_entries | sed 's/=.*//' | paste -sd' ' -)"
  for f in $(all_specs); do
    local id st; id="$(fm_get "$f" id)"; st="$(fm_get "$f" status)"
    case "$(basename "$f")" in "$id"-*|"$id".md) ;; *) e "$f: id '$id' non coerente col nome file";; esac
    in_list "$st" "$SPEC_STATUSES" || e "$f: stato spec non valido '$st'"
    [ "$st" = draft ] || [ -n "$(fm_get "$f" frozen_at)" ] || e "$f: manca frozen_at"
    local tg lb; tg="$(fm_get "$f" target)"; lb="$(fm_get "$f" lane_branch)"
    valid_target "$tg" || e "$f: target sconosciuto '$tg' (corrente, futura o un nome di versione)"
    if [ "$st" != draft ] && is_lane_target "$tg" && [ -z "$lb" ]; then e "$f: target '$tg' senza lane_branch"; fi
    case "$lb" in ""|lane/*) ;; *) e "$f: lane_branch '$lb' deve iniziare con lane/";; esac
    case "$(fm_get "$f" repo)" in ""|"$REPO_HUB") ;; *) e "$f: repo '$(fm_get "$f" repo)' non valido nella spec (vuoto oppure $REPO_HUB)";; esac
  done
  for f in $(all_tasks); do
    local id st sp; id="$(fm_get "$f" id)"; st="$(fm_get "$f" status)"; sp="$(fm_get "$f" spec)"
    case "$(basename "$f")" in "$id"-*|"$id".md) ;; *) e "$f: id '$id' non coerente col nome file";; esac
    case " $ids " in *" $id "*) e "ID duplicato: $id";; esac; ids="$ids $id"
    in_list "$st" "$TASK_STATUSES" || { e "$f: stato task non valido '$st'"; continue; }
    local spf; spf="$(find "$SPECS_DIR" -maxdepth 1 -name "$sp-*.md" | head -1)"
    [ -n "$spf" ] || { e "$f: spec '$sp' inesistente"; continue; }
    [ "$st" = todo ] || [ "$(fm_get "$spf" status)" != draft ] || e "$id è '$st' ma $sp è ancora draft"
    # Repo del task: uno di REPOS; in un hub, senza repo: solo se la spec indica l'hub (repo: hub).
    local repo; repo="$(fm_get "$f" repo)"
    if [ -n "$repo" ]; then
      repo_declared "$repo" || e "$id: repo '$repo' non dichiarato in REPOS (dichiarati: ${repo_names:-nessuno})"
    elif [ -n "$repo_names" ] && [ "$st" != done ] && [ "$(fm_get "$spf" repo)" != "$REPO_HUB" ]; then
      e "$id: senza repo: in un hub con REPOS. Indica repo: <nome> ($repo_names) oppure, se il task è dell'hub, repo: $REPO_HUB nella spec $sp"
    fi
    # Livello del modello (SPEC-006): base o forte; senza level: vale forte.
    case "$(fm_get "$f" level)" in ""|base|forte) ;; *) e "$id: level '$(fm_get "$f" level)' non valido (base o forte)" ;; esac
    # Ambiente richiesto: ogni capacità deve avere una sonda. Senza requires: solo git e shell.
    local cap
    set -f
    for cap in $(fm_get "$f" requires | tr ',' ' '); do
      known_capability "$cap" || e "$id: capacità sconosciuta '$cap' in requires (catalogo: $CAPABILITIES, network:<host>, jdk<N>, oppure tools/probes.local/${cap%%:*}.sh)"
    done
    set +f
    # Corsie: un task dipende solo dalla corrente o dalla propria corsia, mai da un'altra corsia.
    local dep df dsp dspf deps
    deps="$(fm_get "$f" depends_on | tr ',' ' ')"
    for dep in $(spec_task_dependencies "$spf" "$id"); do
      in_list "$dep" "$deps" || e "$id: $dep dichiarata nella tabella di $sp ma assente in depends_on"
    done
    for dep in $deps; do
      df="$(find "$TASKS_DIR" -mindepth 2 -maxdepth 2 -name "$dep-*.md" 2>/dev/null | head -1)"; [ -n "$df" ] || continue
      dsp="$(fm_get "$df" spec)"; [ "$dsp" = "$sp" ] && continue
      dspf="$(find "$SPECS_DIR" -maxdepth 1 -name "$dsp-*.md" | head -1)"; [ -n "$dspf" ] || continue
      if is_lane_target "$(fm_get "$dspf" target)"; then
        if is_lane_target "$(fm_get "$spf" target)"; then e "$id dipende da $dep, che è in un'altra corsia ($dsp)"
        else e "$id è nella corrente ma dipende da $dep, della corsia $(fm_get "$dspf" target) ($dsp)"; fi
      fi
    done
    check_review_metadata "$f" "$id" "$st"
    if [ "$AGENTIC" = 1 ]; then check_criteria_ids "$f" "$id" || err=1; fi
  done
  # Spec congelate: il contenuto non deve cambiare (staged vs HEAD, oppure working tree vs ref)
  if [ "$mode" = --staged ] || [ "$mode" = --against ]; then
    local base="HEAD"; [ "$mode" = --against ] && base="${ref:?Uso: check --against <ref>}"
    local files
    if [ "$mode" = --staged ]; then files="$(git diff --cached --name-only --diff-filter=M -- "$SPECS_DIR")"
    else files="$(git diff --name-only --diff-filter=M "$base"...HEAD -- "$SPECS_DIR")"; fi
    for f in $files; do
      local old new oldst
      old="$(git show "$base:$f" 2>/dev/null)" || continue
      oldst="$(printf '%s\n' "$old" | awk '/^---/{n++;next} n==1&&/^status:/{print $2;exit}')"
      [ "$oldst" = draft ] && continue
      if [ "$mode" = --staged ]; then new="$(git show ":$f")"; else new="$(cat "$f")"; fi
      if [ "$(printf '%s\n' "$old" | spec_frozen_part)" = "$(printf '%s\n' "$new" | spec_frozen_part)" ] ||
         valid_spec_promotion "$old" "$new"; then continue; fi
      local lane_version="" merge_parent=""
      if [ "$mode" = --staged ]; then merge_parent="$(git rev-parse -q --verify MERGE_HEAD || true)"
      else merge_parent="$(git rev-parse -q --verify HEAD^2 || true)"; fi
      if [ -n "$merge_parent" ]; then lane_version="$(git show "$merge_parent:$f" 2>/dev/null || true)"; fi
      { [ -n "$lane_version" ] && valid_spec_promotion "$lane_version" "$new" &&
        [ "$(printf '%s\n' "$old" | spec_frozen_part)" = "$(printf '%s\n' "$lane_version" | spec_frozen_part)" ]; } || e "$f è congelata ($oldst): non si modifica. Crea una nuova spec con 'amends: $(basename "$f" .md | cut -c1-8)'."
    done
  fi
  # Squadra: se c'è team.tsv deve essere confermato da una persona e coerente con il catalogo delle sonde.
  if [ -f team.tsv ]; then
    load_clients
    team_confirmed || e "team.tsv non confermato: rivedilo e scrivi chi e quando dopo '# confermato:' (es. # confermato: andrea 2026-12-06)"
    local trow tcap tlv tcl
    set -f
    while IFS= read -r trow; do
      case "$trow" in
        ERR"	"*) e "team.tsv: ${trow#ERR	}" ;;
        *) for tcap in $(printf '%s' "$trow" | cut -f6); do
             known_capability "$tcap" || e "team.tsv: ${trow%%	*} dichiara una capacità sconosciuta '$tcap'"
           done
           printf '%s' "$trow" | cut -f7 | grep -Eq '^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+$' ||
             e "team.tsv: ${trow%%	*} ha persona@macchina non valido '$(printf '%s' "$trow" | cut -f7)' (es. andrea@mac)"
           if [ "$(printf '%s' "$trow" | cut -f7)" = tu@macchina ] && team_confirmed; then
             e "team.tsv: $(printf '%s' "$trow" | cut -f1) ha ancora il segnaposto tu@macchina: sostituiscilo con persona@macchina"
           fi
           # Client: "-" o vuoto = nessun client agente; altrimenti deve essere nella mappa (SPEC-014 RF-3).
           tcl="$(printf '%s' "$trow" | cut -f4)"
           if [ -n "$tcl" ] && [ "$tcl" != - ] && ! client_known "$tcl"; then
             e "team.tsv: ${trow%%	*} usa il client '$tcl', assente dalla mappa: aggiungilo in tools/clients.local.sh con client_define (client noti: $(client_names))"
           fi
           tlv="$(printf '%s' "$trow" | cut -f8)"
           [ -n "$tlv" ] || e "team.tsv: ${trow%%	*} non dichiara i livelli (base, forte o entrambi)"
           for tcap in $tlv; do case "$tcap" in base|forte) ;; *) e "team.tsv: ${trow%%	*} ha un livello sconosciuto '$tcap' (base o forte)" ;; esac; done
           # Analisi e revisione richiedono sempre un membro forte (SPEC-006 RF-2).
           case "$(printf '%s' "$trow" | cut -f2)" in
             specialista|revisore|orchestratore)
               case " $tlv " in *" forte "*) ;; *) e "team.tsv: ${trow%%	*} è $(printf '%s' "$trow" | cut -f2) ma solo base: analisi e revisione richiedono forte" ;; esac ;;
           esac ;;
      esac
    done <<EOF
$(team_rows)
EOF
    set +f
  fi
  [ $err = 0 ] && ok "Controlli superati." || exit 1
}

# ---------- board: la postazione, in sola lettura ----------
# Legge spec e task dalla ref remota del ramo di stato (non dal checkout, che può essere
# indietro o su un altro ramo). Senza rete usa l'ultima ref nota e lo dichiara.
BOARD_SCHEMA=1
_BOARD_FM_AWK='
{ sub(/\r$/, "") }
/^---[[:space:]]*$/ { n++; next }
n == 1 { i = index($0, ":"); if (i) { k = substr($0, 1, i - 1); v = substr($0, i + 1)
         sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); gsub(/\t/, " ", v); if (!(k in f)) f[k] = v }; next }
n >= 2 && /^##[[:space:]]/ { infiles = ($0 ~ /^##[[:space:]]+File toccati/); next }
n >= 2 && infiles && /^- `/ { s = $0; sub(/^- `/, "", s); sub(/`.*$/, "", s); files = files (files == "" ? "" : ",") s }
END { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s", kind, f["id"], f["spec"], f["title"], f["status"],
      f["owner"], f["branch"], f["claimed_at"], f["depends_on"], f["delivered_commit"], f["approved_commit"],
      f["review_round"], f["target"], files "\t" f["level"] "\t" f["external_spec"] "\t" f["external_id"] \
      "\t" f["pr_url"] "\t" f["integration_commit"] "\t" f["repo"] }'

# Una riga per spec (S) e per task (T); i task hanno in coda sha, ora e pubblicazione del ramo,
# i commit propri del ramo rispetto al ramo di integrazione e, con FINISH_MODE=pr, PR, commit di
# integrazione e se questo è già nel ramo di integrazione. Poi una riga per corsia (L).
_board_rows() {
  local ref="$1" sref="${2:-$1}" path row br head pub own lref level xspec xid pr ic merged trepo gd cref name
  git ls-tree -r --name-only "$sref" -- "$SPECS_DIR" "$TASKS_DIR" 2>/dev/null | while IFS= read -r path; do
    case "$path" in
      "$SPECS_DIR"/SPEC-*.md) git show "$sref:$path" | awk -v kind=S "$_BOARD_FM_AWK"; printf '\t\t\t\t\n' ;;
      "$TASKS_DIR"/SPEC-*/T-*.md)
        row="$(git show "$sref:$path" | awk -v kind=T "$_BOARD_FM_AWK")"
        trepo="${row##*	}"; row="${row%	*}"
        ic="${row##*	}"; row="${row%	*}"
        pr="${row##*	}"; row="${row%	*}"
        xid="${row##*	}"; row="${row%	*}"
        xspec="${row##*	}"; row="${row%	*}"
        level="${row##*	}"; row="${row%	*}"
        br="$(printf '%s' "$row" | cut -f7)"; head=""; pub=""; own=""; lref=""
        # Repo fratello (SPEC-015 RF-4): ramo e integrazione si leggono nel suo checkout, se c'è su questa macchina.
        gd=.; cref="$ref"
        if [ -n "$trepo" ]; then
          gd="$(repo_local_dir "$trepo")"; cref=""
          [ -z "$gd" ] || cref="$(repo_local_base_ref "$gd" "$trepo")"
          [ -n "$cref" ] || gd=""
        fi
        if [ -n "$br" ] && [ -n "$gd" ]; then
          if git -C "$gd" rev-parse -q --verify "refs/remotes/$REMOTE/$br" >/dev/null; then lref="refs/remotes/$REMOTE/$br"; pub=1
          elif git -C "$gd" rev-parse -q --verify "refs/heads/$br" >/dev/null; then lref="refs/heads/$br"; pub=0
          fi
        fi
        if [ -n "$lref" ]; then
          head="$(git -C "$gd" log -1 --format='%H%x09%cI' "$lref")"
          own="$(git -C "$gd" rev-list --count "$cref..$lref" 2>/dev/null || true)"
        fi
        [ -n "$head" ] || head="$(printf '\t')"
        merged=0
        if [ -n "$ic" ] && [ -n "$gd" ] && git -C "$gd" merge-base --is-ancestor "$ic" "$cref" 2>/dev/null; then merged=1; fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$row" "$head" "$pub" "$own" "$level" "$xspec" "$xid" "$pr" "$ic" "$merged" "$trepo" ;;
    esac
  done
  # Repo fratelli dichiarati: nome, ramo base e modalità di finish.
  repos_entries | sed 's/=.*//' | while IFS= read -r name; do
    [ -z "$name" ] || printf 'R\t%s\t%s\t%s\n' "$name" "$(repo_base_branch "$name")" "$(repo_finish_mode "$name")"
  done
  _board_lanes "$ref"
  _board_branches "$ref" "${3:-}"
}
# Checkout locale del repo fratello $1, senza clonarlo: la postazione è in sola lettura. Vuoto se manca.
repo_local_dir() {
  local dir; dir="$(repo_dir_path "$1")" || return 0
  if git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then printf '%s\n' "$dir"; fi
  return 0
}
# Ref del ramo base del repo fratello $2 nel suo checkout $1 (remota se PUSH=1 e nota). Vuota se manca.
repo_local_base_ref() {
  local br; br="$(repo_base_branch "$2")"
  if [ "$PUSH" = 1 ] && git -C "$1" rev-parse -q --verify "refs/remotes/$REMOTE/$br" >/dev/null; then echo "refs/remotes/$REMOTE/$br"
  elif git -C "$1" rev-parse -q --verify "refs/heads/$br" >/dev/null; then echo "refs/heads/$br"; fi
  return 0
}

# Rami candidati al "lavoro non collegato" (RF-5): tutti tranne integrazione, main/master e corsie.
# Chi è collegato a un task lo decide l'awk, che conosce il campo branch dei task.
_board_branches() {
  local ref="$1" pfx r name pattern
  local -a ignored
  IFS=$' \t' read -r -a ignored <<< "${2:-}"
  case "$ref" in "$REMOTE"/*) pfx="refs/remotes/$REMOTE/" ;; *) pfx="refs/heads/" ;; esac
  git for-each-ref --format='%(refname)%09%(objectname)%09%(committerdate:iso-strict)' "$pfx" 2>/dev/null |
    while IFS="$(printf '\t')" read -r r sha t; do
      name="${r#"$pfx"}"
      case "$name" in HEAD|"$BASE_BRANCH"|"$STATE_BRANCH"|main|master|lane/*|"$INTEGRATION_PREFIX"*) continue ;; esac
      for pattern in "${ignored[@]:-}"; do
        [[ "$name" == $pattern ]] && continue 2
      done
      printf 'B\t%s\t%s\t%s\n' "$name" "$sha" "$t"
    done
}

# Conflitto previsto tra due commit, senza toccare checkout né indice: 1 sì, 0 no.
_merge_conflict() {
  local rc=0
  git merge-tree --write-tree --name-only "$1" "$2" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) echo 0 ;; 1) echo 1 ;;
    *) # git < 2.38: formato storico, i conflitti compaiono come marcatori nel diff
       if git merge-tree "$(git merge-base "$1" "$2")" "$1" "$2" 2>/dev/null | grep -q '^+<<<<<<<'; then echo 1; else echo 0; fi ;;
  esac
}

# Rami di corsia (SPEC-002): quanto sono indietro rispetto al ramo di integrazione e se andrebbero in conflitto.
_board_lanes() {
  local ref="$1" pfx l name
  case "$ref" in "$REMOTE"/*) pfx="refs/remotes/$REMOTE/lane/" ;; *) pfx="refs/heads/lane/" ;; esac
  git for-each-ref --format='%(refname)' "$pfx" 2>/dev/null | while IFS= read -r l; do
    name="lane/${l#"$pfx"}"
    printf 'L\t%s\t%s\t%s\t%s\n' "$(printf '%s' "$name" | sed -n 's#^lane/\(SPEC-[0-9]*\).*#\1#p')" "$name" \
      "$(git rev-list --count "$l..$ref" 2>/dev/null || echo 0)" "$(_merge_conflict "$l" "$ref")"
  done
}

# Il nucleo della postazione continua a funzionare anche senza Python o CLI facoltative.
_board_layers() {
  local view="$ROOT/tools/board-view.py" remote="" name dir
  [ -f "$view" ] && command -v python3 >/dev/null 2>&1 || return 0
  if [ "$PUSH:$1" = 1:false ]; then remote="$(git config --get "remote.$REMOTE.url" || true)"; fi
  python3 "$view" --layer-rows "$remote" 2>/dev/null || true
  # PR e CI di ogni repo fratello (SPEC-015 RF-4), dal suo remoto: righe con il nome del repo in coda.
  [ "$PUSH:$1" = 1:false ] || return 0
  repos_entries | sed 's/=.*//' | while IFS= read -r name; do
    [ -n "$name" ] || continue
    dir="$(repo_local_dir "$name")"; remote=""
    if [ -n "$dir" ]; then remote="$(git -C "$dir" config --get "remote.$REMOTE.url" || true)"
    elif repo_is_url "$(repo_source "$name")"; then remote="$(repo_source "$name")"; fi
    [ -z "$remote" ] || python3 "$view" --layer-rows "$remote" "$name" 2>/dev/null || true
  done
}

_BOARD_OUT_AWK='
BEGIN { FS = "\t" }
function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return "\"" s "\"" }
# secondi dal 1970 di un orario ISO 8601 (2026-12-06T10:00Z, ...:00+01:00); -1 se illeggibile
function epoch(s,   y, m, d, r, sec, off, sg) {
  if (s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]/) return -1
  y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0; r = substr(s, 17); sec = 0
  if (r ~ /^:[0-9][0-9]/) { sec = substr(r, 2, 2) + 0; r = substr(r, 4) }
  sub(/^\.[0-9]+/, "", r); off = 0
  if (r ~ /^[+-][0-9][0-9]:?[0-9][0-9]$/) { sg = (substr(r, 1, 1) == "-" ? -1 : 1); gsub(/:/, "", r)
    off = sg * (substr(r, 2, 2) * 3600 + substr(r, 4, 2) * 60) }
  if (m <= 2) { y--; m += 12 }
  return (365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (m - 3) + 2) / 5) + d - 719469) * 86400 \
    + substr(s, 12, 2) * 3600 + substr(s, 15, 2) * 60 + sec - off
}
function hours(t,   e) { e = epoch(t); return (e < 0 ? -1 : int((nowe - e) / 3600)) }
function attn(rule, task, spec, reason) { na++; A_rule[na] = rule; A_task[na] = task; A_spec[na] = spec; A_why[na] = reason }
function list(csv,   a, n, i, o) { o = ""; n = split(csv, a, /[ ,]+/)
  for (i = 1; i <= n; i++) if (a[i] != "") o = o (o == "" ? "" : ",") esc(a[i]); return "[" o "]" }
# PR del task k nel suo repo (vuoto: l hub): quelle del ramo del task e, se c e, quella di integrazione.
# Riempie PN, PS e PC e restituisce quante sono; PROV è il provider del repo.
function task_prs(k,   r, n, i, h, s) {
  r = T[k, 25]; n = 0; PROV = (r == "" ? layer["prs"] : repo_layer[r])
  h = T[k, 7]; s = T[k, 15]
  for (i = 1; i <= pr_count[r, h, s]; i++) { n++; PN[n] = pr_num[r, h, s, i]; PS[n] = pr_state[r, h, s, i]; PC[n] = pr_ci[r, h, s, i] }
  h = iprefix T[k, 2]; s = T[k, 23]
  if (s != "") for (i = 1; i <= pr_count[r, h, s]; i++) { n++; PN[n] = pr_num[r, h, s, i]; PS[n] = pr_state[r, h, s, i]; PC[n] = pr_ci[r, h, s, i] }
  return n
}
$1 == "S" { ns++; S_id[ns] = $2; S_title[ns] = $4; S_st[ns] = $5; S_tg[ns] = ($13 == "" ? "corrente" : $13); S_xs[ns] = $16; S_xi[ns] = $17
            spec_st[$2] = $5; spec_tg[$2] = S_tg[ns]; spec_xs[$2] = $16; spec_xi[$2] = $17; next }
$1 == "T" { nt++; for (i = 2; i <= 25; i++) T[nt, i] = $i; task_st[$2] = $5; next }
$1 == "R" { nr++; R_name[nr] = $2; R_base[nr] = $3; R_mode[nr] = $4; repo_base[$2] = $3; next }
$1 == "B" { nb++; B_name[nb] = $2; B_sha[nb] = $3; B_time[nb] = $4; next }
$1 == "L" { nlb++; L_spec[nlb] = $2; L_br[nlb] = $3; L_behind[nlb] = $4 + 0; L_conf[nlb] = $5 + 0; next }
$1 == "X" { if ($4 != "") repo_layer[$4] = $3; else layer[$2] = $3; next }
$1 == "P" {
  pr_count[$7,$2,$3]++; p = pr_count[$7,$2,$3]
  pr_num[$7,$2,$3,p] = $4 + 0; pr_state[$7,$2,$3,p] = $5; pr_ci[$7,$2,$3,p] = $6; next
}
$1 == "H" {
  agent_count[$2]++; a = agent_count[$2]
  agent_name[$2,a] = $3; agent_state[$2,a] = $4; next
}
END {
  nsec = split("lavorabili in_corso in_revisione in_integrazione da_correggere bloccati fatti altro", SEC, " ")
  active = 0; for (k = 1; k <= nt; k++) if (T[k, 5] == "in-progress") active++
  full = (agentic == 1 && active >= maxw)
  for (k = 1; k <= nt; k++) {
    st = T[k, 5]; sp = T[k, 3]; why = ""
    if (st == "done") sec = "fatti"
    else if (st == "in-progress") sec = "in_corso"
    else if (st == "in-review") sec = "in_revisione"
    else if (st == "integrating") sec = "in_integrazione"
    else if (st == "changes-requested") sec = "da_correggere"
    else if (st == "todo" || st == "suspended") {
      if (spec_st[sp] != "frozen") why = sp
      n = split(T[k, 9], d, /[ ,]+/)
      for (i = 1; i <= n; i++) if (d[i] != "" && task_st[d[i]] != "done") why = why (why == "" ? "" : ",") d[i]
      if (why == "" && full) why = "slot"
      sec = (why == "" ? "lavorabili" : "bloccati")
    } else sec = "altro"
    T_sec[k] = sec; T_why[k] = why; ids[sec] = ids[sec] (ids[sec] == "" ? "" : ",") T[k, 2]
    tot[sp]++; if (st == "done") fatti[sp]++
  }
  # attenzione (RF-4): segnalazioni calcolate, ognuna con il task e il motivo
  for (k = 1; k <= nt; k++) {
    st = T[k, 5]; br = T[k, 7]; age = hours(T[k, 8])
    if (st == "in-progress" && br != "") {
      if (age >= claimh && T[k, 18] + 0 == 0)
        attn("prenotazione_senza_commit", T[k, 2], T[k, 3], sprintf("prenotato da %dh, nessun commit sul ramo %s", age, br))
      if (age >= pubh && T[k, 17] != "1")
        attn("ramo_non_pubblicato", T[k, 2], T[k, 3], sprintf("ramo %s mai pubblicato, prenotato da %dh", br, age))
      idle = hours(T[k, 16])
      if (T[k, 18] + 0 > 0 && idle >= idleh)
        attn("ramo_fermo", T[k, 2], T[k, 3], sprintf("ramo %s fermo da %dh", br, idle))
    }
    if (st != "done" && T[k, 15] != "" && T[k, 17] == "1") {
      if (T[k, 11] != "" && T[k, 11] != T[k, 15])
        attn("referto_superato", T[k, 2], T[k, 3], sprintf("approvato %s, ma il ramo è a %s", substr(T[k, 11], 1, 7), substr(T[k, 15], 1, 7)))
      else if (st == "in-review" && T[k, 10] != "" && T[k, 10] != T[k, 15])
        attn("referto_superato", T[k, 2], T[k, 3], sprintf("in revisione %s, ma il ramo è a %s", substr(T[k, 10], 1, 7), substr(T[k, 15], 1, 7)))
    }
  }
  # FINISH_MODE=pr: il commit di integrazione è già nel ramo di integrazione, sync chiude il task.
  for (k = 1; k <= nt; k++) if (T[k, 5] == "integrating" && T[k, 24] == "1")
    attn("integrazione_unita", T[k, 2], T[k, 3], sprintf("integrazione %s unita in %s: task.sh sync chiude il task", substr(T[k, 23], 1, 7),
      (T[k, 25] == "" ? base : repo_base[T[k, 25]] " del repo " T[k, 25])))
  for (k = 1; k <= nt; k++) {
    if (T[k, 5] != "in-progress" && T[k, 5] != "in-review" && T[k, 5] != "changes-requested") continue
    nf = split(T[k, 14], fk, ",")
    for (j = k + 1; j <= nt; j++) {
      if (T[j, 5] != "in-progress" && T[j, 5] != "in-review" && T[j, 5] != "changes-requested") continue
      common = ""; nfj = split(T[j, 14], fj, ","); split("", inj)
      for (i = 1; i <= nfj; i++) if (fj[i] != "") inj[fj[i]] = 1
      for (i = 1; i <= nf; i++) if (fk[i] in inj && fk[i] != "path/del/file") common = common (common == "" ? "" : ", ") fk[i]
      if (common != "") attn("stessi_file", T[k, 2], T[k, 3], sprintf("stessi file di %s: %s", T[j, 2], common))
    }
  }
  for (i = 1; i <= nlb; i++) {
    if (L_behind[i] > 0) attn("corsia_indietro", "", L_spec[i], sprintf("%s indietro di %d commit rispetto a %s", L_br[i], L_behind[i], base))
    if (L_conf[i]) attn("corsia_in_conflitto", "", L_spec[i], sprintf("%s andrebbe in conflitto con %s", L_br[i], base))
  }
  # lavoro non collegato (RF-5): rami che nessun task dichiara, con la proposta di collegamento
  for (k = 1; k <= nt; k++) { if (T[k, 7] != "") linked[T[k, 7]] = 1; tidx[T[k, 2]] = k }
  for (i = 1; i <= nb; i++) {
    if (B_name[i] in linked) continue
    nu++; U_br[nu] = B_name[i]; U_sha[nu] = B_sha[i]; U_time[nu] = B_time[i]; U_task[nu] = ""
    if (match(B_name[i], /T-[0-9]+-[0-9]+/)) { id = substr(B_name[i], RSTART, RLENGTH)
      if ((id in tidx) && T[tidx[id], 5] != "done" && T[tidx[id], 7] == "") U_task[nu] = id }
    if (U_task[nu] != "") U_cmd[nu] = "task.sh adopt " B_name[i] " " U_task[nu]
    else U_cmd[nu] = "task.sh new-task SPEC-NNN \"Titolo\", poi task.sh adopt " B_name[i] " T-NNN-NN"
  }
  if (mode == "text") {
    printf "Postazione — %s (%s)%s%s\n", ref, kind, (base != ref ? ", codice su " base : ""), (offline == "true" ? ", OFFLINE: ultima ref nota" : "")
    printf "Aggiornato: %s\n", (fetched == "" ? "mai" : fetched)
    printf "Strati: PR/CI %s · Herdr locale %s\n", (layer["prs"] == "" ? "non disponibile" : layer["prs"]),
      (layer["herdr"] == "" ? "non disponibile" : "disponibile")
    if (nr > 0) { printf "Repo fratelli:"
      for (i = 1; i <= nr; i++) printf "%s %s (%s, %s, PR/CI %s)", (i > 1 ? " ·" : ""), R_name[i], R_base[i], R_mode[i],
        (repo_layer[R_name[i]] == "" ? "non disponibile" : repo_layer[R_name[i]])
      printf "\n" }
    if (agentic == 1) printf "Worker attivi: %d su %d%s\n", active, maxw, (full ? " (nessuno slot libero)" : "")
    for (i = 1; i <= ns; i++) if (S_st[i] == "draft") printf "  decisione: congelare %s — %s\n", S_id[i], S_title[i]
    for (i = 1; i <= ns; i++) if (S_st[i] == "ready") printf "  decisione: promuovere %s — %s\n", S_id[i], S_title[i]
    nrt = split(retros, RT, " "); for (i = 1; i <= nrt; i++) printf "  decisione: retrospettiva da rivedere: %s\n", RT[i]
    for (k = 1; k <= nt; k++) if (T[k, 5] == "changes-requested" && T[k, 12] + 0 >= budget) printf "  decisione: escalation %s — %d giri respinti\n", T[k, 2], T[k, 12]
    for (k = 1; k <= nt; k++) if (T[k, 5] == "in-review" && T[k, 23] != "") printf "  decisione: PR chiusa senza merge %s — %s (finish di nuovo o nuova consegna)\n", T[k, 2], T[k, 22]
    if (ahead > 0) printf "  decisione: merge su main — %d commit in attesa\n", ahead
    if (nu > 0) { printf "\nnon_collegati\n"; for (i = 1; i <= nu; i++) printf "  %-30s → %s\n", U_br[i], U_cmd[i] }
    if (na > 0) { printf "\nattenzione\n"; for (i = 1; i <= na; i++) printf "  %-10s %s\n", (A_task[i] != "" ? A_task[i] : A_spec[i]), A_why[i] }
    for (s = 1; s <= nsec; s++) {
      name = SEC[s]; if (ids[name] == "" && (name == "altro" || name == "in_integrazione")) continue
      printf "\n%s\n", name
      for (k = 1; k <= nt; k++) if (T_sec[k] == name) {
        printf "  %-10s %-18s %s", T[k, 2], T[k, 6], T[k, 4]
        if (T_why[k] != "") printf "  (aspetta %s)", T_why[k]
        if (T[k, 25] != "") printf "  [repo: %s]", T[k, 25]
        xs = T[k, 20]; xi = T[k, 21]
        if (xs == "" && xi == "") { xs = spec_xs[T[k, 3]]; xi = spec_xi[T[k, 3]] }
        if (xs != "" || xi != "") printf "  [spec esterna: %s]", (xi != "" && xs != "" ? xi " " xs : xi xs)
        if (T[k, 5] == "integrating") printf "  [PR: %s%s]", (T[k, 22] != "" ? T[k, 22] : "da aprire a mano"), (T[k, 24] == "1" ? ", unita" : "")
        br = T[k, 7]; np = task_prs(k)
        for (i = 1; i <= np; i++)
          printf " · %s #%d %s · CI %s", (PROV == "gitlab" ? "MR" : "PR"), PN[i], PS[i], PC[i]
        for (i = 1; i <= agent_count[br]; i++)
          printf " · Herdr locale %s %s", agent_name[br,i], agent_state[br,i]
        printf "\n"
      }
    }
    exit
  }
  printf "{\"schema\":%d,\"source\":{\"ref\":%s,\"kind\":%s,\"commit\":%s,\"commit_time\":%s,\"base_ref\":%s},", schema, esc(ref), esc(kind), esc(commit), esc(ctime), esc(base)
  printf "\"fetched_at\":%s,\"offline\":%s,", (fetched == "" ? "null" : esc(fetched)), offline
  printf "\"layers\":{\"prs\":{\"available\":%s,\"provider\":%s},\"herdr\":{\"available\":%s,\"scope\":\"locale\"}},",
    (layer["prs"] == "" ? "false" : "true"), (layer["prs"] == "" ? "null" : esc(layer["prs"])),
    (layer["herdr"] == "" ? "false" : "true")
  printf "\"workers\":{\"agentic\":%s,\"active\":%d,\"max\":%d,\"full\":%s},", (agentic == 1 ? "true" : "false"), active, maxw, (full ? "true" : "false")
  # repo fratelli (SPEC-015 RF-4): ramo base, modalità di finish e strato PR/CI di ognuno
  printf "\"repos\":["
  for (i = 1; i <= nr; i++) printf "%s{\"name\":%s,\"base_branch\":%s,\"finish_mode\":%s,\"prs\":{\"available\":%s,\"provider\":%s}}",
    (i > 1 ? "," : ""), esc(R_name[i]), esc(R_base[i]), esc(R_mode[i]), (repo_layer[R_name[i]] == "" ? "false" : "true"),
    (repo_layer[R_name[i]] == "" ? "null" : esc(repo_layer[R_name[i]]))
  printf "],"
  # corsie: una per target (SPEC-002); senza target tutte nella corrente
  printf "\"lanes\":["; nl = 0
  for (i = 1; i <= ns; i++) if (!(S_tg[i] in seen_lane)) { seen_lane[S_tg[i]] = 1; lanes[++nl] = S_tg[i] }
  if (nl == 0) lanes[++nl] = "corrente"
  for (l = 1; l <= nl; l++) { o = ""; for (i = 1; i <= ns; i++) if (S_tg[i] == lanes[l]) o = o (o == "" ? "" : ",") S_id[i]
    lc = 0; lb = 0; lf = 0; rows = ""
    for (i = 1; i <= nlb; i++) if (lanes[l] != "corrente" && spec_tg[L_spec[i]] == lanes[l]) {
      if (L_behind[i] > lb) lb = L_behind[i]
      if (L_conf[i]) lf = 1
      rows = rows sprintf("%s{\"spec\":%s,\"branch\":%s,\"indietro_di\":%d,\"conflitto_previsto\":%s}",
        (lc++ ? "," : ""), esc(L_spec[i]), esc(L_br[i]), L_behind[i], (L_conf[i] ? "true" : "false"))
    }
    known = (lc > 0 || lanes[l] == "corrente")
    printf "%s{\"name\":%s,\"specs\":%s,\"indietro_di\":%s,\"conflitto_previsto\":%s,\"branches\":[%s]}",
      (l > 1 ? "," : ""), esc(lanes[l]), list(o), (known ? lb : "null"),
      (known ? (lf ? "true" : "false") : "null"), rows
  }
  printf "],\"specs\":["
  for (i = 1; i <= ns; i++) printf "%s{\"id\":%s,\"title\":%s,\"status\":%s,\"lane\":%s,\"external_spec\":%s,\"external_id\":%s,\"tasks_total\":%d,\"tasks_done\":%d}",
    (i > 1 ? "," : ""), esc(S_id[i]), esc(S_title[i]), esc(S_st[i]), esc(S_tg[i]), esc(S_xs[i]), esc(S_xi[i]), tot[S_id[i]], fatti[S_id[i]]
  printf "],\"tasks\":["
  for (k = 1; k <= nt; k++) {
    printf "%s{\"id\":%s,\"spec\":%s,\"title\":%s,\"status\":%s,\"section\":%s,\"lane\":%s,\"owner\":%s,\"branch\":%s,\"claimed_at\":%s,\"external_spec\":%s,\"external_id\":%s,",
      (k > 1 ? "," : ""), esc(T[k, 2]), esc(T[k, 3]), esc(T[k, 4]), esc(T[k, 5]), esc(T_sec[k]),
      esc(spec_tg[T[k, 3]] == "" ? "corrente" : spec_tg[T[k, 3]]), esc(T[k, 6]), esc(T[k, 7]), esc(T[k, 8]), esc(T[k, 20]), esc(T[k, 21])
    printf "\"depends_on\":%s,\"blocked_by\":%s,\"delivered_commit\":%s,\"approved_commit\":%s,\"review_round\":%s,\"files\":%s,\"level\":%s,\"repo\":%s,",
      list(T[k, 9]), list(T_why[k]), esc(T[k, 10]), esc(T[k, 11]), esc(T[k, 12]), list(T[k, 14]), esc((T[k, 19] == "" ? "forte" : T[k, 19])),
      (T[k, 25] == "" ? "null" : esc(T[k, 25]))
    if (T[k, 23] == "") printf "\"integration\":null,"
    else printf "\"integration\":{\"commit\":%s,\"pr_url\":%s,\"merged\":%s},", esc(T[k, 23]), (T[k, 22] == "" ? "null" : esc(T[k, 22])), (T[k, 24] == "1" ? "true" : "false")
    if (T[k, 15] == "") printf "\"branch_head\":null"
    else printf "\"branch_head\":{\"sha\":%s,\"time\":%s,\"published\":%s}", esc(T[k, 15]), esc(T[k, 16]), (T[k, 17] == "1" ? "true" : "false")
    br = T[k, 7]; np = task_prs(k)
    if (np > 0) {
      printf ",\"prs\":["
      for (i = 1; i <= np; i++)
        printf "%s{\"provider\":%s,\"number\":%d,\"state\":%s,\"ci\":%s}", (i > 1 ? "," : ""), esc(PROV),
          PN[i], esc(PS[i]), esc(PC[i])
      printf "]"
    }
    if (agent_count[br] > 0) {
      printf ",\"herdr_agents\":["
      for (i = 1; i <= agent_count[br]; i++)
        printf "%s{\"agent\":%s,\"state\":%s}", (i > 1 ? "," : ""), esc(agent_name[br,i]), esc(agent_state[br,i])
      printf "]"
    }
    printf "}"
  }
  printf "],\"sections\":{"
  for (s = 1; s <= nsec; s++) printf "%s%s:%s", (s > 1 ? "," : ""), esc(SEC[s]), list(ids[SEC[s]])
  printf "},\"decisions\":["; c = 0
  for (i = 1; i <= ns; i++) if (S_st[i] == "draft") printf "%s{\"kind\":\"freeze\",\"spec\":%s,\"title\":%s}", (c++ ? "," : ""), esc(S_id[i]), esc(S_title[i])
  for (i = 1; i <= ns; i++) if (S_st[i] == "ready") printf "%s{\"kind\":\"promote\",\"spec\":%s,\"title\":%s}", (c++ ? "," : ""), esc(S_id[i]), esc(S_title[i])
  nrt = split(retros, RT, " "); for (i = 1; i <= nrt; i++) printf "%s{\"kind\":\"retro\",\"spec\":%s}", (c++ ? "," : ""), esc(RT[i])
  for (k = 1; k <= nt; k++) if (T[k, 5] == "changes-requested" && T[k, 12] + 0 >= budget)
    printf "%s{\"kind\":\"escalation\",\"task\":%s,\"title\":%s,\"review_round\":%d}", (c++ ? "," : ""), esc(T[k, 2]), esc(T[k, 4]), T[k, 12]
  for (k = 1; k <= nt; k++) if (T[k, 5] == "in-review" && T[k, 23] != "")
    printf "%s{\"kind\":\"pr_closed\",\"task\":%s,\"title\":%s,\"pr_url\":%s}", (c++ ? "," : ""), esc(T[k, 2]), esc(T[k, 4]), (T[k, 22] == "" ? "null" : esc(T[k, 22]))
  if (ahead > 0) printf "%s{\"kind\":\"merge_main\",\"commits\":%d}", (c++ ? "," : ""), ahead
  printf "],\"thresholds\":{\"claim_hours\":%d,\"publish_hours\":%d,\"idle_hours\":%d},\"attention\":[", claimh, pubh, idleh
  for (i = 1; i <= na; i++) printf "%s{\"rule\":%s,\"task\":%s,\"spec\":%s,\"reason\":%s}", (i > 1 ? "," : ""),
    esc(A_rule[i]), (A_task[i] == "" ? "null" : esc(A_task[i])), esc(A_spec[i]), esc(A_why[i])
  printf "],\"non_collegati\":["
  for (i = 1; i <= nu; i++) printf "%s{\"branch\":%s,\"sha\":%s,\"time\":%s,\"proposal\":%s,\"task\":%s,\"command\":%s}", (i > 1 ? "," : ""),
    esc(U_br[i]), esc(U_sha[i]), esc(U_time[i]), (U_task[i] != "" ? "\"adopt\"" : "\"new_task\""),
    (U_task[i] == "" ? "null" : esc(U_task[i])), esc(U_cmd[i])
  printf "]}\n"
}'

# Retrospettive ancora in bozza con proposte non registrate in docs/decisioni.md (SPEC-013 RF-2).
_board_retro_pending() {
  local ref="$1" decisions path body spec id out=""
  decisions="$(git show "$ref:docs/decisioni.md" 2>/dev/null || true)"
  for path in $(git ls-tree -r --name-only "$ref" -- docs/retrospettive 2>/dev/null | grep -E '/SPEC-[0-9]+\.md$' || true); do
    body="$(git show "$ref:$path")"
    case "$body" in "<!-- taskflow: retrospettiva in bozza -->"*) ;; *) continue ;; esac
    spec="$(basename "$path" .md)"
    for id in $(printf '%s\n' "$body" | grep -Eo 'retro:SPEC-[0-9]+:[[:alnum:]_-]+' | sort -u); do
      if ! printf '%s\n' "$decisions" | grep -Eq "(^|[^[:alnum:]_-])$id([^[:alnum:]_-]|\$)"; then out="$out $spec"; break; fi
    done
  done
  printf '%s' "${out# }"
}

cmd_board() {
  local mode=text offline=false fetched="" ref kind stamp rdir name
  case "${1:-}" in --json) mode=json ;; "") ;; *) die "Uso: task.sh board [--json]" ;; esac
  stamp="$(cd "$(git rev-parse --git-common-dir)" && pwd)/taskflow-board-fetch"
  if [ "$PUSH" = 1 ]; then
    # Tutti i rami: servono anche quelli non collegati a nessun task (RF-5).
    if git fetch -q --prune "$REMOTE" "+refs/heads/*:refs/remotes/$REMOTE/*" 2>/dev/null; then
      fetched="$(now)"; printf '%s\n' "$fetched" > "$stamp" 2>/dev/null || true
      # Rami e integrazioni dei task dei repo fratelli si leggono dai loro checkout: si aggiornano anche quelli.
      repos_entries | sed 's/=.*//' | while IFS= read -r name; do
        [ -n "$name" ] && rdir="$(repo_local_dir "$name")" && [ -n "$rdir" ] || continue
        git -C "$rdir" fetch -q --prune "$REMOTE" "+refs/heads/*:refs/remotes/$REMOTE/*" 2>/dev/null || true
      done
    else
      offline=true; fetched="$(cat "$stamp" 2>/dev/null || true)"
    fi
  fi
  if [ "$PUSH" = 1 ] && git rev-parse -q --verify "refs/remotes/$REMOTE/$BASE_BRANCH" >/dev/null; then
    ref="$REMOTE/$BASE_BRANCH"; kind=remote
  else
    ref="$BASE_BRANCH"; kind=local
  fi
  git rev-parse -q --verify "$ref^{commit}" >/dev/null || die "Ramo $ref inesistente: niente da mostrare."
  # Lo stato si legge dal ramo di stato (SPEC-015 RF-1); i confronti dei rami restano sul codice ($ref).
  # Finché il ramo di stato non esiste, lo stato è ancora quello di BASE_BRANCH.
  local sref="$ref"
  if state_split; then
    if [ "$kind" = remote ] && git rev-parse -q --verify "refs/remotes/$REMOTE/$STATE_BRANCH" >/dev/null; then sref="$REMOTE/$STATE_BRANCH"
    elif [ "$kind" = local ] && git rev-parse -q --verify "refs/heads/$STATE_BRANCH" >/dev/null; then sref="$STATE_BRANCH"
    fi
  fi
  # La configurazione che conta è quella pubblicata sul ramo di stato, non quella locale.
  local cfg agentic maxw ignore_branches main ahead=0
  cfg="$(git show "$sref:.taskflow" 2>/dev/null || true)"
  agentic="$(printf '%s\n' "$cfg" | awk -F= '/^AGENTIC=/{v=$2} END{print v+0}')"
  maxw="$(printf '%s\n' "$cfg" | awk -F= '/^MAX_WORKERS=/{v=$2} END{print (v=="" ? 2 : v+0)}')"
  # Leggi la lista come dati dal ramo di stato, senza eseguire la configurazione remota.
  ignore_branches="$(printf '%s\n' "$cfg" | awk '
    /^[ \t]*IGNORE_BRANCHES=/ {
      v=$0; sub(/^[ \t]*IGNORE_BRANCHES=/, "", v); sub(/[ \t\r]+$/, "", v)
      q=substr(v,1,1)
      if (q=="\"" || q==sprintf("%c",39)) {
        v=substr(v,2); end=index(v,q); v=(end ? substr(v,1,end-1) : "")
      } else sub(/[ \t]+#.*/, "", v)
    }
    END {print v}')"
  # Soglie di attenzione in ore (default 4, 8, 24).
  local claimh pubh idleh
  claimh="$(printf '%s\n' "$cfg" | awk -F= '/^ATTN_CLAIM_HOURS=/{v=$2} END{print (v=="" ? 4 : v+0)}')"
  pubh="$(printf '%s\n' "$cfg" | awk -F= '/^ATTN_PUBLISH_HOURS=/{v=$2} END{print (v=="" ? 8 : v+0)}')"
  idleh="$(printf '%s\n' "$cfg" | awk -F= '/^ATTN_IDLE_HOURS=/{v=$2} END{print (v=="" ? 24 : v+0)}')"
  if [ "$kind" = remote ]; then main="refs/remotes/$REMOTE/main"; else main="refs/heads/main"; fi
  if [ "$BASE_BRANCH" != main ] && git rev-parse -q --verify "$main" >/dev/null; then
    ahead="$(git rev-list --count "$main..$ref" 2>/dev/null || echo 0)"
  fi
  { _board_rows "$ref" "$sref" "$ignore_branches"; _board_layers "$offline"; } | awk -v mode="$mode" -v schema="$BOARD_SCHEMA" -v ref="$sref" -v base="$ref" -v kind="$kind" \
    -v commit="$(git rev-parse "$sref")" -v ctime="$(git log -1 --format=%cI "$sref")" \
    -v fetched="$fetched" -v offline="$offline" -v agentic="$agentic" -v maxw="$maxw" \
    -v ahead="$ahead" -v budget=2 -v claimh="$claimh" -v pubh="$pubh" -v idleh="$idleh" \
    -v iprefix="$INTEGRATION_PREFIX" -v retros="$(_board_retro_pending "$sref")" \
    -v nowe="${TASKFLOW_NOW_EPOCH:-$(date +%s)}" "$_BOARD_OUT_AWK"
}

cmd_install_hooks() {
  local force=0 cur a
  for a in "$@"; do case "$a" in --force) force=1 ;; *) die "install-hooks: opzione sconosciuta: $a" ;; esac; done
  cur="$(git config --get core.hooksPath || true)"
  if [ -n "$cur" ] && [ "$cur" != tools/hooks ] && [ "$force" = 0 ]; then
    echo "⚠ core.hooksPath è già \"$cur\": non lo cambio, per non disattivare i hook esistenti." >&2
    echo "  Aggiungi questa riga al pre-commit già in uso in $cur:" >&2
    echo "    bash tools/hooks/pre-commit || exit \$?" >&2
    echo "  Oppure rilancia con: bash tools/task.sh install-hooks --force" >&2
    return 0
  fi
  git config core.hooksPath tools/hooks; chmod +x tools/hooks/* tools/task.sh 2>/dev/null || true; ok "Hook attivi (core.hooksPath=tools/hooks)."
}

# Id del task che registra il ramo $1 nel campo branch: (mai interpretando il nome del ramo).
# Prima la copia nel checkout, poi il ramo base, che è autorevole e può essere più recente del ramo task.
# Se più task hanno lo stesso ramo vince quello in-progress.
_task_id_for_branch() {
  local br="$1" f st found="" fallback="" path ref tmp
  [ -n "$br" ] && [ "$br" != HEAD ] || return 1
  for f in $(all_tasks); do
    [ "$(fm_get "$f" branch)" = "$br" ] || continue
    st="$(fm_get "$f" status)"
    if [ "$st" = in-progress ]; then found="$(fm_get "$f" id)"; break; fi
    [ -n "$fallback" ] || fallback="$(fm_get "$f" id)"
  done
  if [ -z "$found" ]; then
    if [ "$PUSH" = 1 ] && git rev-parse -q --verify "refs/remotes/$REMOTE/$STATE_BRANCH" >/dev/null; then ref="refs/remotes/$REMOTE/$STATE_BRANCH"
    else ref="refs/heads/$STATE_BRANCH"; fi
    if git rev-parse -q --verify "$ref" >/dev/null; then
      tmp="$(mktemp)"
      while IFS= read -r path; do
        case "$path" in "$TASKS_DIR"/SPEC-*/T-*.md) ;; *) continue ;; esac
        git show "$ref:$path" > "$tmp" 2>/dev/null || continue
        [ "$(fm_get "$tmp" branch)" = "$br" ] || continue
        if [ "$(fm_get "$tmp" status)" = in-progress ]; then found="$(fm_get "$tmp" id)"; break; fi
        [ -n "$fallback" ] || fallback="$(fm_get "$tmp" id)"
      done <<LISTA
$(git ls-tree -r --name-only "$ref" -- "$TASKS_DIR" 2>/dev/null)
LISTA
      rm -f "$tmp"
    fi
  fi
  [ -n "$found" ] || found="$fallback"
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}
# Id del task dal primo argomento oppure dal campo branch: del ramo corrente.
_cur_task_id() {
  local id="${1:-}"
  [ -n "$id" ] || id="$(_task_id_for_branch "$(git -C "$WORK_DIR" rev-parse --abbrev-ref HEAD)" || true)"
  if [ -z "$id" ] && [ "$(cmd_mine | wc -l | tr -d ' ')" = 1 ]; then id="$(cmd_mine | cut -d' ' -f1)"; fi
  [ -n "$id" ] || die "Nessun task registra questo ramo e non hai un solo task in corso: indica l'id (es. T-001-03)."
  echo "$id"
}
# Prima di toccare rami e develop: il task dev'essere in-progress e mio (o --force).
# Il ramo di integrazione è autorevole: sul ramo task il file può essere vecchio.
_assert_mine() {
  local tf="$1" id="$2" expected_branch="${3:-}" allow_review="${4:-0}" st owner br tmp rel mode repo
  tmp="$(mktemp)"; rel="$(state_path "$tf")"
  if [ "$PUSH:$AGENTIC" = 0:1 ]; then
    if ! git show "refs/heads/$STATE_BRANCH:$rel" > "$tmp"; then
      rm -f "$tmp"
      die "$id non è registrato su $STATE_BRANCH."
    fi
  elif [ "$PUSH" = 0 ]; then cat "$tf" > "$tmp"; else
    git fetch -q "$REMOTE" "$STATE_BRANCH" 2>/dev/null || true
    git show "$REMOTE/$STATE_BRANCH:$rel" > "$tmp" 2>/dev/null || cat "$tf" > "$tmp"
  fi
  st="$(fm_get "$tmp" status)"; owner="$(fm_get "$tmp" owner)"; br="$(fm_get "$tmp" branch)"
  # FINISH_MODE del codice del task: quello del repo fratello (FINISH_MODE_<nome>) se il task ha repo:.
  mode="$FINISH_MODE"; repo="$(fm_get "$tmp" repo)"; rm -f "$tmp"
  [ -z "$repo" ] || mode="$(repo_finish_mode "$repo")"
  if [ "$st" != in-progress ] && [ "$allow_review:$st" != 1:in-review ] &&
     { [ "$allow_review:$st" != 1:integrating ] || [ "$mode" != pr ]; }; then
    die "$id non è in-progress (stato: $st)."
  fi
  owner_is_me "$owner" || [ "${FORCE:-0}" = 1 ] || die "$id è di $owner, non tuo. Usa --force solo se concordato."
  [ -z "$expected_branch" ] || [ "$expected_branch" = "$br" ] || die "Consegna dalla worktree del ramo $br."
}
# Committa tutto il lavoro in corso sul ramo task e lo pusha.
_save_branch() {
  local br="$1" msg="$2"
  [ "$(git rev-parse --abbrev-ref HEAD)" = "$br" ] || git switch -q "$br"
  git add -A
  git diff --cached --quiet || git commit -q -m "$msg" || die "Commit fallito (controlla l'output sopra)."
  git push -q -u "$REMOTE" "$br" || die "Push del ramo $br fallito."
}
# Senza rami (BRANCHES=0): committa SOLO i file indicati dopo `--` più il file del task se l'hai modificato
# (spunte dei criteri). Mai `git add -A`: la cartella può essere condivisa con altri agenti.
_commit_own() {
  local msg="$1" tf="$2"; shift 2
  local files=("$@")
  git diff --quiet -- "$tf" || files+=("$tf")
  [ ${#files[@]} -gt 0 ] || return 0
  git add -- "${files[@]}"
  git diff --cached --quiet -- "${files[@]}" || git commit -q -m "$msg" -- "${files[@]}" || die "Commit fallito (controlla l'output sopra)."
}
_finish_local() {
  local id="$1" tf title; shift
  tf="$(task_file "$id")"; title="$(fm_get "$tf" title)"
  [ "$(git rev-parse --abbrev-ref HEAD)" = "$BASE_BRANCH" ] || die "Senza rami si lavora su '$BASE_BRANCH'."
  _assert_mine "$tf" "$id"
  _commit_own "$id: $title" "$tf" "$@"
  ID="$id"; MODE=done; REASON=""
  require_base; transact "task($id): done" _release_apply
  ok "$id chiuso${*:+ (committati: $*)}.$([ "$PUSH" = 0 ] && echo ' Pusha quando vuoi.')"
}
_pause_local() {
  local id="$1" reason="$2" tf; shift 2
  tf="$(task_file "$id")"
  [ "$(git rev-parse --abbrev-ref HEAD)" = "$BASE_BRANCH" ] || die "Senza rami si lavora su '$BASE_BRANCH'."
  _assert_mine "$tf" "$id"
  _commit_own "$id: WIP ($reason)" "$tf" "$@"
  ID="$id"; MODE=suspend; REASON="$reason"
  require_base; transact "task($id): suspend" _release_apply
  ok "$id sospeso${*:+ (committati: $*)}."
}

# Modalità agentica: il checkout del ramo base gestisce i metadati.
# Worktree e cloni possono pubblicare e verificare lo stesso commit via Git.
require_agentic() { [ "$AGENTIC" = 1 ] || die "Abilita AGENTIC=1 in .taskflow."; }
require_clean() { [ -z "$(git status --porcelain)" ] || die "Serve un checkout pulito: salva prima le modifiche."; }
# Punta pubblicata del ramo $1 nel checkout del codice del task (code_git: l'hub o il repo fratello).
published_commit() {
  if [ "$PUSH" = 0 ]; then
    code_git rev-parse --verify --quiet "refs/heads/$1^{commit}" || true
  else
    code_git ls-remote --heads "$REMOTE" "refs/heads/$1" | awk 'NR==1 {print $1}'
  fi
}
# ---------- repository fratelli (SPEC-015 RF-3) ----------
# L'hub dichiara in .taskflow REPOS="nome=percorso-o-URL ..."; un task con repo: <nome> lavora su quel repo.
# Spec, task e referti restano nell'hub. Senza REPOS il progetto è mono-repo, come sempre.
# Per repo: BASE_BRANCH_<nome> (default BASE_BRANCH) e FINISH_MODE_<nome> (default FINISH_MODE).
# Una spec con repo: hub dichiara l'hub stesso come destinazione dei suoi task senza repo:.
REPO_HUB=hub
# Coppie nome=valore di REPOS, una per riga, senza espandere glob.
repos_entries() { local w; set -f; for w in $REPOS; do printf '%s\n' "$w"; done; set +f; }
repo_source() { repos_entries | awk -v n="$1" 'index($0, n "=") == 1 { print substr($0, length(n) + 2); exit }'; }
repo_declared() { [ -n "$1" ] && [ -n "$(repo_source "$1")" ]; }
# Valore di <variabile>_<nome>, oppure il default. Il nome è già validato come identificatore shell.
repo_setting() { local v="$1_$2"; printf '%s\n' "${!v:-$3}"; }
repo_base_branch() { repo_setting BASE_BRANCH "$1" "$BASE_BRANCH"; }
repo_finish_mode() { repo_setting FINISH_MODE "$1" "$FINISH_MODE"; }
# URL (schema://… o scp host:percorso) da clonare; altrimenti percorso locale (C:/… è un percorso).
repo_is_url() {
  case "$1" in *://*) return 0 ;; [A-Za-z]:[\\/]*) return 1 ;; *:*) case "${1%%:*}" in ""|*/*) return 1 ;; esac; return 0 ;; esac
  return 1
}
# Checkout principale dell'hub: ancora dei percorsi relativi di REPOS e della cartella delle worktree.
main_checkout() {
  local project; project="$(git worktree list --porcelain | sed -n '1s/^worktree //p')"
  [ -n "$project" ] || die "Impossibile individuare il checkout principale."
  printf '%s\n' "$project"
}
# Errori di configurazione di REPOS, uno per riga; nessuna riga se la configurazione è valida.
repos_errors() {
  local w name src seen=" " v mode br
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    name="${w%%=*}"; src="${w#*=}"
    if [ "$w" = "$name" ] || [ -z "$src" ]; then echo "REPOS: '$w' deve essere nome=percorso oppure nome=URL"; continue; fi
    if ! [[ "$name" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; then
      echo "REPOS: nome '$name' non valido (lettere, cifre e _, iniziale una lettera: serve per BASE_BRANCH_<nome>)"; continue
    fi
    [ "$name" != "$REPO_HUB" ] || { echo "REPOS: '$REPO_HUB' è riservato all'hub stesso (repo: $REPO_HUB nella spec)"; continue; }
    case "$seen" in *" $name "*) echo "REPOS: repo '$name' dichiarato due volte"; continue ;; esac
    seen="$seen$name "
    br="$(repo_base_branch "$name")"
    git check-ref-format --branch "$br" >/dev/null 2>&1 || echo "BASE_BRANCH_$name '$br' non è un nome di ramo valido"
    mode="$(repo_finish_mode "$name")"
    case "$mode" in
      merge) ;;
      pr) [ "$PUSH" = 1 ] || echo "FINISH_MODE_$name=pr richiede PUSH=1: la PR vive sul remoto del repo $name." ;;
      *) echo "FINISH_MODE_$name deve essere merge o pr (valore: '$mode')" ;;
    esac
  done <<EOF
$(repos_entries)
EOF
  if [ -n "$REPOS" ] && [ "$AGENTIC" != 1 ]; then echo "REPOS richiede AGENTIC=1: i task dei repo fratelli si aprono con task.sh worktree."; fi
  # Impostazioni per un repo non dichiarato: quasi sempre un refuso nel nome.
  for v in $(compgen -v BASE_BRANCH_; compgen -v FINISH_MODE_); do
    name="${v#BASE_BRANCH_}"; name="${name#FINISH_MODE_}"
    case "$seen" in *" $name "*) ;; *) echo "$v: repo '$name' non dichiarato in REPOS" ;; esac
  done
  return 0
}
# Cartella del checkout del repo fratello $1, senza crearla né verificarla.
repo_dir_path() {
  local src; src="$(repo_source "$1")"; [ -n "$src" ] || return 1
  if repo_is_url "$src"; then printf '%s\n' "$(main_checkout).worktrees/.repos/$1"; return; fi
  case "$src" in /*|[A-Za-z]:[\\/]*) printf '%s\n' "$src" ;; *) printf '%s\n' "$(main_checkout)/$src" ;; esac
}
# Checkout locale del repo fratello $1. Un percorso (relativo al checkout principale dell'hub, o assoluto)
# si usa così com'è; un URL si clona, se manca, in <progetto>.worktrees/.repos/<nome> sul suo ramo base.
repo_checkout() {
  local name="$1" src dir
  src="$(repo_source "$name")"; [ -n "$src" ] || die "Repo '$name' non dichiarato in REPOS."
  dir="$(repo_dir_path "$name")" || exit 1
  if repo_is_url "$src"; then
    if [ ! -e "$dir" ]; then
      mkdir -p -- "$(dirname "$dir")"
      info "Clono il repo $name da $src in $dir." >&2
      git clone -q -o "$REMOTE" -b "$(repo_base_branch "$name")" "$src" "$dir" >&2 ||
        die "Clone del repo $name da $src non riuscito."
    fi
  else
    [ -d "$dir" ] || die "Repo $name: la cartella $dir non esiste (REPOS: $name=$src)."
  fi
  dir="$(cd "$dir" && pwd -P)" || die "Repo $name: cartella $dir non accessibile."
  git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || die "Repo $name: $dir non è un repository git."
  printf '%s\n' "$dir"
}
# Punta del ramo base del repo fratello in $1 (remota se PUSH=1).
repo_base_tip() {
  local dir="$1" name="$2" br; br="$(repo_base_branch "$name")"
  if [ "$PUSH" = 1 ]; then
    git -C "$dir" fetch -q "$REMOTE" "refs/heads/$br:refs/remotes/$REMOTE/$br" ||
      die "Il ramo $br del repo $name non è disponibile sul remoto."
    git -C "$dir" rev-parse --verify "refs/remotes/$REMOTE/$br^{commit}"
  else
    git -C "$dir" rev-parse --verify "refs/heads/$br^{commit}" || die "Il ramo $br del repo $name non esiste."
  fi
}
# Cartella in cui girano le sonde del task $1: il checkout del suo repo fratello, o l'hub.
task_probe_dir() {
  local repo; repo="$(fm_get "$1" repo)"
  if [ -n "$repo" ]; then repo_checkout "$repo"; else printf '%s\n' "$ROOT"; fi
}
# Codice del task $1 (SPEC-015 RF-3): con repo: <nome> rami, SHA, integrazione e PR stanno nel repo fratello.
# Imposta CODE_REPO, CODE_DIR (il suo checkout) e CODE_BASE (BASE_BRANCH_<nome>); per un task dell'hub restano
# vuoti e valgono il checkout corrente e BASE_BRANCH. Il chiamante le dichiara local. Lo stato resta nell'hub.
CODE_REPO=""; CODE_DIR=""; CODE_BASE=""
task_code_context() {
  CODE_REPO="$(fm_get "$1" repo)"; CODE_DIR=""; CODE_BASE=""
  [ -n "$CODE_REPO" ] || return 0
  repo_declared "$CODE_REPO" ||
    { echo "✗ $(fm_get "$1" id): repo '$CODE_REPO' non dichiarato in REPOS." >&2; return 1; }
  CODE_DIR="$(repo_checkout "$CODE_REPO")" || return 1
  CODE_BASE="$(repo_base_branch "$CODE_REPO")"
}
# git nel checkout del codice del task; ramo base e modalità di finish del codice del task.
code_git() { git -C "${CODE_DIR:-.}" "$@"; }
code_base() { printf '%s\n' "${CODE_BASE:-$BASE_BRANCH}"; }
code_finish_mode() { if [ -n "$CODE_REPO" ]; then repo_finish_mode "$CODE_REPO"; else printf '%s\n' "$FINISH_MODE"; fi; }
# Cartella Git comune (assoluta) del checkout $1: worktree dello stesso repository hanno la stessa.
git_common_dir() { (cd "$1" && cd "$(git rev-parse --git-common-dir)" && pwd -P); }
# ---------- preflight (SPEC-003 RF-3): l'ambiente offre ciò che il task richiede? ----------
# Esegue le sonde di requires: con tools/probes/run.sh dell'hub, nella cartella $2 (default: l'hub).
# PF_OK e PF_MISSING raccolgono l'esito.
_preflight_run() {
  local tf="$1" dir="${2:-$ROOT}" runner="tools/probes/run.sh" reqs cap out rc
  PF_OK=""; PF_MISSING=""
  reqs="$(fm_get "$tf" requires | tr ',' ' ')"
  set -f
  # shellcheck disable=SC2086
  set -- $reqs
  set +f
  if [ "$#" = 0 ]; then echo "  ok     nessun requires: bastano git e shell"; return 0; fi
  [ -f "$runner" ] || die "Manca $runner: aggiorna gli strumenti con install.sh --update."
  for cap in "$@"; do
    rc=0; out="$(cd "$dir" && bash "$ROOT/$runner" "$cap" 2>/dev/null)" || rc=$?
    if [ "$rc" = 0 ]; then PF_OK="$PF_OK $cap"; printf '  ok     %-18s %s\n' "$cap" "${out#ok: }"
    else PF_MISSING="$PF_MISSING $cap"; printf '  manca  %-18s %s\n' "$cap" "${out#manca: }"; fi
  done
  PF_OK="${PF_OK# }"; PF_MISSING="${PF_MISSING# }"
  [ -z "$PF_MISSING" ]
}
# ---------- squadra (SPEC-003 RF-4): team.tsv ----------
# Mappa dei client (SPEC-014 RF-3): tools/clients.sh e, se presente, tools/clients.local.sh del progetto.
load_clients() {
  [ -n "${CLIENTS_LOADED:-}" ] && return 0
  [ -r "$SELF_DIR/clients.sh" ] || die "Manca clients.sh accanto a task.sh: aggiorna con install.sh --update."
  . "$SELF_DIR/clients.sh"; CLIENTS_LOADED=1
}
# Colonne lette per intestazione (TAB): membro, ruolo, profilo, client, modello, effort, skill, capacità.
TEAM_COLUMNS="membro persona@macchina ruolo profilo client modello effort skill capacità livelli"
team_confirmed() { [ -f team.tsv ] && grep -Eq '^#[[:space:]]*confermato:[[:space:]]*[^[:space:]]' team.tsv; }
# Una riga per membro: membro, ruolo, profilo, client, modello, capacità, persona@macchina, livelli
# (capacità e livelli separati da spazi).
# Righe "ERR\t<messaggio>" per intestazione o righe malformate.
team_rows() {
  [ -f team.tsv ] || return 0
  awk -F'\t' -v want="$TEAM_COLUMNS" '
    { sub(/\r$/, "") }
    /^#/ || /^[[:space:]]*$/ { next }
    !h { h = 1; nh = NF
      for (i = 1; i <= NF; i++) { c = tolower($i); gsub(/^[[:space:]]+|[[:space:]]+$/, "", c); if (c == "capacita") c = "capacità"; col[c] = i }
      nw = split(want, w, " ")
      for (i = 1; i <= nw; i++) if (!(w[i] in col)) printf "ERR\tmanca la colonna %s nell'"'"'intestazione\n", w[i]
      next }
    { if (NF != nh) { printf "ERR\triga %d: %d campi invece di %d (separatore TAB)\n", NR, NF, nh; next }
      m = $(col["membro"]); if (m == "") { printf "ERR\triga %d: membro vuoto\n", NR; next }
      if (m in seen) printf "ERR\tmembro ripetuto: %s\n", m; seen[m] = 1
      caps = $(col["capacità"]); gsub(/[ ,]+/, " ", caps); gsub(/^ | $/, "", caps)
      lv = $(col["livelli"]); gsub(/[ ,]+/, " ", lv); gsub(/^ | $/, "", lv)
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", m, $(col["ruolo"]), $(col["profilo"]), $(col["client"]), $(col["modello"]), caps, $(col["persona@macchina"]), lv }
  ' team.tsv
}
# Membri le cui capacità coprono tutte quelle indicate (argomenti).
# TEAM_LEVEL=forte esclude i membri senza il livello forte; TEAM_PERSON=<persona> tiene solo la sua squadra.
team_cover() {
  team_rows | awk -F'\t' -v need="$*" -v level="${TEAM_LEVEL:-}" -v person="${TEAM_PERSON:-}" '
    $1 == "ERR" { next }
    { n = split($6, have, " "); delete got; for (i = 1; i <= n; i++) got[have[i]] = 1
      k = split(need, nd, " "); ok = 1; for (i = 1; i <= k; i++) if (!(nd[i] in got)) ok = 0
      if (level == "forte" && (" " $8 " ") !~ / forte /) ok = 0
      p = $7; sub(/@.*/, "", p); if (person != "" && tolower(p) != tolower(person)) ok = 0
      if (ok) print }'
}
# Membri di team.tsv che dichiarano le capacità mancanti.
_preflight_who() {
  local cap who
  [ -f team.tsv ] || { echo "  Nessun team.tsv: nessun membro dichiara capacità."; return 0; }
  for cap in $PF_MISSING; do
    who="$(team_cover "$cap" | cut -f1 | paste -sd, - | sed 's/,/, /g')"
    if [ -n "$who" ]; then echo "  $cap: $who"; else echo "  $cap: nessun membro di team.tsv la dichiara"; fi
  done
}
# Capacità richieste dal task (requires:), senza espandere glob, separate da spazi.
task_requires() {
  local r; set -f; r="$(fm_get "$1" requires | tr ',' ' ')"; set +f
  # shellcheck disable=SC2086
  echo $r
}
# Claim di un task forte (SPEC-010 RF-3): serve un membro forte della persona corrente con le capacità richieste.
# Senza team.tsv, senza modalità agentica o con task base non cambia nulla (team_confirmed è già garantito dal chiamante).
_claim_level_check() {
  local tf lvl reqs person
  [ "$AGENTIC" = 1 ] && [ -f team.tsv ] || return 0
  tf="$(task_file "$ID")" || return 0
  lvl="$(fm_get "$tf" level)"; [ "${lvl:-forte}" = forte ] || return 0
  reqs="$(task_requires "$tf")"; person="$(me_person)"
  # shellcheck disable=SC2086
  [ -n "$(TEAM_LEVEL=forte TEAM_PERSON="$person" team_cover $reqs)" ] && return 0
  die "$ID è un task forte${reqs:+ (requires: $reqs)} e la squadra di $person non ha un membro forte con queste capacità. Chi può farlo: task.sh who-can $ID"
}
cmd_who_can() {
  local id="${1:-}" tf reqs lvl mine=""
  [ -n "$id" ] || die "Uso: task.sh who-can T-NNN-NN [--mine]"
  case "${2:-}" in "") ;; --mine) mine="$(me_person)"; mine="${mine%%[/@]*}" ;; *) die "Uso: task.sh who-can T-NNN-NN [--mine]" ;; esac
  tf="$(task_file "$id")"; lvl="$(fm_get "$tf" level)"; lvl="${lvl:-forte}"
  [ -f team.tsv ] || die "Nessun team.tsv: la squadra si sceglie con install.sh --team kmp|godot|web|generic."
  team_confirmed || info "team.tsv non è ancora confermato: è una proposta."
  reqs="$(task_requires "$tf")"
  echo "Chi può fare $id (level: $lvl; requires: ${reqs:-nessuno, bastano git e shell}${mine:+; squadra di $mine}):"
  # Un task forte non va a un membro solo base (SPEC-006 RF-2).
  # shellcheck disable=SC2086
  TEAM_LEVEL="$lvl" TEAM_PERSON="$mine" team_cover $reqs | awk -F'\t' '{ printf "  %-18s %-16s %-12s %-12s %s/%s  [%s]\n", $1, $7, $2, ($3 == "" ? "-" : $3), $4, $5, $8; n++ }
    END { if (!n) print "  nessun membro dichiara tutte le capacità richieste" }'
  echo "La dichiarazione è un'indicazione: la prova è task.sh preflight $id sulla macchina di chi lavora."
}

_preflight_log_apply() { local tf; tf="$(task_file "$ID")" || return 1; log_line "$tf" "$PF_LOG"; echo "$tf"; }
# Registra l'esito nel log del task (con chi e dove: me() è persona/agente@macchina).
_preflight_record() { ID="$1"; PF_LOG="$2"; transact "task($1): $3" _preflight_log_apply; }

cmd_preflight() {
  local id="${1:-}" tf started dir
  [ -n "$id" ] || die "Uso: task.sh preflight T-NNN-NN"
  lock; require_base; require_clean; sync_base
  tf="$(task_file "$id")"
  dir="$(task_probe_dir "$tf")" || exit 1
  echo "Preflight $id su $(me)$([ "$dir" = "$ROOT" ] || echo " nel repo $(fm_get "$tf" repo) ($dir)"):"
  started="$SECONDS"
  if _preflight_run "$tf" "$dir"; then
    _preflight_record "$id" "preflight ok${PF_OK:+: $PF_OK}" "preflight ok"
    ok "Ambiente pronto per $id."
  else
    _preflight_record "$id" "preflight ko: manca $PF_MISSING — durata_s=$((SECONDS - started))" "preflight ko"
    echo "Chi dichiara le capacità mancanti:"; _preflight_who
    die "Ambiente incompleto per $id: manca $PF_MISSING."
  fi
}

cmd_worktree() {
  require_agentic
  local id="${1:-}" path="" tf br published="" skip="" lane base started default_path=0 repo dir
  local usage='Uso: task.sh worktree T-NNN-NN [percorso] [--skip-preflight "motivo"]'
  [[ "$id" =~ ^T-[0-9]+-[0-9]+$ ]] || die "$usage"
  shift
  if [ "$#" -gt 0 ] && [ "$1" != --skip-preflight ]; then path="$1"; shift; fi
  if [ "$#" -gt 0 ]; then
    [ "$#" = 2 ] && [ "$1" = --skip-preflight ] || die "$usage"
    skip="$2"
    [ -n "$(printf '%s' "$skip" | tr -d '[:space:]')" ] || die "--skip-preflight richiede il motivo, che va nel log del task."
  fi
  if [ -z "$path" ]; then
    path="$(main_checkout).worktrees/$id" || exit 1
    default_path=1
  fi
  # Un percorso relativo vale rispetto all'hub anche quando la worktree è di un repo fratello.
  case "$path" in /*|[A-Za-z]:[\\/]*) ;; *) path="$ROOT/$path" ;; esac
  lock; require_base; require_clean; sync_base
  tf="$(task_file "$id")"; _assert_mine "$tf" "$id"
  lane="$(task_lane "$tf")" || return 1
  # Repo fratello (SPEC-015 RF-3): checkout, sonde e ramo del task stanno nel repo dichiarato da repo:.
  repo="$(fm_get "$tf" repo)"
  if [ -n "$repo" ]; then
    repo_declared "$repo" || die "$id: repo '$repo' non dichiarato in REPOS."
    [ -z "$lane" ] || die "$id: le corsie non sono disponibili per i task di un repo fratello (repo: $repo): usa la corsia corrente."
    dir="$(repo_checkout "$repo")" || exit 1
  else
    dir="$ROOT"
  fi
  # Prima di aprire il checkout: l'ambiente deve offrire ciò che il task richiede.
  if [ -n "$skip" ]; then
    _preflight_record "$id" "preflight saltato: $skip" "preflight saltato"
    info "Preflight saltato per $id: $skip"
  else
    echo "Preflight $id su $(me)${repo:+ nel repo $repo ($dir)}:"
    started="$SECONDS"
    if _preflight_run "$tf" "$dir"; then
      _preflight_record "$id" "preflight ok${PF_OK:+: $PF_OK}" "preflight ok"
    else
      _preflight_record "$id" "preflight ko: manca $PF_MISSING — durata_s=$((SECONDS - started))" "preflight ko"
      echo "Chi dichiara le capacità mancanti:"; _preflight_who
      die "Checkout non aperto: manca $PF_MISSING. Procurati le capacità, passa il task (pause) o usa --skip-preflight \"motivo\"."
    fi
  fi
  br="$(fm_get "$tf" branch)"
  if [ "$PUSH" = 1 ]; then
    published="$(cd "$dir" && published_commit "$br")" || die "Non riesco a leggere il ramo remoto $br."
  fi
  if [ -n "$published" ]; then
    git -C "$dir" fetch -q "$REMOTE" "refs/heads/$br:refs/remotes/$REMOTE/$br"
    if git -C "$dir" show-ref --verify --quiet "refs/heads/$br"; then
      git -C "$dir" merge-base --is-ancestor "$br" "$REMOTE/$br" || die "Il ramo locale diverge o ha commit non pubblicati: controlla $br."
      git -C "$dir" branch -f "$br" "$REMOTE/$br" >/dev/null
    fi
  fi
  if [ "$default_path" = 1 ]; then mkdir -p -- "$(dirname "$path")"; fi
  if git -C "$dir" show-ref --verify --quiet "refs/heads/$br"; then
    git -C "$dir" worktree add "$path" "$br"
  elif [ -n "$published" ]; then
    git -C "$dir" worktree add --track -b "$br" "$path" "$REMOTE/$br"
  else
    if [ -n "$repo" ]; then base="$(repo_base_tip "$dir" "$repo")" || return 1
    else base="$(integration_tip "$lane")" || return 1; fi
    git -C "$dir" worktree add -b "$br" "$path" "$base"
  fi
}
cmd_submit() {
  require_agentic
  local id tf br CODE_REPO="" CODE_DIR="" CODE_BASE=""
  lock
  id="$(_cur_task_id "${1:-}")"; tf="$(task_file "$id")"
  br="$(git -C "$WORK_DIR" symbolic-ref --short HEAD)" || die "Consegna dal ramo del task."
  _assert_mine "$tf" "$id" "$br"
  [ -z "$(git -C "$WORK_DIR" status --porcelain)" ] || die "Serve un checkout pulito: salva prima le modifiche."
  # Il ramo si consegna dal repo del task: il fratello di repo: (con tools/task.sh dell'hub), altrimenti l'hub.
  task_code_context "$tf" || exit 1
  [ "$(git_common_dir "$WORK_DIR")" = "$(git_common_dir "${CODE_DIR:-$ROOT}")" ] ||
    die "$id: consegna dalla worktree del task nel repo ${CODE_REPO:-$REPO_HUB} (${CODE_DIR:-$ROOT}), non da $WORK_DIR."
  if [ "$PUSH" = 1 ]; then
    git -C "$WORK_DIR" push -q -u "$REMOTE" "$br"
    ok "$id pubblicato${CODE_REPO:+ nel repo $CODE_REPO}: $(git -C "$WORK_DIR" rev-parse HEAD)"
  else
    ok "$id disponibile nel Git locale${CODE_REPO:+ del repo $CODE_REPO}: $(git -C "$WORK_DIR" rev-parse HEAD)"
  fi
}
# Il modello registrato è quello comunicato dal client.
parse_actor_metadata() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --member|--model)
        [ -n "${2:-}" ] && [[ "$2" != --* ]] || die "Manca il valore per $1."
        case "$2" in *$'\r'*|*$'\n'*|*$'\t'*) die "Il valore di $1 deve stare su una riga." ;; esac
        if [ "$1" = --member ]; then
          [ -z "$ACTOR_MEMBER" ] || die "Specifica un solo membro."
          ACTOR_MEMBER="$2"
        else
          [ -z "$ACTOR_MODEL" ] || die "Specifica un solo modello."
          ACTOR_MODEL="$2"
        fi
        shift 2 ;;
      *) die "Opzione sconosciuta: $1." ;;
    esac
  done
}
actor_log_context() {
  local identity="$1" person="$1" member="$ACTOR_MEMBER" suffix machine
  case "$identity" in
    */*@*)
      person="${identity%%/*}"
      if [ -z "$member" ] && team_confirmed; then
        suffix="${identity#*/}"; machine="${suffix##*@}"
        member="$(team_rows | TASKFLOW_ACTOR="$person@$machine" TASKFLOW_MEMBER="${suffix%@*}" awk -F '\t' '
          $1 != "ERR" && $7 == ENVIRON["TASKFLOW_ACTOR"] && $1 == ENVIRON["TASKFLOW_MEMBER"] { print $1 }
        ')"
      fi
      ;;
    *@*) person="${identity%@*}" ;;
  esac
  printf 'persona=%s — membro=%s — modello=%s' "${person:-n/d}" "${member:-n/d}" "${ACTOR_MODEL:-n/d}"
}
# L'orchestratore registra lo SHA già pubblicato da submit. Nessun aggiornamento
# ai metadati avviene prima della convalida sullo stato corrente.
_deliver_apply() {
  require_operator orchestratore || return 1
  local tf owner state branch published base lane tip CODE_REPO="" CODE_DIR="" CODE_BASE=""
  tf="$(task_file "$ID")" || return 1
  owner="$(fm_get "$tf" owner)"
  [ -n "$owner" ] && [ "$owner" = "$DELIVER_OWNER" ] ||
    { echo "✗ $ID: l'owner della consegna non coincide con quello della prenotazione." >&2; return 1; }
  state="$(fm_get "$tf" status)"
  case "$state" in
    in-progress) ;;
    in-review)
      [ "$(fm_get "$tf" delivered_commit)" = "$DELIVER_SHA" ] ||
        { echo "✗ $ID è già in-review per un altro SHA." >&2; return 1; }
      ;;
    *) echo "✗ $ID non è in-progress (stato: $state)." >&2; return 1 ;;
  esac
  branch="$(fm_get "$tf" branch)"
  [ -n "$branch" ] || { echo "✗ $ID non ha un ramo registrato." >&2; return 1; }
  # Repo fratello (SPEC-015 RF-3): ramo, SHA e base della consegna stanno nel repo di repo:.
  task_code_context "$tf" || return 1
  published="$(published_commit "$branch")" || return 1
  [ "$published" = "$DELIVER_SHA" ] ||
    { echo "✗ Lo SHA della consegna non coincide con la punta disponibile di $branch." >&2; return 1; }
  # Un retry non modifica nota, approvazione o contatore del giro.
  [ "$state" != in-review ] || return 0
  review_budget_allows "$tf" || { echo "✗ $ID: budget esaurito, serve authorize-review." >&2; return 1; }
  # Il checkout di controllo può avere soltanto il ramo base e una base più recente.
  if [ "$PUSH" = 1 ] && ! code_git cat-file -e "$DELIVER_SHA^{commit}" 2>/dev/null; then
    code_git fetch -q "$REMOTE" "refs/heads/$branch" || return 1
  fi
  lane="$(task_lane "$tf")" || return 1
  tip="$(integration_tip "$lane")" || return 1
  base="$(code_git merge-base "$DELIVER_SHA" "$tip")" ||
    { echo "✗ $ID: nessuna base comune tra la consegna e il ramo di integrazione." >&2; return 1; }
  fm_set "$tf" review_mode report
  fm_set "$tf" status in-review
  fm_set "$tf" delivered_commit "$DELIVER_SHA"
  fm_set "$tf" delivery_base "$base"
  fm_set "$tf" approved_commit ""
  log_line "$tf" "deliver $DELIVER_SHA — owner $DELIVER_OWNER — $DELIVER_NOTE — $(actor_log_context "$DELIVER_OWNER")"
  echo "$tf"
}
cmd_deliver() {
  require_agentic
  local ID="${1:-}" DELIVER_SHA="${2:-}" DELIVER_OWNER="${3:-}" DELIVER_NOTE="${4:-}"
  local ACTOR_MEMBER="" ACTOR_MODEL=""
  [ "$#" -ge 4 ] && [ -n "$ID" ] && is_commit_id "$DELIVER_SHA" &&
    [ -n "$DELIVER_OWNER" ] && [ -n "$DELIVER_NOTE" ] ||
    die 'Uso: task.sh deliver T-NNN-NN <SHA completo> <owner> "nota" [--member <membro>] [--model <modello>]'
  shift 4
  parse_actor_metadata "$@"
  case "$DELIVER_OWNER$DELIVER_NOTE" in *$'\n'*|*$'\r'*) die "Owner e nota devono stare su una riga." ;; esac
  lock; require_base; require_clean
  transact "task($ID): deliver $DELIVER_SHA" _deliver_apply
  if [ "$TRANSACTION_CHANGED" = 1 ]; then
    ok "$ID: consegna registrata in-review per $DELIVER_SHA."
  else
    ok "$ID: nessuna modifica, consegna $DELIVER_SHA già registrata."
  fi
}
# Il referto viene letto una volta. Si rivalidano contenuto, giro e punta a ogni retry.
validate_review_report() {
  python3 -c '
import json
import re
import sys
from pathlib import Path

task_path, task_id, expected_round, owner, criteria_format = sys.argv[1:]

def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"chiave duplicata: {key}")
        result[key] = value
    return result

def require(condition, message):
    if not condition:
        raise ValueError(message)

try:
    report = json.load(sys.stdin, object_pairs_hook=unique_object)
    require(isinstance(report, dict) and set(report) == {
        "task", "round", "sha", "reviewer", "criteria", "verdict"
    }, "campi del referto non validi")
    require(report["task"] == task_id, "referto di un altro task")
    require(type(report["round"]) is int and report["round"] == int(expected_round),
            f"giro non valido: atteso {expected_round}")
    sha, reviewer = report["sha"], report["reviewer"]
    require(isinstance(sha, str) and re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", sha),
            "serve uno SHA completo")
    require(isinstance(reviewer, str) and reviewer.strip() == reviewer and reviewer and
            not any(ord(ch) < 32 or ord(ch) == 127 for ch in reviewer), "revisore non valido")
    require(reviewer != owner and ("/" in owner or "@" in owner or
            re.split(r"[/@]", reviewer, maxsplit=1)[0] != owner),
            "serve un revisore con identità diversa dall\x27owner")

    expected = []
    in_criteria = False
    for line in Path(task_path).read_text(encoding="utf-8").splitlines():
        if re.match(r"^##\s", line):
            in_criteria = line.strip() == "## Criteri di accettazione"
        match = re.match(r"^\s*[-*+]\s+\[[ xX]\]\s*(.*)", line) if in_criteria else None
        if match:
            criterion_id = re.match(r"^(AC-[0-9]+)(?=[:\s]|$)", match[1])
            require(criterion_id or criteria_format != "ids", "criterio senza ID")
            # Per task storici congelati senza ID si usa l\x27ordine delle spunte.
            expected.append(criterion_id[1] if criterion_id else f"AC-{len(expected) + 1}")
    require(expected and len(set(expected)) == len(expected), "criteri assenti o ambigui")

    criteria = report["criteria"]
    require(isinstance(criteria, list), "criteri del referto non validi")
    seen, passed = set(), True
    for item in criteria:
        require(isinstance(item, dict) and set(item) == {"id", "outcome", "evidence"},
                "un criterio richiede ID, esito ed evidenza")
        criterion_id = item["id"]
        require(isinstance(criterion_id, str) and criterion_id in expected and criterion_id not in seen,
                "criterio estraneo o duplicato")
        require(item["outcome"] in ("passato", "fallito", "non verificabile"), "esito non valido")
        require(isinstance(item["evidence"], str) and item["evidence"].strip(), "evidenza mancante")
        seen.add(criterion_id)
        passed = passed and item["outcome"] == "passato"
    require(seen == set(expected), "referto incompleto")
    verdict = "approve" if passed else "changes"
    require(report["verdict"] == verdict, "verdetto incoerente con gli esiti")
    print(f"{sha}\t{verdict}\t{reviewer}")
except (ValueError, OSError) as exc:
    sys.exit(f"✗ Referto: {exc}")
' "$@" <<< "$REPORT_JSON"
}

_review_apply() {
  require_operator orchestratore || return 1
  local tf br published state owner round sha verdict reviewer details directory report CODE_REPO="" CODE_DIR="" CODE_BASE=""
  tf="$(task_file "$ID")" || return 1
  state="$(fm_get "$tf" status)"
  owner="$(fm_get "$tf" owner)"

  if [ -z "$REPORT_JSON" ]; then
    [ -z "$(operator_identity orchestratore)" ] || { echo "✗ Serve un referto registrato dopo deliver." >&2; return 1; }
    # Compatibilità per task mai consegnati con deliver.
    [ "$state" = in-progress ] && [ -z "$(fm_get "$tf" review_mode)" ] &&
      [ -z "$(fm_get "$tf" delivered_commit)" ] && [ "$(review_round_count "$tf")" = 0 ] ||
      { echo "✗ Per questo task usa review T-NNN-NN --report <file JSON> dopo deliver." >&2; return 1; }
    owner_is_me "$owner" &&
      { echo "✗ Serve un revisore con identità diversa dal responsabile del task." >&2; return 1; }
    sha="$CANDIDATE"; verdict="$VERDICT"; reviewer="$(me)"
  else
    [ "$state" = in-review ] || { echo "✗ $ID non è in-review." >&2; return 1; }
    review_budget_allows "$tf" || { echo "✗ $ID: budget esaurito, serve authorize-review." >&2; return 1; }
    round="$(review_round_count "$tf")" || return 1
    round=$((round + 1))
    details="$(validate_review_report "$tf" "$ID" "$round" "$owner" "$(fm_get "$tf" criteria_format)")" || return 1
    IFS=$'\t' read -r sha verdict reviewer <<< "$details"
    [ "$(fm_get "$tf" delivered_commit)" = "$sha" ] ||
      { echo "✗ Lo SHA della revisione non coincide con la consegna registrata." >&2; return 1; }
    [ -z "$(fm_get "$tf" approved_commit)" ] ||
      { echo "✗ La consegna ha già un referto favorevole." >&2; return 1; }
  fi

  br="$(fm_get "$tf" branch)"
  # Repo fratello (SPEC-015 RF-3): lo SHA rivisto è quello pubblicato nel repo di repo:; il referto resta nell'hub.
  task_code_context "$tf" || return 1
  published="$(published_commit "$br")" || return 1
  [ -n "$published" ] && [ "$published" = "$sha" ] ||
    { echo "✗ Lo SHA non corrisponde al ramo pubblicato." >&2; return 1; }
  if [ -n "$REPORT_JSON" ]; then
    directory="reviews/$ID"
    report="$directory/round-$round.json"
    if [ -L reviews ] || [ -L "$directory" ] || [ -e "$report" ] || [ -L "$report" ]; then
      echo "✗ Percorso del referto non disponibile: $report." >&2; return 1
    fi
    mkdir -p -- "$directory" && printf '%s\n' "$REPORT_JSON" > "$report" || return 1
    fm_set "$tf" review_mode report
    fm_set "$tf" review_round "$round"
    fm_set "$tf" review_report "$report"
    if [ -n "$(fm_get "$tf" authorized_review_round)" ]; then fm_set "$tf" authorized_review_round ""; fi
    if [ "$verdict" = changes ]; then fm_set "$tf" status changes-requested; fi
    log_line "$tf" "review $verdict $sha — giro $round — revisore $reviewer — $report — $(actor_log_context "$reviewer")"
    if [ "$verdict" = changes ] && [ "$round" -ge 2 ]; then
      log_line "$tf" "escalation: serve una decisione umana per un nuovo giro"
    fi
    echo "$report"
  else
    log_line "$tf" "review $verdict $sha — $REASON — $(actor_log_context "$reviewer")"
  fi
  fm_set "$tf" approved_commit ""
  if [ "$verdict" = approve ]; then
    fm_set "$tf" approved_commit "$sha"
  elif [ "$(fm_get "$tf" level)" = base ]; then
    fm_set "$tf" level forte
    log_line "$tf" "risalita livello: base → forte dopo review changes dello SHA $sha"
  fi
  echo "$tf"
}
cmd_review() {
  require_agentic
  local ID="${1:-}" CANDIDATE="" VERDICT="" REASON="" REPORT_JSON="" ACTOR_MEMBER="" ACTOR_MODEL=""
  [[ "$ID" =~ ^T-[0-9]+-[0-9]+$ ]] || die "Indica un task valido."
  if [ "${2:-}" = --report ]; then
    [ "$#" -ge 3 ] && [ -f "$3" ] || die "Uso: task.sh review T-NNN-NN --report <file JSON> [--member <membro>] [--model <modello>]"
    REPORT_JSON="$(cat -- "$3")" && [ -n "$REPORT_JSON" ] || die "Referto mancante o vuoto."
    shift 3
  else
    [ "$#" -ge 4 ] && is_commit_id "$2" && [ -n "$4" ] ||
      die 'Uso: task.sh review T-NNN-NN <SHA completo> approve|changes "prove"'
    CANDIDATE="$2"; VERDICT="$3"; REASON="$4"; shift 4
    case "$VERDICT" in approve|changes) ;; *) die "Verdetto: approve oppure changes." ;; esac
    case "$REASON" in *$'\n'*|*$'\r'*) die "Riassumi le verifiche o i rilievi su una riga." ;; esac
  fi
  parse_actor_metadata "$@"
  lock; require_base; require_clean
  transact "task($ID): review ${VERDICT:-report}" _review_apply
  ok "$ID: revisione ${VERDICT:+$VERDICT }registrata."
}

_authorize_review_apply() {
  require_operator persona || return 1
  local tf state round
  tf="$(task_file "$ID")" || return 1
  round="$(review_round_count "$tf")" || return 1
  [ "$round" -ge 2 ] || { echo "✗ Il budget automatico non è esaurito." >&2; return 1; }
  [ "$(fm_get "$tf" authorized_review_round)" != "$((round + 1))" ] || return 0
  state="$(fm_get "$tf" status)"
  case "$state" in
    changes-requested|suspended) ;;
    in-review)
      review_delivery_is_stale "$tf" || { echo "✗ La consegna in-review è ancora corrente." >&2; return 1; }
      fm_set "$tf" status changes-requested
      fm_set "$tf" approved_commit ""
      ;;
    *) echo "✗ Impossibile autorizzare un nuovo giro dallo stato $state." >&2; return 1 ;;
  esac
  fm_set "$tf" authorized_review_round "$((round + 1))"
  log_line "$tf" "decisione umana: autorizzato giro $((round + 1)) — $REASON"
  echo "$tf"
}
cmd_authorize_review() {
  require_agentic
  local ID="${1:-}" REASON="${2:-}"
  [ "$#" = 2 ] && [[ "$ID" =~ ^T-[0-9]+-[0-9]+$ ]] && [ -n "$REASON" ] ||
    die 'Uso: task.sh authorize-review T-NNN-NN "decisione umana"'
  case "$REASON" in *$'\n'*|*$'\r'*) die "La decisione deve stare su una riga." ;; esac
  lock; require_base; require_clean
  transact "task($ID): authorize-review" _authorize_review_apply
  ok "$ID: autorizzazione al prossimo giro registrata."
}
verify_approved_report() {
  local tf="$1" id="$2" approved="$3" round report details sha verdict REPORT_JSON
  round="$(review_round_count "$tf")" || return 1
  report="$(fm_get "$tf" review_report)"
  [ "$round" -gt 0 ] && [ "$report" = "reviews/$id/round-$round.json" ] ||
    die "$id: riferimento al referto approvato non valido."
  REPORT_JSON="$(git show "HEAD:$report")" || die "$id: referto approvato assente su Git."
  details="$(validate_review_report "$tf" "$id" "$round" "$(fm_get "$tf" owner)" "$(fm_get "$tf" criteria_format)")" || return 1
  IFS=$'\t' read -r sha verdict _ <<< "$details"
  [ "$sha:$verdict" = "$approved:approve" ] || die "$id: il referto non approva lo SHA consegnato."
}

# Prepara il merge sul checkout d’integrazione effettivo e ripete le prove richieste.
_finish_prepare_merge() {
  local approved="$1" tree
  shift
  if ! git merge -q --no-ff --no-commit "$approved"; then
    git merge --abort
    echo "✗ Conflitto: aggiorna il ramo del task e fai rivedere il nuovo commit." >&2
    return 1
  fi
  if [ "$#" -gt 0 ]; then
    tree="$(git write-tree)" || return 1
    if ! "$@" || [ "$tree" != "$(git write-tree)" ] ||
        ! git diff --quiet || [ -n "$(git ls-files --others --exclude-standard)" ]; then
      # Il merge è partito da un checkout pulito. Annulla eventuali modifiche
      # del verificatore ai file tracciati prima di ripristinare il ramo base.
      git restore --source="$tree" --staged --worktree -- . ||
        { echo "✗ $ID: ripristino dei file tracciati dopo la verifica non riuscito." >&2; return 1; }
      if git rev-parse -q --verify MERGE_HEAD >/dev/null; then git merge --abort; fi
      echo "✗ $ID: prove mirate fallite o checkout modificato durante la verifica." >&2
      return 1
    fi
  fi
  return 0
}

# Prepara due commit separati e pubblica entrambi i riferimenti in un solo
# aggiornamento. Il checkout di develop si sposta solo dopo la pubblicazione.
_finish_lane() {
  local lane="$1" lane_start="$2" base_start="$3" approved="$4" branch="$5"
  shift 5
  local stage lane_commit base_commit tip
  if [ "$PUSH" = 0 ] && git worktree list --porcelain | grep -Fxq "branch refs/heads/$lane"; then
    echo "✗ Libera il checkout della corsia prima di aggiornare $lane." >&2
    return 1
  fi
  stage="$(mktemp -d "${TMPDIR:-/tmp}/taskflow-lane.XXXXXXXX")" || return 1
  if git worktree add -q --detach "$stage/code" "$lane_start" &&
     (
       cd "$stage/code" &&
         _finish_prepare_merge "$approved" "$@" &&
         { ! git rev-parse -q --verify MERGE_HEAD >/dev/null ||
           git commit -qm "task($ID): integra $approved in $lane"; }
     ); then
    lane_commit="$(git -C "$stage/code" rev-parse HEAD)"
  fi
  if [ -d "$stage/code" ]; then git worktree remove --force "$stage/code" || return 1; fi
  if [ -z "${lane_commit:-}" ]; then rmdir "$stage"; return 1; fi

  if git worktree add -q --detach "$stage/control" "$base_start" &&
     (
       cd "$stage/control" || exit 1
       MODE=done; REASON=""
       local paths
       paths="$(_release_apply)" &&
         git add -- $paths &&
         git commit -qm "task($ID): done su $lane a $lane_commit"
     ); then
    base_commit="$(git -C "$stage/control" rev-parse HEAD)"
  fi
  if [ -d "$stage/control" ]; then git worktree remove --force "$stage/control" || return 1; fi
  rmdir "$stage" || return 1
  [ -n "${base_commit:-}" ] || return 1

  if ! tip="$(published_commit "$branch")" || [ "$tip" != "$approved" ]; then
    echo "✗ $ID: il ramo della consegna è cambiato durante l’integrazione." >&2
    return 1
  fi
  if [ "$PUSH" = 1 ]; then
    git push -q --atomic "$REMOTE" "$lane_commit:refs/heads/$lane" "$base_commit:refs/heads/$STATE_BRANCH" || return 2
    git merge -q --ff-only "$base_commit" ||
      die "Il remoto è aggiornato. Riallinea il checkout locale di $STATE_BRANCH."
  else
    printf 'update refs/heads/%s %s %s\nupdate refs/heads/%s %s %s\n' \
      "$lane" "$lane_commit" "$lane_start" "$STATE_BRANCH" "$base_commit" "$base_start" |
      git update-ref --stdin || return 2
    git read-tree -u -m "$base_start" "$base_commit" ||
      die "I riferimenti locali sono aggiornati. Riallinea indice e checkout di $STATE_BRANCH."
  fi
  ok "$ID chiuso: integrato il commit approvato $approved in $lane."
}

# Dopo il merge rimuovi solo il checkout locale collegato al ramo del task (nel repo del codice del task).
_finish_remove_worktree() {
  local branch="$1" path status reason
  path="$(code_git worktree list --porcelain | awk -v ref="refs/heads/$branch" '
    /^worktree / { path=substr($0, 10) }
    $0 == "branch " ref { print path }
  ')"
  [ -n "$path" ] || return 0
  if [ ! -d "$path" ] || [ "$(git -C "$path" symbolic-ref -q HEAD 2>/dev/null)" != "refs/heads/$branch" ]; then
    info "Worktree conservata: $path (checkout non accessibile da questa macchina)."
    return 0
  fi
  if ! status="$(git -C "$path" status --porcelain --untracked-files=all --ignored)" || [ -n "$status" ]; then
    info "Worktree conservata: $path (contiene modifiche o file locali)."
    return 0
  fi
  if reason="$(code_git worktree remove -- "$path" 2>&1)"; then
    ok "Worktree rimossa: $path"
  else
    info "Worktree conservata: $path. $reason"
  fi
}

# ---------- finish con pull request (SPEC-015 RF-2, FINISH_MODE=pr) ----------
# Il merge dello SHA approvato su BASE_BRANCH va sul ramo integra/<task>, testa di una PR verso BASE_BRANCH.
# Nessun push su BASE_BRANCH: il task resta integrating finché la PR non risulta unita (sync, block-check).

# Provider della PR dal remoto del codice del task: PR_PROVIDER github|gitlab, PR_HOST e PR_PROJECT (gruppo/progetto).
# 1 se sconosciuto.
pr_remote() {
  local url rest
  PR_PROVIDER=""; PR_HOST=""; PR_PROJECT=""
  url="$(code_git config --get "remote.$REMOTE.url" || true)"
  case "$url" in
    *://*) rest="${url#*://}"; rest="${rest#*@}"; PR_HOST="${rest%%/*}"; PR_HOST="${PR_HOST%%:*}"; PR_PROJECT="${rest#*/}" ;;
    *:*) rest="${url#*@}"; PR_HOST="${rest%%:*}"; PR_PROJECT="${rest#*:}" ;;
    *) return 1 ;;
  esac
  PR_PROJECT="${PR_PROJECT%/}"; PR_PROJECT="${PR_PROJECT%.git}"
  PR_HOST="$(printf '%s' "$PR_HOST" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  [[ "$PR_HOST" =~ ^[a-z0-9.-]+$ ]] && [[ "$PR_PROJECT" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+$ ]] || return 1
  case "$PR_HOST" in
    github.com|github.*) PR_PROVIDER=github ;;
    gitlab.com|gitlab.*) PR_PROVIDER=gitlab ;;
    *) return 1 ;;
  esac
}
# API REST del provider: gh api (GitHub) o glab api (GitLab).
pr_api() {
  if [ "$PR_PROVIDER" = github ]; then gh api --hostname "$PR_HOST" "$@"; else glab api --hostname "$PR_HOST" "$@"; fi
}
# Legge la risposta JSON dell'API. first: indirizzo della prima PR di un elenco (vuoto se nessuna);
# url: indirizzo della PR; state: merged, closed oppure open.
pr_json() {
  python3 -c '
import json, re, sys
mode = sys.argv[1]
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
if mode == "first":
    if not isinstance(data, list):
        sys.exit(1)
    if not data:
        sys.exit(0)
    data = data[0]
if not isinstance(data, dict):
    sys.exit(1)
if mode == "state":
    state = data.get("state")
    if data.get("merged") is True or data.get("merged_at") or state == "merged":
        print("merged")
    elif state == "closed":
        print("closed")
    elif state in ("open", "opened"):
        print("open")
    else:
        sys.exit(1)
else:
    url = data.get("html_url") or data.get("web_url")
    if not isinstance(url, str) or not re.fullmatch(r"https?://[^\s\x00-\x1f\x7f]+/[0-9]+", url):
        sys.exit(1)
    print(url)
' "$1"
}
# Apre o aggiorna la PR da $1 verso il ramo base del codice del task (code_base) e ne mette l'indirizzo in PR_URL.
# Senza gh/glab, o se l'API non risponde, PR_URL resta vuoto e si stampa l'indirizzo per aprirla a mano.
pr_open() {
  local head="$1" title="$2" body="$3" cli endpoint query new found number base
  PR_URL=""; base="$(code_base)"
  if ! pr_remote; then
    info "Il remoto $REMOTE non è GitHub né GitLab: apri a mano una PR da $head verso $base."
    return 0
  fi
  if [ "$PR_PROVIDER" = github ]; then
    cli=gh; endpoint="repos/$PR_PROJECT/pulls"
    query="?head=${PR_PROJECT%%/*}:$head&base=$base&state=open"
    new="https://$PR_HOST/$PR_PROJECT/compare/$base...$head?expand=1"
  else
    cli=glab; endpoint="projects/${PR_PROJECT//\//%2F}/merge_requests"
    query="?source_branch=$head&target_branch=$base&state=opened"
    new="https://$PR_HOST/$PR_PROJECT/-/merge_requests/new?merge_request%5Bsource_branch%5D=$head&merge_request%5Btarget_branch%5D=$base"
  fi
  if ! command -v "$cli" >/dev/null 2>&1; then
    info "$cli non disponibile: apri la PR a mano: $new"
    return 0
  fi
  if found="$(pr_api "$endpoint$query" | pr_json first)"; then
    if [ -n "$found" ]; then
      number="${found##*/}"
      if [ "$PR_PROVIDER" = github ]; then
        pr_api -X PATCH "$endpoint/$number" -f title="$title" -f body="$body" >/dev/null && PR_URL="$found"
      else
        pr_api -X PUT "$endpoint/$number" -f title="$title" -f description="$body" >/dev/null && PR_URL="$found"
      fi
      if [ -n "$PR_URL" ]; then info "PR aggiornata: $PR_URL"; fi
    else
      if [ "$PR_PROVIDER" = github ]; then
        PR_URL="$(pr_api -X POST "$endpoint" -f title="$title" -f head="$head" -f base="$base" -f body="$body" | pr_json url)" || PR_URL=""
      else
        PR_URL="$(pr_api -X POST "$endpoint" -f source_branch="$head" -f target_branch="$base" -f title="$title" -f description="$body" | pr_json url)" || PR_URL=""
      fi
      if [ -n "$PR_URL" ]; then info "PR aperta: $PR_URL"; fi
    fi
  fi
  [ -z "$PR_URL" ] || return 0
  info "$cli api non è riuscito ad aprire o aggiornare la PR: aprila a mano: $new"
}
# Stato della PR $1 letto dall'API: merged, closed oppure open. Fallisce se non si può sapere.
pr_state() {
  local number="${1##*/}" endpoint
  [[ "$number" =~ ^[0-9]+$ ]] && pr_remote || return 1
  if [ "$PR_PROVIDER" = github ]; then
    command -v gh >/dev/null 2>&1 || return 1
    endpoint="repos/$PR_PROJECT/pulls/$number"
  else
    command -v glab >/dev/null 2>&1 || return 1
    endpoint="projects/${PR_PROJECT//\//%2F}/merge_requests/$number"
  fi
  pr_api "$endpoint" | pr_json state
}

# Merge dello SHA approvato $1 sulla punta $2 in una worktree temporanea del checkout del codice del task, con le
# prove di --verify. STAGED_COMMIT (dichiarata dal chiamante) è il commit risultante: la punta stessa se lo SHA è già
# integrato. Fallisce, senza toccare nessun ramo, su conflitto o prove fallite.
_stage_integration() {
  local approved="$1" integration="$2" stage
  shift 2
  STAGED_COMMIT=""
  stage="$(mktemp -d "${TMPDIR:-/tmp}/taskflow-pr.XXXXXXXX")" || die "$ID: cartella temporanea non disponibile."
  if code_git worktree add -q --detach "$stage/code" "$integration" &&
     (
       cd "$stage/code" &&
         _finish_prepare_merge "$approved" "$@" &&
         { ! git rev-parse -q --verify MERGE_HEAD >/dev/null ||
           git commit -qm "task($ID): integra $approved"; }
     ); then
    STAGED_COMMIT="$(git -C "$stage/code" rev-parse HEAD)"
  fi
  if [ -d "$stage/code" ]; then code_git worktree remove --force "$stage/code" || info "Worktree da ripulire: $stage/code"; fi
  rmdir "$stage" 2>/dev/null || true
  [ -n "$STAGED_COMMIT" ]
}

# Prepara il merge in una worktree temporanea, ripete --verify, pubblica integra/<task>, apre o aggiorna la PR
# e porta il task a integrating sul ramo di stato. Per un repo fratello ramo e PR stanno nel suo remoto.
_finish_pr() {
  local approved="$1" integration="$2" branch="$3" title="$4" commit tip head="$INTEGRATION_PREFIX$ID" base
  local INTEGRATION_APPROVED INTEGRATION_COMMIT PR_URL STAGED_COMMIT=""
  shift 4
  base="$(code_base)"
  _stage_integration "$approved" "$integration" "$@" || die "$ID: integrazione interrotta, nessuna PR aperta o aggiornata."
  commit="$STAGED_COMMIT"
  if ! tip="$(published_commit "$branch")" || [ "$tip" != "$approved" ]; then
    die "$ID: il ramo della consegna è cambiato durante l'integrazione."
  fi
  code_git push -q "$REMOTE" "+$commit:refs/heads/$head" ||
    die "$ID: pubblicazione del ramo di integrazione $head non riuscita."
  ok "Ramo di integrazione $head pubblicato${CODE_REPO:+ nel repo $CODE_REPO}: $commit (merge di $approved su $base)."
  pr_open "$head" "$ID: $title" "Integra in $base il commit approvato $approved del task $ID (ramo $branch). Aperta da task.sh finish con FINISH_MODE=pr."
  INTEGRATION_APPROVED="$approved"; INTEGRATION_COMMIT="$commit"
  transact "task($ID): integrating $approved" _integrating_apply
  if [ -n "$PR_URL" ]; then
    ok "$ID in integrazione: PR $PR_URL verso $base. Quando è unita: task.sh sync."
  else
    ok "$ID in integrazione dal ramo $head: quando è unito in $base, task.sh sync chiude il task."
  fi
}
_integrating_apply() {
  local tf state
  tf="$(task_file "$ID")" || return 1
  state="$(fm_get "$tf" status)"
  { [ "$state" = in-review ] || [ "$state" = integrating ]; } &&
    [ "$(fm_get "$tf" approved_commit)" = "$INTEGRATION_APPROVED" ] ||
    { echo "✗ $ID è cambiato durante l'integrazione (stato: $state)." >&2; return 1; }
  fm_set "$tf" status integrating
  fm_set "$tf" integration_commit "$INTEGRATION_COMMIT"
  fm_set "$tf" pr_url "$PR_URL"
  log_line "$tf" "integrating $INTEGRATION_APPROVED — ${CODE_REPO:+repo $CODE_REPO, }$INTEGRATION_PREFIX$ID a $INTEGRATION_COMMIT — PR ${PR_URL:-da aprire a mano}"
  echo "$tf"
}

# Repo fratello con FINISH_MODE_<nome>=merge (SPEC-015 RF-3): integra lo SHA approvato nel ramo base del repo
# fratello, poi chiude il task nell'hub. Codice e stato vivono in due repository: prima si pubblica il codice,
# poi lo stato; se lo stato non si registra, un nuovo finish trova lo SHA già integrato e chiude soltanto.
# Restituisce 2 se il push sul ramo base è rifiutato (il chiamante ricontrolla e riprova).
_finish_repo_merge() {
  local approved="$1" integration="$2" branch="$3" tip checkout="" STAGED_COMMIT="" FINISH_APPROVED FINISH_COMMIT
  shift 3
  if [ "$PUSH" = 0 ]; then
    # Il ramo base del fratello può essere aperto in un suo checkout: si aggiorna insieme al ramo, se è pulito.
    checkout="$(code_git worktree list --porcelain | awk -v ref="refs/heads/$CODE_BASE" '
      /^worktree / { path=substr($0, 10) }
      $0 == "branch " ref { print path }
    ')"
    if [ -n "$checkout" ] && [ -n "$(git -C "$checkout" status --porcelain)" ]; then
      echo "✗ $ID: il checkout $checkout del ramo $CODE_BASE (repo $CODE_REPO) ha modifiche: salvale prima." >&2
      return 1
    fi
  fi
  _stage_integration "$approved" "$integration" "$@" || return 1
  if ! tip="$(published_commit "$branch")" || [ "$tip" != "$approved" ]; then
    echo "✗ $ID: il ramo della consegna è cambiato durante l'integrazione." >&2
    return 1
  fi
  if [ "$STAGED_COMMIT" != "$integration" ]; then
    if [ "$PUSH" = 1 ]; then
      code_git push -q "$REMOTE" "$STAGED_COMMIT:refs/heads/$CODE_BASE" 2>/dev/null || return 2
    else
      code_git update-ref "refs/heads/$CODE_BASE" "$STAGED_COMMIT" "$integration" || return 2
      if [ -n "$checkout" ]; then
        git -C "$checkout" read-tree -u -m "$integration" "$STAGED_COMMIT" ||
          die "Il ramo $CODE_BASE del repo $CODE_REPO è aggiornato: riallinea indice e checkout di $checkout."
      fi
    fi
  fi
  ok "Integrato il commit approvato $approved in $CODE_BASE del repo $CODE_REPO: $STAGED_COMMIT."
  FINISH_APPROVED="$approved"; FINISH_COMMIT="$STAGED_COMMIT"
  transact "task($ID): done, integrato $approved nel repo $CODE_REPO" _finish_repo_apply
  ok "$ID chiuso: integrato il commit approvato $approved nel repo $CODE_REPO."
}
_finish_repo_apply() {
  local tf state
  tf="$(task_file "$ID")" || return 1
  state="$(fm_get "$tf" status)"
  [ "$state" = in-review ] && [ "$(fm_get "$tf" approved_commit)" = "$FINISH_APPROVED" ] ||
    { echo "✗ $ID è cambiato durante l'integrazione (stato: $state)." >&2; return 1; }
  log_line "$tf" "integra $FINISH_APPROVED — repo $CODE_REPO, $CODE_BASE a $FINISH_COMMIT"
  MODE=done; REASON=""
  _release_apply
}

# Esito di un task integrating: merged, closed, open oppure unknown (PR non verificabile).
# Prima Git (commit di integrazione contenuto nel ramo base del codice: merge o fast-forward), poi l'API (anche squash).
integration_outcome() {
  local commit="$1" url="$2" base ref
  base="$(code_base)"
  if [ "$PUSH" = 1 ]; then
    code_git fetch -q "$REMOTE" "refs/heads/$base:refs/remotes/$REMOTE/$base" 2>/dev/null || { echo unknown; return 0; }
    ref="refs/remotes/$REMOTE/$base"
  else
    ref="refs/heads/$base"
  fi
  if code_git merge-base --is-ancestor "$commit" "$ref" 2>/dev/null; then echo merged; return 0; fi
  if [ -z "$url" ]; then echo open; return 0; fi
  pr_state "$url" || echo unknown
}
# PR unita → task done; PR chiusa senza merge → in-review, con la decisione in postazione.
# Un task di un repo fratello si controlla nel suo repo (ramo base e PR); lo stato si registra nell'hub.
integration_sync() {
  local f id url outcome found=0 ID INTEGRATION_OUTCOME INTEGRATION_COMMIT CODE_REPO="" CODE_DIR="" CODE_BASE=""
  for f in $(all_tasks); do
    [ "$(fm_get "$f" status)" = integrating ] || continue
    found=1
    id="$(fm_get "$f" id)"; url="$(fm_get "$f" pr_url)"
    INTEGRATION_COMMIT="$(fm_get "$f" integration_commit)"
    if ! task_code_context "$f"; then info "$id: repo $(fm_get "$f" repo) non disponibile, stato non verificabile."; continue; fi
    outcome="$(integration_outcome "$INTEGRATION_COMMIT" "$url")"
    case "$outcome" in
      merged|closed)
        ID="$id"; INTEGRATION_OUTCOME="$outcome"
        if [ "$outcome" = merged ]; then transact "task($id): PR unita, done" _integration_result_apply
        else transact "task($id): PR chiusa senza merge" _integration_result_apply; fi
        [ "$TRANSACTION_CHANGED" = 1 ] || continue
        if [ "$outcome" = merged ]; then
          ok "$id chiuso: integrazione unita in $(code_base)${CODE_REPO:+ del repo $CODE_REPO}."
          _finish_remove_worktree "$(fm_get "$f" branch)"
        else
          info "$id: PR chiusa senza merge, torna in-review. Decisione: finish $id per riaprirla, oppure una nuova consegna."
        fi ;;
      unknown) info "$id: stato della PR non verificabile ($url)." ;;
      *) info "$id: in attesa del merge in $(code_base)${CODE_REPO:+ del repo $CODE_REPO}${url:+ ($url)}." ;;
    esac
  done
  [ "$found" = 1 ] || info "Nessun task in integrazione."
}
_integration_result_apply() {
  local tf pr
  tf="$(task_file "$ID")" || return 1
  # Un sync concorrente o un nuovo finish ha già cambiato il task: niente da fare.
  [ "$(fm_get "$tf" status)" = integrating ] &&
    [ "$(fm_get "$tf" integration_commit)" = "$INTEGRATION_COMMIT" ] || return 0
  pr="$(fm_get "$tf" pr_url)"
  if [ "$INTEGRATION_OUTCOME" = merged ]; then
    fm_set "$tf" status done
    log_line "$tf" "done: $INTEGRATION_COMMIT unito in $(code_base)${CODE_REPO:+ del repo $CODE_REPO}${pr:+ — PR $pr}"
    echo "$tf"
    close_spec_if_done "$tf"
  else
    fm_set "$tf" status in-review
    log_line "$tf" "PR chiusa senza merge: $pr — decisione: finish di nuovo o nuova consegna"
    echo "$tf"
  fi
}
cmd_sync() {
  require_agentic
  [ "$#" = 0 ] || die "Uso: task.sh sync"
  lock; require_base; require_clean; sync_base
  integration_sync
}

_finish_agentic() {
  local lane integration rc mode
  local tf sf br approved start tip paths try state delivery_base tree
  local FINISH_AS_ORCHESTRATOR=0 ID="${1:-}" CODE_REPO="" CODE_DIR="" CODE_BASE=""
  [[ "$ID" =~ ^T-[0-9]+-[0-9]+$ ]] ||
    die "Uso: task.sh finish T-NNN-NN [--verify comando argomenti...]"
  shift
  if [ "$#" -gt 0 ]; then
    [ "$1" = --verify ] && [ "$#" -gt 1 ] ||
      die "Uso: task.sh finish T-NNN-NN [--verify comando argomenti...]"
    shift
  fi
  # In un hub con REPOS il ramo base che conta è quello del codice del task: si controlla dopo averlo letto.
  [ -n "$REPOS" ] || [ "$BASE_BRANCH" != main ] || die "L'integrazione verso main spetta a una persona tramite il gate del remoto."
  require_operator orchestratore
  lock; require_base; require_clean
  for try in 1 2 3; do
    sync_base
    require_operator orchestratore
    tf="$(task_file "$ID")"
    # Repo fratello (SPEC-015 RF-3): ramo, SHA, merge o PR nel repo di repo:, con BASE_BRANCH_<nome> e
    # FINISH_MODE_<nome>; i commit di stato restano nell'hub.
    task_code_context "$tf" || exit 1
    mode="$(code_finish_mode)"
    [ "$(code_base)" != main ] || die "L'integrazione verso main spetta a una persona tramite il gate del remoto."
    state="$(fm_get "$tf" status)"
    start="$(git rev-parse HEAD)"
    if [ -n "$(operator_identity orchestratore)" ]; then
      [ "$state" = in-review ] || [ "$mode:$state" = pr:integrating ] || die "$ID non è in-review."
      FINISH_AS_ORCHESTRATOR=1
      if [ "$PUSH" = 1 ]; then
        [ "$start" = "$(git rev-parse "$REMOTE/$STATE_BRANCH")" ] ||
          die "Il ramo base contiene commit non pubblicati."
      fi
    else
      _assert_mine "$tf" "$ID" "" 1
    fi
    approved="$(fm_get "$tf" approved_commit)"
    [ -n "$approved" ] || die "$ID è in attesa di revisione positiva."
    if [ "$(fm_get "$tf" status)" = in-review ] || [ "$(fm_get "$tf" status)" = integrating ]; then
      [ "$approved" = "$(fm_get "$tf" delivered_commit)" ] ||
        die "$ID: lo SHA approvato non coincide con la consegna registrata."
      verify_approved_report "$tf" "$ID" "$approved" || exit 1
    fi
    br="$(fm_get "$tf" branch)"
    if [ "$PUSH" = 0 ]; then
      tip="$(published_commit "$br")"
    else
      code_git fetch -q "$REMOTE" "refs/heads/$br:refs/remotes/$REMOTE/$br"
      tip="$(code_git rev-parse "refs/remotes/$REMOTE/$br")"
    fi
    [ "$tip" = "$approved" ] || die "$ID: il commit pubblicato è cambiato. Serve una nuova revisione."
    lane="$(task_lane "$tf")" || return 1
    if [ -n "$CODE_REPO" ] && [ -n "$lane" ]; then
      die "$ID: le corsie non sono disponibili per i task di un repo fratello (repo: $CODE_REPO): usa la corsia corrente."
    fi
    integration="$(integration_tip "$lane")" || return 1
    # Un repo fratello porta solo codice: spec, task e referti stanno nell'hub, non nel suo ramo.
    if [ -z "$CODE_REPO" ]; then
      git diff --quiet "$integration...$approved" -- "$SPECS_DIR" "$TASKS_DIR" reviews .taskflow ||
        die "Il ramo modifica spec, task, referti o configurazione: gestisci questi file dal ramo base."
    fi
    delivery_base="$(fm_get "$tf" delivery_base)"
    if [ -n "$delivery_base" ]; then
      is_commit_id "$delivery_base" && code_git merge-base --is-ancestor "$delivery_base" "$integration" ||
        die "$ID: base registrata della consegna non valida."
      if ! code_git diff --quiet "$delivery_base" "$integration" -- . ":(exclude)$SPECS_DIR" ":(exclude)$TASKS_DIR" ':(exclude)reviews'; then
        [ "$#" -gt 0 ] || die "$ID: la base applicativa è cambiata. Usa finish $ID --verify con le prove mirate."
      fi
    elif [ "$FINISH_AS_ORCHESTRATOR" = 1 ]; then
      [ "$#" -gt 0 ] || die "$ID: base della consegna assente. Usa finish $ID --verify con le prove mirate."
    fi
    # FINISH_MODE=pr: nessun push su BASE_BRANCH, il merge va in una PR. Le corsie future restano come sono.
    if [ "$mode" = pr ] && [ -z "$lane" ]; then
      _finish_pr "$approved" "$integration" "$br" "$(fm_get "$tf" title)" "$@"
      return 0
    fi
    # Repo fratello in modalità merge: il codice va nel ramo base del fratello, lo stato done nell'hub.
    if [ -n "$CODE_REPO" ]; then
      rc=0
      _finish_repo_merge "$approved" "$integration" "$br" "$@" || rc=$?
      case "$rc" in
        0) _finish_remove_worktree "$br"; return 0 ;;
        2) info "Push su $CODE_BASE del repo $CODE_REPO rifiutato, ricontrollo la revisione ($try/3)."; continue ;;
        *) die "$ID: integrazione nel repo $CODE_REPO interrotta." ;;
      esac
    fi
    # Con il ramo di stato separato il codice va in BASE_BRANCH e lo stato done in STATE_BRANCH:
    # due commit pubblicati insieme, come per le corsie.
    if [ -n "$lane" ] || state_split; then
      rc=0
      _finish_lane "${lane:-$BASE_BRANCH}" "$integration" "$start" "$approved" "$br" "$@" || rc=$?
      case "$rc" in
        0) _finish_remove_worktree "$br"; return 0 ;;
        2) info "Pubblicazione atomica rifiutata, ricontrollo la corsia ($try/3)."; continue ;;
        *) die "$ID: integrazione di corsia interrotta." ;;
      esac
    fi
    _finish_prepare_merge "$approved" "$@" || exit 1
    if ! tip="$(published_commit "$br")" || [ "$tip" != "$approved" ]; then
      git merge --abort
      die "$ID: il ramo della consegna è cambiato durante l'integrazione."
    fi
    sf="$(spec_file "$(fm_get "$tf" spec)")"
    MODE=done; REASON=""
    # Il codice e lo stato done entrano in develop con lo stesso push.
    # shellcheck disable=SC2086
    if ! paths="$(_release_apply)" || ! git add -- $paths || ! git commit -q -m "task($ID): integra $approved"; then
      if git rev-parse -q --verify MERGE_HEAD >/dev/null; then git merge --abort
      else git restore --source="$start" --staged --worktree -- "$tf" "$sf"; fi
      die "Integrazione interrotta."
    fi
    if [ "$PUSH" = 0 ] || git push -q "$REMOTE" "HEAD:$BASE_BRANCH"; then
      ok "$ID chiuso: integrato il commit approvato $approved."
      _finish_remove_worktree "$br"
      return
    fi
    git reset -q --keep "$start"
    info "Push rifiutato, riallineo e ricontrollo la revisione ($try/3)."
  done
  die "Push su $(code_base) non riuscito."
}
_pause_agentic_apply() {
  local tf published CODE_REPO="" CODE_DIR="" CODE_BASE=""
  tf="$(task_file "$ID")" || return 1
  task_code_context "$tf" || return 1
  published="$(published_commit "$(fm_get "$tf" branch)")" || return 1
  [ -n "$published" ] || { echo "✗ Salva il lavoro sul ramo del task e usa submit prima di sospendere." >&2; return 1; }
  _release_apply
}
_pause_agentic() {
  ID="${1:-}"; REASON="${2:-}"
  [ -n "$ID" ] && [ -n "$REASON" ] && [ "$#" = 2 ] || die "Uso: task.sh pause T-NNN-NN \"motivo\" (dal ramo base, dopo submit)"
  lock; require_base; require_clean
  MODE=suspend
  transact "task($ID): suspend" _pause_agentic_apply
  ok "$ID sospeso. Il prossimo responsabile riparte dal ramo salvato."
}

# UN SOLO COMANDO per chiudere: commit + push ramo + merge su develop + push + task done.
# Senza rami: finish [T-NNN-NN] [--force] [-- file…]  → commit dei file indicati + task done.
cmd_finish() {
  if [ "$AGENTIC" = 1 ]; then _finish_agentic "$@"; return; fi
  local id="" tf br title try a; FORCE=0
  local files=() rest=0
  for a in "$@"; do
    if [ "$rest" = 1 ]; then files+=("$a"); continue; fi
    case "$a" in --) rest=1 ;; --force) FORCE=1 ;; *) id="$a" ;; esac
  done
  if [ "$BRANCHES" = 0 ]; then id="$(_cur_task_id "$id")"; _finish_local "$id" ${files[@]+"${files[@]}"}; return; fi
  state_view
  id="$(_cur_task_id "$id")"; tf="$(task_file "$id")"; br="$(fm_get "$tf" branch)"
  local lane
  lane="$(task_lane "$tf")" || return 1
  [ -z "$lane" ] || die "Le corsie future richiedono la modalità agentica."
  _assert_mine "$tf" "$id"
  [ -n "$br" ] || die "$id non ha un ramo registrato."
  title="$(fm_get "$tf" title)"
  if state_split; then
    # Come nel finish agentico: con lo stato separato il ramo del task porta solo codice.
    # Spec, task (spunte comprese) e referti si scrivono sul ramo di stato.
    local tip_code
    tip_code="$(code_tip)" || exit 1
    if [ -n "$(git status --porcelain -- specs tasks reviews .taskflow 2>/dev/null)" ] ||
       ! git diff --quiet "$tip_code...$br" -- specs tasks reviews .taskflow; then
      die "Il ramo $br modifica spec, task, referti o configurazione: con STATE_BRANCH vanno solo su $STATE_BRANCH.
  Togli le modifiche dal ramo (es. git checkout $tip_code -- tasks specs, poi commit), lancia di nuovo finish,
  e spunta i criteri nel file del task dal checkout di $STATE_BRANCH (commit e push lì)."
    fi
  fi
  info "Salvo e pusho ${br}..."; _save_branch "$br" "$id: $title"
  git fetch -q "$REMOTE" "$BASE_BRANCH"
  git switch -q "$BASE_BRANCH"; sync_code
  for try in 1 2 3; do
    git merge -q --no-ff -m "Merge $id: $title" "$br" || { git merge --abort 2>/dev/null; git switch -q "$br"; die "Conflitto nel merge con $BASE_BRANCH: sul ramo $br esegui 'git merge $BASE_BRANCH', risolvi, poi rilancia finish."; }
    git push -q "$REMOTE" "$BASE_BRANCH" 2>/dev/null && break
    [ "$try" = 3 ] && die "Push su $BASE_BRANCH non riuscito."
    info "Push rifiutato: riallineo… ($try/3)"; git reset -q --hard "$REMOTE/$BASE_BRANCH"; sync_code
  done
  if state_split; then
    # Il codice è in BASE_BRANCH: lo stato done si registra sul ramo di stato.
    state_view_off
    git switch -q "$STATE_BRANCH" || die "$id integrato in $BASE_BRANCH. Passa a $STATE_BRANCH e chiudi con: task.sh release $id --done"
    sync_base
  fi
  ID="$id"; MODE=done; REASON=""
  transact "task($id): done" _release_apply
  git push -q "$REMOTE" --delete "$br" 2>/dev/null || true; git branch -q -D "$br" 2>/dev/null || true
  ok "$id chiuso: mergiato su $BASE_BRANCH e pushato. Sei su $STATE_BRANCH."
  info "Prossimo: task.sh available  →  task.sh claim T-NNN-NN"
}
# Sospende: salva+pusha il ramo e libera il task.
cmd_pause() {
  if [ "$AGENTIC" = 1 ]; then _pause_agentic "$@"; return; fi
  local id="" reason="" br tf a; FORCE=0
  local files=() rest=0
  for a in "$@"; do
    if [ "$rest" = 1 ]; then files+=("$a"); continue; fi
    case "$a" in --) rest=1 ;; --force) FORCE=1 ;; T-[0-9]*-[0-9]*) [ -z "$id" ] && id="$a" || reason="$a" ;; *) reason="$a" ;; esac
  done
  [ -n "$reason" ] || die "Uso: task.sh pause [T-NNN-NN] \"motivo\" [--force] [-- file…]"
  if [ "$BRANCHES" = 0 ]; then id="$(_cur_task_id "$id")"; _pause_local "$id" "$reason" ${files[@]+"${files[@]}"}; return; fi
  state_view
  id="$(_cur_task_id "$id")"; tf="$(task_file "$id")"; br="$(fm_get "$tf" branch)"
  _assert_mine "$tf" "$id"
  [ -n "$br" ] || die "$id non ha un ramo registrato."
  _save_branch "$br" "$id: WIP ($reason)"
  state_view_off
  git switch -q "$STATE_BRANCH"; sync_base
  ID="$id"; MODE=suspend; REASON="$reason"
  transact "task($id): suspend" _release_apply
  ok "$id sospeso, ramo $br salvato. Sei su $STATE_BRANCH."
}

# adopt: collega a un task un ramo nato fuori dal flusso (RF-5). Registra solo il nome nel task:
# il ramo non viene toccato, nessuna storia riscritta.
_adopt_apply() {
  local tf st cur t; tf="$(task_file "$ID")" || return 1; st="$(fm_get "$tf" status)"; cur="$(fm_get "$tf" branch)"
  [ "$st" != done ] || { echo "✗ $ID è chiuso: crea un task nuovo per questo ramo." >&2; return 1; }
  if [ -n "$cur" ] && [ "$cur" != "$ADOPT_BR" ]; then echo "✗ $ID ha già il ramo $cur." >&2; return 1; fi
  for t in $(all_tasks); do
    [ "$t" = "$tf" ] && continue
    [ "$(fm_get "$t" branch)" = "$ADOPT_BR" ] && { echo "✗ Il ramo $ADOPT_BR è già di $(fm_get "$t" id)." >&2; return 1; }
  done
  [ "$cur" = "$ADOPT_BR" ] && { echo "✗ $ID ha già il ramo $ADOPT_BR: niente da fare." >&2; return 1; }
  fm_set "$tf" branch "$ADOPT_BR"; log_line "$tf" "adopt $ADOPT_BR"
  echo "$tf"
}
cmd_adopt() {
  ADOPT_BR="${1:-}"; ID="${2:-}"
  [ -n "$ADOPT_BR" ] && [ -n "$ID" ] || die "Uso: task.sh adopt <ramo> T-NNN-NN"
  case "$ADOPT_BR" in "$BASE_BRANCH"|"$STATE_BRANCH"|main|master|lane/*) die "$ADOPT_BR non è un ramo di task." ;; esac
  if [ "$PUSH" = 1 ]; then
    git ls-remote --exit-code --heads "$REMOTE" "$ADOPT_BR" >/dev/null 2>&1 || die "Il ramo $ADOPT_BR non è su $REMOTE: pubblicalo prima, così i colleghi lo vedono."
  else
    git rev-parse -q --verify "refs/heads/$ADOPT_BR" >/dev/null || die "Il ramo $ADOPT_BR non esiste."
  fi
  require_base; transact "task($ID): adopt $ADOPT_BR" _adopt_apply
  ok "$ADOPT_BR collegato a $ID (il ramo non è stato modificato)."
}

# Il report usa il ramo base locale. Il TSV facoltativo aggiunge misure
# comunicate dal client e coordinamento, che Git non può misurare.
cmd_retro() {
  local id="" pilot="" snapshot mode=draft
  if [ "$#" -gt 0 ]; then id="$1"; shift; fi
  [[ "$id" =~ ^SPEC-[0-9]+$ ]] ||
    die "Uso: task.sh retro SPEC-NNN [--metrics] [--pilot <file TSV>]"
  if [ "${1:-}" = --metrics ]; then mode=metrics; shift; fi
  if [ "$#" -ne 0 ]; then
    [ "$#" = 2 ] && [ "$1" = --pilot ] || die "Indica un file TSV dopo --pilot."
    case "$2" in /*) pilot="$2" ;; *) pilot="$CALLER_DIR/$2" ;; esac
    [ -f "$pilot" ] || die "File TSV non trovato: $pilot."
  fi
  snapshot="$(git rev-parse --verify "refs/heads/$STATE_BRANCH")" || die "Il ramo locale $STATE_BRANCH non esiste."
  command -v python3 >/dev/null 2>&1 || die "retro richiede python3."
  python3 - "$mode" "$snapshot" "$id" "$pilot" "$SPECS_DIR" "$TASKS_DIR" <<'PYRETRO'
import csv
from collections import defaultdict
from datetime import datetime
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

mode, snapshot, spec_id, pilot_path, specs_dir, tasks_dir = sys.argv[1:]
UNKNOWN = "n/d"
TIMES = (
    "attivo_s", "attesa_s", "totale_s", "attesa_revisione_s", "attesa_umana_s",
    "rilavorazione_s", "preflight_falliti_s", "sessioni_abbandonate_s",
    "sprecato_s", "coordinamento_s",
)
COUNTS = ("giri_respinti", "preflight_falliti", "sessioni_abbandonate")
FIELDS = TIMES + COUNTS
LOG = re.compile(r"^- (\S+) — .*? — (.*)$")


def git(*args, stderr=None):
    return subprocess.check_output(["git", *args], text=True, stderr=stderr)


def elapsed(start, end):
    return end - start if start is not None and end is not None and end >= start else None


def timestamp(value):
    return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp())


def measure(value):
    if value in ("ND", "NA", UNKNOWN):
        return None
    if not re.fullmatch(r"[0-9]+", value):
        raise ValueError(f"misura non valida nel TSV o nel log: {value}")
    return int(value)


def total(values):
    return None if None in values else sum(values)


def excluding_preflight(work, preflight):
    if work is None or total(preflight) is None:
        return None
    return max(0, work - sum(preflight))


def initial_level(body):
    header = body.partition("---")[2].partition("---")[0]
    declared = re.search(r"^level:\s*(base|forte)\s*$", header, re.MULTILINE)
    if "\n## Log\n" in body and re.search(r"^.* — risalita livello: base → forte ", body, re.MULTILINE):
        return "base"
    return declared[1] if declared else "forte"


def actual_model(value):
    return value.strip() if value is not None and value.strip() not in ("", "NA", "ND", UNKNOWN) else UNKNOWN


def event_model(event):
    match = re.search(r"(?:^| — )modello=(.+)$", event)
    return actual_model(match[1] if match else None)


def task_metrics(body):
    _, _, log = body.partition("\n## Log\n")
    metrics = defaultdict(list)
    model_rows = defaultdict(lambda: defaultdict(list))
    level = initial_level(body)
    delivered_group = None
    review_number = 1
    round_levels = {}
    first = start = delivered = delivered_work = approved = done = escalation = None
    failed_preflight = []
    for line in log.splitlines():
        match = LOG.fullmatch(line)
        if not match:
            continue
        stamp, event = match.groups()
        when = timestamp(stamp)
        words = event.split()
        if not words:
            continue
        verb = words[0].rstrip(":")
        data = dict(re.findall(r"(?:^|[ —])(token|durata_s)=([0-9]+|ND|n/d)(?=$|[ —])", event))
        if verb == "claim":
            if start is not None:
                metrics["attivo_s"].append(None)
            first = when if first is None else first
            start, failed_preflight = when, []
            if delivered is not None:
                metrics["attesa_revisione_s"].append(elapsed(delivered, when))
            delivered = delivered_work = delivered_group = None
            if approved is not None:
                metrics["attesa_umana_s"].append(elapsed(approved, when))
            approved = None
        elif event.startswith("preflight ko:"):
            spent = measure(data.get("durata_s", UNKNOWN))
            metrics["preflight_falliti"].append(1)
            metrics["preflight_falliti_s"].append(spent)
            metrics["sprecato_s"].append(spent)
            if start is not None:
                failed_preflight.append(spent)
        elif verb in ("deliver", "review"):
            token = measure(data.get("token", UNKNOWN))
            metrics["token"].append(token)
            group = level, event_model(event)
            model_rows[group]["token"].append(token)
            if verb == "deliver":
                round_levels.setdefault(str(review_number), level)
                delivered_group = group
                if start is not None or delivered is None:
                    delivered_work = elapsed(start, when)
                    metrics["attivo_s"].append(delivered_work)
                    model_rows[group]["attivo_s"].append(delivered_work)
                delivered, start, approved = when, None, None
            elif len(words) >= 2 and words[1] in ("changes", "approve"):
                round_levels.setdefault(str(review_number), level)
                review_number += 1
                metrics["attesa_revisione_s"].append(elapsed(delivered, when))
                if words[1] == "changes":
                    metrics["giri_respinti"].append(1)
                    model_rows[delivered_group or (level, UNKNOWN)]["giri_respinti"].append(1)
                    metrics["rilavorazione_s"].append(delivered_work)
                    metrics["sprecato_s"].append(excluding_preflight(delivered_work, failed_preflight))
                else:
                    approved = when
                delivered = delivered_work = delivered_group = None
        elif event.startswith("risalita livello: base → forte "):
            level = "forte"
        elif verb in ("suspended", "done"):
            if start is not None:
                if verb == "suspended":
                    work = elapsed(start, when)
                    abandoned = excluding_preflight(work, failed_preflight)
                    metrics["attivo_s"].append(work)
                    model_rows[level, UNKNOWN]["attivo_s"].append(work)
                    metrics["sessioni_abbandonate"].append(1)
                    metrics["sessioni_abbandonate_s"].append(abandoned)
                    metrics["sprecato_s"].append(abandoned)
                else:
                    metrics["attivo_s"].append(None)
            if delivered is not None:
                metrics["attesa_revisione_s"].append(elapsed(delivered, when))
            if approved is not None:
                metrics["attesa_umana_s"].append(elapsed(approved, when))
            if verb == "done":
                done = when
            start = delivered = approved = delivered_group = None
        elif verb == "escalation" and escalation is None:
            escalation = when
        elif event.startswith("decisione umana: autorizzato giro") and escalation is not None:
            metrics["attesa_umana_s"].append(elapsed(escalation, when))
            escalation = None

    if start is not None or first is None:
        metrics["attivo_s"].append(None)
    if delivered is not None:
        metrics["attesa_revisione_s"].append(None)
    if approved is not None or escalation is not None:
        metrics["attesa_umana_s"].append(None)
    wall = elapsed(first, done)
    metrics["totale_s"].append(wall)
    metrics["attesa_s"].append(elapsed(total(metrics["attivo_s"]), wall))
    return metrics, model_rows, round_levels, level


def pilot_metrics(tasks):
    results = defaultdict(lambda: defaultdict(list))
    if not pilot_path:
        return results
    with open(pilot_path, encoding="utf-8", newline="") as source:
        rows = csv.DictReader(source, delimiter="\t")
        required = {"misura_id", "flusso", "task", "record", "attivo_s", "token"}
        if not required.issubset(rows.fieldnames or ()):
            raise ValueError("intestazione TSV del pilota incompleta")
        seen = set()
        for row in rows:
            key, task, record = row["misura_id"], row["task"], row["record"]
            if not key or key in seen or None in row or None in row.values():
                raise ValueError(f"riga TSV del pilota non valida: {key}")
            seen.add(key)
            if task in tasks and record == "totale_task" and row["flusso"] in ("fattoria", "baseline"):
                results[task]["confronti"].append(row)
            if row["flusso"] != "fattoria":
                continue
            if task not in tasks and (task != "NA" or record != "overhead"):
                continue
            if record == "overhead":
                results[task]["coordinamento_s"].append(measure(row["attivo_s"]))
            if task in tasks and record in ("sessione", "overhead"):
                results[task]["sessioni"].append(row)
            if record in ("sessione", "overhead") and row["token"] != "NA":
                results[task]["token"].append(measure(row["token"]))
    return results


def collect_model_rows(summary, groups, pilot_sessions, round_levels, first_level, last_level):
    # Le sessioni del TSV costituiscono la fonte delle misure del client per il task.
    # I verdetti restano quelli registrati nel log Git.
    if pilot_sessions:
        for key, values in groups.items():
            summary[key]["giri_respinti"].extend(values["giri_respinti"])
        for session in pilot_sessions:
            fallback = first_level if first_level == last_level else UNKNOWN
            level = round_levels.get(session.get("giro"), fallback)
            values = summary[level, actual_model(session.get("modello_effettivo"))]
            values["attivo_s"].append(measure(session["attivo_s"]))
            if session["token"] != "NA":
                values["token"].append(measure(session["token"]))
    else:
        for key, values in groups.items():
            for field in ("attivo_s", "token", "giri_respinti"):
                summary[key][field].extend(values[field])


def comparable_times(rows):
    runs = defaultdict(lambda: defaultdict(list))
    for sample in rows:
        evidence = sample.get("evidenza", "")
        base = re.search(r"(?:^|\|)base=([a-fA-F0-9]{40}|[a-fA-F0-9]{64})(?:\||$)", evidence)
        criteria = re.search(r"(?:^|\|)criteri=([^|]+)", evidence)
        context = tuple(sample.get(field) for field in ("fase", "caso", "ambiente", "cache"))
        if not base or not criteria or any(v in (None, "", "NA", "ND", UNKNOWN) for v in context):
            continue
        time = measure(sample["attivo_s"])
        if time is not None:
            runs[(*context, base[1].lower(), tuple(sorted(criteria[1].split(","))))][sample["flusso"]].append(time)
    for flow in runs.values():
        if len(flow["fattoria"]) == len(flow["baseline"]) == 1:
            yield flow["fattoria"][0], flow["baseline"][0]


def row(writer, key, values, level='', model=''):
    durations = [total(values[field]) for field in FIELDS]
    tokens = values["token"]
    observed = [value for value in tokens if value is not None]
    writer.writerow([key, *(UNKNOWN if value is None else value for value in durations),
                     sum(observed) if observed else UNKNOWN, len(observed), len(tokens) - len(observed), level, model])


def label(value):
    return "-".join(re.findall(r"[\w]+", value.casefold()))[:96].rstrip("-")


def recurring_problems(tasks):
    problems = defaultdict(set)
    for task, (path, body) in tasks.items():
        section = ""
        for line_num, line in enumerate(body.splitlines(), 1):
            if line.startswith("## "):
                section = line[3:].strip()
            where = f"[{task}, riga {line_num}](../../{path}#L{line_num})"
            match = LOG.fullmatch(line) if section == "Log" else None
            event = match[2] if match else ""
            missing = re.match(r"preflight ko: manca (.+?)(?: — |$)", event)
            if missing:
                for probe in re.split(r"[\s,]+", missing[1]):
                    if probe:
                        problems["sonda", label(probe)].add(where)
            negative = re.match(r"review changes [a-fA-F0-9]+ — (.+)", event)
            if negative:
                round_match = re.match(r"giro ([0-9]+) —", negative[1])
                evidences = [negative[1]]
                if round_match:
                    round_number = int(round_match[1])
                    review = f"reviews/{task}/round-{round_number}.json"
                    try:
                        data = json.loads(git("show", f"{snapshot}:{review}", stderr=subprocess.DEVNULL))
                    except (ValueError, subprocess.CalledProcessError):
                        continue
                    evidences = [item["evidence"] for item in data.get("criteria", [])
                                 if isinstance(item, dict) and item.get("outcome") != "passato"
                                 and isinstance(item.get("evidence"), str)] if isinstance(data, dict) else []
                    where = f"[{task}, giro {round_number}](../../{review})"
                for evidence in evidences:
                    category = re.search(r"\bcategoria=([\w.-]+)", evidence)
                    key = label(category[1] if category else evidence)
                    if key:
                        problems["revisione", key].add(where)
            manual = re.search(r"(?:\bmanuale=([\w.-]+)|passo manuale:\s*(.+))",
                               line if section == "Note" else event)
            if manual:
                key = label(manual[1] or manual[2])
                if key:
                    problems["passo manuale", key].add(where)
    return {name: sorted(evidence) for name, evidence in problems.items() if len(evidence) >= 2}


def reuse_catalog():
    catalog = []
    project = Path.cwd()
    codex = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
    agent_dirs = ("agents", ".codex/agents", ".claude/agents", "scaffold/common/agents")
    for folder in agent_dirs:
        for path in sorted((project / folder).rglob("*")):
            if path.is_file() and path.suffix in (".md", ".toml"):
                name = str(path.relative_to(project))
                if not path.stem.lower().startswith("readme"):
                    catalog.append((name, path.stem, path, 0))
    skill_dirs = ((project / ".codex/skills", "Codex, progetto", 0),
                  (project / ".claude/skills", "Claude, progetto", 0),
                  (codex / "skills", "Codex", 1),
                  (Path.home() / ".claude/skills", "Claude", 1))
    for folder, origin, priority in skill_dirs:
        for path in sorted(folder.glob("*/SKILL.md")):
            name = path.parent.name
            catalog.append((f"{name} (skill {origin})", name, path, priority))
    items = {}
    for display, name, file, priority in catalog:
        try:
            with file.open(encoding="utf-8", errors="replace") as source:
                items[display] = (priority, label(name) + " " + source.read(4096).casefold())
        except OSError:
            continue
    team = project / "team.tsv"
    if team.is_file():
        with team.open(encoding="utf-8", newline="") as source:
            rows = csv.DictReader((line for line in source if line.strip() and not line.startswith("#")), delimiter="\t")
            for item in rows:
                name = item.get("membro")
                if name:
                    text = " ".join(str(item.get(key) or "")
                                    for key in ("membro", "ruolo", "profilo", "skill", "capacità"))
                    items[f"{name} (team.tsv)"] = (0, text.casefold())
    return items


def reuse_matches(key, catalog):
    words = {word for word in key.split("-") if len(word) >= 3}
    ranked = []
    for display, (priority, text) in catalog.items():
        tokens = set(re.findall(r"[\w]+", text.casefold()))
        score = len(words & tokens)
        if score:
            ranked.append((-score, priority, display))
    return [display for _, _, display in sorted(ranked)[:3]]


DRAFT_MARKER = "<!-- taskflow: retrospettiva in bozza -->"


def atomic_text(path, value):
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as output:
            temporary = Path(output.name)
            output.write(value)
        temporary.chmod(path.stat().st_mode & 0o777 if path.exists() else 0o644)
        temporary.replace(path)
    finally:
        if temporary is not None and temporary.exists():
            temporary.unlink()

def draft_report(content, tasks, comparisons):
    root = Path("docs/retrospettive")
    draft = root / f"{spec_id}.md"
    if draft.exists() and not draft.read_text(encoding="utf-8").startswith(DRAFT_MARKER):
        raise ValueError(f"{draft} contiene una retrospettiva redatta a mano")
    rows = list(csv.reader(io.StringIO(content), delimiter="\t"))
    metrics = ["| " + " | ".join(cell.replace("|", r"\|") for cell in row) + " |" for row in rows]
    metrics.insert(1, "| " + " | ".join("---" for _ in rows[0]) + " |")
    output = [DRAFT_MARKER, f"# Retrospettiva di {spec_id} (bozza)", "",
              f"Misure dallo snapshot Git {snapshot}. Tempi in secondi.", "", *metrics, "",
              "## Candidati di miglioramento", ""]
    problems = recurring_problems(tasks)
    catalog = reuse_catalog() if problems else {}
    decisions = Path("docs/decisioni.md")
    recorded = set(re.findall(r"\bretro:SPEC-[0-9]+:[\w-]+",
                   decisions.read_text(encoding="utf-8"))) if decisions.is_file() else set()
    if not problems:
        output.append("I log letti non contengono problemi ricorrenti.")
    for (kind, key), evidence in sorted(problems.items()):
        identifier = f"retro:{spec_id}:{label(kind)}-{key}"
        matches = reuse_matches(key, catalog)
        output.extend([f"### {kind.capitalize()} · {key}", "",
                       f"Riferimento per la decisione: {identifier}.",
                       "Stato: decisione registrata." if identifier in recorded else "Stato: aperta.",
                       "", *[f"- {item}" for item in evidence], ""])
        if matches:
            output.append("Riuso da verificare: " + ", ".join(matches) + ".")
            output.append("Se il riuso non copre il problema, valuta una nuova skill o un nuovo profilo.")
        else:
            output.append("Nessuna corrispondenza tra profili, skill installate e squadra. Valuta una nuova skill o un nuovo profilo.")
        output.append("")
    if comparisons:
        factory = sum(pair[0] for pair in comparisons)
        baseline = sum(pair[1] for pair in comparisons)
        if factory > baseline:
            output.extend(["## Soglia del livello base", "",
                           f"Il lavoro iniziato a livello base ha richiesto {factory} s attivi "
                           f"contro {baseline} s della baseline in {len(comparisons)} confronti comparabili.",
                           "Decisione aperta. Valutare una soglia più selettiva per assegnare il livello base.", ""])
    root.mkdir(parents=True, exist_ok=True)
    atomic_text(draft, "\n".join(output).rstrip() + "\n")
    index = root / "README.md"
    content = index.read_text(encoding="utf-8") if index.exists() else "# Retrospettive\n"
    if f"]({draft.name})" not in content:
        atomic_text(index, content.rstrip() + f"\n\n- [{spec_id}]({draft.name}) · bozza\n")
    print(f"Bozza aggiornata: {draft}")


def report():
    files = git("ls-tree", "-r", "--name-only", snapshot, "--", specs_dir, tasks_dir).splitlines()
    spec = next((path for path in files if path.startswith(f"{specs_dir}/{spec_id}-") and path.endswith(".md")), None)
    if spec is None:
        raise ValueError(f"spec non trovata: {spec_id}")
    tasks = {}
    for path in files:
        if path.startswith(f"{tasks_dir}/{spec_id}/"):
            match = re.fullmatch(r"(T-[0-9]+-[0-9]+)-.+\.md", path.rsplit("/", 1)[-1])
            if match:
                tasks[match[1]] = (path, git("show", f"{snapshot}:{path}"))
    pilot = pilot_metrics(tasks)
    buffer = io.StringIO() if mode == "draft" else sys.stdout
    writer = csv.writer(buffer, delimiter="\t", lineterminator="\n")
    writer.writerow(["task", *FIELDS, "token", "token_misure", "token_mancanti", "livello", "modello"])
    cycle = defaultdict(list)
    models = defaultdict(lambda: defaultdict(list))
    comparisons = []
    for task, (_, body) in sorted(tasks.items()):
        metrics, groups, round_levels, last_level = task_metrics(body)
        first_level = initial_level(body)
        collect_model_rows(models, groups, pilot[task]["sessioni"], round_levels, first_level, last_level)
        if first_level == "base":
            comparisons.extend(comparable_times(pilot[task]["confronti"]))
        metrics.update(pilot[task])
        if not metrics["coordinamento_s"]:
            metrics["coordinamento_s"].append(None)
        row(writer, task, metrics)
        for field in FIELDS + ("token",):
            if field != "coordinamento_s":
                cycle[field].extend(metrics[field])
    front_matter = git("show", f"{snapshot}:{spec}").split("---", 2)[1]
    frozen = re.search(r"^frozen_at: (\S+)", front_matter, re.MULTILINE)
    added = git("log", "--first-parent", "--diff-filter=A", "-1", "--format=%ct", snapshot, "--", spec).strip()
    if frozen or "status: draft" in front_matter:
        created = int(added) // 60 * 60 if added else None
        cycle["attesa_umana_s"].append(elapsed(created, timestamp(frozen[1]) if frozen else None))
    cycle_overhead = pilot["NA"]
    if cycle_overhead["coordinamento_s"]:
        shared = defaultdict(list, {field: [None] for field in TIMES})
        shared.update(cycle_overhead)
        row(writer, "COORDINAMENTO_CICLO", shared)
    cycle["coordinamento_s"] = [value for values in pilot.values() for value in values["coordinamento_s"]] or [None]
    cycle["token"].extend(cycle_overhead["token"])
    row(writer, "TOTALE", cycle)
    for (level, model), values in sorted(models.items()):
        if not any(values.values()):
            continue
        if not values["attivo_s"]:
            values["attivo_s"].append(None)
        for field in TIMES:
            if field != "attivo_s":
                values[field].append(None)
        row(writer, "LIVELLO_MODELLO", values, level, model)
    if mode == "draft":
        draft_report(buffer.getvalue(), tasks, comparisons)


try:
    report()
except (ValueError, OSError, subprocess.CalledProcessError) as error:
    sys.exit(f"retro: {error}")
PYRETRO
}

# Chiusa la spec (ultimo task integrato: done, o ready per una corsia futura) la bozza di retrospettiva
# nasce da sola, in un commit di metadati. Non blocca mai la chiusura già avvenuta.
_retro_apply() {
  if ! ( cmd_retro "$RETRO_SPEC" ) >&2; then
    info "Retrospettiva di $RETRO_SPEC non generata: esegui task.sh retro $RETRO_SPEC." >&2
    return 0
  fi
  git status --porcelain -- docs/retrospettive | awk '{print $2}'
}
retro_alla_chiusura() {
  local arg tid="" tf sf
  for arg in "$@"; do case "$arg" in T-[0-9]*-[0-9]*) tid="$arg"; break ;; esac; done
  # finish e release senza id risolvono il task corrente e lo lasciano in ID.
  [ -n "$tid" ] || tid="${ID:-}"
  [ -n "$tid" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  tf="$(task_file "$tid" 2>/dev/null)" || return 0
  RETRO_SPEC="$(fm_get "$tf" spec)"
  sf="$(spec_file "$RETRO_SPEC" 2>/dev/null)" || return 0
  case "$(fm_get "$sf" status)" in done|ready) ;; *) return 0 ;; esac
  [ "$(git rev-parse --abbrev-ref HEAD)" = "$STATE_BRANCH" ] || return 0
  [ ! -e "docs/retrospettive/$RETRO_SPEC.md" ] || return 0
  ( transact "retro($RETRO_SPEC): bozza alla chiusura" _retro_apply ) ||
    info "Retrospettiva di $RETRO_SPEC non generata: esegui task.sh retro $RETRO_SPEC."
}

# Brief di un task per worker o revisore: i campi che il flusso conosce, compreso il collegamento
# a una specifica esterna (external_spec:/external_id: di spec e task). Sola lettura: la fonte
# esterna non viene copiata né modificata, l'agente la apre dal percorso o dall'URL indicato.
cmd_brief() {
  local id="${1:-}" role="${2:-worker}" tf sf sid xs xi
  [[ "$id" =~ ^T-[0-9]+-[0-9]+$ ]] && case "$role" in worker|revisore) true ;; *) false ;; esac ||
    die "Uso: task.sh brief T-NNN-NN [worker|revisore]"
  tf="$(task_file "$id")"; sid="$(fm_get "$tf" spec)"; sf="$(spec_file "$sid")"
  echo "Ruolo: $role"
  echo "Task: $id — $(fm_get "$tf" title) (stato: $(fm_get "$tf" status))"
  echo "Spec congelata: $sid — $(fm_get "$sf" title) ($(state_path "$sf")${STATE_VIEW:+ sul ramo $STATE_BRANCH})"
  echo "Ramo: $(fm_get "$tf" branch)"
  echo "File autorizzati: $(awk '/^##[ \t]/{s=($0 ~ /^##[ \t]+File toccati/); next} s && /^- `/{x=$0; sub(/^- `/,"",x); sub(/`.*$/,"",x); printf "%s%s", (n++ ? ", " : ""), x}' "$tf")"
  xs="$(fm_get "$sf" external_spec)"; xi="$(fm_get "$sf" external_id)"
  if [ -n "$xs$xi" ]; then echo "Specifica esterna della spec: ${xi:+$xi }${xs}"; fi
  xs="$(fm_get "$tf" external_spec)"; xi="$(fm_get "$tf" external_id)"
  if [ -n "$xs$xi" ]; then echo "Specifica esterna del task: ${xi:+$xi }${xs}"; fi
  echo "Criteri:"
  awk '/^##[ \t]/{s=($0 ~ /^##[ \t]+Criteri di accettazione/); next} s && /^[ \t]*[-*+][ \t]+\[[ xX]\]/{print "  " $0}' "$tf"
}

usage() { cat <<EOF
Uso: tools/task.sh <comando>

  new-spec "Titolo"                     crea specs/SPEC-NNN-*.md (draft)
  new-task SPEC-NNN "Titolo" [--depends T-..,T-..]
  freeze SPEC-NNN [--target T]          congela la spec (commit su $BASE_BRANCH; push se PUSH=1);
                                        target futura o una versione: crea il ramo di corsia lane/SPEC-NNN-…
  available [--lane L | --all]          task prenotabili adesso (di default solo la corsia corrente)
  claim T-NNN-NN [--no-branch]          prenota (commit = lock; push e ramo da BRANCH_TEMPLATE se PUSH/BRANCHES=1)
  finish [T-NNN-NN] [--force]           CHIUDI TUTTO: commit+push, merge su $BASE_BRANCH, push, task done
  finish [T-NNN-NN] -- file…            (BRANCHES=0) committa solo quei file + spunte del task, task done
  pause [T-NNN-NN] "motivo" [--force]   sospendi: salva+pusha il ramo e libera il task
  pause [T-NNN-NN] "motivo" -- file…    (BRANCHES=0) committa quei file come WIP e libera il task
  release T-NNN-NN --done               (basso livello) chiude il task (dopo il merge su $BASE_BRANCH)
  release T-NNN-NN --suspend "motivo"   libera il task, il ramo resta per chi riprende
  lane-sync SPEC-NNN                    integra il ramo base nella corsia della spec
  promote SPEC-NNN --into <ramo>        promuove una corsia pronta in develop o release/*
  list [stato]  |  mine                 panoramica / i miei task
  board [--json]                        postazione: stato letto dal remoto (sola lettura)
  retro SPEC-NNN [--metrics] [--pilot <TSV>]  bozza di retrospettiva o metriche TSV
  adopt <ramo> T-NNN-NN                 collega a un task un ramo nato fuori dal flusso
  brief T-NNN-NN [worker|revisore]      brief del task: file, criteri, ramo e specifica esterna collegata
  check [--staged | --against <ref>]    validazioni (hook e CI)
  install-hooks [--force]               attiva il pre-commit (non sovrascrive un core.hooksPath altrove)

Modalità agentica (AGENTIC=1):
  worktree T-NNN-NN [percorso]          apre il task prenotato in un checkout separato (prima esegue il preflight;
                                        --skip-preflight "motivo" lo salta e registra il motivo)
  who-can T-NNN-NN [--mine]             membri di team.tsv che coprono requires: e level: del task (--mine: la tua squadra)
  preflight T-NNN-NN                    verifica che l'ambiente offra le capacità di requires: (esito nel log)
  submit [T-NNN-NN]                     pubblica il commit dalla worktree (push se PUSH=1)
  deliver T-NNN-NN <SHA> <owner> "nota"  registra il commit per la revisione dal ramo base
  review T-NNN-NN --report <file JSON>  registra referto e verdetto dal ramo base
  review T-NNN-NN <SHA> approve|changes "prove"   compatibilità prima di deliver
  block-check T-NNN-NN [--status] --env <ambiente> -- <comando>  esegue o verifica la prova condivisa
  block-check T-NNN-NN --abandon <ID esecuzione>                 chiude una prova interrotta
  deliver e review accettano --member <membro> e --model <modello effettivo>
  authorize-review T-NNN-NN "decisione"          registra la decisione umana per un giro ulteriore
  pause T-NNN-NN "motivo"               dal ramo base, dopo submit
  finish T-NNN-NN [--verify comando argomenti...]  integra lo SHA approvato sul ramo base; ripete le prove mirate sul merge
                                        (FINISH_MODE=pr: pubblica il merge su integra/T-NNN-NN e apre o aggiorna la PR
                                        verso il ramo base con gh api/glab api, senza push sul ramo base; task integrating)
  sync                                  PR unita → task done; PR chiusa senza merge → in-review (decisione in postazione)

Modalità (.taskflow): PUSH=$PUSH BRANCHES=$BRANCHES AGENTIC=$AGENTIC MAX_WORKERS=$MAX_WORKERS
Rami: stato su STATE_BRANCH=$STATE_BRANCH, codice integrato in BASE_BRANCH=$BASE_BRANCH (STATE_BRANCH vuoto = BASE_BRANCH)
Finish: FINISH_MODE=$FINISH_MODE (merge: push sul ramo base; pr: pull request verso il ramo base)
Hub: REPOS="nome=percorso-o-URL ..." (repo: <nome> nel task; BASE_BRANCH_<nome>, FINISH_MODE_<nome>; repo: hub nella spec)
     dalla worktree di un repo fratello: bash <hub>/tools/task.sh submit; deliver, review, finish e sync dall'hub
Rami: BRANCH_TEMPLATE=$BRANCH_TEMPLATE (segnaposto {prefix} {id} {slug} {spec} {date}; il task si ritrova dal campo branch:)
Owner: \$TASKFLOW_ME oppure persona/agente@macchina (TASKFLOW_PERSON, TASKFLOW_AGENT, TASKFLOW_MACHINE)
EOF
}

cmd="${1:-help}"; shift || true
validate_worker_cap
case "$FINISH_MODE" in merge|pr) ;; *) die "FINISH_MODE deve essere merge o pr (valore: '$FINISH_MODE')." ;; esac
if [ "$FINISH_MODE" = pr ]; then
  [ "$AGENTIC" = 1 ] || die "FINISH_MODE=pr richiede AGENTIC=1: la PR integra lo SHA approvato dalla revisione."
  [ "$PUSH" = 1 ] || die "FINISH_MODE=pr richiede PUSH=1: la PR vive sul remoto."
  state_split || die "FINISH_MODE=pr richiede STATE_BRANCH diverso da BASE_BRANCH (es. taskflow/state) per non pushare sul ramo base"
fi
# REPOS e impostazioni per repo (SPEC-015 RF-3): check le elenca tutte, gli altri comandi si fermano.
if [ "$cmd" != check ]; then msg="$(repos_errors)"; [ -z "$msg" ] || die "${msg%%$'\n'*}"; fi
if [ "$AGENTIC" = 1 ]; then
  [ "$BRANCHES" = 1 ] || die "AGENTIC=1 richiede BRANCHES=1."
  case "$PUSH" in 0|1) ;; *) die "AGENTIC=1 richiede PUSH=0 o PUSH=1." ;; esac
fi
if state_split && [ "$cmd" != check ]; then
  if msg="$(state_branch_error)"; then die "$msg"; fi
  [ "$BRANCHES" = 1 ] || die "STATE_BRANCH richiede BRANCHES=1: con un checkout condiviso stato e codice stanno sullo stesso ramo."
  # I comandi in lettura vedono lo stato del ramo di stato anche da worktree e rami di task.
  case "$cmd" in list|available|mine|submit|brief|who-can) state_view ;; esac
fi
case "$cmd" in
  block-check)
    cmd_block_check "$@"
    # --status e --abandon non chiudono nulla: restano senza scritture.
    case " $* " in *" --status "*|*" --abandon "*) ;; *) retro_alla_chiusura "$@" ;; esac ;;
  new-spec) cmd_new_spec "$@";; new-task) cmd_new_task "$@";; freeze) cmd_freeze "$@";;
  claim) cmd_claim "$@";; finish) cmd_finish "$@"; retro_alla_chiusura "$@";; pause) cmd_pause "$@";; release) cmd_release "$@"; retro_alla_chiusura "$@";; list) cmd_list "$@";; available) cmd_available "$@";;
  lane-sync) cmd_lane_sync "$@";;
  promote) cmd_promote "$@";;
  sync) cmd_sync "$@";;
  worktree) cmd_worktree "$@";; preflight) cmd_preflight "$@";; submit) cmd_submit "$@";; deliver) cmd_deliver "$@";; review) cmd_review "$@";; authorize-review) cmd_authorize_review "$@";;
  retro) cmd_retro "$@";;
  board) cmd_board "$@";; who-can) cmd_who_can "$@";; adopt) cmd_adopt "$@";; brief) cmd_brief "$@";; mine) cmd_mine;; check) cmd_check "$@";; install-hooks) cmd_install_hooks "$@";; *) usage;;
esac
