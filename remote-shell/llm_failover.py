#!/usr/bin/env python3
"""LLM-Modell-Failover fuer den Odroid: schaltet nur um, wenn das MODELL fehlt.

Abgrenzung (der Kern des Ganzen):
  * "Modell nicht verfuegbar"  -> umschalten. Der Lauf ist sonst verloren.
  * "Key ungueltig" (auth)     -> NICHT umschalten. Ein Modellwechsel wuerde
                                  genau das Problem verdecken, das am 2026-12-04
                                  den Chat still getoetet hat.
  * alles andere (Netz, 429)   -> nichts tun, spaeter erneut.

Geprueft wird mit dem 1-Token-Preflight des agent-servers
(/api/profiles/<name>/validate), nicht mit einer echten Conversation:
kostet ~1 s und keinen Token-Verbrauch.

Aufruf:
  failover.py            # entscheiden und anwenden
  failover.py --dry-run  # nur berichten
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ.get("OH_AGENT_BASE", "http://127.0.0.1:8000")
KEYFILE = os.environ.get("OH_KEYFILE", "/etc/openhands/llm-key")
PROFILES = [p for p in os.environ.get("OH_FAILOVER_PROFILES", "default,fast").split(",") if p]

# Reihenfolge = Praeferenz. Erster funktionierender gewinnt.
CHAIN = [m.strip() for m in os.environ.get(
    "OH_FAILOVER_CHAIN",
    "openhands/deepseek-v4-flash,openhands/deepseek-v4.1-flash",
).split(",") if m.strip()]

STATE = "/var/lib/llm-failover/state.json"
PROBE_NAME = "failoverprobe"


def log(msg):
    print("%s %s" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), msg))


def classify(err):
    """Fehlerart aus der validate-Antwort: auth | model | other | None."""
    if not err:
        return None
    etype = (err.get("type") or "").lower()
    msg = (err.get("message") or "").lower()
    if "authentication" in etype or "invalid api key" in msg or "token_not_found" in msg:
        return "auth"
    if "model" in msg and ("not available" in msg or "invalid" in msg):
        return "model"
    return "other"


def decide(current, results):
    """Reine Entscheidung: Zielmodell oder None (= bleiben).

    results: {modell: None (ok) | "auth" | "model" | "other"}
    """
    cur = results.get(current, "other")

    if cur is None:
        return None  # laeuft - kein Hin-und-Her
    if cur == "auth":
        return None  # Key kaputt: Modellwechsel wuerde das Problem verdecken
    if cur == "model":
        for cand in CHAIN:
            if cand != current and results.get(cand) is None:
                return cand
        return None
    return None  # unklar: abwarten


def api(method, path, body=None, timeout=40):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read() or b"{}")


def read_key():
    try:
        return open(KEYFILE).read().strip()
    except OSError:
        return ""


def validate(model, key):
    """1-Token-Preflight -> (ok, art, detail)."""
    body = {"llm": {"model": model, "api_key": key, "auth_type": "api_key"}}
    res = api("POST", "/api/profiles/%s/validate" % PROBE_NAME, body)
    if res.get("valid"):
        return True, None, ""
    err = res.get("error") or {}
    return False, classify(err), (err.get("message") or "")[:160]


def list_profiles():
    """Profil-Liste (der Einzelabruf /api/profiles/<name> liefert hier nicht)."""
    data = api("GET", "/api/profiles", timeout=20)
    return {p["name"]: p for p in data.get("profiles", [])}


def current_model(name):
    return list_profiles().get(name, {}).get("model")


def apply_model(name, model, key):
    """Nur Modell (und Key) setzen - die uebrigen Felder des Profils bleiben."""
    prof = list_profiles().get(name) or {}
    body = {"model": model, "auth_type": prof.get("auth_type") or "api_key"}
    if key:
        body["api_key"] = key
    api("POST", "/api/profiles/" + name, {"llm": body})
    return model


def main():
    dry = "--dry-run" in sys.argv
    key = read_key()
    if not key.startswith("sk-"):
        log("FEHLER: kein Key in %s" % KEYFILE)
        return 1

    model = current_model(PROFILES[0])
    if not model:
        log("FEHLER: Profil %s nicht lesbar" % PROFILES[0])
        return 1
    log("aktuell: %s" % model)

    results = {}
    for cand in [model] + [c for c in CHAIN if c != model]:
        ok, kind, detail = validate(cand, key)
        results[cand] = kind
        log("  %-40s %s" % (cand, "OK" if ok else (kind or "?")))
        if not ok and detail:
            log("    %s" % detail)

    target = decide(model, results)
    if target is None:
        if results.get(model) == "auth":
            log("KEY ABGELEHNT - kein Modellwechsel (wuerde das Problem verdecken).")
            return 1
        log("kein Wechsel noetig")
        return 0

    if dry:
        log("[dry-run] wuerde wechseln: %s -> %s" % (model, target))
        return 0

    for name in PROFILES:
        log("Profil %s -> %s" % (name, apply_model(name, target, key)))
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    with open(STATE, "w") as fh:
        json.dump({"from": model, "to": target, "ts": int(time.time())}, fh)
    log("umgeschaltet: %s -> %s" % (model, target))
    return 0


if __name__ == "__main__":
    sys.exit(main())
