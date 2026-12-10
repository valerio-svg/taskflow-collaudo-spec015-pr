# Flusso agentico con collaboratori remoti

Per una nuova installazione, usa `install.sh --agentic`. Per un progetto già configurato,
usa `install.sh --update --agentic`. Commit e push dell'aggiornamento sul ramo di integrazione
lo rendono disponibile agli altri cloni. La modalità richiede `PUSH=1`, `BRANCHES=1` e
l'accesso Git in scrittura al ramo di integrazione per chi prenota, registra i verdetti o integra.

## Riprendere da Git

Apri il repository al ramo di integrazione e allinea il clone quando lavori con un
remoto. Il file del task sul ramo di integrazione registra owner, ramo, stato,
`delivered_commit`, `approved_commit`, `review_round`, referto e log.
`TASKFLOW_ME` identifica l’operatore. I permessi si assegnano nel remoto Git
o tramite la separazione fra checkout di controllo e checkout di lavoro.

| Ruolo | Da leggere all’avvio | Risultato da lasciare |
|---|---|---|
| Specialista | `AGENTS.md`, `.taskflow`, spec pertinenti in `specs/`, `docs/decisioni.md` e, per un’evolutiva, `docs/retrospettive/README.md` e le schede collegate | Spec e task versionati, criteri osservabili e ripartizione delle prove. Prima del freeze collega ogni lezione pertinente a un criterio, al piano di test o a una decisione, citando la scheda e la sua evidenza. |
| Orchestratore | `bash tools/task.sh available`, `list` e `list in-review`, file dei task sotto `tasks/`, referti sotto `reviews/<task>/` e decisioni versionate | Ricostruisci dipendenze, prenotazioni, consegne e giri consumati. Prepara il brief, registra consegna e referto sul ramo base e integra lo SHA approvato. |
| Worker | Brief, spec congelata, file del task e worktree assegnata | Commit sul ramo del task, SHA completo pubblicato, esito delle prove mirate e verifiche rinviate al blocco. |
| Revisore | Brief, spec congelata, file del task, diff e worktree separata allo SHA consegnato | Referto JSON per criterio con evidenze indipendenti. Il profilo `agents/reviewer.md` nel sorgente della skill descrive la sequenza di verifica. |

Se un progetto nuovo è ancora privo di retrospettive, registralo nel brief
dell’evolutiva. Il freeze, la decisione su un giro oltre il budget e il merge su
`main` spettano a una persona abilitata. Un profilo di ruolo descrive
responsabilità e contesto tecnico. L’autorità deriva dai permessi operativi.

## Brief portabile fra client

Usa questo formato in testo semplice. Nel passaggio tra client, copia lo stesso
brief e apri il checkout indicato. I percorsi nella tabella dei ruoli e nel brief
sono relativi alla radice del progetto, quindi ogni macchina può risolverli dal
proprio clone. Quando cambia lo SHA, lo stato o il prossimo passo, ricostruisci
il brief leggendo il repository e il registro del task.

```text
Ruolo e profilo:
Repository e ramo d’integrazione:
Identità TASKFLOW_ME:
Membro assegnato da team.tsv (se usato):
Client scelto:
Modello richiesto (se esplicito):
Spec congelata e decisioni rilevanti:
Task, dipendenze e file autorizzati:
Ramo e checkout assegnato (percorso nel clone o della worktree):
SHA completo di partenza per il worker:
SHA completo della base per il diff e SHA consegnato per il revisore:
Giro atteso e referti precedenti (per una revisione):
Specifica esterna collegata (external_spec / external_id di spec e task, se presenti):
Criteri (ID, comportamento atteso, evidenza richiesta):
Verifiche del task (criterio, comando, ambiente, risultato atteso):
Verifiche di blocco (ID del task dedicato, comando o pipeline, stato):
Retrospettive pertinenti (scheda e criterio, prova o decisione aggiornata):
Esito del passaggio e prossimo passo:
```

L’orchestratore può compilare file, criteri, ramo e collegamento con
`bash tools/task.sh brief T-NNN-NN [worker|revisore]`.

Per prove di blocco non assegnate scrivi «nessuna verifica di blocco assegnata».
Se la spec indica una prova di blocco senza un task identificato, chiedi
all’orchestratore di indicarne l’ID prima di considerare la prova delegata.
Il worker esegue le prove mirate, il revisore le replica e l’orchestratore
accoda le prove ampie sul blocco integrato. Un check obbligatorio di blocco
fallito o mancante resta aperto per il gate verso `main`.

