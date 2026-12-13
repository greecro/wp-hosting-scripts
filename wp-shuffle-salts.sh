#!/bin/bash
# WordPress-Salts einer Site rotieren, ohne FluentSMTP-Zugangsdaten unlesbar zu machen
# (WPHO-31, WPHO-66). Gemeinsamer Schritt für rotate-keys.sh, rotate-keys-auto.sh und
# rotate-site-creds.sh — dort NIE mehr `wp config shuffle-salts` direkt aufrufen.
#
# Aufruf (root):  wp-shuffle-salts.sh <site_path>
# Installiert von setup-web.sh nach /usr/local/sbin (700), PHP-Teil nach
# /usr/local/lib/wp-hosting/fluentsmtp-keep.php (644).
#
# Ablauf, wenn fluent-smtp aktiv ist:
#   1. Verbindungen entschlüsselt sichern (tmpfs /dev/shm, umask 077), wp-config.php ebenso
#   2. wp config shuffle-salts
#   3. Verbindungen mit den neuen Salts neu speichern, Rückweg prüfen
#   4. Scheitert 3: alte wp-config.php zurück, Verbindungen erneut speichern (alter Stand)
#   Sicherungen werden immer per shred entfernt (trap).
# Gibt nie Werte aus, nur Anzahlen.
# Exit: 0 ok · 1 nichts geändert · 2 Rotation zurückgenommen · 3 Rücknahme gescheitert (SMTP prüfen!)

set -euo pipefail

KEEP_PHP="${FSMTP_KEEP_PHP:-/usr/local/lib/wp-hosting/fluentsmtp-keep.php}"
SITE_PATH="${1:?Aufruf: wp-shuffle-salts.sh <site_path>}"
SITE_PATH="${SITE_PATH%/}"
CFG="${SITE_PATH}/wp-config.php"

fail() { echo "wp-shuffle-salts: FEHLER: $2" >&2; exit "$1"; }

[[ $EUID -eq 0 ]] || fail 1 "als root ausführen"
[[ -f "$CFG" ]] || fail 1 "${CFG} fehlt"

# wp-cli als Besitzer des Site-Verzeichnisses, nie als root (wie rotate-keys.sh, WPHO-9).
# WP_AS_ENV: zusätzliche Umgebungsvariablen (VAR=wert) für genau diesen Aufruf.
WP_AS_ENV=()
wp_as() {  # wp_as <site_path> <wp-args…>
    local p="$1" u; shift
    u=$(stat -c %U "$p") || return 1
    if [[ "$u" == "root" ]]; then echo "wp_as: ${p} gehört root, kein wp-cli-Aufruf" >&2; return 1; fi
    timeout "${WP_AS_TIMEOUT:-0}" runuser -u "$u" -- env -i PATH=/usr/local/bin:/usr/bin:/bin \
        HOME=/nonexistent LANG=C.UTF-8 WP_CLI_CONFIG_PATH=/dev/null \
        WP_CLI_PACKAGES_DIR="${WP_AS_PACKAGES_DIR:-/nonexistent}" WP_CLI_DISABLE_AUTO_CHECK_UPDATE=1 \
        "${WP_AS_ENV[@]+"${WP_AS_ENV[@]}"}" \
        wp --path="$p" --no-color "$@"
}

