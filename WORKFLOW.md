# Flusso di lavoro: Spec → Freeze → Task

Regola d'oro: **nessuno sviluppa senza una spec congelata e un task prenotato da sé.**
Tutto passa da `tools/task.sh` (su Windows: Git Bash).

Con `AGENTIC=1`, segui [il flusso agentico](AGENTIC.md) per prenotazione, worktree, consegna, revisione e chiusura.

## Rami
- `main` — release stabili.
- `develop` — integrazione. Qui vivono anche le prenotazioni dei task (commit di metadati).
- `task/T-NNN-NN-slug` — un ramo per task, PR verso `develop`.

### Modalità locale (più agenti nella stessa cartella)
Se `.taskflow` ha `PUSH=0` e `BRANCHES=0` (installazione con `--local`):
- `freeze`, `claim`, `finish`, `pause`, `release` fanno **solo commit locali** su `develop`: niente push automatici,
  niente pipeline a ogni prenotazione. Due operazioni contemporanee sono serializzate da `.git/taskflow.lock`:
  se due agenti prenotano lo stesso task, il secondo si ferma. **Si pusha quando si vuole.**
- Niente rami: si lavora tutti su `develop`. Il lock sui file sono i "File toccati" del task + le dipendenze.
- Ogni agente usa un suo nome owner: `export TASKFLOW_ME=claude-code` (o `codex`, `andrea`…).
- Chiudere: `task.sh finish T-NNN-NN -- file1 file2` → committa **solo** quei file (+ le spunte nel file del task) e chiude.
  Sospendere: `task.sh pause T-NNN-NN "motivo" -- file…`.
- Mai `git add -A`, `git add .`, `git commit -a`, `git stash`, `git checkout -- .`, `git reset --hard`: tocchi il lavoro dell'altro agente.

## Ciclo

```
 1. SPEC (draft)        task.sh new-spec "Titolo"           → specs/SPEC-NNN-*.md
    compila: requisito funzionale · struttura · impatto sul codice · fuori scopo
 2. TASK                task.sh new-task SPEC-NNN "Titolo" [--depends T-..]
    atomici: 1 task = 1 ramo = 1 PR, criteri di accettazione verificabili (vedi «Task atomici e parallelizzabili»)
    → commit + push della spec in draft, revisione dei colleghi
 3. FREEZE              task.sh freeze SPEC-NNN             (push su develop)
    da qui la spec NON si modifica: hook e CI lo bloccano.
    Cambiano i requisiti? → nuova spec con `amends: SPEC-NNN`.
 4. PRENOTA             task.sh available ; task.sh claim T-NNN-NN
    push immediato su develop = lock. Se un collega l'ha preso un attimo prima,
    il push viene rifiutato e lo script si ferma: scegline un altro.
    Crea e ti sposta sul ramo task/…
 5. SVILUPPA            commit sul ramo quando vuoi
 6. RILASCIA            un solo comando, da qualunque punto del ramo task:
    a) finito:   task.sh finish            (commit + push + merge su develop + push + task done)
    b) ti fermi: task.sh pause "motivo"    (salva+pusha il ramo, libera il task)
       il task torna prenotabile; chi lo riprende con `claim` ritrova il tuo ramo.
    Quando tutti i task sono done la spec passa da sola a `done`.
```

## Evolutive per una versione futura

In modalità agentica, congela con `bash tools/task.sh freeze SPEC-NNN --target futura`
quando l’analisi è pronta e la versione è ancora da decidere. Per una versione
già identificata usa il suo nome come target. Dal ramo base, `available --lane futura`
mostra i task parcheggiati. Quando decidi di svilupparli, prenotazione e revisione
seguono il flusso agentico. `finish` integra il codice approvato in `lane/…` e
aggiorna lo stato dei task su `develop`. Chiusi tutti i task, la spec è `ready`.

Quando la versione è decisa, l’orchestratore esegue
`bash tools/task.sh lane-sync SPEC-NNN` dal ramo base aggiornato. Se il merge
segnala conflitti, risolvili sulla corsia e ripeti il controllo. Una persona
abilitata esegue `bash tools/task.sh promote SPEC-NNN --into develop` (oppure
`--into release/<versione>`). Con tutti i task chiusi e la corsia allineata,
il comando integra l’intera evolutiva in un merge e registra la spec come
`done` con target `corrente`. La promozione verso un ramo `release/…` lascia
il codice su quel ramo e aggiorna in `develop` lo stato della spec.

## Task atomici e parallelizzabili
Un task piccolo si prenota, si sviluppa e si rivede in fretta, e non blocca i colleghi.
- **Dimensione**: 1–2 file applicativi logici per task, con effort breve (≤ 10–15 minuti dove possibile).
  Se servono più file o più tempo, spezza il lavoro in più task.