Scegli client e modello separatamente per ogni ruolo. Per esempio, apri Codex
o Claude Code nella stessa worktree assegnata e incolla lo stesso brief,
senza importare le chat. Se ometti il modello, usa il default del client.
Se il modello esplicito manca, chiedi una scelta prima dell’avvio. Nel report
del ruolo indica il modello effettivo quando il client lo comunica. Per il
worker va nella nota di consegna, per il revisore in `evidence` di un criterio
del referto. Quando il dato manca, scrivi «modello effettivo non disponibile».

## Preparare la retrospettiva del giro

Esegui `bash tools/task.sh retro SPEC-NNN` per aggiornare la bozza e
l’indice in `docs/retrospettive/`. Usa `--metrics` per leggere i tempi
in TSV e `--pilot <file TSV>` per aggiungere le misure del client.
La bozza cita i preflight falliti, le categorie di revisione e i passi
manuali ripetuti. In ogni rilievo del referto, il revisore aggiunge
`categoria=nome` al campo `evidence`. La stessa categoria aiuta a
raggruppare descrizioni diverse dello stesso problema. Registra i passi
manuali con `manuale=nome` nel log o nelle note del task. I candidati propongono prima il riuso di risorse pertinenti.
Registra una decisione in `docs/decisioni.md` citando il riferimento
riportato nella bozza. Per conservare una scheda curata a mano rimuovi il
commento iniziale che la identifica come bozza generata.

## Eseguire una verifica condivisa

Lo specialista assegna un task di verifica con `block_profile:` e le dipendenze
del blocco. Quando `task.sh available` lo mostra come lavorabile, l’orchestratore
esegue `task.sh block-check T-NNN-NN --env <ambiente> -- <comando>` dal ramo base.
Il comando registra l’esito sul task e può riusare una prova valida con gli
stessi input. Prima del merge umano verso `main`, esegui lo stesso comando
con `--status` per ogni verifica di blocco obbligatoria.

## Un task dall’apertura alla revisione

1. Dal checkout pulito del ramo base, l’orchestratore usa l’identità del writer
   per `bash tools/task.sh claim <task>` e
   `bash tools/task.sh worktree <task>` apre `../<repo>.worktrees/<task>`.
   Per usare un’altra cartella, passa il percorso dopo l’ID. Fornisce al worker il brief
   con SHA di partenza e file autorizzati. Per ogni task apre una sessione nuova.
2. Nella worktree, il worker esegue le prove assegnate, committa i file autorizzati
   e pubblica con `bash tools/task.sh submit <task>` da un checkout pulito.
   Restituisce SHA completo e nota. I metadati in `specs/`, `tasks/` e
   `.taskflow` si gestiscono dal ramo di integrazione.
3. Dal ramo base l’orchestratore registra la consegna e libera lo slot del worker.

   ```bash
   bash tools/task.sh deliver <task> <SHA> <owner> "Comandi eseguiti ed esiti"
   ```

4. L’orchestratore prepara una nuova sessione di revisione in un checkout separato
   allo SHA esatto e dà al revisore un’identità distinta dall’owner. Il revisore
   consulta spec, criteri e diff dalla base indicata. Riesegue le prove pertinenti
   in uno spazio di verifica temporaneo con il sorgente in sola lettura.
   Restituisce il referto, indicando per ogni criterio `passato`, `fallito` o
   `non verificabile`, con comando ed esito, evidenza osservata o motivo del blocco.
   Usa gli ID esistenti, oppure `AC-1`, `AC-2` e così via nell’ordine dei criteri
   per i task storici privi di ID. Usa lo schema `review-report.schema.json`
   nel progetto installato oppure `scaffold/common/review-report.schema.json`
   nel repository della skill. Il referto contiene `task`, `round`, `sha`, `reviewer`,
   `criteria` (con `id`, `outcome`, `evidence`) e `verdict`.
   Usa `approve` solo se tutti i criteri sono passati.
5. L’orchestratore importa il referto dal ramo base con
   `bash tools/task.sh review <task> --report <file-json>`.
   Se il task è `changes-requested`, una correzione richiede un nuovo `claim`
   e una nuova consegna. A budget esaurito, serve una decisione umana da
   registrare con `authorize-review <task> "decisione"`.
