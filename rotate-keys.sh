#!/bin/bash
# Rotiert WordPress Security Keys & Salts aller (oder einer einzelnen) Site
# Zwingt alle eingeloggten User zum Re-Login — empfohlen alle 3-6 Monate
# Voraussetzung: setup-web.sh wurde ausgeführt, als root ausführen

set -euo pipefail

# wp-cli als Besitzer des Site-Verzeichnisses, nie als root: Mit --allow-root entstehen
# root-eigene Dateien (Plugins, Logs in uploads/), und Updates aus dem WP-Admin scheitern
# (2026-12-07, WPHO-9). Gehärtet wie in dashy-wp-update. Optional: WP_AS_TIMEOUT (Sekunden),
# WP_AS_PACKAGES_DIR (gemeinsames wp-cli-Paketverzeichnis, z. B. für doctor).
wp_as() {  # wp_as <site_path> <wp-args…>
    local p="$1" u; shift
    u=$(stat -c %U "$p") || return 1
    if [[ "$u" == "root" ]]; then echo "wp_as: ${p} gehört root, kein wp-cli-Aufruf" >&2; return 1; fi
    timeout "${WP_AS_TIMEOUT:-0}" runuser -u "$u" -- env -i PATH=/usr/local/bin:/usr/bin:/bin \
        HOME=/nonexistent LANG=C.UTF-8 WP_CLI_CONFIG_PATH=/dev/null \
        WP_CLI_PACKAGES_DIR="${WP_AS_PACKAGES_DIR:-/nonexistent}" WP_CLI_DISABLE_AUTO_CHECK_UPDATE=1 \
        wp --path="$p" --no-color "$@"
}

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
info() { echo -e "${BLUE}[i]${NC} $1"; }

[[ $EUID -ne 0 ]] && err "Als root ausführen: sudo bash rotate-keys.sh"
[[ ! -f /etc/wp-hosting/config ]] && err "Konfiguration nicht gefunden."
command -v wp &>/dev/null || err "WP-CLI nicht gefunden."

source /etc/wp-hosting/config

# Salts nur über wp-shuffle-salts.sh rotieren: es sichert die FluentSMTP-Zugangsdaten, die mit
# LOGGED_IN_KEY/LOGGED_IN_SALT verschlüsselt sind, und speichert sie danach neu (WPHO-31).
# Ein direktes `wp config shuffle-salts` macht das SMTP-Passwort unlesbar, der Versand scheitert.
SHUFFLE="/usr/local/sbin/wp-shuffle-salts.sh"
[[ -x "$SHUFFLE" && -f /usr/local/lib/wp-hosting/fluentsmtp-keep.php ]] \
    || err "${SHUFFLE} oder fluentsmtp-keep.php fehlt — setup-web.sh erneut ausführen (ohne sie bricht SMTP nach der Rotation)."

SITES_DIR="/etc/wp-hosting/sites"
[[ -z "$(ls -A "$SITES_DIR" 2>/dev/null)" ]] && err "Keine installierten Sites gefunden."

clear 2>/dev/null || true
echo -e "${BOLD}"
echo "╔══════════════════════════════════════════════╗"
echo "║   WordPress Security Keys rotieren           ║"
echo "╚══════════════════════════════════════════════╝"
echo -e "${NC}"
echo -e "${YELLOW}  Alle eingeloggten Benutzer werden abgemeldet!${NC}"
echo ""

# ── Site-Auswahl ──────────────────────────────────────────────────────────
echo "Welche Sites sollen rotiert werden?"
echo "  1) Alle Sites"
echo "  2) Einzelne Site auswählen"
echo ""
read -rp "Auswahl [1/2]: " rotate_choice

