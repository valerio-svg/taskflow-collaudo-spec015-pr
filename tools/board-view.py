#!/usr/bin/env python3
"""board-view.py — la postazione in una pagina del browser. Sola lettura.

  python3 tools/board-view.py [--port N] [--every S] [--open] [cartella-progetto ...]

Mostra quello che `tools/task.sh board --json` sa di uno o più progetti: lavorabili, in corso,
in revisione, da correggere, bloccati con il motivo, decisioni che aspettano una persona, spec.
Lo stato viene dal remoto (lo legge task.sh), quindi include i colleghi su altre macchine.

Senza cartelle mostra il progetto in cui si trova questo script (tools/..). Ascolta solo su
127.0.0.1, risponde solo a GET e solo a richieste indirizzate a 127.0.0.1 o localhost.
Per guardarla da un'altra macchina: un tunnel ssh. Non ha pulsanti: prenotare, approvare e
integrare si fa con task.sh.

  /             la pagina, che si ricarica ogni --every secondi (20)
  /status.json  la stessa lettura come dati: una voce per cartella, con "data" o "error"

--every è un numero intero di secondi (1-3600). --port vale 4790; 0 prende una porta libera. La prima riga stampata è l'indirizzo.
--open apre il browser di questa macchina. Codici di uscita: 0 fermato, 1 non può ascoltare,
2 argomenti sbagliati.
"""
import argparse
import html
import json
import os
import re
import subprocess
import sys
import threading
import time
import webbrowser
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, urlsplit

HOST = "127.0.0.1"
SECTIONS = [
    ("in_corso", "In corso", "#60A5FA"),
    ("lavorabili", "Lavorabili adesso", "#4ADE80"),
    ("in_revisione", "In revisione", "#C084FC"),
    ("in_integrazione", "In integrazione (PR)", "#2DD4BF"),
    ("da_correggere", "Da correggere", "#FBBF24"),
    ("bloccati", "Bloccati", "#6B7280"),
    ("altro", "Stato non previsto", "#F87171"),
    ("fatti", "Fatti", "#9AA3B2"),
]
DECISION_TEXT = {
    "freeze": lambda d: "Congelare {} — {}".format(d.get("spec", ""), d.get("title", "")),
    "promote": lambda d: "Promuovere la corsia {} — {}".format(d.get("spec", ""), d.get("title", "")),
    "escalation": lambda d: "Escalation {} — {} giri respinti".format(d.get("task", ""), d.get("review_round", "")),
    "merge_main": lambda d: "Merge su main — {} commit in attesa".format(d.get("commits", "")),
    "pr_closed": lambda d: "PR chiusa senza merge {} — {}: finish di nuovo o nuova consegna".format(
        d.get("task", ""), d.get("pr_url") or "PR aperta a mano"),
}

