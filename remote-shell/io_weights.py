#!/usr/bin/env python3
"""Setzt IOWeight fuer die lauten Dienste - nur absenken, nie anheben.

Prinzip: Der Chat (openhands-agent/agent-ui) bleibt auf dem systemd-Default 100.
Die Dienste, die I/O erzeugen ohne Nutzen fuer den Nutzer, bekommen weniger.
Dadurch gewinnt der Chat bei Gleichzeitigkeit, ohne dass irgendetwas
ausgehungert wird (journald/HA bleiben ebenfalls bei 100).

Warum systemctl set-property und nicht ein Drop-in:
  * wirkt SOFORT, ohne Neustart der Dienste (kein Verbindungsabbruch)
  * persistiert in /etc/systemd/system.control/ (ueberlebt Reboot)
  * kollidiert nicht mit vorhandenen Drop-ins anderer Chats

Aufruf: python3 io_weights.py [--dry-run]
"""
import subprocess
import sys

# unit -> IOWeight. Default ist 100. Nur senken.
PLAN = {
    "odroid-cmd-agent.service": 50,   # loggte bei toten Zielen im Sekundentakt
    "board-guard.service": 30,        # laeuft alle 15 s, prueft viel
    "key-sync.service": 20,           # Timer, 1x/10 min
    "llm-failover.service": 20,       # Timer, 1x/30 min
    "llm-auth-watch.service": 20,     # Timer, 1x/15 min
    "openhands-keybroker.service": 50,  # winzig, aber Netz-gebunden
}

# Diese bleiben absichtlich bei 100 (nicht anfassen):
UNTOUCHED = ("openhands-agent.service", "agent-ui.service", "nginx.service",
             "homeassistant.service", "docker.service", "systemd-journald.service")


def run(args):
    return subprocess.run(args, capture_output=True, text=True)


def main():
    dry = "--dry-run" in sys.argv
    fails = []
    for unit, weight in PLAN.items():
        st = run(["systemctl", "show", unit, "-p", "LoadState", "--value"]).stdout.strip()
        if st != "loaded":
            print("  SKIP %-30s (LoadState=%s)" % (unit, st or "?"))
            continue
        cur = run(["systemctl", "show", unit, "-p", "IOWeight", "--value"]).stdout.strip()
        if cur == str(weight):
            print("  OK   %-30s bereits %s" % (unit, weight))
            continue
        if dry:
            print("  [dry] %-30s %s -> %s" % (unit, cur or "?", weight))
            continue
        r = run(["systemctl", "set-property", unit, "IOWeight=%d" % weight])
        if r.returncode == 0:
            print("  SET  %-30s %s -> %s" % (unit, cur or "?", weight))
        else:
            print("  FAIL %-30s %s" % (unit, (r.stderr or "").strip()[:90]))
            fails.append(unit)

    print("\nunveraendert (bewusst): " + ", ".join(UNTOUCHED))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
