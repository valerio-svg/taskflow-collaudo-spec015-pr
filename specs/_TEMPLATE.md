---
id: {{ID}}
title: {{TITLE}}
status: draft
author: {{AUTHOR}}
created_at: {{DATE}}
frozen_at:
amends:
target: corrente
lane_branch:
external_spec:
external_id:
---

# {{ID}} — {{TITLE}}

## 1. Requisito funzionale
Cosa deve poter fare l'utente / il sistema. Comportamenti osservabili, casi limite.

- RF-1:
- RF-2:

## 2. Struttura
Moduli, file, API, dati e dipendenze coinvolti. Schema o elenco.

## 3. Impatto sul codice
| Area / file | Nuovo / Modifica | Note |
|---|---|---|
| `path/del/file` | | |

Rischi, conflitti probabili con altri lavori, impatto su piattaforme, performance, compatibilità.

Con `external_spec:` (percorso o URL della specifica di origine: un ADR, un ticket, `.walden/specs/…`) ed
`external_id:` la spec può limitarsi ai criteri di accettazione e alla tabella dei task e rimandare all'esterno per il
resto. Il flusso mostra il collegamento a worker, revisore e postazione, ma non copia né modifica la fonte esterna.

## 4. Fuori scopo
Cosa NON fa questa spec.

## 5. Task
Generati con `tools/task.sh new-task {{ID}} "Titolo"` → `tasks/{{ID}}/`.
Atomici: un task = un ramo = una PR, chiudibile in ≤ 1 giorno, con criteri di accettazione verificabili.