CSS = """
body{margin:0;background:#0F1115;color:#E6E8EC;font:14px/1.45 Inter,system-ui,-apple-system,sans-serif}
.wrap{max-width:1440px;margin:0 auto;padding:24px 32px 48px;box-sizing:border-box}
.mono{font-family:'JetBrains Mono',ui-monospace,Menlo,monospace}
.muted{color:#9AA3B2}.small{font-size:12px}
header{display:flex;flex-wrap:wrap;justify-content:space-between;gap:12px 24px;border-bottom:1px solid #262B36;padding-bottom:14px;margin-bottom:18px}
h1{margin:0;font-size:24px}h2{margin:0 0 10px;font-size:15px}h3{margin:28px 0 12px;font-size:18px}
.meta{display:flex;flex-wrap:wrap;gap:6px 18px}
.kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:12px;margin-bottom:18px}
.card{background:#171A21;border:1px solid #262B36;border-radius:10px;padding:14px 16px}
.kpi b{display:block;font-size:28px}
.cols{display:flex;flex-wrap:wrap;gap:18px;align-items:flex-start}
.main{flex:999 1 560px;min-width:0;display:flex;flex-direction:column;gap:18px}
.side{flex:1 1 320px;min-width:0;display:flex;flex-direction:column;gap:18px}
.row{display:flex;flex-wrap:wrap;justify-content:space-between;gap:4px 16px;padding:9px 0;border-top:1px solid #262B36}
.pill{background:#1E293B;color:#BFDBFE;border-radius:999px;padding:2px 10px;font-size:12px}
.dot{display:inline-block;width:8px;height:8px;border-radius:4px;margin-right:8px}
.warn{background:#1F1A10;border-color:#5B4513}.warn h2{color:#FBBF24}
.err{background:#2A1215;border-color:#7F1D1D;color:#FECACA}
.bar{height:6px;background:#262B36;border-radius:3px}.bar i{display:block;height:6px;background:#60A5FA;border-radius:3px}
table{width:100%;border-collapse:collapse;font-size:13px}td,th{text-align:left;padding:6px 8px 6px 0;border-top:1px solid #262B36}
th{color:#9AA3B2;font-weight:500;border-top:0}
.scroll{overflow-x:auto}
"""


def e(value):
    """Ogni testo che viene dai task passa da qui: mai markup."""
    return html.escape("" if value is None else str(value), quote=True)


def command_output(*args):
    try:
        completed = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True,
                                   text=True, timeout=4, check=True)
        return completed.stdout
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def command_json(*args):
    result = command_output(*args)
    if result is not None:
        try:
            return json.loads(result)
        except ValueError:
            pass
    return None


def remote_project(remote):
    if "://" not in remote:
        match = re.fullmatch(r"(?:[^/@:]+@)?([A-Za-z0-9.-]+):([^:]+)", remote)
        if not match:
            return None, None
        host, project = match.groups()
    else:
        try:
            parts = urlsplit(remote)
            host, project = parts.hostname or "", parts.path.lstrip("/")
        except ValueError:
            return None, None
    project = project.rstrip("/").removesuffix(".git")
    if not re.fullmatch(r"[A-Za-z0-9.-]+", host) or not re.fullmatch(r"[\w.-]+(?:/[\w.-]+)+", project):
        return None, None
    return host.lower(), project


def ci_status(states):
    states = {state.lower() for state in states if isinstance(state, str) and state}
    if states & {"failure", "failed", "error", "cancelled", "canceled", "timed_out",
                 "action_required", "startup_failure", "stale"}:
        return "fallita"
    if states & {"pending", "queued", "in_progress", "running", "requested", "waiting",
                 "created", "preparing", "scheduled", "manual", "waiting_for_resource"}:
        return "in attesa"
    if "success" in states and states <= {"success", "neutral", "skipped"}:
        return "passata"
    if states and states <= {"neutral", "skipped"}:
        return "saltata"
    return "non disponibile"


def github_prs(host, project):
    result = command_json("gh", "pr", "list", "--repo", f"{host}/{project}", "--state", "open",
                          "--limit", "100", "--json",
                          "number,headRefName,headRefOid,isCrossRepository,isDraft,statusCheckRollup")
    if not isinstance(result, list):
        return None
    prs = []
    for pr in result:
        if not isinstance(pr, dict) or pr.get("isCrossRepository"):
            continue
        checks = pr.get("statusCheckRollup") or []
        states = [(check.get("conclusion") or check.get("state") or check.get("status"))
                  for check in checks if isinstance(check, dict)]
        prs.append((pr.get("headRefName"), pr.get("headRefOid"), pr.get("number"),
                    "bozza" if pr.get("isDraft") else "aperta", ci_status(states)))
    return prs