6. L’orchestratore integra sul ramo base con `bash tools/task.sh finish <task>`,
   con l’identità dell’owner richiesta dal comando. Se la punta del ramo è
   cambiata dopo l’approvazione, prepara una nuova consegna e revisione.
   A integrazione riuscita, `finish` rimuove la worktree locale del task se è
   pulita e accessibile. Se contiene modifiche o file locali, stampa il percorso
   e la conserva. Esegui `git worktree prune` solo dalla macchina che vede
   i percorsi effettivi delle worktree.
   Le prove di blocco si eseguono sul codice integrato secondo gli ID del brief.

## Passaggio di consegne

Il worker si ferma dopo aver fatto commit e `submit` dalla worktree. L'owner esegue
`bash tools/task.sh pause T-000-01 "verificato X, resta Y"` dal ramo base. Il collega
esegue `claim` e `worktree` dal suo clone e riparte dal ramo pubblicato. Il nuovo claim
azzera il verdetto precedente. Lavorare contemporaneamente è previsto su task indipendenti,
con una sola sessione che scrive per ramo.

## Avvio diretto e Herdr

Salva il brief portabile in un file di testo. Usa il checkout assegnato e la
stessa identità operativa su entrambi i percorsi. Dal ramo base usa
`task.sh who-can T-NNN-NN --mine` per scegliere un membro compatibile.
Il worker o revisore usa la propria identità e indica il nome della riga
nel `team.tsv` confermato del checkout.

```bash
TASKFLOW_ME=andrea/codex@mac bash tools/task-herdr.sh \
  /percorso/assoluto/T-000-01 worker-t00001 --member sviluppatore \
  --brief /percorso/brief.txt --direct
```

Nel repository che distribuisce la skill, usa il launcher in `scaffold/common/tools/task-herdr.sh`.
Nei progetti installati è disponibile il percorso dell’esempio.

Da un terminale gestito da Herdr usa lo stesso comando senza `--direct`.
Il launcher legge client e modello dal membro scelto e li scrive in testa al
brief insieme al nome del membro. Il valore `default` conserva il default del
client. Herdr crea un workspace nel checkout e inoltra lo stesso brief dopo
il rilevamento dell’agente. Herdr e `jq` servono solo in questa modalità.

In un IDE apri lo stesso checkout, incolla il brief e imposta client e
modello dalla stessa riga della squadra. Senza `team.tsv` puoi passare il client
in posizione dopo il nome della sessione e usare `--model` per sceglierlo.
Il launcher supporta `codex`, `claude`, `cursor` e `grok`.
Se avvio o invio falliscono in Herdr, usa il riferimento al pane mostrato
dall’errore per leggere l’output nativo del client. Un modello esplicito
rifiutato richiede una nuova scelta. Controlla se il client è ancora attivo
prima di riprovare, e riusa checkout e brief dalla prenotazione corrente.

L’avvio usa un checkout esistente. `blocked` e `done` in Herdr indicano lo stato
del client. Usa `bash tools/task.sh list` e il file del task sul ramo
d’integrazione per ricostruire prenotazione, consegna e verdetto. Un retry
dell’avvio continua dalla prenotazione esistente.

