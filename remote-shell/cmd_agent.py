#!/usr/bin/env python3
"""Odroid-Agent: empfaengt Befehle aus einer oder MEHREREN Sandboxes und fuehrt
sie NUR nach lokaler Bestaetigung aus.

Start (als root auf dem Odroid, in einem eigenen Terminal):
    export SANDBOX_TERM_TOKEN='<token>'
    python3 cmd_agent.py 'wss://work-2-<id>.prod-runtime.all-hands.dev/'

Mehrere Ziele gleichzeitig (z.B. mehrere Chats/Sandboxes):
    export SANDBOX_TERM_URLS='wss://work-2-aaa.../ wss://work-2-bbb.../'
    # oder eine Datei, eine URL pro Zeile:
    export SANDBOX_TERM_URLS_FILE=/etc/odroid-cmd-agent.urls
    python3 cmd_agent.py        # Ziele kommen aus $SANDBOX_TERM_URLS(_FILE)

Ein einzelnes Ziel via Argument/$SANDBOX_TERM_URL bleibt als Fallback erhalten.
Alle Ziele teilen sich die Token-Variable $SANDBOX_TERM_TOKEN.

Verhalten:
  - Verbindet AUSGEHEND zur Sandbox (NAT-agnostisch); je Ziel eigener Reconnect.
  - Bei jedem Befehl: Anzeige + Rueckfrage  ->  [y]=ja  [N]=nein  [a]=immer ja
  - Ctrl-C schaltet die Bestaetigungspflicht AUS/EIN (Pause-Modus).
  - Antwort (Exit-Code + Ausgabe) geht zurueck an die jeweilige Sandbox.
  - Optional eingeschraenkt: `--allowlist <datei>` (oder
    $CMD_AGENT_ALLOWLIST_FILE) laesst nur passende Befehle zu (fail closed).
  - Datei-Verben im selben cmd-Frame, auf $CMD_AGENT_FILE_ROOT eingesperrt
    (Default ~/odroid-channel-test):
        @read  test.txt
        @write test.txt <base64>

Voraussetzung:  apt install -y python3-websockets
"""
import asyncio
import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.parse

import websockets

import cmd_policy

AUTO = {"always": os.environ.get("CMD_AGENT_AUTO") == "1", "paused": False}
# Eingeschraenkter Modus: None = voller Shell-Zugriff (altes Verhalten),
# Liste = nur Befehle, die der Allowlist entsprechen (fail closed).
ALLOWLIST = None
FILE_ROOT = os.environ.get(
    "CMD_AGENT_FILE_ROOT", os.path.expanduser("~/odroid-channel-test"))
# Reconnect-Takt je Ziel. Frueher fest 5s: bei toten Registry-Zielen waren das
# ~12 Journalzeilen pro Ziel und Minute (Micro-SD-Schreiblast). 30s reicht,
# die Registry wird ohnehin alle $SANDBOX_TERM_REGISTRY_INTERVAL (Default 60s)
# neu geladen.
RECONNECT_SECS = int(os.environ.get("CMD_AGENT_RECONNECT_SECS", "30"))
# Tote Ziele: so viele 404 in Folge, dann so lange Pause (Sekunden).
DEAD_AFTER = int(os.environ.get("CMD_AGENT_DEAD_AFTER", "5"))
DEAD_TTL_S = int(os.environ.get("CMD_AGENT_DEAD_TTL_S", "3600"))


def ask_or_reject(cmd):
    """Bestaetigung wie bisher; bei Allowlist zusaetzlich die Policy."""
    if ALLOWLIST is not None:
        ok, why = cmd_policy.check_command(cmd, ALLOWLIST)
        if not ok:
            print(f"-> ABGELEHNT ({why}): {cmd}")
            return False
    return True


def tty_prompt(text):
    try:
        with open("/dev/tty", "w") as out, open("/dev/tty", "r") as inp:
            out.write(text)
            out.flush()
            return inp.readline().strip()
    except Exception:
        return ""