def gitlab_prs(host, project):
    endpoint = f"projects/{quote(project, safe='')}/merge_requests"
    command = ("glab", "api", "--hostname", host)
    result = command_json(*command, endpoint + "?state=opened&scope=all&per_page=100")
    if not isinstance(result, list):
        return None

    def request(row):
        number = row["iid"]
        details = command_json(*command, f"{endpoint}/{number}")
        details = details if isinstance(details, dict) else {}
        pipeline = details.get("head_pipeline") or {}
        state = pipeline.get("status") if isinstance(pipeline, dict) else None
        return (row.get("source_branch"), details.get("sha") or row.get("sha"), number,
                "bozza" if row.get("draft") or row.get("work_in_progress") else "aperta",
                ci_status([state]))

    valid = [row for row in result if isinstance(row, dict) and type(row.get("iid")) is int
             and row.get("source_project_id") == row.get("target_project_id")]
    with ThreadPoolExecutor(max_workers=10) as pool:
        return list(pool.map(request, valid))


def herdr_agents():
    result = command_json("herdr", "agent", "list")
    agents = result.get("result") if isinstance(result, dict) else None
    agents = agents.get("agents") if isinstance(agents, dict) else None
    if not isinstance(agents, list):
        return None
    worktrees = command_output("git", "worktree", "list", "--porcelain")
    if worktrees is None:
        return None
    by_path = {}
    for block in worktrees.strip().split("\n\n"):
        data = dict(line.split(" ", 1) for line in block.splitlines() if " " in line)
        if data.get("worktree") and data.get("branch", "").startswith("refs/heads/"):
            by_path[os.path.realpath(data["worktree"])] = data["branch"][len("refs/heads/"):]

    statuses = {"working": "lavora", "blocked": "bloccato", "idle": "fermo", "done": "fermo", "unknown": "sconosciuto"}
    rows = []
    for agent in agents:
        if not isinstance(agent, dict):
            continue
        location = agent.get("foreground_cwd") or agent.get("cwd")
        state = agent.get("agent_status")
        label = agent.get("agent")
        if not isinstance(location, str) or not os.path.isabs(location) or not isinstance(state, str):
            continue
        path = os.path.realpath(location)
        while path not in by_path:
            parent = os.path.dirname(path)
            if parent == path:
                break
            path = parent
        if path in by_path:
            rows.append((by_path[path], label, statuses.get(state, "sconosciuto")))
    return rows


def layer_row(*fields):
    # Le righe di trasporto non possono generare nuovi record nella board.
    if all(isinstance(field, (str, int)) and not re.search(r"[\x00-\x1f\x7f]", str(field))
           for field in fields):
        print("\t".join(map(str, fields)))


def layer_rows(remote, repo=""):
    """Righe X/P (PR e CI) del remoto; con repo, un repo fratello dell'hub: righe con il suo nome in coda, senza Herdr."""
    host, project = remote_project(remote)
    tag = (repo,) if repo else ()
    provider = None
    if host == "github.com" or (host and host.startswith("github.")):
        provider, collect_prs = "github", github_prs
    elif host == "gitlab.com" or (host and host.startswith("gitlab.")):
        provider, collect_prs = "gitlab", gitlab_prs
    if provider:
        prs = collect_prs(host, project)
        if prs is not None:
            layer_row("X", "prs", provider, *tag)
            for branch, sha, number, state, ci in prs:
                if type(number) is int and number > 0 and isinstance(sha, str) and re.fullmatch(r"[a-f0-9]{40,64}", sha):
                    layer_row("P", branch, sha, number, state, ci, *tag)
    if repo:
        return
    agents = herdr_agents()
    if agents is not None:
        layer_row("X", "herdr", "locale")
        for branch, label, state in sorted(set(row for row in agents if isinstance(row[1], str))):
            layer_row("H", branch, label, state)