SITES_TO_ROTATE=()
case "$rotate_choice" in
    1)
        for f in "${SITES_DIR}"/*.txt; do
            SITES_TO_ROTATE+=("$(basename "$f" .txt)")
        done
        ;;
    2)
        echo ""
        echo "Installierte Sites:"
        for f in "${SITES_DIR}"/*.txt; do
            echo "  - $(basename "$f" .txt)"
        done
        echo ""
        read -rp "Domain: " SINGLE_DOMAIN
        SINGLE_DOMAIN=$(echo "$SINGLE_DOMAIN" | tr '[:upper:]' '[:lower:]' | sed 's/^www\.//')
        [[ ! -f "${SITES_DIR}/${SINGLE_DOMAIN}.txt" ]] && err "Site '${SINGLE_DOMAIN}' nicht gefunden."
        SITES_TO_ROTATE=("$SINGLE_DOMAIN")
        ;;
    *) err "Ungültige Auswahl." ;;
esac

echo ""
info "${#SITES_TO_ROTATE[@]} Site(s) werden rotiert..."
echo ""

# ── Rotation ──────────────────────────────────────────────────────────────
ROTATED=(); FAILED=()

for DOMAIN in "${SITES_TO_ROTATE[@]}"; do
    SITE_PATH="/var/www/${DOMAIN}"

    if [[ ! -d "$SITE_PATH" ]]; then
        warn "Verzeichnis nicht gefunden: ${SITE_PATH} — übersprungen"
        FAILED+=("$DOMAIN")
        continue
    fi

    echo -e "${BLUE}──────────────────────────────────────────────${NC}"
    info "Rotiere Keys: ${BOLD}${DOMAIN}${NC}"

    if "$SHUFFLE" "$SITE_PATH" 2>&1 | sed 's/^/      /'; then
        log "  Security Keys rotiert"
        # Alle aktiven Sessions für alle User beenden (</dev/null: wp darf die Userliste nicht schlucken)
        if wp_as "$SITE_PATH" user list --field=user_login 2>/dev/null | \
           while IFS= read -r _u; do wp_as "$SITE_PATH" user session destroy "$_u" --all </dev/null 2>/dev/null || exit 1; done; then
            log "  Alle User-Sessions beendet"
        else
            warn "  Sessions konnten nicht vollständig beendet werden"
        fi
        ROTATED+=("$DOMAIN")
    else
        warn "  Key-Rotation fehlgeschlagen"
        FAILED+=("$DOMAIN")
    fi
done

# ── Webhook-Benachrichtigung ──────────────────────────────────────────────
if [[ -n "${WEBHOOK_URL:-}" ]]; then
    MSG="${#ROTATED[@]} Site(s): Security Keys rotiert"
    [[ ${#FAILED[@]} -gt 0 ]] && MSG="${MSG}, ${#FAILED[@]} Fehler: ${FAILED[*]}"
    STATUS=$( [[ ${#FAILED[@]} -eq 0 ]] && echo "up" || echo "down" )
    curl -fsS -G \
        --data-urlencode "msg=${MSG}" \
        "${WEBHOOK_URL}?status=${STATUS}" \
        -o /dev/null 2>/dev/null && log "Webhook-Benachrichtigung gesendet" || warn "Webhook fehlgeschlagen"
fi

# ── Zusammenfassung ───────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗"
echo -e "║   Key-Rotation abgeschlossen ✓               ║"
echo -e "╚══════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  Rotiert:  ${BOLD}${#ROTATED[@]}${NC} Site(s)"
[[ ${#FAILED[@]} -gt 0 ]] && echo -e "${RED}  Fehler:   ${BOLD}${#FAILED[@]}${NC}${RED} Site(s): ${FAILED[*]}${NC}"
echo ""
echo -e "${YELLOW}  → Alle eingeloggten Benutzer wurden abgemeldet.${NC}"
echo ""

# ── Optionaler Cron einrichten ────────────────────────────────────────────
CRON_FILE="/etc/cron.d/wp-rotate-keys"

INTERVAL=""
if [[ ! -f "$CRON_FILE" ]]; then
    echo ""
    echo "Automatische Key-Rotation einrichten?"
    echo "  1) Alle 3 Monate (1. Jan, Apr, Jul, Okt — 04:00 Uhr)"
    echo "  2) Alle 6 Monate (1. Jan + Jul — 04:00 Uhr)"
    echo "  3) Kein automatischer Cron"
    echo ""
    read -rp "Auswahl [1/2/3]: " cron_choice

    case "$cron_choice" in
        1)
            echo "0 4 1 1,4,7,10 * root /usr/local/bin/rotate-keys-auto.sh" > "$CRON_FILE"
            chmod 644 "$CRON_FILE"
            INTERVAL="vierteljährlich"
            ;;
        2)
            echo "0 4 1 1,7 * root /usr/local/bin/rotate-keys-auto.sh" > "$CRON_FILE"
            chmod 644 "$CRON_FILE"
            INTERVAL="halbjährlich"
            ;;
        3)
            info "Kein Cron eingerichtet."
            exit 0
            ;;
        *) err "Ungültige Auswahl." ;;
    esac
fi

# Nicht-interaktives Wrapper-Script für den Cron. Wird bei jedem Lauf neu geschrieben, damit
# ältere Fassungen (direktes shuffle-salts, WPHO-31) auf bestehenden VMs ersetzt werden.
cat > /usr/local/bin/rotate-keys-auto.sh <<'AUTOEOF'
#!/bin/bash
# Automatische Security-Key-Rotation (alle Sites, nicht-interaktiv)
set -euo pipefail

[[ ! -f /etc/wp-hosting/config ]] && exit 0
source /etc/wp-hosting/config

command -v wp &>/dev/null || exit 1

# wp-cli als Besitzer des Site-Verzeichnisses, nie als root: Mit --allow-root entstehen
# root-eigene Dateien (Plugins, Logs in uploads/), und Updates aus dem WP-Admin scheitern
# (2026-12-07, WPHO-9). Gehärtet wie in dashy-wp-update. Optional: WP_AS_TIMEOUT (Sekunden),
# WP_AS_PACKAGES_DIR (gemeinsames wp-cli-Paketverzeichnis, z. B. für doctor).
wp_as() {  # wp_as <site_path> <wp-args…>
    local p="$1" u; shift
    u=$(stat -c %U "$p") || return 1
    if [[ "$u" == "root" ]]; then echo "wp_as: ${p} gehört root, kein wp-cli-Aufruf" >&2; return 1; fi
    timeout "${WP_AS_TIMEOUT:-0}" runuser -u "$u" -- env -i PATH=/usr/local/bin:/usr/bin:/bin \
        HOME=/nonexistent LANG=C.UTF-8 WP_CLI_CONFIG_PATH=/dev/null \
        WP_CLI_PACKAGES_DIR="${WP_AS_PACKAGES_DIR:-/nonexistent}" WP_CLI_DISABLE_AUTO_CHECK_UPDATE=1 \
        wp --path="$p" --no-color "$@"
}

ROTATED=0; FAILED=0
SITES_DIR="/etc/wp-hosting/sites"

for f in "${SITES_DIR}"/*.txt; do
    DOMAIN=$(basename "$f" .txt)
    SITE_PATH="/var/www/${DOMAIN}"
    [[ ! -d "$SITE_PATH" ]] && continue

    # wp-shuffle-salts.sh: FluentSMTP-Zugangsdaten bleiben lesbar (WPHO-31); fehlt es, nicht rotieren
    if [[ -x /usr/local/sbin/wp-shuffle-salts.sh ]] && /usr/local/sbin/wp-shuffle-salts.sh "$SITE_PATH" &>/dev/null; then
        wp_as "$SITE_PATH" user list --field=user_login 2>/dev/null | \
            while IFS= read -r _u; do wp_as "$SITE_PATH" user session destroy "$_u" --all </dev/null &>/dev/null; done || true
        ROTATED=$((ROTATED + 1))
    else
        FAILED=$((FAILED + 1))
    fi
done

# Webhook
if [[ -n "${WEBHOOK_URL:-}" ]]; then
    MSG="${ROTATED} Site(s): Security Keys rotiert (auto)"
    [[ $FAILED -gt 0 ]] && MSG="${MSG}, ${FAILED} Fehler"
    STATUS=$( [[ $FAILED -eq 0 ]] && echo "up" || echo "down" )
    curl -fsS -G \
        --data-urlencode "msg=${MSG}" \
        "${WEBHOOK_URL}?status=${STATUS}" \
        -o /dev/null 2>/dev/null || true
fi

logger "wp-rotate-keys: ${ROTATED} rotiert, ${FAILED} Fehler"
AUTOEOF
chmod +x /usr/local/bin/rotate-keys-auto.sh
if [[ -n "$INTERVAL" ]]; then
    log "Cron eingerichtet: ${INTERVAL} (/etc/cron.d/wp-rotate-keys)"
else
    log "rotate-keys-auto.sh aktualisiert (Cron bestand schon: ${CRON_FILE})"
fi