Per verificare i parametri senza credenziali usa `bash tests/test-herdr.sh`
dal repository della skill. Nel pilota con un terminale Herdr registra
`herdr --version`, i client disponibili nel `PATH` e l’esito di
`herdr agent list` e `herdr agent get <nome>` dopo ciascun avvio. Se il
rilevamento differisce fra client, registra lo stato e l’evidenza del pane.
La [guida ai comandi](https://herdr.dev/tui/docs/cli-reference/) descrive
avvio, rilevamento ed errori del socket.

Un progetto con ramo base protetto che accetta solo PR richiede un adattamento. Questa modalità
scrive sul ramo di integrazione per prenotazioni, verdetti e chiusure.

## Adottare il flusso in un progetto esistente

Il default non cambia: ogni adattamento è una riga o un file esplicito, e `bash tools/task.sh check` lo controlla.
Gli esempi sono stati eseguiti su un progetto di prova con `install.sh` di questa versione. `install.sh` sta nel repo
del flusso, non nel progetto: nei comandi sotto `/percorso/agentic-dev-workflow/install.sh` è il suo percorso, e il
progetto da adottare è la cartella corrente (`.`).

### Hook già configurati

`install.sh` legge `core.hooksPath` prima di cambiarlo. Se è vuoto o già `tools/hooks`, lo imposta. Se punta altrove
(`.githooks`, Husky, Lefthook…) non lo tocca e stampa la riga da aggiungere al pre-commit esistente:

```bash
bash /percorso/agentic-dev-workflow/install.sh --ci none .
# ⚠ core.hooksPath è già ".githooks": non lo cambio, per non disattivare i hook esistenti.
#   Aggiungi questa riga al pre-commit già in uso in .githooks:
#     bash tools/hooks/pre-commit || exit $?
#   Oppure rilancia con --hooks-path tools/hooks per forzare il cambio.
```

Per forzare il cambio, con una scelta esplicita: `bash /percorso/agentic-dev-workflow/install.sh --hooks-path tools/hooks .`.
Il percorso degli hook sta in `git config core.hooksPath`, non in `.taskflow`.

### Convenzioni dei rami

In `.taskflow` la riga `BRANCH_TEMPLATE` decide il nome del ramo al claim. Segnaposto: `{prefix}`, `{id}`, `{slug}`,
`{spec}`, `{date}`. Il default è `{prefix}{id}-{slug}`. Il template deve contenere `{id}` o `{slug}`, altrimenti `check`
lo rifiuta.

```bash
# .taskflow
BRANCH_TEMPLATE='feat/{id}-{slug}'
```

Con questa riga, `bash tools/task.sh claim T-000-01` crea `feat/T-000-01-checkout-carta`. Il task ritrova il suo ramo dal
campo `branch:` del file del task, non dal nome del ramo.

Il ramo di release si sceglie con l'installer, che lo scrive nella CI:
`bash /percorso/agentic-dev-workflow/install.sh --ci github --release-branch master .` fa partire la CI su
`[develop, master]`. Senza l'opzione, il nome viene da `origin/HEAD`, poi da `main` o `master` se esistono.

### Client aggiuntivi

I client noti sono `claude`, `codex`, `cursor` e `grok`, nella mappa `tools/clients.sh`. Un client del progetto va in
`tools/clients.local.sh`, che `install.sh --update` non tocca mai. Ogni voce ha nome, comando, flag del modello, modo del
prompt (oggi solo `arg`) e, facoltativo, un comando di ripiego:

```bash
# tools/clients.local.sh
client_define aider aider-cli --model arg
```

L'esempio usa `aider-cli` come comando fittizio: sostituiscilo con il comando reale del client. Poi il nome va in `team.tsv`
nella colonna `client` della riga del membro, oppure si passa come agente:

```bash
bash tools/task-herdr.sh "$PWD" revisore --member revisore --brief brief.txt --direct
bash tools/avvia.sh --ruolo revisore --agente aider --direct --brief brief.txt
```

`task.sh check` rifiuta un client assente dalla mappa e indica dove aggiungerlo. `-` o vuoto significa nessun client agente.
Il launcher passa il nome del client a Herdr con `--kind`: Herdr deve riconoscerlo. Prova prima con `--direct`.
Il profilo di ruolo non viene generato dal launcher. Per Claude Code e Codex i profili stanno in `.claude/agents/` e
`.codex/agents/`, se lo stack li installa; per un altro client va scritto nel formato di quel client.

### Spec esterne collegate

Spec e task accettano due campi facoltativi nel front matter, `external_spec` (percorso o URL della fonte) ed
`external_id`. Li scrivi nella spec del flusso e nel task del flusso, non nella fonte esterna: il flusso non copia né
modifica la fonte. Esempio nella spec `SPEC-000` e nel task `T-000-01`, con un ID proprio per il task:

```yaml
# specs/SPEC-000-pagamenti.md
external_spec: .walden/specs/pagamenti.md
external_id: WAL-12

# tasks/SPEC-000/T-000-01-checkout-carta.md
external_id: WAL-12-b
```

Il brief mostra i collegamenti della spec e del task:

```bash
bash tools/task.sh brief T-000-01 worker
# Specifica esterna della spec: WAL-12 .walden/specs/pagamenti.md
# Specifica esterna del task: WAL-12-b
```

### CLAUDE.md

Con `--no-claude-md`, `install.sh` non crea né modifica `CLAUDE.md`, per chi non usa Claude Code. Un `AGENTS.md` esistente
riceve comunque la sezione del flusso, una sola volta: `bash /percorso/agentic-dev-workflow/install.sh --no-claude-md .`.

### Verifica dell'adozione

```bash
bash tools/task.sh check    # validazioni, anche team.tsv e BRANCH_TEMPLATE
bash tools/task.sh mine     # i tuoi task in corso
```