def read_board(folder):
    script = os.path.join(folder, "tools", "task.sh")
    if not os.path.isfile(script):
        return {"folder": folder, "error": "tools/task.sh non trovato: il flusso non è installato qui"}
    try:
        out = subprocess.run(["bash", script, "board", "--json"], cwd=folder, capture_output=True,
                             text=True, timeout=60)
    except subprocess.TimeoutExpired:
        return {"folder": folder, "error": "task.sh board non ha risposto entro 60 secondi"}
    if out.returncode != 0:
        msg = (out.stderr or out.stdout).strip().splitlines()
        return {"folder": folder, "error": msg[-1] if msg else "task.sh board è fallito"}
    try:
        return {"folder": folder, "data": json.loads(out.stdout)}
    except ValueError:
        return {"folder": folder, "error": "task.sh board non ha restituito JSON (versione del flusso senza board?)"}


class Cache:
    """Una lettura per volta, al massimo una ogni `every` secondi: board fa un git fetch."""

    def __init__(self, folders, every):
        self.folders, self.every = folders, every
        self.lock, self.when, self.value = threading.Lock(), 0.0, None

    def get(self):
        with self.lock:
            if self.value is None or time.time() - self.when >= self.every:
                self.value = [read_board(f) for f in self.folders]
                self.when = time.time()
            return self.value


def task_line(t):
    bits = ['<div class="row"><div><span class="mono">{}</span> {}</div><div class="small muted">'.format(e(t.get("id")), e(t.get("title")))]
    extra = []
    if t.get("repo"):
        extra.append('<span class="pill mono">repo {}</span>'.format(e(t["repo"])))
    if t.get("owner"):
        extra.append('<span class="pill mono">{}</span>'.format(e(t["owner"])))
    if t.get("branch") and t.get("section") in ("in_corso", "in_revisione", "da_correggere"):
        head = t.get("branch_head") or {}
        state = "pubblicato" if head.get("published") else "non pubblicato"
        extra.append('<span class="mono">{}</span> · {}{}'.format(
            e(t["branch"]), state, (" · " + e(head.get("time"))) if head.get("time") else ""))
    for pr in t.get("prs", []):
        extra.append("{} #{} {} · CI {}".format(
            e("MR" if pr.get("provider") == "gitlab" else "PR"),
            e(pr.get("number")), e(pr.get("state")), e(pr.get("ci"))))
    integration = t.get("integration") or {}
    if t.get("section") == "in_integrazione" and integration:
        extra.append("PR {}{}".format(e(integration.get("pr_url") or "da aprire a mano"),
                                      " · unita, manca task.sh sync" if integration.get("merged") else ""))
    for agent in t.get("herdr_agents", []):
        extra.append("Herdr locale · {} {}".format(e(agent.get("agent")), e(agent.get("state"))))
    if t.get("review_round"):
        extra.append("giro {}".format(e(t["review_round"])))
    if t.get("blocked_by"):
        extra.append("aspetta {}".format(e(", ".join(t["blocked_by"]))))
    bits.append(" · ".join(extra) if extra else e(t.get("spec")))
    bits.append("</div></div>")
    return "".join(bits)