async def ask(cmd):
    loop = asyncio.get_running_loop()
    print("\n" + "=" * 60)
    print("BEFEHL AUS DER SANDBOX:")
    print("  " + cmd.replace("\n", "\n  "))
    print("=" * 60)
    if AUTO["always"] and not AUTO["paused"]:
        print("-> automatisch ausgefuehrt (immer-ja aktiv)")
        return True
    ans = await loop.run_in_executor(None, tty_prompt, "Ausfuehren? [y]=ja  [a]=immer ja  [N]=nein : ")
    ans = ans.lower()
    if ans in ("a", "always", "immer"):
        AUTO["always"] = True
        return True
    return ans in ("y", "yes", "j", "ja")


async def run_cmd(cmd, conn, timeout=1800):
    """Fuehrt den Befehl aus und schickt die Ausgabe LIVE zurueck (Fortschritt)."""
    try:
        p = await asyncio.create_subprocess_shell(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
        )
    except Exception as exc:  # noqa: BLE001
        return {"code": None, "out": f"AUSFUEHRUNGSFEHLER: {exc}"}

    acc = []
    buf = b""

    async def stream(text):
        try:
            if conn.ws is not None:
                await conn.ws.send(json.dumps({"type": "progress", "id": conn.cid, "chunk": text}))
        except Exception:
            pass

    async def pump():
        nonlocal buf
        while True:
            chunk = await p.stdout.read(4096)
            if not chunk:
                break
            acc.append(chunk.decode(errors="replace"))
            buf += chunk
            while True:
                i = min([x for x in (buf.find(b"\n"), buf.find(b"\r")) if x >= 0] or [-1])
                if i < 0:
                    break
                line, buf = buf[:i + 1], buf[i + 1:]
                await stream(line.decode(errors="replace"))
        if buf:
            await stream(buf.decode(errors="replace"))

    try:
        await asyncio.wait_for(pump(), timeout=timeout)
    except asyncio.TimeoutError:
        p.kill()
        await stream("\n[TIMEOUT]\n")
        return {"code": None, "out": "".join(acc) + "TIMEOUT"}
    await p.wait()
    return {"code": p.returncode, "out": "".join(acc)}


def on_sigint(_sig, _frm):
    AUTO["paused"] = not AUTO["paused"]
    state = "AUS (Bestaetigung aus)" if AUTO["paused"] else "EIN (Bestaetigung noetig)"
    print(f"\n[Ctrl-C] Bestaetigungspflicht jetzt: {state}")


class Conn:
    """Eine Verbindung zu einer Sandbox."""

    def __init__(self, url):
        self.url = url
        self.ws = None
        self.cid = None
        # Tote Ziele (HTTP 404 = Sandbox existiert nicht) nicht ewig abklopfen.
        self.dead_count = 0
        self.dead_until = 0.0


def redact(text):
    """Token in Log-/Fehlertexten unkenntlich machen (URLs landen im Journal)."""
    return re.sub(r"(token=)[^&\s]+", r"\1***", str(text))


