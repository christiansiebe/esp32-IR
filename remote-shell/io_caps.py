#!/usr/bin/env python3
"""Harte Schreib-Deckel gegen SD-Karten-Verschleiss (nur mmcblk0 = 179:0).

Warum nur Deckel und kein Lesen-Deckel: Gelesen wird aus dem Page-Cache, das
kostet die Karte fast nichts. Geschrieben wird echt - und genau das verbraucht
die Flash-Zellen.

Werte (gemessen 2026-12-04, Gesamtlast war ~73 KB/s = 262 MB/h):
  openhands-agent   2 MB/s   (Ist: ~4,5 KB/s - Faktor 400 Luft, deckt aber
                              einen Event-Burst beim Condensen ab)
  containerd        1 MB/s   (Ist: ~12 KB/s, groesster Schreiber)
  docker            1 MB/s
  Rest (Timers)   256 KB/s   (Ist: <1 KB/s)

Die Deckel greifen nur im Notfall. Im Normalbetrieb ist niemand in der Naehe.
Ein Deckel ist eine Obergrenze, keine Drosselung - er kostet nichts, solange
man darunter bleibt.

Aufruf: python3 io_caps.py [--dry-run] [--remove]
"""
import subprocess
import sys

SD = "179:0"  # mmcblk0 ( ganzes Geraet, deckt p1 mit ab )

# unit -> Schreib-Obergrenze
CAPS = {
    "openhands-agent.service": "2M",
    "containerd.service": "1M",
    "docker.service": "1M",
    "agent-ui.service": "512K",
    "odroid-cmd-agent.service": "256K",
    "board-guard.service": "128K",
    "llm-failover.service": "64K",
    "llm-auth-watch.service": "64K",
    "key-sync.service": "64K",
}

# Diese bleiben OHNE Deckel (koennten sonst HA oder das Logging abwuergen):
UNTOUCHED = ("systemd-journald.service", "homeassistant.service",
             "hassio-supervisor.service", "nginx.service")


def run(args):
    return subprocess.run(args, capture_output=True, text=True)


def main():
    dry = "--dry-run" in sys.argv
    remove = "--remove" in sys.argv
    fails = []
    for unit, cap in CAPS.items():
        st = run(["systemctl", "show", unit, "-p", "LoadState", "--value"]).stdout.strip()
        if st != "loaded":
            print("  SKIP %-30s (nicht geladen)" % unit)
            continue
        prop = "IOWriteBandwidthMax=/dev/mmcblk0 %s" % cap
        if remove:
            prop = "IOWriteBandwidthMax="
        if dry:
            print("  [dry] %-30s %s" % (unit, prop))
            continue
        r = run(["systemctl", "set-property", unit, prop])
        if r.returncode == 0:
            print("  SET  %-30s %s" % (unit, prop))
        else:
            print("  FAIL %-30s %s" % (unit, (r.stderr or "").strip()[:90]))
            fails.append(unit)
    print("\nohne Deckel (bewusst): " + ", ".join(UNTOUCHED))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
