#!/bin/bash
# Zentraler Entschlüsselungs-Check für wp-hosting-Backups.
#
# Läuft NICHT auf den VMs — die halten bewusst nur den öffentlichen
# age-Recipient, nicht den privaten Key (keys/wp-hosting age Stack-Key in
# 1Password). backup-verify.sh prüft dort deshalb nur noch Existenz/Größe;
# die echte Entschlüsselbarkeit prüft dieses Script von einem Host mit
# 1Password-Zugriff (Admin-Mac, Ops-Host).
#
#   verify-backups-central.sh [--db-vm <ip>]… [--notify] [<web-vm-ip> …]
#
# Web-VMs: je VM das jüngste Datei-Backup (/var/backups/wp-files, tar-Struktur).
# DB-VM:   je Datenbank der jüngste Dump (/var/backups/mysql/<db>_<datum>_<zeit>.sql.gz.age):
#          entschlüsseln, gzip -t über die ganze Datei, Anfang = SQL, Ende = "-- Dump completed".
#          Ist der jüngste Lauf älter als MAX_AGE_H Stunden (Standard 36), ist das ein Fehler.
#
# Zugriff per ssh als SSH_USER (Standard ubuntu; root-Login ist auf den VMs gesperrt).
# Backups werden per `cat` gelesen, bei fehlendem Leserecht per `sudo -n cat`.
# Die Datei läuft verschlüsselt durch die Leitung und liegt entschlüsselt nie auf der Platte.
#
# Exit: 0 = alles OK, 1 = mindestens eine Prüfung fehlgeschlagen, 2 = Aufruf/Voraussetzung.
# --notify: bei Exit 1 Zusammenfassung an Slack, Webhook aus SLACK_WEBHOOK_URL (nie ausgegeben).
#
# Ops-Host ohne 1Password: AGE_KEY_FILE=<600-Datei> statt op, SSH_IDENTITY=<ssh-key> (README).
#
# Voraussetzung: `op` ist authentifiziert (OP_SERVICE_ACCOUNT_TOKEN gesetzt
# oder Desktop-Integration entsperrt), age, ssh-Key für SSH_USER auf den VMs.

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; }
info() { echo -e "${BLUE}[i]${NC} $1"; }
usage() { echo "Aufruf: $0 [--db-vm <ip>]… [--notify] [<web-vm-ip> …]  (mindestens eine VM)" >&2; exit 2; }

SSH_USER="${SSH_USER:-ubuntu}"
MAX_AGE_H="${MAX_AGE_H:-36}"
VMS=(); DB_VMS=(); NOTIFY=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --db-vm)  [[ $# -ge 2 ]] || usage; DB_VMS+=("$2"); shift 2 ;;
        --notify) NOTIFY=true; shift ;;
        -h|--help) usage ;;
        -*)       usage ;;
        *)        VMS+=("$1"); shift ;;
    esac