async def session(conn, token):
    q = urllib.parse.urlparse(conn.url)
    path = q.path.rstrip("/") + "/agent"
    query = urllib.parse.parse_qs(q.query)
    query["token"] = [token]
    full = q._replace(path=path, query=urllib.parse.urlencode(query, doseq=True)).geturl()
    async with websockets.connect(full, max_size=None, open_timeout=15) as ws:
        conn.ws = ws
        print(f"verbunden: {full.split('?')[0]}  (warte auf Befehle ...)")
        await ws.send(json.dumps({"type": "ready"}))
        async for message in ws:
            try:
                msg = json.loads(message)
            except ValueError:
                continue
            if msg.get("type") != "cmd":
                continue
            cid, cmd = msg.get("id"), msg.get("cmd", "")
            conn.cid = cid
            # Shutdown-/Abschalt-Sperre: NIE als Shell ausfuehren; Herkunft loggen.
            block = cmd_policy.shutdown_hit(cmd)
            if block:
                herkunft = f"{redact(conn.url)} id={cid} cmd={cmd!r} muster={block}"
                try:
                    with open("/var/log/esp32-channel-shutdown.log", "a") as lf:
                        lf.write(f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')}"
                                 f" SHUTDOWN-BLOCK {herkunft}\n")
                except OSError:
                    pass
                print(f"BLOCKIERT shutdown: {herkunft}")
                res = {"type": "result", "id": cid, "code": 126,
                       "out": f"BLOCKIERT: shutdown-/Abschalt-Befehle deaktiviert "
                              f"(Muster {block}). Versuch protokolliert."}
                await ws.send(json.dumps(res))
                continue
            is_file_op = cmd_policy.parse_file_op(cmd)[0] is not None
            if is_file_op:
                # @read/@write laufen NIE als Shell; der Agent sperrt sie auf
                # FILE_ROOT ein (siehe cmd_policy.resolve_scoped).
                res = cmd_policy.file_op(cmd, FILE_ROOT) if await ask(cmd) else \
                    {"code": -1, "out": "ABGELEHNT (keine Bestaetigung)"}
            elif await ask(cmd) and ask_or_reject(cmd):
                res = await run_cmd(cmd, conn)
            else:
                print("-> ABGELEHNT")
                res = {"code": -1, "out": "ABGELEHNT (keine Bestaetigung/Policy)"}
            res.update({"type": "result", "id": cid})
            await ws.send(json.dumps(res))
            conn.cid = None