def render_project(entry):
    folder = entry["folder"]
    name = os.path.basename(os.path.abspath(folder)) or folder
    if "error" in entry:
        return '<h3>{}</h3><div class="card err">{}</div>'.format(e(name), e(entry["error"]))
    d = entry["data"]
    src = d.get("source", {})
    workers = d.get("workers") or {}
    tasks = d.get("tasks", [])
    by_id = {t.get("id"): t for t in tasks}
    out = ['<h3>{} <span class="small muted mono">{}</span></h3>'.format(e(name), e(folder))]
    meta = ['ramo <b class="mono">{}</b> ({})'.format(e(src.get("ref")), e(src.get("kind"))),
            "aggiornato {}".format(e(d.get("fetched_at") or "mai"))]
    # Ramo di stato separato (STATE_BRANCH): lo stato viene da source.ref, il codice si integra in base_ref.
    if src.get("base_ref") and src.get("base_ref") != src.get("ref"):
        meta[0] = 'stato da <b class="mono">{}</b> ({}), codice su <b class="mono">{}</b>'.format(
            e(src.get("ref")), e(src.get("kind")), e(src.get("base_ref")))
    meta.append('<span style="color:#F87171">● offline, ultima ref nota</span>' if d.get("offline")
                else '<span style="color:#4ADE80">● online</span>')
    layers = d.get("layers") or {}
    for kind, label in (("prs", "PR/CI"), ("herdr", "Herdr locale")):
        if kind in layers:
            meta.append("{} {}".format(label, "disponibile" if layers[kind].get("available") else "non disponibile"))
    if workers.get("agentic"):
        meta.append("worker {} su {}{}".format(e(workers.get("active")), e(workers.get("max")),
                                               " — nessuno slot libero" if workers.get("full") else ""))
    out.append('<div class="meta small muted" style="margin-bottom:12px">{}</div>'.format(" · ".join(meta)))

    sections = d.get("sections", {})
    out.append('<div class="kpis">')
    for key, label, color in SECTIONS[:6]:
        if key == "in_integrazione" and not sections.get(key):
            continue
        out.append('<div class="card kpi"><span class="small muted">{}</span><b style="color:{}">{}</b></div>'.format(
            e(label), color, len(sections.get(key, []))))
    out.append('<div class="card kpi"><span class="small muted">Decisioni tue</span><b>{}</b></div></div>'.format(
        len(d.get("decisions", []))))

    out.append('<div class="cols"><div class="main">')
    for key, label, color in SECTIONS:
        ids = sections.get(key, [])
        if not ids and key in ("altro", "fatti", "in_integrazione"):
            continue
        out.append('<section class="card"><h2><span class="dot" style="background:{}"></span>{} '
                   '<span class="muted small">· {}</span></h2>'.format(color, e(label), len(ids)))
        if not ids:
            out.append('<div class="muted">Nessuno.</div>')
        for tid in ids:
            if tid in by_id:
                out.append(task_line(by_id[tid]))
        out.append("</section>")
    out.append('</div><div class="side">')

    decisions = d.get("decisions", [])
    out.append('<section class="card warn"><h2>Decisioni tue</h2>')
    if not decisions:
        out.append('<div class="muted">Nessuna in attesa.</div>')
    for dec in decisions:
        text = DECISION_TEXT.get(dec.get("kind"), lambda x: json.dumps(x, ensure_ascii=False))(dec)
        out.append('<div class="row">{}</div>'.format(e(text)))
    out.append("</section>")

    repos = d.get("repos") or []
    if repos:
        out.append('<section class="card"><h2>Repo fratelli</h2>')
        for r in repos:
            prs = r.get("prs") or {}
            out.append('<div class="row"><span class="mono">{}</span><span class="muted small">{} · {} · PR/CI {}</span></div>'.format(
                e(r.get("name")), e(r.get("base_branch")), e(r.get("finish_mode")),
                e(prs.get("provider")) if prs.get("available") else "non disponibile"))
        out.append("</section>")

    out.append('<section class="card"><h2>Chi lavora</h2>')
    owners = {}
    for t in tasks:
        if t.get("section") in ("in_corso", "in_revisione", "da_correggere") and t.get("owner"):
            owners.setdefault(t["owner"], []).append(t.get("id"))
    if not owners:
        out.append('<div class="muted">Nessuno al lavoro.</div>')
    for owner in sorted(owners):
        out.append('<div class="row"><span class="mono">{}</span><span class="muted mono small">{}</span></div>'.format(
            e(owner), e(", ".join(owners[owner]))))
    out.append("</section>")

    out.append('<section class="card"><h2>Spec</h2>')
    for s in d.get("specs", []):
        total, done = s.get("tasks_total", 0) or 0, s.get("tasks_done", 0) or 0
        pct = int(100 * done / total) if total else 0
        out.append('<div class="row" style="display:block"><div style="display:flex;justify-content:space-between;gap:12px">'
                   '<span><span class="mono muted">{}</span> {} <span class="small muted">({}, {})</span></span>'
                   '<span class="mono muted" style="white-space:nowrap">{} / {}</span></div><div class="bar" style="margin-top:6px">'
                   '<i style="width:{}%"></i></div></div>'.format(
                       e(s.get("id")), e(s.get("title")), e(s.get("status")), e(s.get("lane")), done, total, pct))
    out.append("</section></div></div>")
    return "".join(out)