done
# Echte Adressen gehören nicht ins öffentliche Repo — deshalb keine Standard-Liste.
[[ ${#VMS[@]} -gt 0 || ${#DB_VMS[@]} -gt 0 ]] || usage
for h in "${VMS[@]+"${VMS[@]}"}" "${DB_VMS[@]+"${DB_VMS[@]}"}"; do
    [[ "$h" =~ ^[A-Za-z0-9.:-]+$ ]] || { err "Ungültige Adresse: $h"; exit 2; }
done
[[ "$SSH_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || { err "Ungültiger SSH_USER"; exit 2; }
[[ "$MAX_AGE_H" =~ ^[0-9]+$ ]] || { err "MAX_AGE_H muss eine Zahl sein"; exit 2; }
if $NOTIFY && [[ ! "${SLACK_WEBHOOK_URL:-}" =~ ^https://hooks\.slack\.com/ ]]; then
    err "--notify braucht SLACK_WEBHOOK_URL (https://hooks.slack.com/…)"; exit 2
fi

AGE_KEY_FILE="${AGE_KEY_FILE:-}"
SSH_IDENTITY="${SSH_IDENTITY:-}"
if [[ -n "$AGE_KEY_FILE" ]]; then
    [[ -f "$AGE_KEY_FILE" && -r "$AGE_KEY_FILE" ]] || { err "AGE_KEY_FILE nicht lesbar: $AGE_KEY_FILE"; exit 2; }
    perm=$(stat -c %a "$AGE_KEY_FILE" 2>/dev/null || stat -f %Lp "$AGE_KEY_FILE")
    [[ "$perm" =~ ^[0-7]00$ ]] || { err "AGE_KEY_FILE muss 600 oder 400 sein (ist $perm)"; exit 2; }
else
    command -v op >/dev/null || { err "'op' nicht gefunden (oder AGE_KEY_FILE setzen)."; exit 2; }
fi
[[ -z "$SSH_IDENTITY" || -r "$SSH_IDENTITY" ]] || { err "SSH_IDENTITY nicht lesbar: $SSH_IDENTITY"; exit 2; }
command -v age  >/dev/null || { err "'age' nicht gefunden (brew install age)."; exit 2; }
if $NOTIFY && ! { command -v jq >/dev/null && command -v curl >/dev/null; }; then err "--notify braucht jq und curl"; exit 2; fi

TMP=$(mktemp -d)
# $? in der Trap-Kette selbst erfassen und am Ende erneut exiten — sonst
# überschreibt der letzte Aufräum-Befehl den eigentlich beabsichtigten Exit-Code.
trap 'code=$?; rm -P "$TMP/key.txt" "$TMP/curl.cfg" 2>/dev/null || true; rm -rf "$TMP"; exit $code' EXIT

if [[ -n "$AGE_KEY_FILE" ]]; then
    # Ops-Host ohne 1Password: Key-Datei (600, root) bleibt liegen, wird nur gelesen
    KEYF="$AGE_KEY_FILE"
    log "Key aus AGE_KEY_FILE"
else
    info "Hole privaten age-Key aus 1Password (keys/wp-hosting age Stack-Key)…"
    (umask 077; op read "op://keys/wp-hosting age Stack-Key/private_key" > "$TMP/key.txt" 2>"$TMP/op-err.txt") || true
    if [[ ! -s "$TMP/key.txt" ]]; then
        err "Key konnte nicht geholt werden:"; cat "$TMP/op-err.txt" >&2
        exit 2
    fi
    chmod 600 "$TMP/key.txt"
    KEYF="$TMP/key.txt"
    log "Key geholt (bleibt nur im Tempdir, wird am Ende sicher entfernt)"
fi

OK=0
FAILED=0
FAILED_ITEMS=()
fail() { FAILED_ITEMS+=("$1"); FAILED=$((FAILED+1)); }

SSH_OPTS=(-o ConnectTimeout=10 -o BatchMode=yes)
[[ -n "$SSH_IDENTITY" ]] && SSH_OPTS+=(-i "$SSH_IDENTITY" -o IdentitiesOnly=yes)
# Befehl wird bewusst lokal zusammengesetzt (Pfade/Namen vorher per Regex geprüft)
# shellcheck disable=SC2029
remote() { ssh "${SSH_OPTS[@]}" "${SSH_USER}@$1" "$2"; }
# Liste "<mtime-epoch> <dateiname>" der Backups eines Verzeichnisses
remote_list() {
    remote "$1" "find '$2' -maxdepth 1 -type f -name '$3' -printf '%T@ %f\n' 2>/dev/null" 2>/dev/null || true
}
# Backup-Datei verschlüsselt nach lokal holen; Name ist vorher gegen eine Regex geprüft
fetch() {
    local vm="$1" path="$2" out="$3"
    remote "$vm" "if [ -r '$path' ]; then cat -- '$path'; else sudo -n cat -- '$path'; fi" > "$out" 2>/dev/null \
        && [[ -s "$out" ]]
}

check_files() {
    local vm="$1" name="$2" f="$TMP/$2"
    fetch "$vm" "/var/backups/wp-files/$name" "$f" || { fail "${vm}:${name} (Holen fehlgeschlagen)"; return; }
    if age -d -i "$KEYF" "$f" 2>/dev/null | tar -tzf - >/dev/null 2>&1; then
        log "${vm}:${name}"; OK=$((OK+1))
    else
        fail "${vm}:${name} (Entschlüsselung/tar)"
    fi
    rm -f "$f"
}

check_db() {
    local vm="$1" name="$2" f="$TMP/$2" sql_head sql_tail
    fetch "$vm" "/var/backups/mysql/$name" "$f" || { fail "${vm}:${name} (Holen fehlgeschlagen)"; return; }
    if ! age -d -i "$KEYF" "$f" 2>/dev/null | gzip -t 2>/dev/null; then
        fail "${vm}:${name} (Entschlüsselung/gzip)"; rm -f "$f"; return
    fi
    # head beendet die Pipe früh (SIGPIPE) — deshalb || true; gewertet wird nur der Inhalt
    sql_head=$(age -d -i "$KEYF" "$f" 2>/dev/null | gzip -dc 2>/dev/null | head -c 4096 | tr -d '\0') || true
    sql_tail=$(age -d -i "$KEYF" "$f" 2>/dev/null | gzip -dc 2>/dev/null | tail -c 512 | tr -d '\0') || true
    if ! grep -qE '^(CREATE|INSERT|--|/\*)' <<<"$sql_head"; then
        fail "${vm}:${name} (kein SQL am Anfang)"
    elif ! grep -q -- '-- Dump completed' <<<"$sql_tail"; then
        fail "${vm}:${name} (Dump unvollständig, kein \"Dump completed\" am Ende)"
    else
        log "${vm}:${name}"; OK=$((OK+1))
    fi
    rm -f "$f"
}

for vm in "${VMS[@]+"${VMS[@]}"}"; do
    echo; info "=== Web-VM $vm ==="
    newest=$(remote_list "$vm" /var/backups/wp-files '*.tar.gz.age' | sort -rn | sed -n '1s/^[^ ]* //p')
    if [[ -z "$newest" ]]; then
        fail "${vm}: kein Datei-Backup (.tar.gz.age) gefunden oder kein Zugriff"
    elif [[ "$newest" =~ ^[A-Za-z0-9._-]+\.tar\.gz\.age$ ]]; then
        check_files "$vm" "$newest"
    else
        fail "${vm}: unerwarteter Dateiname im Backup-Verzeichnis"
    fi
done

now=$(date +%s)
for vm in "${DB_VMS[@]+"${DB_VMS[@]}"}"; do
    echo; info "=== DB-VM $vm ==="
    list=$(remote_list "$vm" /var/backups/mysql '*.sql.gz.age')
    if [[ -z "$list" ]]; then
        fail "${vm}: keine DB-Backups (.sql.gz.age) gefunden oder kein Zugriff"; continue
    fi
    # je DB der jüngste Dump: Name <db>_JJJJMMTT_HHMM.sql.gz.age, Zeitstempel im Namen sortiert lexikalisch
    newest_run=""; latest=()
    while read -r db stamp name; do
        latest+=("$db $stamp $name")
        if [[ "$stamp" > "$newest_run" ]]; then newest_run="$stamp"; fi
    done < <(awk '{ print $2 }' <<<"$list" \
        | sed -nE 's/^(([A-Za-z0-9_$-]+)_([0-9]{8}_[0-9]{4})\.sql\.gz\.age)$/\2 \3 \1/p' \
        | sort -k1,1 -k2,2r | awk '!seen[$1]++')
    if [[ ${#latest[@]} -eq 0 ]]; then
        fail "${vm}: keine Dumps im Namensschema <db>_<datum>_<zeit>.sql.gz.age"; continue
    fi
    # Alter des jüngsten Laufs per mtime (Namen tragen Ortszeit der VM)
    newest_mtime=$(awk '{ split($1, a, "."); print a[1] }' <<<"$list" | sort -rn | sed -n '1p')
    age_h=$(( (now - newest_mtime) / 3600 ))
    if (( age_h > MAX_AGE_H )); then
        fail "${vm}: jüngster DB-Dump ist ${age_h} h alt (Grenze ${MAX_AGE_H} h)"
    else
        info "Jüngster Lauf ${newest_run} (${age_h} h alt), ${#latest[@]} Datenbank(en)"
    fi
    for entry in "${latest[@]}"; do
        read -r db stamp name <<<"$entry"
        # Eine DB, die im jüngsten Lauf fehlt, ist meist gelöscht (Dumps bleiben 7 Tage) — nur Warnung
        [[ "$stamp" == "$newest_run" ]] || warn "${vm}: ${db} fehlt im jüngsten Lauf (letzter Dump ${stamp})"
        check_db "$vm" "$name"
    done
done

echo
TOTAL=$((OK + FAILED))
if [[ $FAILED -eq 0 ]]; then
    log "${OK}/${TOTAL} entschlüsselt und geprüft — alles OK"
    exit 0
fi
err "${FAILED}/${TOTAL} fehlgeschlagen:"
for i in "${FAILED_ITEMS[@]}"; do echo "  - $i"; done
if $NOTIFY; then
    # Webhook nie in argv/Ausgabe: URL über eine 600-Konfigdatei an curl, Text per stdin
    (umask 077; printf 'url = "%s"\n' "$SLACK_WEBHOOK_URL" > "$TMP/curl.cfg")
    msg=$(printf 'Backup-Prüfung (zentral): %s von %s fehlgeschlagen\n' "$FAILED" "$TOTAL"; printf '• %s\n' "${FAILED_ITEMS[@]}")
    if jq -n --arg t "$msg" '{text: $t}' \
        | curl -sS -o /dev/null -f -K "$TMP/curl.cfg" -H 'Content-Type: application/json' --data-binary @- 2>/dev/null; then
        info "Slack benachrichtigt"
    else
        warn "Slack-Benachrichtigung fehlgeschlagen"
    fi
fi
exit 1
