#!/bin/bash
# pre-update-purge.sh — löscht Pre-Update-Snapshots (update-wp.sh) spätestens nach 30 Tagen
#
#   sudo pre-update-purge.sh            # Trockenlauf: Liste mit Alter und Größe, löscht nichts
#   sudo pre-update-purge.sh --apply    # löscht fällige Snapshots
#
# Fällig ab 29 Tagen: der Job läuft täglich, so ist keine Datei je älter als 30 Tage.
# Angefasst werden nur normale Dateien direkt in PRE_DIR mit dem Namensmuster von update-wp.sh
# (<domain>_JJJJMMTT_HHMMSS.tar.gz|.sql.gz). Alles andere bleibt liegen und wird gemeldet.
# Exit 1, wenn etwas nicht gelöscht werden konnte (healthchecks über hc-run.sh).
set -euo pipefail

PRE_DIR="/var/backups/wp-pre-update"
MAX_DAYS=30
PATTERN='^[a-z0-9.-]+_[0-9]{8}_[0-9]{6}\.(tar|sql)\.gz$'

APPLY=false
case "${1:-}" in
    "") ;;
    --apply) APPLY=true ;;
    *) echo "Unbekanntes Argument: $1 (nur --apply)" >&2; exit 2 ;;
esac
[[ $EUID -eq 0 ]] || { echo "Als root ausführen" >&2; exit 2; }
[[ -L "$PRE_DIR" ]] && { echo "$PRE_DIR ist ein Symlink, Abbruch" >&2; exit 1; }
[[ -d "$PRE_DIR" ]] || { echo "$PRE_DIR gibt es nicht, nichts zu tun"; exit 0; }

NOW=$(date +%s); LIMIT=$(( (MAX_DAYS - 1) * 86400 ))
KEPT=0; DUE=0; DUE_BYTES=0; DELETED=0; FOREIGN=0; ERRORS=0
$APPLY && MODE="Echtlauf" || MODE="Trockenlauf"
echo "[$(date '+%Y-%m-%d %H:%M')] $MODE, Höchstalter ${MAX_DAYS} Tage"

while IFS= read -r -d '' F; do
    NAME=$(basename "$F")
    if [[ -L "$F" || ! -f "$F" || ! "$NAME" =~ $PATTERN ]]; then
        echo "  fremd     $NAME"; FOREIGN=$((FOREIGN + 1)); continue
    fi
    AGE=$(( NOW - $(stat -c %Y "$F") )); SIZE=$(stat -c %s "$F")
    INFO=$(printf '%3d Tage %6d MB  %s' $((AGE / 86400)) $((SIZE / 1048576)) "$NAME")
    if (( AGE < LIMIT )); then
        echo "  bleibt    $INFO"; KEPT=$((KEPT + 1)); continue
    fi
    DUE=$((DUE + 1)); DUE_BYTES=$((DUE_BYTES + SIZE))
    if ! $APPLY; then
        echo "  fällig    $INFO"
    elif rm -f -- "$F" && [[ ! -e "$F" ]]; then
        echo "  gelöscht  $INFO"; DELETED=$((DELETED + 1))
    else
        echo "  FEHLER    $INFO"; ERRORS=$((ERRORS + 1))
    fi
done < <(find "$PRE_DIR" -mindepth 1 -maxdepth 1 -print0 | sort -z)

echo "  Summe: bleibt $KEPT, fällig $DUE ($((DUE_BYTES / 1048576)) MB), gelöscht $DELETED, fremd $FOREIGN, Fehler $ERRORS"
(( ERRORS == 0 ))
