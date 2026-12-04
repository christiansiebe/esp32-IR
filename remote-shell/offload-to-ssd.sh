#!/usr/bin/env bash
# offload-to-ssd.sh - schreibintensive Verzeichnisse beim Boot auf die SSD legen.
#
# Muster wie die vorhandenen Eintraege (ha-home, agent-runtime/*):
#   * SSD vorhanden  -> Daten abgleichen, dann per bind-mount nutzen
#   * SSD fehlt      -> NICHTS tun, der Boot laeuft weiter, die SD-Version
#                       bleibt in Benutzung (= Backup-Fallback)
#
# Es wird NIE geloescht: rsync laeuft ohne --delete. Die Kopie auf der SD
# bleibt als Rueckfallebene stehen.
#
# Aufruf:
#   offload-to-ssd.sh            # anwenden (Boot)
#   offload-to-ssd.sh --dry-run  # nur zeigen, was passieren wuerde
set -u

SSD=/mnt/ssd
BASE="$SSD/agent-runtime"
LOG_TAG="offload-to-ssd"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

# SD-Pfad -> Name des SSD-Ziels unter $BASE
MAPS="
/root/.openhands:dot-openhands
/root/esp32-IR:esp32-IR
/root/oh:dot-oh
"

log() { echo "[$(date -Is)] $*"; }

if ! mountpoint -q "$SSD"; then
    log "SSD nicht gemountet - SD bleibt in Benutzung (Fallback), nichts zu tun"
    exit 0
fi

rc=0
while IFS=: read -r src name; do
    [ -z "${src:-}" ] && continue
    dst="$BASE/$name"

    if [ ! -d "$src" ]; then
        log "SKIP $src (existiert nicht)"
        continue
    fi
    if mountpoint -q "$src"; then
        log "OK   $src ist bereits gemountet"
        continue
    fi

    if [ "$DRY" = "1" ]; then
        log "[dry] rsync $src/ -> $dst/ ; mount --bind $dst $src"
        continue
    fi

    mkdir -p "$dst" || { log "FEHLER mkdir $dst"; rc=1; continue; }

    # Daten angleichen, NIE loeschen (kein --delete): die SD-Kopie bleibt
    # als Rueckfallebene. --inplace spart Schreiblast.
    if ! rsync -aHAX --numeric-ids --inplace "$src/" "$dst/" 2>&1 | tail -2; then
        log "WARNUNG rsync meldete Probleme bei $src (weiter)"
    fi

    if mount --bind "$dst" "$src"; then
        log "GEBUNDEN $src -> $dst"
    else
        log "FEHLER bind-mount $src (Daten liegen jetzt auf der SSD, SD bleibt aktiv)"
        rc=1
    fi
done <<< "$MAPS"

exit $rc