- **File disgiunti**: progetta i task di una spec in modo che gli elenchi di "File toccati" non si sovrappongano,
  così colleghi e agenti lavorano in parallelo senza conflitti. Se due task devono toccare lo stesso file,
  dichiara la dipendenza con `--depends` e integrali in sequenza.
- **Test in file dedicati**: metti i test nuovi in un file proprio (es. `tests/test-<tema>.sh`) invece di
  accodarli sempre alla stessa suite monolitica: è il punto in cui i task paralleli confliggono più spesso.

## Stati
| Spec | significato | Task | significato |
|---|---|---|---|
| `draft` | in scrittura, modificabile | `todo` | libero |
| `frozen` | congelata, task prenotabili | `in-progress` | prenotato (owner, branch, claimed_at) |
| `done` | tutti i task chiusi | `suspended` | lasciato a metà, libero, il ramo esiste |
| | | `done` | chiuso |

Il blocco `## Log` di ogni task tiene la storia di claim / sospensioni / chiusure.

## Tre configurazioni: dove vive lo stato e dove si integra il codice

Il default non cambia. Le altre due si attivano solo in `.taskflow` (SPEC-015).

### 1. Mono-repo (default)
Stato e codice sullo stesso repo; `claim`, `deliver` e `finish` fanno push su `develop`.
```
BASE_BRANCH=develop
REMOTE=origin
BRANCH_PREFIX=task/
PUSH=1
BRANCHES=1
AGENTIC=1
```

### 2. Ramo base protetto (solo PR approvate)
`develop` accetta soltanto pull request. Lo stato del flusso (claim, consegne, referti, chiusure) va su un ramo
separato, `STATE_BRANCH`, che nessuna protezione blocca; il codice arriva su `develop` con una PR aperta da `finish`.
Installazione: `bash install.sh --agentic --state-branch taskflow/state --finish-mode pr --base develop /percorso`.
```
BASE_BRANCH=develop
STATE_BRANCH=taskflow/state
FINISH_MODE=pr
PUSH=1
BRANCHES=1
AGENTIC=1
```
- `STATE_BRANCH` deve essere diverso dal ramo base (evita `main`, `master`, `lane/`). Il primo comando di stato lo crea
  dal ramo base; finché non esiste `check` lo segnala.
- `finish` non pusha su `develop`: pubblica il ramo `integra/…` con lo SHA approvato e apre la PR via `gh`/`glab`.
  Senza `gh`/`glab` stampa l'URL da aprire a mano. Il task passa a `integrating` con il link della PR.
- PR unita → `task.sh sync` (o `board`/`block-check`) porta il task a `done` sul ramo di stato.
  PR chiusa senza merge → il task torna `in-review` con una decisione in postazione.
- Il merge della PR resta una decisione umana o della CI del progetto.

### 3. Hub con repository fratelli
Spec, task, referti e postazione stanno in un repo hub; il codice sta in uno o più repo fratelli.
```
BASE_BRANCH=develop
AGENTIC=1
REPOS="mobile=../app-mobile web=git@github.com:org/web.git"
BASE_BRANCH_mobile=main
FINISH_MODE_web=pr
```
- `REPOS` è `nome=percorso-o-URL`; il nome ha lettere, cifre e `_`, e non può essere `hub`. Richiede `AGENTIC=1`.
- Ogni task dichiara `repo: <nome>` nel front matter. Una spec con `repo: hub` indica che i suoi task senza `repo:`
  sono dell'hub. In un hub, un task senza `repo:` è segnalato da `check`.
- `BASE_BRANCH_<nome>` e `FINISH_MODE_<nome>` valgono per quel repo; senza, valgono `BASE_BRANCH` e `FINISH_MODE`.
- `worktree` apre il checkout del repo del task (clone locale se manca); `submit`, `deliver`, `review` e `finish`
  operano su rami e SHA di quel repo. Dallo stesso fratello si lancia sempre `tools/task.sh` dell'hub.
- `list`, `board` e `board --json` hanno la colonna/campo `repo`.
- Le configurazioni si combinano: un hub con `STATE_BRANCH` e `FINISH_MODE=pr`.

## Comandi utili
```bash
tools/task.sh install-hooks     # una volta per clone: attiva il pre-commit
tools/task.sh list [stato]      # panoramica
tools/task.sh mine              # i miei task in corso
tools/task.sh check             # validazioni (le fa anche la CI)
```

## Regole
- Non modificare a mano `status/owner/claimed_at/branch`: usa lo script.
- Non lavorare su un task che `list` mostra in-progress di un altro. `--force` solo se concordato (es. collega assente).
- Un task tocca solo i file elencati in "File toccati"; se serve altro, parlane o apri un task nuovo.
- Task atomici: 1–2 file applicativi logici, ≤ 10–15 minuti, file disgiunti dai task paralleli, test nuovi in file dedicati.
- Ogni commit sul ramo: `T-NNN-NN: descrizione`.