STASH="" CFG_BAK="" PHASE="start"   # start → rotated → done (PHASE führt cleanup)
# shellcheck disable=SC2329  # per trap aufgerufen
cleanup() {
    local f
    # Abbruch (Fehler, INT/TERM/HUP) nach der Rotation, bevor FluentSMTP neu gespeichert war:
    # erst den alten Zustand herstellen, DANN die Sicherungen vernichten — sonst wären Salts neu
    # und das SMTP-Passwort unlesbar, ohne Rückweg.
    if [[ "$PHASE" == "rotated" && -s "$CFG_BAK" ]]; then
        cat "$CFG_BAK" > "$CFG"
        echo "wp-shuffle-salts: ABBRUCH nach der Rotation — alte wp-config.php zurückgeschrieben" >&2
        if [[ -s "$STASH" ]]; then
            WP_AS_ENV=(FSMTP_KEEP=import)
            wp_as "$SITE_PATH" eval-file "$KEEP_PHP" < "$STASH" \
                || echo "wp-shuffle-salts: FluentSMTP-Wiederherstellung gescheitert — SMTP-Zugang prüfen!" >&2
        fi
        PHASE="done"
    fi
    for f in "$STASH" "$CFG_BAK"; do
        [[ -n "$f" && -e "$f" ]] || continue
        shred -u "$f" 2>/dev/null || rm -f "$f"
    done
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP   # Signal → exit → EXIT-Trap räumt auf (genau einmal)

if ! wp_as "$SITE_PATH" plugin is-active fluent-smtp </dev/null >/dev/null 2>&1; then
    wp_as "$SITE_PATH" config shuffle-salts </dev/null >/dev/null 2>&1 || fail 1 "shuffle-salts fehlgeschlagen"
    echo "Salts rotiert (FluentSMTP nicht aktiv, nichts zu sichern)"
    exit 0
fi

[[ -f "$KEEP_PHP" ]] || fail 1 "${KEEP_PHP} fehlt — setup-web.sh erneut ausführen. Salts NICHT rotiert."

umask 077
SECRET_DIR="${WP_SHUFFLE_TMPDIR:-/dev/shm}"   # tmpfs: Klartext landet nie auf der Platte
STASH=$(mktemp "${SECRET_DIR}/wp-fsmtp.XXXXXX")
CFG_BAK=$(mktemp "${SECRET_DIR}/wp-config.XXXXXX")
cat "$CFG" > "$CFG_BAK"

# 1. Sichern: nur die Markerzeile landet in der Datei, nichts auf dem Bildschirm
WP_AS_ENV=(FSMTP_KEEP=export)
if ! wp_as "$SITE_PATH" eval-file "$KEEP_PHP" </dev/null | sed -n '/^FSMTP-KEEP:/p' > "$STASH"; then
    fail 1 "FluentSMTP-Sicherung fehlgeschlagen — Salts NICHT rotiert."
fi
[[ -s "$STASH" ]] || fail 1 "FluentSMTP-Sicherung leer — Salts NICHT rotiert."

# 2. Rotieren
WP_AS_ENV=()
if ! wp_as "$SITE_PATH" config shuffle-salts </dev/null >/dev/null 2>&1; then
    cat "$CFG_BAK" > "$CFG"
    fail 1 "shuffle-salts fehlgeschlagen — wp-config.php unverändert zurückgeschrieben."
fi
PHASE="rotated"

# 3. Mit den neuen Salts neu speichern
WP_AS_ENV=(FSMTP_KEEP=import)
if wp_as "$SITE_PATH" eval-file "$KEEP_PHP" < "$STASH"; then
    PHASE="done"
    echo "Salts rotiert, FluentSMTP neu verschlüsselt"
    exit 0
fi

# 4. Rücknahme: alte Salts zurück (cat erhält Eigentümer und Rechte), Verbindungen erneut
#    speichern — Schritt 3 kann sie schon mit den neuen Salts geschrieben haben.
# PHASE bleibt "rotated": ein Abbruch mittendrin lässt cleanup dasselbe wiederholen (idempotent).
cat "$CFG_BAK" > "$CFG"
if wp_as "$SITE_PATH" eval-file "$KEEP_PHP" < "$STASH"; then
    PHASE="done"
    fail 2 "FluentSMTP-Neuverschlüsselung gescheitert — Rotation zurückgenommen (alte Salts, SMTP unverändert)."
fi
PHASE="done"
fail 3 "FluentSMTP-Neuverschlüsselung UND Rücknahme gescheitert — Salts alt, SMTP-Zugang in FluentSMTP neu setzen!"
