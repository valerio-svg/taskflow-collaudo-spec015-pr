# Flusso di sviluppo

Leggi [WORKFLOW.md](WORKFLOW.md) e la configurazione in `.taskflow`. Se `AGENTIC=1`,
usa il [flusso agentico](AGENTIC.md) e applica il ruolo assegnato dall'orchestratore.
Prima di modificare codice, verifica task, spec congelata e worktree. Registra
consegne e verdetti con gli strumenti del repository.


Per riprendere una fase agentica, usa la sezione del tuo ruolo e il brief
portabile in [AGENTIC.md](AGENTIC.md). Verifica task, checkout, SHA e prove
assegnate dai file versionati e dal registro Git. Quando prepari un’evolutiva,
parti dall’indice in `docs/retrospettive/README.md` e collega le lezioni
pertinenti a criteri, test o decisioni.