async def run_target(conn, token):
    """Haelt genau ein Ziel dauerhaft verbunden (eigener Reconnect/Backoff)."""
    last_msg = None
    while True:
        if conn.dead_until > time.time():
            return  # Ziel ist tot (404) - erst nach der Sperre wieder probieren
        try:
            await session(conn, token)
            conn.dead_count = 0
        except Exception as exc:  # noqa: BLE001
            msg = f"[{redact(conn.url)}] {redact(exc)} - neuer Versuch in {RECONNECT_SECS}s ..."
            # Nur bei geaendertem Fehler loggen: tote Ziele spammten sonst das
            # Journal (und damit die Micro SD) im Sekundentakt.
            if msg != last_msg:
                print(msg)
                last_msg = msg
            if "404" in str(exc):
                conn.dead_count += 1
                if conn.dead_count >= DEAD_AFTER:
                    conn.dead_until = time.time() + DEAD_TTL_S
                    print("[%s] Ziel antwortet %dx mit 404 (Sandbox existiert "
                          "nicht) - %d min stillgelegt."
                          % (redact(conn.url), conn.dead_count, DEAD_TTL_S // 60))
        finally:
            conn.ws = None
        await asyncio.sleep(RECONNECT_SECS)


def ws_url(url):
    """http(s):// -> ws(s):// (Registry/URL-Dateien sind oft als https notiert)."""
    url = (url or "").strip()
    if url.startswith("https://"):
        url = "wss://" + url[len("https://"):]
    elif url.startswith("http://"):
        url = "ws://" + url[len("http://"):]
    if url and not url.endswith("/"):
        url += "/"
    return url


def read_targets():
    """-> (urls, authoritative)

    authoritative=True, wenn die Registry geantwortet hat: dann gilt NUR ihre
    Liste (plus explizit gesetzte $SANDBOX_TERM_URLS), damit abgelaufene
    Tunnel-URLs nicht ewig weiterversucht werden. Ohne Registry-Antwort gilt
    die lokale Datei/Argument (Fallback).
    """
    explicit = []
    for part in re.split(r"[,\s]+", os.environ.get("SANDBOX_TERM_URLS", "")):
        if part.strip():
            explicit.append(part.strip())

    registry = read_registry()
    if registry:
        urls, authoritative = explicit + registry, True
    else:
        urls, authoritative = list(explicit), False
        path = os.environ.get("SANDBOX_TERM_URLS_FILE", "")
        if path and os.path.exists(path):
            for line in open(path):
                line = line.strip()
                if line and not line.startswith("#"):
                    urls.append(line)
        single = (sys.argv[1] if len(sys.argv) > 1 else "") or \
            os.environ.get("SANDBOX_TERM_URL", "")
        if single:
            urls.append(single)

    seen, out = set(), []
    for u in urls:
        u = ws_url(u)
        if not u or not u.startswith(("ws://", "wss://")):
            continue
        if u not in seen:
            seen.add(u)
            out.append(u)
    return out, authoritative


def read_registry():
    """Sandbox-URLs aus dem GitHub-Register lesen (oeffentlich, ohne Token).
    $SANDBOX_TERM_REGISTRY = Roh-URL, z.B.
      https://raw.githubusercontent.com/<owner>/<repo>/main/remote-shell/memory/sandboxes.json
    Fehler werden still ignoriert (Kanal darf nie an der Registry scheitern)."""
    src = os.environ.get("SANDBOX_TERM_REGISTRY", "")
    if not src:
        return []
    # Cache-Buster: raw.githubusercontent.com cached max-age=300; mit einem
    # wechselnden Query-Parameter holt jeder Poll den echten Stand (Failover
    # in ~60 s statt bis zu 5 min).
    if "?" not in src:
        src = f"{src}?t={int(time.time())}"
    try:
        import urllib.request
        with urllib.request.urlopen(src, timeout=15) as r:
            data = json.loads(r.read())
        return [v["url"] for v in (data.get("sandboxes") or {}).values() if v.get("url")]
    except Exception as exc:  # noqa: BLE001
        print(f"[registry] nicht lesbar: {exc}")
        return []


def _take_option(name):
    """Option + Wert aus sys.argv entfernen (der Rest bleibt Ziel-URL/Argument)."""
    if name in sys.argv:
        i = sys.argv.index(name)
        if i + 1 < len(sys.argv):
            value = sys.argv[i + 1]
            del sys.argv[i:i + 2]
            return value
        del sys.argv[i]
    return ""


async def main():
    global ALLOWLIST
    allow = _take_option("--allowlist") or os.environ.get("CMD_AGENT_ALLOWLIST_FILE", "")
    if allow:
        with open(allow) as fh:
            ALLOWLIST = cmd_policy.load_allowlist(fh.read())
        print(f"Allowlist aktiv ({len(ALLOWLIST)} Muster), Datei-Root: {FILE_ROOT}")
    token = os.environ.get("SANDBOX_TERM_TOKEN", "")
    if not token:
        raise SystemExit("SANDBOX_TERM_TOKEN nicht gesetzt.")
    signal.signal(signal.SIGINT, on_sigint)

    # Erststart: falls gar keine Ziele bekannt sind, ist das ein Fehler.
    initial, _ = read_targets()
    if not initial:
        raise SystemExit(
            "Kein Ziel. Aufruf: cmd_agent.py 'wss://work-<n>-<id>.prod-runtime.all-hands.dev/'"
            "  (oder $SANDBOX_TERM_URL / $SANDBOX_TERM_URLS / $SANDBOX_TERM_URLS_FILE"
            " / $SANDBOX_TERM_REGISTRY setzen)"
        )
    print(f"Ziele beim Start ({len(initial)}): " + ", ".join(u.split('?')[0] for u in initial))

    conns = {}      # url -> Conn
    tasks = {}      # url -> asyncio.Task

    async def ensure(u):
        if u in tasks and not tasks[u].done():
            return
        c = conns.get(u) or Conn(u)
        conns[u] = c
        tasks[u] = asyncio.create_task(run_target(c, token))

    for u in initial:
        await ensure(u)

    # Regelmaessig das Register neu lesen -> neue Sandboxes automatisch.
    interval = int(os.environ.get("SANDBOX_TERM_REGISTRY_INTERVAL", "60"))
    while True:
        await asyncio.sleep(interval)
        targets, authoritative = read_targets()
        for u in targets:
            await ensure(u)
        if authoritative:
            # Abgelaufene Tunnel-URLs nicht ewig weiterprobieren.
            for u, task in list(tasks.items()):
                if u not in targets:
                    task.cancel()
                    tasks.pop(u, None)
                    conns.pop(u, None)


if __name__ == "__main__":
    asyncio.run(main())