def render_page(entries, every):
    body = "".join(render_project(x) for x in entries)
    return ('<!doctype html><html lang="it"><head><meta charset="utf-8">'
            '<meta http-equiv="refresh" content="{every}"><meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>Postazione</title><style>{css}</style></head><body><div class="wrap">'
            '<header><div><div class="small muted" style="text-transform:uppercase;letter-spacing:.08em">Postazione</div>'
            '<h1>Stato dei progetti</h1></div><div class="small muted">sola lettura · si aggiorna ogni {every} s · '
            '{now}</div></header>{body}'
            '<p class="small muted" style="margin-top:28px">Prenotare, approvare e integrare si fa con '
            '<span class="mono">tools/task.sh</span>.</p></div></body></html>').format(
                every=int(every), css=CSS, body=body, now=e(time.strftime("%d/%m %H:%M:%S")))


def make_handler(cache, every):
    class Handler(BaseHTTPRequestHandler):
        server_version = "board-view"

        def log_message(self, fmt, *args):
            pass

        def _host_ok(self):
            host = (self.headers.get("Host") or "").rsplit(":", 1)[0].strip("[]")
            return host in (HOST, "localhost")

        def _send(self, code, ctype, body):
            data = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if not self._host_ok():
                return self._send(403, "text/plain; charset=utf-8", "Solo richieste a 127.0.0.1 o localhost.\n")
            path = self.path.split("?", 1)[0]
            if path == "/":
                return self._send(200, "text/html; charset=utf-8", render_page(cache.get(), every))
            if path == "/status.json":
                return self._send(200, "application/json; charset=utf-8", json.dumps(cache.get(), ensure_ascii=False))
            return self._send(404, "text/plain; charset=utf-8", "Non trovato.\n")

        def _refuse(self):
            self._send(405, "text/plain; charset=utf-8", "Sola lettura: solo GET.\n")

        do_POST = do_PUT = do_DELETE = do_PATCH = _refuse

    return Handler


def main(argv=None):
    parser = argparse.ArgumentParser(description="La postazione in una pagina del browser (sola lettura).")
    parser.add_argument("--port", type=int, default=4790)
    parser.add_argument("--every", type=int, default=20, help="secondi interi tra un aggiornamento e l'altro, da 1 a 3600 (20)")
    parser.add_argument("--open", action="store_true", help="apre il browser di questa macchina")
    parser.add_argument("folders", nargs="*")
    args = parser.parse_args(argv)
    if not (1 <= args.every <= 3600) or not (0 <= args.port <= 65535):
        parser.error("--every deve essere un intero fra 1 e 3600 e --port fra 0 e 65535")
    folders = args.folders or [os.path.dirname(os.path.dirname(os.path.abspath(__file__)))]
    folders = [os.path.abspath(f) for f in folders]
    try:
        server = ThreadingHTTPServer((HOST, args.port), make_handler(Cache(folders, args.every), args.every))
    except OSError as exc:
        print("Non posso ascoltare su {}:{}: {}".format(HOST, args.port, exc), file=sys.stderr)
        return 1
    url = "http://{}:{}/".format(HOST, server.server_address[1])
    print(url, flush=True)
    if args.open:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    if len(sys.argv) in (3, 4) and sys.argv[1] == "--layer-rows":
        layer_rows(*sys.argv[2:])
    else:
        sys.exit(main())
