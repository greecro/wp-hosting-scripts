#!/bin/bash
# Installiert eine neue WordPress- oder WooCommerce-Site
# Voraussetzung: setup-web.sh wurde ausgeführt, als root ausführen

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
info() { echo -e "${BLUE}[i]${NC} $1"; }

# Lokale Plugin-ZIP robust installieren: Install und Aktivierung in GETRENNTE
# wp-cli-Prozesse. Manche Aktivierungs-Hooks laden WP-Core-Dateien (plugin-install.php,
# class-wp-upgrader.php) per require erneut → "Cannot (re)declare …" im selben Prozess
# wie "install --activate". Der Slug wird aus dem Top-Ordner der ZIP ermittelt (unzip),
# kein fragiles Parsen der wp-cli-Ausgabe. Nutzt globale $SYSTEM_USER / $SITE_PATH.
install_local_zip() {
    local zip="$1" label="${2:-$1}" slug
    [[ -f "$zip" ]] || { warn "ZIP fehlt: ${zip} — ${label} übersprungen"; return 1; }
    # || true: head schließt die Pipe nach der 1. Zeile → unzip (schreibt alle ZIP-
    # Einträge) bekommt SIGPIPE, was unter set -o pipefail als Exit 141 durchschlägt.
    slug=$(unzip -Z1 "$zip" 2>/dev/null | head -1 | cut -d/ -f1) || true
    sudo -u "$SYSTEM_USER" wp plugin install "$zip" --path="$SITE_PATH" --allow-root \
        || { warn "${label}: Install fehlgeschlagen, übersprungen"; return 1; }
    if [[ -n "$slug" ]]; then
        sudo -u "$SYSTEM_USER" wp plugin activate "$slug" --path="$SITE_PATH" --allow-root \
            || warn "${label}: Aktivierung fehlgeschlagen (Slug ${slug}), übersprungen"
    else
        warn "${label}: Slug nicht aus ZIP ermittelbar — nicht aktiviert"
    fi
}

[[ $EUID -ne 0 ]] && err "Als root ausführen: sudo bash install-wp.sh"
[[ ! -f /etc/wp-hosting/config ]] && err "Konfiguration nicht gefunden. Bitte zuerst setup-web.sh ausführen."

# ── Flags ─────────────────────────────────────────────────────────────────
FORCE_RESUME=false
NON_INTERACTIVE=false
CLI_DOMAIN=""
CLI_TYPE=""
CLI_ADMIN_IP=""
CLI_SHOP_NAME=""
CLI_LOCALE=""
i=0
ARGS=("$@")
while [[ $i -lt ${#ARGS[@]} ]]; do
    case "${ARGS[$i]}" in
        --resume|--force) FORCE_RESUME=true ;;
        --yes|--non-interactive) NON_INTERACTIVE=true ;;
        --domain)         i=$((i+1)); CLI_DOMAIN="${ARGS[$i]}" ;;
        --type)           i=$((i+1)); CLI_TYPE="${ARGS[$i]}" ;;
        --admin-ip)       i=$((i+1)); CLI_ADMIN_IP="${ARGS[$i]}" ;;
        --shop-name)      i=$((i+1)); CLI_SHOP_NAME="${ARGS[$i]}" ;;
        --locale)         i=$((i+1)); CLI_LOCALE="${ARGS[$i]}" ;;
        -h|--help)
            cat <<HELP
Usage: install-wp.sh [Optionen]

Interaktiv (alle Eingaben werden abgefragt):
  sudo bash install-wp.sh

Non-Interaktiv (für Automation):
  sudo bash install-wp.sh --domain shop.de --type woocommerce --shop-name "Mein Shop" --locale de_DE --yes

Optionen:
  --domain <name>         Domain (z.B. meinshop.de)
  --type <woo>            nur 'woocommerce' (Standard; reine WordPress-Blogs gibt es nicht mehr)
  --admin-ip <ip>         WP-Admin-Zugang auf IP beschränken
  --shop-name <name>      Shop-Name (nur bei WooCommerce)
  --locale <code>         WordPress-Sprache (z.B. de_DE; Standard: en_US)
  --yes                   Bestätigungs-Prompts überspringen
  --resume                Reste einer abgebrochenen Installation entfernen
HELP
            exit 0 ;;
    esac
    i=$((i+1))
done

# ── Konfiguration laden ────────────────────────────────────────────────────
source /etc/wp-hosting/config

# clear scheitert ohne TERM (z.B. non-interaktiv über SSH) und würde mit set -e
# das ganze Skript killen → non-fatal machen.
clear 2>/dev/null || true
echo -e "${BOLD}"
echo "╔══════════════════════════════════════════════╗"
echo "║   WordPress Site Installer                   ║"
echo "╚══════════════════════════════════════════════╝"
echo -e "${NC}"
info "VM-Typ: ${BOLD}${VM_TYPE}${NC} | DB-Host: ${BOLD}${DB_HOST}${NC}"
echo ""

# ── Eingaben ────────────────────────────────────────────────────────────────
if [[ -n "$CLI_DOMAIN" ]]; then
    DOMAIN="$CLI_DOMAIN"
else
    read -rp "Domain (ohne https://, z.B. meinshop.de): " DOMAIN
fi
DOMAIN=$(echo "$DOMAIN" | tr '[:upper:]' '[:lower:]' | sed 's/^www\.//')
[[ -z "$DOMAIN" ]] && err "Domain darf nicht leer sein."
[[ ! "$DOMAIN" =~ ^[a-z0-9][a-z0-9.-]+\.[a-z]{2,}$ ]] && err "Ungültige Domain: ${DOMAIN}"

# Admin-E-Mail nach festem Schema aus der Domain ableiten: admin_dany@<domain>.
# Überschreibt bewusst einen etwaigen Wert aus /etc/wp-hosting/config.
WP_ADMIN_EMAIL="admin_dany@${DOMAIN}"

# Es gibt nur noch WooCommerce (WordPress-Blog-Rolle seit 2026-11-03 abgeschafft, Blogs laufen
# auf Astro + Cloudflare). SITE_TYPE bleibt als Variable, weil Ausgaben und Creds-Datei sie nutzen.
case "${CLI_TYPE:-woocommerce}" in
    woo|woocommerce|wc) SITE_TYPE="woocommerce" ;;
    wp|wordpress) err "--type wordpress gibt es nicht mehr: reine WordPress-Blogs wurden abgeschafft (Blogs laufen auf Astro + Cloudflare). Nur woocommerce." ;;
    *) err "Ungültiger --type: ${CLI_TYPE} (erlaubt: woocommerce)" ;;
esac

# ── Sanity Check: VM muss eine WooCommerce-VM sein ───────────────────────
# Der WP-Vhost bräuchte sonst keinen Cart/Checkout/Account-Bypass im FastCGI-Cache →
# kaputte/cross-customer Shop-Seiten. Deshalb hart ablehnen.
if [[ "${VM_TYPE:-}" != "woocommerce" ]]; then
    err "Diese VM ist nicht als WooCommerce-VM eingerichtet (VM_TYPE=${VM_TYPE:-unbekannt}). Erst setup-web.sh ausführen — sonst fehlt der Cart/Checkout-Cache-Bypass."
fi

if [[ -n "$CLI_ADMIN_IP" ]]; then
    ADMIN_IP="$CLI_ADMIN_IP"
elif ! $NON_INTERACTIVE; then
    echo ""
    read -rp "WP-Admin-Zugang auf bestimmte IP beschränken? (leer = kein Limit): " ADMIN_IP
else
    ADMIN_IP=""
fi

# Shop-Name nur bei WooCommerce
WOO_SHOP_NAME=""
if [[ "$SITE_TYPE" == "woocommerce" ]]; then
    if [[ -n "$CLI_SHOP_NAME" ]]; then
        WOO_SHOP_NAME="$CLI_SHOP_NAME"
    elif ! $NON_INTERACTIVE; then
        echo ""
        read -rp "Shop-Name für E-Mail-Versand (leer = Domain): " WOO_SHOP_NAME
    fi
    [[ -z "$WOO_SHOP_NAME" ]] && WOO_SHOP_NAME="$DOMAIN"
fi

# Sprache: bestimmt Core-Download, WPLANG und die Sprachpakete aller Plugins/Themes.
# en_US bleibt der Standard; WooCommerce legt seine Seiten (Warenkorb, Kasse, Mein Konto)
# bei der Aktivierung in der dann aktiven Sprache an, deshalb muss sie vorher feststehen.
if [[ -n "$CLI_LOCALE" ]]; then
    WP_LOCALE="$CLI_LOCALE"
elif ! $NON_INTERACTIVE; then
    echo ""
    read -rp "Sprache (WP-Locale, z.B. de_DE; leer = en_US): " WP_LOCALE
else
    WP_LOCALE=""
fi
[[ -z "$WP_LOCALE" ]] && WP_LOCALE="en_US"
[[ ! "$WP_LOCALE" =~ ^[a-z]{2,3}(_[A-Za-z]{2,10})*$ ]] && err "Ungültige Locale: ${WP_LOCALE} (Format wie de_DE, de_DE_formal, en_US)"

echo ""
info "Domain:    ${BOLD}${DOMAIN}${NC}"
info "Typ:       ${BOLD}${SITE_TYPE}${NC}"
info "Sprache:   ${BOLD}${WP_LOCALE}${NC}"
[[ -n "$ADMIN_IP" ]]       && info "Admin-IP:  ${BOLD}${ADMIN_IP}${NC}"
[[ -n "$WOO_SHOP_NAME" ]]  && info "Shop-Name: ${BOLD}${WOO_SHOP_NAME}${NC}"
echo ""
if ! $NON_INTERACTIVE; then
    read -rp "Installation starten? [j/N]: " confirm
    [[ "$confirm" != "j" && "$confirm" != "J" ]] && err "Abgebrochen."
fi

# ── Zugangsdaten generieren ────────────────────────────────────────────────
# Kollisionsfreier, deterministischer Identifier: lesbares Präfix + sha256-Hash der Domain.
# (Früher: tr . _ | tr - _  → a-b.com und a.b-com kollidierten; :0:20 kappte lange Domains.)
DOMAIN_SAFE="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9' | cut -c1-12)_$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]' | sha256sum | cut -c1-8)"

DB_NAME="wp_${DOMAIN_SAFE}"
# DB-Username max 32 Zeichen (MariaDB-Limit)
DB_USER="wpdb_$(cat /dev/urandom | tr -dc 'a-z0-9' | head -c 10 || true)"
DB_PASS=$(cat /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 32) || true

WP_ADMIN_USER=$(cat /dev/urandom | tr -dc 'a-z0-9' | head -c 14) || true
WP_ADMIN_PASS=$(cat /dev/urandom | tr -dc 'A-Za-z0-9!@#%^&*' | head -c 28) || true

SITE_PATH="/var/www/${DOMAIN}"
SYSTEM_USER="wp_${DOMAIN_SAFE}"   # DOMAIN_SAFE ist bereits längenbegrenzt (≤21) → wp_<21> = ≤24 < 32
PHP_POOL="/etc/php/8.3/fpm/pool.d/${DOMAIN}.conf"
NGINX_VHOST="/etc/nginx/sites-available/${DOMAIN}"

# ── Pre-Flight-Checks ─────────────────────────────────────────────────────
# Frühe Validierung — verhindert dass die Installation mittendrin scheitert
info "Pre-Flight-Check..."

# DNS auflösbar?
if command -v dig &>/dev/null; then
    DNS_RESULT=$(dig +short +time=3 +tries=1 "$DOMAIN" 2>/dev/null | head -1 || true)
    if [[ -z "$DNS_RESULT" ]]; then
        warn "  DNS: ${DOMAIN} ist nicht auflösbar (Cloudflare A-Record fehlt?)"
        $NON_INTERACTIVE || { read -rp "Trotzdem fortfahren? [j/N]: " ans; [[ "$ans" != "j" && "$ans" != "J" ]] && err "Abgebrochen."; }
    else
        log "  DNS: ${DOMAIN} → ${DNS_RESULT}"
    fi
fi

# DB erreichbar?
if ! MYSQL_PWD="$DB_ADMIN_PASS" mysqladmin ping -h "$DB_HOST" -u "$DB_ADMIN_USER" --silent 2>/dev/null; then
    err "  DB-Host ${DB_HOST} nicht erreichbar oder Credentials falsch."
fi
log "  DB: ${DB_HOST} erreichbar"

# Disk-Space (mind. 1 GB frei in /var/www)
FREE_MB=$(df -m /var/www 2>/dev/null | tail -1 | awk '{print $4}')
if [[ -n "$FREE_MB" && "$FREE_MB" -lt 1024 ]]; then
    err "  Disk-Space: nur ${FREE_MB} MB frei in /var/www (mind. 1 GB nötig)"
fi
log "  Disk: ${FREE_MB} MB frei"

# Reverse-Proxy (Caddy) erreichbar? — HTTPS-Port 443 (NPM/Port 81 gibt es nicht mehr)
if [[ -n "${NPM_IP:-}" ]] && [[ "$NPM_IP" != "127.0.0.1" ]]; then
    if timeout 2 bash -c "</dev/tcp/${NPM_IP}/443" 2>/dev/null; then
        log "  Reverse-Proxy: ${NPM_IP}:443 erreichbar"
    else
        warn "  Reverse-Proxy: ${NPM_IP}:443 NICHT erreichbar — Endpunkt via provision-endpoint.sh einrichten"
    fi
fi

# ── Prüfen ob Site bereits existiert ─────────────────────────────────────
if [[ -d "$SITE_PATH" || -f "$NGINX_VHOST" ]]; then
    if $FORCE_RESUME; then
        warn "Reste einer vorherigen Installation gefunden — werden entfernt (--resume)"
        # Dieselbe Cleanup-Logik wie beim Trap, nur ohne Trap-Trigger:
        rm -f "/etc/nginx/sites-enabled/${DOMAIN}" "/etc/nginx/sites-available/${DOMAIN}"
        rm -f "/etc/php/8.3/fpm/pool.d/${DOMAIN}.conf"
        rm -f "/etc/cron.d/wpcron-${DOMAIN_SAFE}"
        SFTP_CHROOT="/var/sftp/wp_${DOMAIN_SAFE:0:20}"
        if mountpoint -q "${SFTP_CHROOT}/site" 2>/dev/null; then umount "${SFTP_CHROOT}/site" || true; fi
        sed -i "\|${SITE_PATH}.*${SFTP_CHROOT}/site|d" /etc/fstab 2>/dev/null || true
        rm -rf "$SFTP_CHROOT" "$SITE_PATH"
        id "wp_${DOMAIN_SAFE:0:20}" &>/dev/null && userdel "wp_${DOMAIN_SAFE:0:20}" 2>/dev/null || true
        getent group "wp_${DOMAIN_SAFE:0:20}" &>/dev/null && groupdel "wp_${DOMAIN_SAFE:0:20}" 2>/dev/null || true
        MYSQL_PWD="$DB_ADMIN_PASS" mysql -h "$DB_HOST" -u "$DB_ADMIN_USER" 2>/dev/null <<SQL || true
DROP DATABASE IF EXISTS \`wp_${DOMAIN_SAFE}\`;
SQL
        rm -f "/etc/wp-hosting/sites/${DOMAIN}.txt"
        systemctl reload nginx 2>/dev/null || true
        systemctl reload php8.3-fpm 2>/dev/null || true
        log "Cleanup abgeschlossen — Installation startet neu"
    else
        [[ -d "$SITE_PATH" ]]   && err "Verzeichnis ${SITE_PATH} existiert bereits. (Tipp: --resume)"
        [[ -f "$NGINX_VHOST" ]] && err "Nginx-Vhost für ${DOMAIN} existiert bereits. (Tipp: --resume)"
    fi
fi

# ── Cleanup-Trap bei Fehler ───────────────────────────────────────────────
# Wird bei set -e automatisch ausgelöst wenn ein Befehl fehlschlägt.
# Hinterlässt keine halb-fertigen Überreste.
_INSTALL_DONE=false
cleanup_on_error() {
    [[ "$_INSTALL_DONE" == "true" ]] && return
    local FAILED_CMD="${BASH_COMMAND:-?}"
    local FAILED_LINE="${BASH_LINENO[0]:-?}"
    echo ""
    echo -e "${RED}[✗]${NC} Installation fehlgeschlagen (Zeile ${FAILED_LINE}: ${FAILED_CMD})"
    echo -e "${RED}[✗]${NC} Räume auf — bereits angelegte Ressourcen werden entfernt..."

    # Logfile mit Aufräum-Aktionen
    CLEANUP_LOG="/var/log/wp-install-cleanup.log"
    echo "[$(date '+%Y-%m-%d %H:%M')] Cleanup für ${DOMAIN:-?} (Zeile ${FAILED_LINE})" >> "$CLEANUP_LOG"

    # Nginx-Vhost entfernen
    rm -f "/etc/nginx/sites-enabled/${DOMAIN}"
    rm -f "/etc/nginx/sites-available/${DOMAIN}"

    # PHP-FPM Pool entfernen
    rm -f "/etc/php/8.3/fpm/pool.d/${DOMAIN}.conf"

    # WP-Cron entfernen
    rm -f "/etc/cron.d/wpcron-${DOMAIN_SAFE}"

    # SFTP Chroot unmounten und entfernen
    SFTP_CHROOT="/var/sftp/${SYSTEM_USER}"
    if mountpoint -q "${SFTP_CHROOT}/site" 2>/dev/null; then
        umount "${SFTP_CHROOT}/site" 2>/dev/null || true
    fi
    sed -i "\|${SITE_PATH}.*${SFTP_CHROOT}/site|d" /etc/fstab 2>/dev/null || true
    rm -rf "$SFTP_CHROOT"

    # Filebrowser User entfernen. Auch hier gilt: der laufende Dienst haelt die Bolt-DB
    # exklusiv, ein CLI-Zugriff liefe sonst in "Error: timeout" und der User bliebe als
    # Leiche zurueck. Dienst daher kurz stoppen (best effort, Rollback-Pfad).
    FB_DB="/etc/filebrowser/database.db"
    FB_USER="${DOMAIN_SAFE:0:32}"
    if [[ -f "$FB_DB" ]] && command -v filebrowser &>/dev/null; then
        _fb_was_active=false
        if systemctl is-active --quiet filebrowser 2>/dev/null; then _fb_was_active=true; fi
        $_fb_was_active && { systemctl stop filebrowser 2>/dev/null || true; }
        filebrowser users rm "$FB_USER" --database "$FB_DB" >/dev/null 2>&1 || true
        $_fb_was_active && { systemctl start filebrowser 2>/dev/null || true; }
    fi

    # Site-Verzeichnis entfernen
    rm -rf "$SITE_PATH"

    # Systemuser + gleichnamige Gruppe entfernen (Gruppe bleibt sonst verwaist zurück,
    # weil www-data noch Mitglied ist → blockiert useradd beim nächsten Lauf).
    id "$SYSTEM_USER" &>/dev/null && userdel "$SYSTEM_USER" 2>/dev/null || true
    getent group "$SYSTEM_USER" &>/dev/null && groupdel "$SYSTEM_USER" 2>/dev/null || true

    # Datenbank und User entfernen
    WEB_VM_IP=$(hostname -I | awk '{print $1}')
    MYSQL_PWD="$DB_ADMIN_PASS" mysql -h "$DB_HOST" -u "$DB_ADMIN_USER" 2>/dev/null <<SQL || true
DROP DATABASE IF EXISTS \`${DB_NAME}\`;
DROP USER IF EXISTS '${DB_USER}'@'${WEB_VM_IP}';
SQL

    # Services neu laden
    systemctl reload nginx 2>/dev/null || true
    systemctl reload php8.3-fpm 2>/dev/null || true

    echo -e "${YELLOW}[!]${NC} Cleanup abgeschlossen. Ursache prüfen und Installation erneut starten."
}
trap cleanup_on_error ERR

# ── Systemuser anlegen ────────────────────────────────────────────────────
if ! id "$SYSTEM_USER" &>/dev/null; then
    # Die gleichnamige Gruppe kann aus einem früheren (abgebrochenen) Lauf verwaist
    # übrig sein — userdel entfernt sie nicht, wenn www-data noch Mitglied ist. groupadd -f
    # toleriert eine vorhandene Gruppe; useradd -g nutzt sie explizit, statt eine neue
    # anzulegen (sonst "useradd: group already exists", Exit-Code 9 → Abbruch bei --resume).
    groupadd -f "$SYSTEM_USER"
    useradd -r -s /sbin/nologin -d "$SITE_PATH" -g "$SYSTEM_USER" "$SYSTEM_USER"
fi
# Mandantentrennung: jede Site hat eine eigene Gruppe (= Username). Der PHP-FPM-Worker
# läuft als ${SYSTEM_USER}:${SYSTEM_USER} → PHP-Prozesse anderer Sites (fremde Gruppe)
# können die Dateien dieser Site nicht lesen. Damit nginx (www-data) die statischen
# Dateien trotzdem ausliefern kann, kommt www-data in die Site-Gruppe (nginx-RESTART
# unten übernimmt die neue Gruppenmitgliedschaft).
usermod -aG "$SYSTEM_USER" www-data
# wp-cli-Cache ausserhalb des Webroots: das Home des Site-Users ist der Webroot, ohne
# eigenes Verzeichnis landete der Download-Cache unter $HOME/.wp-cli (per HTTP abrufbar).
# Der wp-Wrapper aus setup-web.sh setzt WP_CLI_CACHE_DIR=/var/cache/wp-cli/<user>.
install -d -o root -g root -m 755 /var/cache/wp-cli
install -d -o "$SYSTEM_USER" -g "$SYSTEM_USER" -m 700 "/var/cache/wp-cli/${SYSTEM_USER}"
log "Systemuser: ${SYSTEM_USER}"

# ── Site-Verzeichnis ──────────────────────────────────────────────────────
mkdir -p "${SITE_PATH}"
chown "${SYSTEM_USER}:${SYSTEM_USER}" "${SITE_PATH}"
chmod 750 "${SITE_PATH}"
log "Verzeichnis: ${SITE_PATH}"

# ── PHP-FPM Pool ──────────────────────────────────────────────────────────
TOTAL_RAM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
TOTAL_RAM_MB=$((TOTAL_RAM_KB / 1024))

# WooCommerce: static process manager für konstante Performance
WORKER_MEM=120
MAX_CHILDREN=$((TOTAL_RAM_MB / 4 / WORKER_MEM))
[[ $MAX_CHILDREN -lt 4 ]] && MAX_CHILDREN=4
[[ $MAX_CHILDREN -gt 20 ]] && MAX_CHILDREN=20

cat > "$PHP_POOL" <<EOF
[${DOMAIN}]
user  = ${SYSTEM_USER}
group = ${SYSTEM_USER}

listen = /run/php/php8.3-fpm-${DOMAIN}.sock
listen.owner = www-data
listen.group = www-data
listen.mode  = 0660

; static: Prozesse bleiben immer aktiv — besser für WooCommerce unter Last
pm               = static
pm.max_children  = ${MAX_CHILDREN}
pm.max_requests  = 500

; Status-Endpoint für Pool-Monitoring (über nginx /fpm-status, Basic-Auth)
pm.status_path   = /fpm-status
ping.path        = /fpm-ping
ping.response    = pong

php_admin_value[memory_limit]         = 512M
php_admin_value[upload_max_filesize]  = 128M
php_admin_value[post_max_size]        = 128M
php_admin_value[max_execution_time]   = 300
php_admin_value[max_input_time]       = 300
php_admin_value[max_input_vars]       = 10000
php_admin_value[error_log]            = /var/log/php/${DOMAIN}.error.log
php_admin_flag[log_errors]            = on

slowlog                               = /var/log/php/${DOMAIN}.slow.log
request_slowlog_timeout               = 5s
EOF

mkdir -p /var/log/php
# error_log öffnet der FPM-Worker als Site-User — in /var/log/php (root 755) kann er die Datei
# nicht selbst anlegen, PHP-Fehler gingen sonst nach stderr statt ins Site-Log (WPHO-61).
# logrotate rotiert *.error.log per copytruncate, Besitzer und Rechte bleiben.
[[ -f "/var/log/php/${DOMAIN}.error.log" ]] || install -m 640 -o "${SYSTEM_USER}" -g adm /dev/null "/var/log/php/${DOMAIN}.error.log"
log "PHP-FPM Pool konfiguriert (${SITE_TYPE}, ${MAX_CHILDREN} Worker)"

# ── Nginx Vhost ───────────────────────────────────────────────────────────
SOCK="/run/php/php8.3-fpm-${DOMAIN}.sock"

# WooCommerce: FastCGI-Cache mit smarten Bypass-Regeln
cat > "$NGINX_VHOST" <<EOF
server {
    listen 80;
    server_name ${DOMAIN} www.${DOMAIN};
    root ${SITE_PATH};
    index index.php;

    access_log /var/log/nginx/${DOMAIN}.access.log main;
    error_log  /var/log/nginx/${DOMAIN}.error.log warn;

    add_header X-Frame-Options "SAMEORIGIN";
    add_header X-Content-Type-Options "nosniff";
    add_header X-XSS-Protection "1; mode=block";

    # Cache-Bypass: Warenkörbe, Login, Admin, POST-Requests. /wp-json: REST-Antworten nie cachen —
    # die Store API (wc/store/*) liefert Warenkorb und Nonces je Besucher (WHS-4).
    set \$skip_cache 0;
    if (\$request_method = POST)                                          { set \$skip_cache 1; }
    if (\$query_string != "")                                             { set \$skip_cache 1; }
    if (\$request_uri ~* "/cart|/checkout|/my-account|/wc-api|/wp-admin|/wp-json|\?wc-ajax=|/feed") {
        set \$skip_cache 1;
    }
    # Deutsche WooCommerce-Seitenslugs (de_DE-Standard) und Widerrufsseite
    if (\$request_uri ~* "/(warenkorb|kasse|mein-konto|vertrag-widerrufen)(/|\?|\$)") { set \$skip_cache 1; }
    if (\$http_cookie ~* "wordpress_logged_in|woocommerce_items_in_cart|woocommerce_cart_hash|wp_woocommerce_session") {
        set \$skip_cache 1;
    }

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    # Sperren VOR dem PHP-Block: nginx nimmt die erste passende Regex-Location (WPHO-190)
    location ~ /\.(?!well-known/)              { deny all; }
    location ~* /wp-config[^/]*\$                { deny all; }
    location ~ /(readme\.html|license\.txt)\$   { deny all; }
    location ~* /(?:uploads|files)/.*\.php\$     { deny all; }
    # Direkte Aufrufe von PHP-Dateien aus wp-admin/includes und wp-includes: legitim nie (WordPress bindet sie
    # nur ein), Scanner erzeugen damit aber PHP-Fatals im Log (WPHO-205). Ausnahme: wp-tinymce.php (klassischer Editor).
    location ~* ^/wp-admin/includes/.*\.php\$  { deny all; }
    location ~* ^/wp-includes/(?!js/tinymce/wp-tinymce\.php\$).*\.php\$ { deny all; }

    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${SOCK};
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        include fastcgi_params;

        fastcgi_cache            WPCACHE;
        # Nur 200er cachen: TLS endet am vorgelagerten Proxy; ein interner http-Request ohne
        # X-Forwarded-Proto bekommt von WordPress einen 301 auf https, der sonst eine Stunde
        # lang allen Besuchern ausgeliefert wuerde (Redirect-Schleife) (WPHO-30).
        fastcgi_cache_valid      200 1h;
        fastcgi_cache_use_stale  error timeout updating http_500;
        fastcgi_cache_lock       on;
        fastcgi_cache_bypass     \$skip_cache;
        fastcgi_no_cache         \$skip_cache;
        # X-Forwarded-Proto im Key: http- und https-Antworten (Asset-URLs, Canonicals) nie vermischen (WPHO-30).
        # Format wird von maintenance.sh beim Purge ausgewertet (Zeile "KEY: " im Cache-Eintrag).
        fastcgi_cache_key        "\$scheme\$http_x_forwarded_proto\$request_method\$host\$request_uri";
        add_header               X-FastCGI-Cache \$upstream_cache_status;
    }

    location ~* \.(jpg|jpeg|png|gif)\$ {
        add_header Vary Accept;
        try_files \$uri\$webp_suffix \$uri =404;
        expires 30d;
        add_header Cache-Control "public, no-transform";
        log_not_found off;
    }

    location ~* \.(ico|css|js|pdf|txt|woff|woff2|ttf|svg|webp|avif)\$ {
        expires 30d;
        add_header Cache-Control "public, no-transform";
        log_not_found off;
    }

    # robots.txt kommt aus WordPress (virtuell, SEOPress), nicht als statische Datei: ohne diese Zeile faengt die
    # Regel fuer .txt unten die Anfrage ab und antwortet 404, weil keine Datei existiert.
    location = /robots.txt                 { try_files \$uri /index.php?\$args; }
    location = /xmlrpc.php                 { deny all; }

    # OPcache-Status (Basic-Auth, gleiches Passwort wie phpMyAdmin)
    location = /opcache-status {
        auth_basic           "Restricted";
        auth_basic_user_file /etc/nginx/.pma_htpasswd;
        include              snippets/fastcgi-php.conf;
        fastcgi_pass         unix:${SOCK};
        fastcgi_param        SCRIPT_FILENAME /var/lib/wp-hosting/opcache-status.php;
        include              fastcgi_params;
    }

    # PHP-FPM Pool-Status (Basic-Auth, gleiches Passwort wie phpMyAdmin)
    location = /fpm-status {
        auth_basic           "Restricted";
        auth_basic_user_file /etc/nginx/.pma_htpasswd;
        fastcgi_pass         unix:${SOCK};
        fastcgi_param        SCRIPT_FILENAME \$fastcgi_script_name;
        include              fastcgi_params;
    }
    location = /fpm-ping {
        access_log           off;
        fastcgi_pass         unix:${SOCK};
        fastcgi_param        SCRIPT_FILENAME \$fastcgi_script_name;
        include              fastcgi_params;
    }

$(if [[ -n "$ADMIN_IP" ]]; then
cat <<IPEOF
    location /wp-admin/ {
        allow ${ADMIN_IP};
        deny all;
    }
    location = /wp-login.php {
        allow ${ADMIN_IP};
        deny all;
        limit_req zone=login burst=3 nodelay;
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${SOCK};
        include fastcgi_params;
    }
IPEOF
else
cat <<NOIPEOF
    location = /wp-login.php { limit_req zone=login burst=3 nodelay; include snippets/fastcgi-php.conf; fastcgi_pass unix:${SOCK}; include fastcgi_params; }
NOIPEOF
fi)
}
EOF

# Rate-Limit Zone für wp-login (einmalig in nginx.conf wenn noch nicht vorhanden)
if ! grep -q "zone=login" /etc/nginx/nginx.conf; then
    sed -i '/http {/a\    limit_req_zone $binary_remote_addr zone=login:10m rate=1r\/s;' /etc/nginx/nginx.conf
fi

ln -sf "$NGINX_VHOST" "/etc/nginx/sites-enabled/${DOMAIN}"
log "Nginx Vhost erstellt"

# ── Datenbank anlegen ─────────────────────────────────────────────────────
MYSQL_PWD="$DB_ADMIN_PASS" mysql -h "$DB_HOST" -u "$DB_ADMIN_USER" <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'$(hostname -I | awk '{print $1}')' IDENTIFIED BY '${DB_PASS}';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX, REFERENCES, CREATE TEMPORARY TABLES, LOCK TABLES, EXECUTE, CREATE VIEW, SHOW VIEW, CREATE ROUTINE, ALTER ROUTINE, EVENT, TRIGGER ON \`${DB_NAME}\`.* TO '${DB_USER}'@'$(hostname -I | awk '{print $1}')';
FLUSH PRIVILEGES;
SQL
log "Datenbank angelegt: ${DB_NAME}"

# ── WordPress installieren ────────────────────────────────────────────────
# wp-cli 'rewrite structure/flush' nutzt intern runcommand(launch=true) und spawnt
# einen Subprozess via proc_open, der das aktuelle Arbeitsverzeichnis erbt. Läuft das
# Script aus /home/ubuntu (Standard bei 'sudo bash install-wp.sh'), kann der nologin-
# Systemuser dieses cwd nicht betreten → posix_spawn 'Permission denied' → Fatal.
# Daher ins Site-Verzeichnis wechseln, das dem Systemuser gehört.
cd "$SITE_PATH"
info "WordPress wird heruntergeladen..."
sudo -u "$SYSTEM_USER" wp core download --path="$SITE_PATH" --locale="$WP_LOCALE" --allow-root

# DB-Passwort per stdin (--prompt=dbpass), nicht als --dbpass in der argv (Prozessliste).
# stdout nach /dev/null: wp-cli druckt bei --prompt die zusammengesetzte Kommandozeile
# inklusive Passwort. Fehler kommen weiter über stderr.
printf '%s\n' "$DB_PASS" | sudo -u "$SYSTEM_USER" wp config create \
    --path="$SITE_PATH" \
    --dbname="$DB_NAME" \
    --dbuser="$DB_USER" \
    --prompt=dbpass --quiet \
    --dbhost="$DB_HOST" \
    --dbcharset="utf8mb4" \
    --dbcollate="utf8mb4_unicode_ci" \
    --extra-php="define('WP_REDIS_HOST', '127.0.0.1');
define('WP_REDIS_PORT', 6379);
define('WP_REDIS_DISABLE_BANNERS', true);
define('DISABLE_WP_CRON', true);
define('WP_POST_REVISIONS', 5);
define('EMPTY_TRASH_DAYS', 7);
define('DISALLOW_FILE_EDIT', true);
define('FORCE_SSL_ADMIN', true);
define('WP_DEBUG', false);
define('WP_DEBUG_LOG', false);
define('WP_DEBUG_DISPLAY', false);
define('WP_MEMORY_LIMIT', '256M');
define('WP_MAX_MEMORY_LIMIT', '512M');
define('AUTOSAVE_INTERVAL', 120);
define('WP_CACHE', true);
if (isset(\$_SERVER['HTTP_X_FORWARDED_PROTO']) && \$_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') { \$_SERVER['HTTPS'] = 'on'; }" \
    --allow-root >/dev/null

# Nächste freie Redis-Datenbank (1–15) über alle Sites dieser VM. db0 bleibt frei, damit
# eine Site ohne WP_REDIS_DATABASE nie den Cache einer anderen sieht (WPHO-209).
next_redis_db() {
    local used n
    used=$(grep -hoE "define\( *'WP_REDIS_DATABASE', *[0-9]+" /var/www/*/wp-config.php 2>/dev/null | grep -oE '[0-9]+$' | sort -n)
    for n in $(seq 1 15); do grep -qx "$n" <<<"$used" || { echo "$n"; return 0; }; done
    return 1
}
REDIS_DB=$(next_redis_db) || err "Keine freie Redis-Datenbank (1–15) mehr auf dieser VM"
sudo -u "$SYSTEM_USER" wp config set WP_REDIS_DATABASE "$REDIS_DB" --raw --path="$SITE_PATH" --allow-root >/dev/null
log "Redis-Datenbank ${REDIS_DB}"

# WP_CACHE_KEY_SALT trennt die Redis-Schlüssel der Sites. wp-cli ab 2.x schreibt ihn mit
# den übrigen Salts selbst (zufällig je Site); ein zweites define über --extra-php wäre
# wirkungslos und warnt bei jedem Request. Nur nachtragen, wenn er fehlt (ältere wp-cli).
if ! sudo -u "$SYSTEM_USER" wp config has WP_CACHE_KEY_SALT --path="$SITE_PATH" --allow-root 2>/dev/null; then
    sudo -u "$SYSTEM_USER" wp config set WP_CACHE_KEY_SALT "${DOMAIN}:" --path="$SITE_PATH" --allow-root >/dev/null
fi

# Lizenzschlüssel nicht über --extra-php (argv → sudo-Log), sondern per Bash vor die
# "That's all"-Zeile der wp-config.php schreiben (stdin ist schon durch --prompt belegt).
if [[ -n "${SEOPRESS_KEY:-}" ]]; then
    _cfg="${SITE_PATH}/wp-config.php"; _tmp=$(mktemp "${SITE_PATH}/.wp-config.XXXXXX"); _n=0
    while IFS= read -r _l || [[ -n "$_l" ]]; do
        if [[ "$_l" == "/* That's all, stop editing"* ]]; then
            printf "define( 'SEOPRESS_LICENSE_KEY', '%s' );\n" "$SEOPRESS_KEY"; _n=$((_n + 1))
        fi
        printf '%s\n' "$_l"
    done < "$_cfg" > "$_tmp"
    [[ $_n -eq 1 ]] || { rm -f "$_tmp"; err "wp-config.php: Einfügemarke ${_n}x gefunden (erwartet 1)"; }
    chown --reference="$_cfg" "$_tmp"; mv "$_tmp" "$_cfg"
fi

# Admin-Passwort ebenfalls per stdin (--prompt=admin_password), stdout aus demselben Grund weg.
printf '%s\n' "$WP_ADMIN_PASS" | sudo -u "$SYSTEM_USER" wp core install \
    --path="$SITE_PATH" \
    --url="https://${DOMAIN}" \
    --title="${DOMAIN}" \
    --admin_user="$WP_ADMIN_USER" \
    --prompt=admin_password --quiet \
    --admin_email="$WP_ADMIN_EMAIL" \
    --skip-email \
    --allow-root >/dev/null
log "WordPress installiert"

# ── WordPress-Einstellungen ────────────────────────────────────────────────
sudo -u "$SYSTEM_USER" wp option update timezone_string "Europe/Berlin"  --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update date_format "Y-m-d"              --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update time_format "H:i"                --path="$SITE_PATH" --allow-root
# WPLANG: en_US ist in WordPress der leere Wert. Für alle anderen Sprachen das Core-Paket
# sicherstellen (das lokalisierte Download-Paket bringt es mit, --resume oder ein
# en-Fallback von wordpress.org nicht) und die Site umschalten.
if [[ "$WP_LOCALE" == "en_US" ]]; then
    sudo -u "$SYSTEM_USER" wp option update WPLANG ""                    --path="$SITE_PATH" --allow-root
else
    sudo -u "$SYSTEM_USER" wp language core install "$WP_LOCALE"         --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp site switch-language "$WP_LOCALE"          --path="$SITE_PATH" --allow-root \
        || err "Sprachpaket ${WP_LOCALE} für WordPress nicht installierbar (Locale-Code prüfen, wordpress.org erreichbar?)"
    # Das lokalisierte Download-Paket setzt $wp_local_package, get_locale liefert dann schon
    # die Sprache und switch-language schreibt WPLANG nie. Deshalb ausdrücklich setzen.
    sudo -u "$SYSTEM_USER" wp option update WPLANG "$WP_LOCALE"         --path="$SITE_PATH" --allow-root
fi
sudo -u "$SYSTEM_USER" wp rewrite structure "/%category%/%postname%/"    --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp rewrite flush                                  --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp user update "$WP_ADMIN_USER" \
    --first_name="Danijel" \
    --last_name="Janzin" \
    --nickname="Dany" \
    --display_name="Dany" \
    --path="$SITE_PATH" --allow-root

# Kommentar-Einstellungen
sudo -u "$SYSTEM_USER" wp option update require_name_email          "1"    --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update comment_moderation          "0"    --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update comment_previously_approved "1"    --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update close_comments_for_old_posts "1"  --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update close_comments_days_old     "90"  --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update default_comment_status      "open" --path="$SITE_PATH" --allow-root

# Media-Größen
sudo -u "$SYSTEM_USER" wp option update thumbnail_size_w "300"  --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update thumbnail_size_h "300"  --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update thumbnail_crop   "1"    --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update medium_size_w    "768"  --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update medium_size_h    "0"    --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update large_size_w     "1200" --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update large_size_h     "0"    --path="$SITE_PATH" --allow-root

log "Einstellungen gesetzt (Timezone: Europe/Berlin, Sprache: ${WP_LOCALE}, Permalinks: /%category%/%postname%/)"

# ── Theme: Blocksy + Child ────────────────────────────────────────────────
# Blocksy als Standard-Theme (FSE-fähig, performant). Child wird aktiviert,
# damit Anpassungen Updates des Parent-Themes überleben.
THEMES_DIR="/etc/wp-hosting/themes"
if [[ -f "${THEMES_DIR}/blocksy.zip" ]]; then
    sudo -u "$SYSTEM_USER" wp theme install "${THEMES_DIR}/blocksy.zip" \
        --path="$SITE_PATH" --allow-root 2>/dev/null || true

    if [[ -f "${THEMES_DIR}/blocksy-child.zip" ]]; then
        sudo -u "$SYSTEM_USER" wp theme install "${THEMES_DIR}/blocksy-child.zip" --activate \
            --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
        log "Blocksy + Child Theme installiert (Child aktiv → Anpassungen update-sicher)"
    else
        sudo -u "$SYSTEM_USER" wp theme activate blocksy --path="$SITE_PATH" --allow-root
        log "Blocksy Theme installiert und aktiviert"
    fi
else
    warn "Blocksy nicht gefunden (${THEMES_DIR}/blocksy.zip) — sync-plugins.sh --themes ausführen"
fi

# ── Redis Object Cache ─────────────────────────────────────────────────────
sudo -u "$SYSTEM_USER" wp plugin install redis-cache --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
sudo -u "$SYSTEM_USER" wp redis enable --path="$SITE_PATH" --allow-root 2>/dev/null || true
log "Redis Object Cache aktiviert"

# ── FluentSMTP (E-Mail-Versand) ───────────────────────────────────────────
sudo -u "$SYSTEM_USER" wp plugin install fluent-smtp --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
log "FluentSMTP installiert (→ SMTP-Zugangsdaten in WP-Admin → FluentSMTP eintragen)"

# ── WebP Bildoptimierung ──────────────────────────────────────────────────
sudo -u "$SYSTEM_USER" wp plugin install webp-converter-for-media --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
log "Converter for Media installiert (WebP-Konvertierung bei Upload)"

# ── Two Factor (2FA für WP-Admin) ────────────────────────────────────────
sudo -u "$SYSTEM_USER" wp plugin install two-factor --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
log "Two Factor installiert (→ Profil → Two Factor Options → QR-Code scannen)"

# ── SEOpress ──────────────────────────────────────────────────────────────
sudo -u "$SYSTEM_USER" wp plugin install wp-seopress --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
SEOPRESS_PRO_ZIP="/etc/wp-hosting/plugins/seopress-pro.zip"
if [[ -f "$SEOPRESS_PRO_ZIP" ]]; then
    sudo -u "$SYSTEM_USER" wp plugin install "$SEOPRESS_PRO_ZIP" --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
    log "SEOpress + SEOpress Pro installiert"
else
    log "SEOpress installiert (Pro ZIP nicht gefunden → /etc/wp-hosting/plugins/seopress-pro.zip)"
fi

# ── FAZ Cookie Manager (DSGVO Cookie Consent) ────────────────────────────
FAZ_URL=$(curl -s https://api.github.com/repos/fabiodalez-dev/FAZ-Cookie-Manager/releases/latest \
    | grep "browser_download_url.*full\.zip" | head -1 | sed 's/.*"\(https[^"]*\)".*/\1/' || true)
if [[ -n "$FAZ_URL" ]]; then
    sudo -u "$SYSTEM_USER" wp plugin install "$FAZ_URL" --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
    log "FAZ Cookie Manager installiert (→ Setup-Wizard in WP-Admin ausführen)"
else
    warn "FAZ Cookie Manager: GitHub-URL nicht gefunden — manuell installieren"
fi

# ── Antispam Bee (Kommentar-Spam) ─────────────────────────────────────────
sudo -u "$SYSTEM_USER" wp plugin install antispam-bee --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
sudo -u "$SYSTEM_USER" wp option update antispam_bee \
    '{"regexp_check":1,"gravatar_check":1,"time_check":1,"country_code":"","flag_spam":0,"delete_spam":1,"spam_delete_days":7,"generate_css":0,"already_commented":0,"safe_number_chars":0,"no_comment_reason":0}' \
    --format=json --path="$SITE_PATH" --allow-root 2>/dev/null || true
log "Antispam Bee aktiviert"

# ── Cloudflare Turnstile (Fake-Anmeldungen / Bot-Schutz) ──────────────────
sudo -u "$SYSTEM_USER" wp plugin install simple-cloudflare-turnstile --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
log "Cloudflare Turnstile installiert (→ Site Key + Secret Key in WP-Admin eintragen)"

# ── Nginx Helper (FastCGI Cache-Invalidierung — für alle Site-Typen) ───────
# Purge des Plugins AUS (WHS-26): get_request braucht eine Purge-Location, die es nicht gibt,
# unlink_files scheitert an den Rechten (Cache gehört www-data). Jede Änderung schickte sonst
# nutzlose GET-Anfragen über die öffentliche Adresse. Geleert wird per cache-purge-marker.php.
sudo -u "$SYSTEM_USER" wp plugin install nginx-helper --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
sudo -u "$SYSTEM_USER" wp option update rt_wp_nginx_helper_options \
    '{"enable_purge":null,"cache_method":"enable_fastcgi","purge_method":"get_request","enable_map":null,"enable_log":null,"log_level":"INFO","log_filesize":"5","enable_stamp":null,"purge_homepage_on_edit":"1","purge_homepage_on_del":"1","purge_archive_on_edit":"1","purge_archive_on_del":"1","purge_archive_on_new_comment":"1","purge_archive_on_deleted_comment":"1","purge_page_on_mod":"1","purge_page_on_new_comment":"1","purge_page_on_deleted_comment":"1","nginx_server_ip":"127.0.0.1","purge_url":"","redis_hostname":"127.0.0.1","redis_port":"6379","redis_prefix":"nginx-cache:"}' \
    --format=json --path="$SITE_PATH" --allow-root 2>/dev/null || true
log "Nginx Helper installiert (eigener Purge aus — Cache-Leerung über cache-purge-marker.php)"

# ── Fluent Forms (Formulare — Free-Basis + Pro-Add-on) ─────────────────────
# Pro ist ein Add-on und benötigt die Free-Basis aus dem WP-Repo darunter.
sudo -u "$SYSTEM_USER" wp plugin install fluentform --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
FLUENTFORM_PRO_ZIP="/etc/wp-hosting/plugins/fluentformpro.zip"
if [[ -f "$FLUENTFORM_PRO_ZIP" ]]; then
    sudo -u "$SYSTEM_USER" wp plugin install "$FLUENTFORM_PRO_ZIP" --activate --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
    log "Fluent Forms + Fluent Forms Pro installiert"

    # Lizenz hinterlegen UND aktivieren. Das blosse Setzen der Option genuegt NICHT —
    # die Aktivierung ist ein Remote-Call (EDD activate_license) an wpmanageninja.
    # tryActivateLicense() ist genau der Handler, den auch das Admin-Formular ausloest.
    # Der Key wird per eval-file uebergeben, damit er nicht in der Prozessliste steht.
    # Hinweis: FluentFormAddOnChecker ist eine plugin-interne Klasse, kein offizielles
    # API — schlaegt der Aufruf fehl (z.B. nach Umbenennung), gibt es nur eine Warnung.
    if [[ -n "${FLUENTFORM_KEY:-}" ]]; then
        FF_ACT_PHP=$(mktemp /tmp/ffact.XXXXXX.php)
        chmod 600 "$FF_ACT_PHP"
        cat > "$FF_ACT_PHP" <<'FFEOF'
<?php
$key = trim(getenv('FF_LICENSE_KEY'));
if (!$key) { echo "no-key\n"; return; }
update_option('_ff_fluentform_pro_license_key', $key);
if (!class_exists('FluentFormAddOnChecker')) { echo "no-class\n"; return; }
$checker = FluentFormAddOnChecker::getInstance();
if (!is_object($checker) || !method_exists($checker, 'tryActivateLicense')) { echo "no-method\n"; return; }
$res = $checker->tryActivateLicense($key);
echo (is_array($res) && isset($res['status'])) ? $res['status'] . "\n" : "unknown\n";
FFEOF
        # Kein chown: die Datei enthaelt keinen Schluessel (der kommt per Env), sie muss
        # nur vom Site-User lesbar sein. Ein Eigentuemerwechsel wuerde das spaetere rm
        # in /tmp (Sticky Bit) unnoetig erschweren.
        chmod 644 "$FF_ACT_PHP"
        FF_STATUS=$(FF_LICENSE_KEY="$FLUENTFORM_KEY" sudo -u "$SYSTEM_USER" --preserve-env=FF_LICENSE_KEY \
            wp eval-file "$FF_ACT_PHP" --path="$SITE_PATH" --allow-root 2>/dev/null | tr -d '\r' | tail -1)
        rm -f "$FF_ACT_PHP"
        if [[ "$FF_STATUS" == "valid" ]]; then
            log "Fluent Forms Pro Lizenz aktiviert"
        else
            warn "Fluent Forms Pro Lizenz NICHT aktiviert (Status: ${FF_STATUS:-keine Antwort}) — im wp-admin nachholen"
        fi
    fi
else
    log "Fluent Forms (Free) installiert — Pro-ZIP nicht gefunden (→ /etc/wp-hosting/plugins/fluentformpro.zip)"
fi

# ── WooCommerce ────────────────────────────────────────────────────────────
if [[ "$SITE_TYPE" == "woocommerce" ]]; then
    info "WooCommerce wird installiert..."
    # Erst installieren, Sprachpaket laden, DANN aktivieren: WooCommerce legt bei der
    # Aktivierung seine Seiten (Cart/Checkout/My account) über _x() an — liegt das
    # Sprachpaket da schon, heißen sie Warenkorb/Kasse/Mein Konto, sonst bleiben sie englisch.
    sudo -u "$SYSTEM_USER" wp plugin install woocommerce --path="$SITE_PATH" --allow-root || warn "Install-Schritt fehlgeschlagen, uebersprungen"
    if [[ "$WP_LOCALE" != "en_US" ]]; then
        sudo -u "$SYSTEM_USER" wp language plugin install woocommerce "$WP_LOCALE" --path="$SITE_PATH" --allow-root 2>/dev/null \
            || warn "Sprachpaket ${WP_LOCALE} für WooCommerce nicht gefunden — Shop-Seiten bleiben englisch"
    fi
    sudo -u "$SYSTEM_USER" wp plugin activate woocommerce --path="$SITE_PATH" --allow-root || warn "WooCommerce-Aktivierung fehlgeschlagen"
    log "WooCommerce installiert"
fi

# ── Blocksy Companion Pro (Theme-Erweiterung) ─────────────────────────────
PLUGINS_DIR="/etc/wp-hosting/plugins"
if [[ -f "${PLUGINS_DIR}/blocksy-companion-pro.zip" ]]; then
    install_local_zip "${PLUGINS_DIR}/blocksy-companion-pro.zip" "Blocksy Companion Pro"
    log "Blocksy Companion Pro installiert (Theme-Builder, Header/Footer, Custom Post Types)"
fi

# ── TranslatePress (Mehrsprachigkeit) — Free-Basis + Business-Addon ────────
# Beide ZIPs kommen aus dem Bucket (Dany laedt dort die aktuellen Staende hoch);
# das Business-Addon laeuft nur mit aktiver Free-Basis, daher diese Reihenfolge.
if [[ -f "${PLUGINS_DIR}/translatepress-free.zip" ]]; then
    install_local_zip "${PLUGINS_DIR}/translatepress-free.zip" "TranslatePress"
    log "TranslatePress (Free-Basis) installiert"
    if [[ -f "${PLUGINS_DIR}/translatepress-business.zip" ]]; then
        install_local_zip "${PLUGINS_DIR}/translatepress-business.zip" "TranslatePress Business"
        log "TranslatePress Business installiert (Mehrsprachigkeits-Addon)"
    fi
fi

# ── Site-Type-spezifische Pro-Plugins ─────────────────────────────────────
if [[ "$SITE_TYPE" == "woocommerce" ]]; then
    # Kein FunnelKit und kein Rechnungs-Plugin mehr (Entscheidung 2026-10-26): E-Mail-Marketing
    # und Rechnungen kommen aus externen Diensten, die je Shop ein eigenes Plugin mitbringen.

    # Weitere Pro-Plugins aus dem Bucket (Entscheidung 2026-10-26): Datenbank-Bereinigung,
    # Medienordner und die BYOK-Brücke für TranslatePress (braucht dessen Free-Basis
    # von oben). Lizenzen je Shop von Hand. GP Premium bewusst nicht: braucht das GeneratePress-
    # Theme als aktives Theme, auf Blocksy lädt es keins seiner Module. Permalink Manager Pro
    # entfernt (2026-12-07, WPHO-202): lief ohne Lizenz, bekam keine Sicherheitsupdates und
    # wurde auf keinem Shop gebraucht; Kategoriepfade kann WooCommerce selbst (/produkt/%product_cat%).
    for PZ in advanced-database-cleaner-premium happyfiles-pro tp-byok-bridge; do
        if install_local_zip "${PLUGINS_DIR}/${PZ}.zip" "$PZ"; then
            log "${PZ} installiert"
        fi
    done

    # Payment Gateways — nur Plugin-Install + Aktivierung; API-Keys je Shop manuell
    info "Payment Gateways werden installiert (API-Keys je Shop manuell konfigurieren)..."
    PAYMENT_GATEWAYS=(
        mollie-payments-for-woocommerce
        woocommerce-paypal-payments
        woocommerce-gateway-stripe
        woocommerce-gateway-amazon-payments-advanced
    )
    for PG_SLUG in "${PAYMENT_GATEWAYS[@]}"; do
        if sudo -u "$SYSTEM_USER" wp plugin install "$PG_SLUG" --activate --path="$SITE_PATH" --allow-root 2>/dev/null; then
            log "Payment Gateway: ${PG_SLUG}"
        else
            warn "Payment Gateway ${PG_SLUG} fehlgeschlagen (Slug prüfen / WP-Repo erreichbar?)"
        fi
    done
    # Am Zustand prüfen, nicht am Exit-Code (WPHO-34): ein Gateway kann sich installieren, aber
    # bei der Aktivierung still scheitern (fehlende Abhängigkeit, Fatal im Plugin) — dann fehlt
    # die Zahlart im Checkout, ohne dass es jemand merkt. Laut warnen, nicht abbrechen.
    PG_INACTIVE=()
    for PG_SLUG in "${PAYMENT_GATEWAYS[@]}"; do
        sudo -u "$SYSTEM_USER" wp plugin is-active "$PG_SLUG" --path="$SITE_PATH" 2>/dev/null || PG_INACTIVE+=("$PG_SLUG")
    done
    if (( ${#PG_INACTIVE[@]} > 0 )); then
        warn "${RED}${BOLD}Payment Gateway(s) NICHT aktiv: ${PG_INACTIVE[*]}${NC} — im WP-Admin prüfen und aktivieren, sonst fehlt die Zahlart im Checkout!"
    else
        log "Payment Gateways aktiv geprüft (${#PAYMENT_GATEWAYS[@]}/${#PAYMENT_GATEWAYS[@]})"
    fi

    # ── Produktfeeds (Lean-Architektur: PFM für ALLE Feeds, PMW für alle Pixel) ──
    # Product Feed Manager (Free): erzeugt JEDEN Katalog/Feed — Google (Content-API-
    #   Auto-Sync), Meta, TikTok, Pinterest, Bing Shopping, Idealo/Preisvergleiche.
    #   Free deckt 24h-Schedule, Custom Fields, Varianten als eigene Zeilen ab.
    #   200-Produkte/Feed-Limit → Pro-Lizenz MANUELL auf Shop mit >200 Produkten
    #   aktivieren (kein Auto-Install, da nur 1-Site-Lizenz).
    # KEINE offiziellen Channel-Plugins (Google/Meta/TikTok for WooCommerce) und KEIN
    #   Pinterest-Plugin (buggy) — PMW + PFM decken Pixel + Feeds vollständig ab.
    info "Product Feed Manager wird installiert (Feed-Konfig je Shop manuell)..."
    if sudo -u "$SYSTEM_USER" wp plugin install best-woocommerce-feed --activate --path="$SITE_PATH" --allow-root 2>/dev/null; then
        log "Product Feed Manager (Free) installiert"
    else
        warn "Product Feed Manager fehlgeschlagen (Slug: best-woocommerce-feed)"
    fi

    # ── Pixel Manager (PMW): EIN Pixel-Tool für alle Ad-Plattformen ──────────
    # Free = Google Ads + GA4 + Meta. Pro (Bucket-ZIP) = TikTok, Pinterest,
    #   Microsoft/Bing, Snapchat … + Server-Side CAPI. Ersetzt Google Tag Manager.
    #   Consent-Gating je Shop über FAZ Cookie Manager (Consent Mode v2).
    #   Pixel-IDs/CAPI je Shop manuell in der GUI. GA4-Measurement-ID setzt das
    #   Provisioning (provision-endpoint.sh, ensure_ga4) — hier nichts eintragen.
    if sudo -u "$SYSTEM_USER" wp plugin install woocommerce-google-adwords-conversion-tracking-tag --activate --path="$SITE_PATH" --allow-root 2>/dev/null; then
        log "Pixel Manager (Free-Basis) installiert"
    else
        warn "Pixel Manager fehlgeschlagen (Slug: woocommerce-google-adwords-conversion-tracking-tag)"
    fi
    if [[ -f "${PLUGINS_DIR}/pixel-manager-pro.zip" ]]; then
        install_local_zip "${PLUGINS_DIR}/pixel-manager-pro.zip" "Pixel Manager PRO"
        log "Pixel Manager PRO installiert (TikTok/Pinterest/Bing + Server-Side CAPI)"
        # Microsoft Clarity gibt es erst ab 1.68.0: mit 1.58.9 stand die ID in den Optionen,
        # aber nie im HTML. Eine veraltete Bucket-ZIP soll auffallen, nicht still durchlaufen.
        PMW_MIN="1.68.0"
        PMW_VER=$(sudo -u "$SYSTEM_USER" wp plugin get pixel-manager-pro-for-woocommerce --field=version --path="$SITE_PATH" 2>/dev/null || true)
        if [[ -z "$PMW_VER" || "$(printf '%s\n%s\n' "$PMW_MIN" "$PMW_VER" | sort -V | head -n1)" != "$PMW_MIN" ]]; then
            warn "Pixel Manager PRO ${PMW_VER:-unbekannt} ist älter als ${PMW_MIN} (kein Clarity) — neuere pixel-manager-pro.zip in den Plugin-Bucket legen"
        fi
    else
        warn "Pixel Manager PRO ZIP fehlt: ${PLUGINS_DIR}/pixel-manager-pro.zip — für TikTok/Pinterest/Bing + CAPI nötig"
    fi
fi

# ── Sprachpakete für alle Plugins und Themes ──────────────────────────────
# Erst jetzt, wenn der Stack komplett ist. Zieht die Übersetzungen von wordpress.org
# für alles, was dort gelistet ist; Pro-/Bucket-Plugins bringen ihre eigenen mit und
# werden still übersprungen. Für en_US gibt es nichts zu laden.
if [[ "$WP_LOCALE" != "en_US" ]]; then
    info "Sprachpakete ${WP_LOCALE} werden installiert..."
    sudo -u "$SYSTEM_USER" wp language plugin install --all "$WP_LOCALE" --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp language theme  install --all "$WP_LOCALE" --path="$SITE_PATH" --allow-root 2>/dev/null || true
    log "Sprachpakete ${WP_LOCALE} installiert (Plugins + Themes, soweit auf wordpress.org vorhanden)"
fi

# ── Bloat entfernen ───────────────────────────────────────────────────────
# Überflüssige Plugins
sudo -u "$SYSTEM_USER" wp plugin delete hello akismet \
    --path="$SITE_PATH" --allow-root 2>/dev/null || true

# Default-Themes löschen — Blocksy ist aktiv, twentytwentyfive bleibt als Notfall-Fallback
# (wp theme delete weigert sich aktive Themes oder Parents aktiver Themes zu löschen)
for theme in twentytwentyone twentytwentytwo twentytwentythree twentytwentyfour; do
    sudo -u "$SYSTEM_USER" wp theme delete "$theme" \
        --path="$SITE_PATH" --allow-root 2>/dev/null || true
done

# Standard-Inhalte
sudo -u "$SYSTEM_USER" wp post delete 1 2 --force \
    --path="$SITE_PATH" --allow-root 2>/dev/null || true   # Hello World + Sample Page
sudo -u "$SYSTEM_USER" wp comment delete 1 --force \
    --path="$SITE_PATH" --allow-root 2>/dev/null || true   # Standard-Kommentar

# Pingbacks / Trackbacks deaktivieren
sudo -u "$SYSTEM_USER" wp option update default_ping_status "closed" \
    --path="$SITE_PATH" --allow-root
sudo -u "$SYSTEM_USER" wp option update default_pingback_flag "0" \
    --path="$SITE_PATH" --allow-root

# Admin-E-Mail-Bestätigung deaktivieren (WordPress-Nag alle 6 Monate)
sudo -u "$SYSTEM_USER" wp option update admin_email_lifespan "2147483647" \
    --path="$SITE_PATH" --allow-root

# WordPress-eigene Registrierungsseite deaktivieren (WooCommerce nicht betroffen)
sudo -u "$SYSTEM_USER" wp option update users_can_register "0" \
    --path="$SITE_PATH" --allow-root

# Sicherheits-Dateien entfernen
rm -f "${SITE_PATH}/readme.html" \
      "${SITE_PATH}/license.txt" \
      "${SITE_PATH}/wp-config-sample.php"

# WooCommerce-Tracking + Marketing + Einstellungen
if [[ "$SITE_TYPE" == "woocommerce" ]]; then
    sudo -u "$SYSTEM_USER" wp option update woocommerce_allow_tracking "no"                  --path="$SITE_PATH" --allow-root 2>/dev/null || true
    # WooCommerce-eigener „Coming soon“-Modus aus: Vor dem Go-Live schützt unser Wartungsmodus
    # (.maintenance-active). Woos Modus versteckt sonst Shop-Seiten und die AGB (Terms-Seite) und bliebe
    # nach dem Go-Live still an (best4software.com, WPHO-37).
    sudo -u "$SYSTEM_USER" wp option update woocommerce_coming_soon "no"                     --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_store_pages_only "no"                --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_show_marketplace_suggestions "no"    --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_remote_logging_enabled "no"          --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_default_country "DE"                 --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_currency "EUR"                       --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_weight_unit "kg"                     --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_dimension_unit "cm"                  --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_enable_guest_checkout "yes"          --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_enable_checkout_login_reminder "yes" --path="$SITE_PATH" --allow-root 2>/dev/null || true

    # E-Mail-Absender
    sudo -u "$SYSTEM_USER" wp option update woocommerce_email_from_name    "${WOO_SHOP_NAME}"                                              --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_email_from_address "noreply@${DOMAIN}"                                             --path="$SITE_PATH" --allow-root 2>/dev/null || true
    sudo -u "$SYSTEM_USER" wp option update woocommerce_email_footer_text  "${WOO_SHOP_NAME} | https://${DOMAIN} | Impressum: https://${DOMAIN}/impressum" --path="$SITE_PATH" --allow-root 2>/dev/null || true
fi

log "Bloat entfernt (Plugins, Themes, Demo-Inhalte, Pingbacks, Sicherheitsdateien)"

# ── WooCommerce: Rechtliche Seiten (Digital-Only) ─────────────────────────
if [[ "$SITE_TYPE" == "woocommerce" ]]; then
    info "Rechtliche Seiten werden als Entwurf angelegt..."
    # Als Entwurf (WHS-13, Entscheidung 2026-12-13): Platzhaltertexte duerfen nie oeffentlich
    # stehen. Die Optionen unten duerfen auf Entwuerfe zeigen: WooCommerce zeigt die AGB-Checkbox
    # weiter an (Link fuehrt bis zur Veroeffentlichung ins Leere), get_privacy_policy_url() liefert
    # fuer einen Entwurf nichts, Menueeintraege auf Entwuerfe blendet WordPress aus. Menues legt
    # dieses Script keine an. Vor dem Livegang muessen die Seiten befuellt und veroeffentlicht sein.

    IMPRESSUM_ID=$(sudo -u "$SYSTEM_USER" wp post create \
        --post_type=page --post_title="Impressum" --post_name="impressum" \
        --post_status=draft \
        --post_content="<p><em>[Impressum-Text hier einfügen]</em></p><p>Empfehlung: <a href=\"https://www.it-recht-kanzlei.de\">IT-Recht Kanzlei</a></p>" \
        --porcelain --path="$SITE_PATH" --allow-root)

    DATENSCHUTZ_ID=$(sudo -u "$SYSTEM_USER" wp post create \
        --post_type=page --post_title="Datenschutzerklaerung" --post_name="datenschutz" \
        --post_status=draft \
        --post_content="<p><em>[Datenschutzerklärung hier einfügen]</em></p><p>Empfehlung: <a href=\"https://www.it-recht-kanzlei.de\">IT-Recht Kanzlei</a></p>" \
        --porcelain --path="$SITE_PATH" --allow-root)

    AGB_ID=$(sudo -u "$SYSTEM_USER" wp post create \
        --post_type=page --post_title="AGB" --post_name="agb" \
        --post_status=draft \
        --post_content="<p><em>[AGB hier einfügen]</em></p><p>Empfehlung: <a href=\"https://www.it-recht-kanzlei.de\">IT-Recht Kanzlei</a></p>" \
        --porcelain --path="$SITE_PATH" --allow-root)

    WIDERRUF_ID=$(sudo -u "$SYSTEM_USER" wp post create \
        --post_type=page --post_title="Widerrufsbelehrung" --post_name="widerrufsbelehrung" \
        --post_status=draft \
        --post_content="<p><em>[Widerrufsbelehrung fuer digitale Gueter hier einfuegen]</em></p><p>Hinweis: Bei digitalen Produkten erlischt das Widerrufsrecht mit Beginn der Ausfuehrung (Paragraph 356 Abs. 6 BGB).</p><p>Empfehlung: <a href=\"https://www.it-recht-kanzlei.de\">IT-Recht Kanzlei</a></p>" \
        --porcelain --path="$SITE_PATH" --allow-root)

    LIEFERUNG_ID=$(sudo -u "$SYSTEM_USER" wp post create \
        --post_type=page --post_title="Lieferung und Download" --post_name="lieferung" \
        --post_status=draft \
        --post_content="<p><em>[Lieferbedingungen fuer digitale Produkte hier einfuegen]</em></p><p>Digitale Produkte werden nach abgeschlossener Zahlung sofort per Download bereitgestellt.</p>" \
        --porcelain --path="$SITE_PATH" --allow-root)

    # WooCommerce/WordPress Seiten zuweisen
    sudo -u "$SYSTEM_USER" wp option update woocommerce_terms_page_id     "$AGB_ID"         --path="$SITE_PATH" --allow-root
    sudo -u "$SYSTEM_USER" wp option update wp_page_for_privacy_policy    "$DATENSCHUTZ_ID" --path="$SITE_PATH" --allow-root

    # Versandkostenrechner im Warenkorb ausblenden (digital = kein Versand)
    sudo -u "$SYSTEM_USER" wp option update woocommerce_enable_shipping_calc "no" --path="$SITE_PATH" --allow-root 2>/dev/null || true

    log "Rechtliche Seiten als ENTWURF angelegt: Impressum (${IMPRESSUM_ID}), Datenschutz (${DATENSCHUTZ_ID}), AGB (${AGB_ID}), Widerruf (${WIDERRUF_ID}), Lieferung (${LIEFERUNG_ID})"
fi

# ── Admin-Notices aufräumen ───────────────────────────────────────────────
# Entfernt die Dauer-Banner der Stack-Plugins im Dashboard, indem genau die
# Dismissal-Persistenz gesetzt wird, die der jeweilige Klick setzen wuerde —
# KEIN pauschales Notice-Unterdruecken (echte Warnungen bleiben sichtbar).
# Redis-Banner laufen ueber WP_REDIS_DISABLE_BANNERS in der wp-config (oben).
NOTICE_PHP=$(mktemp /tmp/notices.XXXXXX.php)
cat > "$NOTICE_PHP" <<'NOTICEEOF'
<?php
// Converter for Media: Welcome-Notice (zeigt bis webpc_is_new_installation != '1')
update_option('webpc_is_new_installation', '0');

// Blocksy Companion (Freemius): Opt-in-Notice per anonymem Skip beenden
if (function_exists('blocksy_companion_fs') && is_object(blocksy_companion_fs())) {
    try { blocksy_companion_fs()->skip_connection(); } catch (\Throwable $e) {}
}

// Core: "Welcome to WordPress!"-Panel aus + Standard-Anordnung der Dashboard-Widgets
// (Referenz-Layout von 4you.download, 2026-08-18: Redis+Matomo | Consent+GA |
// FluentSMTP | Site Health+Fluent Forms). Unbekannte Widget-IDs ignoriert WP einfach.
$widget_order = array(
    'normal'  => 'dashboard_rediscache,seopress_matomo_dashboard_widget',
    'side'    => 'faz_consent_widget,seopress_ga_dashboard_widget',
    'column3' => 'fluentsmtp_reports_widget',
    'column4' => 'dashboard_site_health,fluentform_stat_widget',
);
foreach (get_users(array('role' => 'administrator', 'fields' => 'ID')) as $uid) {
    update_user_meta($uid, 'show_welcome_panel', 0);
    update_user_meta($uid, 'meta-box-order_dashboard', $widget_order);
}
echo "notices-cleaned\n";
NOTICEEOF
chmod 644 "$NOTICE_PHP"
if sudo -u "$SYSTEM_USER" wp eval-file "$NOTICE_PHP" --path="$SITE_PATH" --allow-root 2>/dev/null | grep -q 'notices-cleaned'; then
    log "Admin-Notices aufgeräumt (WebP/Blocksy/Welcome-Panel; Redis via wp-config)"
else
    warn "Admin-Notices-Aufräumen fehlgeschlagen — Banner ggf. im Dashboard wegklicken"
fi
rm -f "$NOTICE_PHP"

# ── Must-Use Plugin: Cache-Check deaktivieren ────────────────────────────
mkdir -p "${SITE_PATH}/wp-content/mu-plugins"

# Dashboard entrümpeln: die vier Core-Widgets (At a Glance, Activity, Quick Draft,
# Events and News) braucht auf den Hosting-Sites niemand — die nützlichen Widgets
# (Redis, Site Health, FluentSMTP, Fluent Forms, Matomo, Cookie Consent) bleiben.
cat > "${SITE_PATH}/wp-content/mu-plugins/dashboard-cleanup.php" <<'MUPLUGIN'
<?php
/**
 * Plugin Name: Dashboard Cleanup
 * Description: Entfernt die vier Core-Dashboard-Widgets (At a Glance, Activity, Quick Draft, Events and News).
 */
add_action('wp_dashboard_setup', function () {
    remove_meta_box('dashboard_right_now',   'dashboard', 'normal'); // At a Glance
    remove_meta_box('dashboard_activity',    'dashboard', 'normal'); // Activity
    remove_meta_box('dashboard_quick_press', 'dashboard', 'side');   // Quick Draft
    remove_meta_box('dashboard_primary',     'dashboard', 'side');   // WP Events and News
}, 99);
MUPLUGIN

# Blocksy-Footer: Standard-Copyright mit Markenhinweis statt "WordPress Theme by
# Creative Themes". Greift nur, solange im Customizer nichts anderes gesetzt ist.
# Marke aus der Option wph_brand_name (setzen: wp option update wph_brand_name "<Marke>"),
# sonst Site-Titel. Englischer Text bei en_*-Locale (auch TranslatePress-EN-Seiten).
# {current_year} ersetzt Blocksy beim Rendern — das Jahr ist damit dynamisch.
cat > "${SITE_PATH}/wp-content/mu-plugins/footer-copyright.php" <<'MUPLUGIN'
<?php
/**
 * Plugin Name: Footer Copyright
 * Description: Blocksy-Footer-Copyright-Standard: Jahr + Marke + Holding-Hinweis statt Theme-Werbung.
 */
add_filter('blocksy:footer:copyright:default-value', function () {
    $brand = trim((string) get_option('wph_brand_name', ''));
    if ($brand === '') {
        $brand = get_bloginfo('name');
    }
    $brand = esc_html($brand);
    if (strpos(determine_locale(), 'en') === 0) {
        return "&copy; {current_year} {$brand} is a brand of Janzin Holding, owner Danijel Janzin";
    }
    return "&copy; {current_year} {$brand} ist ein Brand der Janzin Holding, Inh. Danijel Janzin";
});
MUPLUGIN

# eazyanalytics-Pixel: Host + Key setzt das Provisioning (provision-endpoint.sh) als Optionen —
# hier bewusst kein Hostname (public Repo). Tracking ist consent-pflichtig (advanced/Replays):
# die FAZ-Filter stufen das Script als "analytics" ein, FAZ blockt es bis zum Opt-in.
# Die Platzhalterseite (maintenance-mode.php) lädt es nie — dort gibt es kein Consent-Banner.
cat > "${SITE_PATH}/wp-content/mu-plugins/eazyanalytics-pixel.php" <<'MUPLUGIN'
<?php
/**
 * Plugin Name: eazyanalytics Pixel
 * Description: Tracking-Snippet, sobald das Provisioning pixel_host + pixel_key gesetzt hat; FAZ blockt es bis zum Cookie-Opt-in (Kategorie analytics).
 */
function wph_eazy_pixel_host() {
    $h = get_option('eazyanalytics_pixel_host');
    return (is_string($h) && preg_match('/^[a-z0-9.-]+$/i', $h)) ? $h : '';
}
add_action('wp_head', function () {
    $h = wph_eazy_pixel_host();
    $k = get_option('eazyanalytics_pixel_key');
    if (!$h || !is_string($k) || !preg_match('/^[A-Za-z0-9]+$/', $k)) {
        return;
    }
    echo '<script defer src="https://' . $h . '/pixel/' . $k . '"></script>' . "\n";
}, 20);
add_filter('faz_blocking_rules', function ($map) {
    $h = wph_eazy_pixel_host();
    if ($h) { $map[$h] = 'analytics'; }
    return $map;
});
add_filter('faz_blocking_rules_client', function ($providers) {
    $h = wph_eazy_pixel_host();
    if ($h) { $providers[$h] = array('analytics'); }
    return $providers;
});
// Widerruf: FAZ löscht beim Ablehnen und bei jedem Aufruf ohne Einwilligung alle Cookies und
// Local-Storage-Einträge, deren Name zu einer gesperrten Kategorie passt. Die Einträge des Trackers
// heißen __<Pixel-Key>_visitor_uuid usw.; ohne dieses Muster blieben sie nach dem Widerruf stehen.
add_filter('faz_store_data', function ($store) {
    $k = get_option('eazyanalytics_pixel_key');
    if (is_array($store) && wph_eazy_pixel_host() && is_string($k) && preg_match('/^[A-Za-z0-9]+$/', $k)) {
        $store['_cookieCategoryMap'] = array('__' . $k . '_*' => 'analytics') + (array) ($store['_cookieCategoryMap'] ?? array());
    }
    return $store;
});
MUPLUGIN

cat > "${SITE_PATH}/wp-content/mu-plugins/server-cache.php" <<'MUPLUGIN'
<?php
/**
 * Caching wird durch Nginx FastCGI Cache + Redis auf Server-Ebene gehandhabt.
 * Deaktiviert den WordPress Site Health Page-Cache-Check.
 */
add_filter('site_status_tests', function($tests) {
    unset($tests['async']['page_cache']);
    return $tests;
});
MUPLUGIN

# Cache-Purge-Marker (WHS-26): bei Inhaltsänderungen Marker in den Spool-Ordner der Site,
# der Root-Dienst wp-cache-purge leert dann nur den FastCGI-Cache dieser Domain.
# Spool-Ordner gehört dem Site-User (nur er kann dort einen Marker legen), Basis root 0755.
install -d -m 755 -o root -g root /var/lib/wp-cache-purge
install -d -m 700 -o "$SYSTEM_USER" -g "$SYSTEM_USER" "/var/lib/wp-cache-purge/${DOMAIN}"
if [[ -f /usr/local/lib/wp-hosting/cache-purge-marker.php ]]; then
    install -m 640 -o "$SYSTEM_USER" -g "$SYSTEM_USER" /usr/local/lib/wp-hosting/cache-purge-marker.php \
        "${SITE_PATH}/wp-content/mu-plugins/cache-purge-marker.php"
    if [[ -f /etc/systemd/system/wp-cache-purge@.path ]]; then
        systemctl enable --now "wp-cache-purge@${DOMAIN}.path" >/dev/null 2>&1 \
            || warn "wp-cache-purge@${DOMAIN}.path ließ sich nicht starten (der Watchdog versucht es alle 5 min)"
    else
        warn "wp-cache-purge@.path fehlt — Cache-Purge greift erst nach setup-web.sh"
    fi
else
    warn "cache-purge-marker.php fehlt (setup-web.sh nicht aktuell) — Seitenänderungen erst nach Cache-Ablauf sichtbar"
fi

cat > "${SITE_PATH}/wp-content/mu-plugins/performance.php" <<'MUPLUGIN'
<?php
/**
 * Performance & Security:
 * - Heartbeat im Frontend deaktivieren, im Admin auf 60 Sek. drosseln
 * - Admin-Bar für Nicht-Admins ausblenden
 * - Author-Enumeration blockieren
 */

// Heartbeat
add_filter('heartbeat_settings', function($settings) {
    $settings['interval'] = 60;
    return $settings;
});
add_action('init', function() {
    if (!is_admin()) {
        wp_deregister_script('heartbeat');
    }
});

// Admin-Bar für Nicht-Admins ausblenden
add_action('after_setup_theme', function() {
    if (!current_user_can('manage_options')) {
        show_admin_bar(false);
    }
});

// Author-Enumeration blockieren
add_action('template_redirect', function() {
    if (is_author() && isset($_GET['author'])) {
        wp_redirect(home_url('/'), 301);
        exit;
    }
});
add_action('init', function() {
    if (preg_match('/\?author=([0-9]*)/i', $_SERVER['REQUEST_URI'])) {
        wp_redirect(home_url('/'), 301);
        exit;
    }
});
MUPLUGIN

log "Must-Use Plugins erstellt (Cache-Check, Heartbeat, Admin-Bar, Author-Enumeration)"

# ── Must-Use Plugin: Digital Checkout Consent (nur WooCommerce) ───────────
if [[ "$SITE_TYPE" == "woocommerce" ]]; then
    cat > "${SITE_PATH}/wp-content/mu-plugins/digital-checkout.php" <<'MUPLUGIN'
<?php
/**
 * Digital Goods Checkout: Widerrufsrecht-Checkbox (§ 356 Abs. 6 BGB, Fassung ab 19.06.2026)
 *
 * Zeigt beim Checkout eine Pflicht-Checkbox an, wenn der Warenkorb mindestens
 * ein virtuelles ODER downloadbares Produkt enthält (Lizenzschlüssel-Produkte
 * sind nur virtuell). Nur physische Produkte: keine Checkbox.
 *
 * Zwei Wege, weil WooCommerce zwei Checkouts hat:
 * - Klassischer Checkout (Shortcode): Checkbox über woocommerce_review_order_before_submit,
 *   Prüfung über woocommerce_checkout_process.
 * - Block-Checkout: Additional Checkout Fields API (woocommerce_register_additional_checkout_field,
 *   Location 'order', Typ checkbox). Pflicht und Sichtbarkeit hängen per JSON-Schema an
 *   cart.extensions.wph_digital.has_digital — das Flag liefert die Store-API-Erweiterung unten.
 *   WooCommerce wertet die Regel im Browser UND serverseitig aus (Store API, Warenkorb aus
 *   der Session, nicht aus dem Request). Bedingte Regeln brauchen WooCommerce >= 9.9.
 *
 * Die Zustimmung wird mit Zeitstempel an der Bestellung gespeichert (Meta
 * _digital_withdrawal_consent, HPOS-kompatibel) und in den Kunden-Mails sowie
 * in der Bestellansicht im Admin ausgegeben.
 */

const WPH_DIGITAL_CONSENT_FIELD = 'wph/digital-withdrawal-consent';
const WPH_DIGITAL_CONSENT_META  = '_digital_withdrawal_consent';
const WPH_DIGITAL_CONSENT_LABEL = 'Ich stimme ausdrücklich zu, dass ihr vor Ablauf der Widerrufsfrist mit der Ausführung des Vertrags beginnt. Mir ist bekannt, dass ich durch meine Zustimmung mit Beginn der Ausführung mein Widerrufsrecht verliere.';
const WPH_DIGITAL_CONSENT_ERROR = 'Bitte stimme zu, dass wir vor Ablauf der Widerrufsfrist mit der Ausführung beginnen, und bestätige, dass dein Widerrufsrecht damit erlischt.';

/**
 * Prüft ob der aktuelle Warenkorb virtuelle oder downloadbare Produkte enthält.
 */
function _wph_cart_has_digital(): bool {
    if ( ! function_exists( 'WC' ) || ! WC()->cart ) {
        return false;
    }
    foreach ( WC()->cart->get_cart() as $item ) {
        $product = $item['data'] ?? null;
        if ( $product && ( $product->is_virtual() || $product->is_downloadable() ) ) {
            return true;
        }
    }
    return false;
}

/**
 * Block-Checkout: Store API liefert im Warenkorb das Flag
 * extensions.wph_digital.has_digital — Grundlage der Feldregeln unten.
 */
add_action( 'woocommerce_blocks_loaded', function () {
    if ( ! function_exists( 'woocommerce_store_api_register_endpoint_data' ) ) {
        return;
    }
    woocommerce_store_api_register_endpoint_data( array(
        'endpoint'        => 'cart',
        'namespace'       => 'wph_digital',
        'data_callback'   => function () {
            return array( 'has_digital' => _wph_cart_has_digital() );
        },
        'schema_callback' => function () {
            return array(
                'has_digital' => array(
                    'description' => 'Warenkorb enthält virtuelle oder downloadbare Produkte.',
                    'type'        => 'boolean',
                    'context'     => array( 'view', 'edit' ),
                    'readonly'    => true,
                ),
            );
        },
        'schema_type'     => ARRAY_A,
    ) );
} );

/**
 * Block-Checkout: Checkbox als zusätzliches Bestellfeld. Ausgeblendet nur, wenn der
 * Warenkorb ausdrücklich has_digital = false meldet; sonst sichtbar und Pflicht.
 * Fehlt das Flag (Erweiterung nicht geladen), bleibt die Checkbox Pflicht — lieber
 * einmal zu viel gefragt als eine digitale Bestellung ohne Zustimmung.
 */
add_action( 'woocommerce_init', function () {
    if ( ! function_exists( 'woocommerce_register_additional_checkout_field' ) ) {
        return;
    }
    $cart_not_digital = array(
        'properties' => array(
            'extensions' => array(
                'properties' => array(
                    'wph_digital' => array(
                        'properties' => array( 'has_digital' => array( 'const' => false ) ),
                        'required'   => array( 'has_digital' ),
                    ),
                ),
                'required'   => array( 'wph_digital' ),
            ),
        ),
        'required'   => array( 'extensions' ),
    );
    woocommerce_register_additional_checkout_field( array(
        'id'                         => WPH_DIGITAL_CONSENT_FIELD,
        'label'                      => WPH_DIGITAL_CONSENT_LABEL,
        'optionalLabel'              => WPH_DIGITAL_CONSENT_LABEL,
        'location'                   => 'order',
        'type'                       => 'checkbox',
        'required'                   => array( 'cart' => array( 'not' => $cart_not_digital ) ),
        'hidden'                     => array( 'cart' => $cart_not_digital ),
        'error_message'              => WPH_DIGITAL_CONSENT_ERROR,
        // Eigene Ausgabe mit Zeitstempel (siehe unten) statt "Label: Ja" von WooCommerce.
        'show_in_order_confirmation' => false,
    ) );
} );

/**
 * Block-Checkout: Zustimmung aus dem Feld in die gemeinsame Meta mit Zeitstempel übernehmen.
 * Läuft nach Validierung und vor der Zahlung.
 */
add_action( 'woocommerce_store_api_checkout_order_processed', function ( $order ) {
    if ( ! wc_string_to_bool( $order->get_meta( '_wc_other/' . WPH_DIGITAL_CONSENT_FIELD ) ) ) {
        return;
    }
    if ( $order->get_meta( WPH_DIGITAL_CONSENT_META ) ) {
        return;
    }
    $order->update_meta_data( WPH_DIGITAL_CONSENT_META, current_time( 'mysql' ) );
    $order->save();
} );

/**
 * Klassischer Checkout: Checkbox vor dem Bestell-Button anzeigen.
 */
add_action( 'woocommerce_review_order_before_submit', function () {
    if ( ! _wph_cart_has_digital() ) {
        return;
    }

    $widerruf_url = '';
    $widerruf_page = get_page_by_path( 'widerrufsbelehrung' );
    // get_page_by_path findet auch Entwuerfe; deren Link fuehrt Besucher ins Leere (WHS-13)
    if ( $widerruf_page && 'publish' === $widerruf_page->post_status ) {
        $widerruf_url = get_permalink( $widerruf_page->ID );
    }
    ?>
    <div class="digital-withdrawal-consent" style="margin:0 0 1.2em;padding:.8em;background:#f8f8f8;border-left:3px solid #d63638;">
        <label style="display:flex;align-items:flex-start;gap:.6em;cursor:pointer;font-size:.9em;line-height:1.4;">
            <input type="checkbox"
                   name="digital_withdrawal_consent"
                   id="digital_withdrawal_consent"
                   value="1"
                   style="margin-top:.15em;flex-shrink:0;" />
            <span>
                <?php echo esc_html( WPH_DIGITAL_CONSENT_LABEL ); ?>
                <?php if ( $widerruf_url ) : ?>
                    (<a href="<?php echo esc_url( $widerruf_url ); ?>" target="_blank" rel="noopener">Widerrufsbelehrung</a>)
                <?php endif; ?>
            </span>
        </label>
    </div>
    <?php
} );

/**
 * Klassischer Checkout: serverseitige Validierung — läuft unabhängig vom Theme.
 */
add_action( 'woocommerce_checkout_process', function () {
    if ( ! _wph_cart_has_digital() ) {
        return;
    }
    if ( empty( $_POST['digital_withdrawal_consent'] ) ) {
        wc_add_notice( WPH_DIGITAL_CONSENT_ERROR, 'error' );
    }
} );

/**
 * Klassischer Checkout: Zustimmung mit Zeitstempel in der Bestellung speichern.
 */
add_action( 'woocommerce_checkout_order_created', function ( $order ) {
    if ( ! empty( $_POST['digital_withdrawal_consent'] ) ) {
        $order->update_meta_data( WPH_DIGITAL_CONSENT_META, current_time( 'mysql' ) );
        $order->save();
    }
} );

/**
 * Zeitstempel der Zustimmung lesbar formatieren (gespeichert in Site-Zeitzone).
 */
function _wph_digital_consent_text( $order ): string {
    $stamp = (string) $order->get_meta( WPH_DIGITAL_CONSENT_META );
    if ( '' === $stamp ) {
        return '';
    }
    $date = date_create_immutable_from_format( 'Y-m-d H:i:s', $stamp, wp_timezone() );
    $when = $date ? $date->format( 'd.m.Y, H:i' ) . ' Uhr' : $stamp;
    return 'Am ' . $when . ' hast du ausdrücklich zugestimmt, dass wir vor Ablauf der Widerrufsfrist mit der Ausführung des Vertrags beginnen, und bestätigt, dass du dadurch mit Beginn der Ausführung dein Widerrufsrecht verlierst.';
}

/**
 * Bestellbestätigung: Zustimmung in Kunden-Mails ausgeben (nicht in Admin-Mails).
 */
add_action( 'woocommerce_email_after_order_table', function ( $order, $sent_to_admin, $plain_text ) {
    if ( $sent_to_admin || ! $order instanceof WC_Order ) {
        return;
    }
    $text = _wph_digital_consent_text( $order );
    if ( '' === $text ) {
        return;
    }
    if ( $plain_text ) {
        echo "\n" . 'Widerrufsrecht bei digitalen Inhalten' . "\n" . $text . "\n\n";
        return;
    }
    echo '<h2>Widerrufsrecht bei digitalen Inhalten</h2><p>' . esc_html( $text ) . '</p>';
}, 10, 3 );

/**
 * Admin-Bestellansicht: Zustimmung unter den allgemeinen Bestelldaten anzeigen.
 */
add_action( 'woocommerce_admin_order_data_after_order_details', function ( $order ) {
    $text = _wph_digital_consent_text( $order );
    if ( '' === $text ) {
        return;
    }
    echo '<p class="form-field form-field-wide"><strong>Widerruf (digitale Inhalte):</strong><br>' . esc_html( $text ) . '</p>';
} );

/**
 * Button-Lösung (§ 312j Abs. 3 BGB): Bestell-Button muss die Zahlungspflicht
 * unmissverständlich ausweisen. WooCommerce-Default ("Bestellung aufgeben")
 * gilt als nicht eindeutig. Ohne Germanized hier zentral gesetzt.
 */
add_filter( 'woocommerce_order_button_text', function () {
    return 'Zahlungspflichtig bestellen';
} );
MUPLUGIN
    log "Must-Use Plugin: Digital Checkout Consent (Widerruf-Checkbox + Button-Lösung § 312j)"

    # Widerrufsfunktion nach § 356a BGB: /vertrag-widerrufen/ (Rewrite-Endpunkt, keine Seite nötig),
    # Link im Footer und in "Mein Konto", Eingangsbestätigung per Mail an Kunde und Shop.
    # Shop-Empfänger: Option wph_withdrawal_email, sonst support@<Domain>.
    cat > "${SITE_PATH}/wp-content/mu-plugins/withdrawal-function.php" <<'MUPLUGIN'
<?php
/**
 * Plugin Name: Widerrufsfunktion
 * Description: Elektronische Widerrufsfunktion nach § 356a BGB (ab 19.06.2026) unter /vertrag-widerrufen/.
 *
 * - Seite /vertrag-widerrufen/ als Rewrite-Endpunkt, ohne angelegte WordPress-Seite.
 * - Link "Vertrag widerrufen" im Footer jeder Seite und im Menü "Mein Konto".
 * - Zwei Stufen: Angaben (Bestellnummer, Name, E-Mail, optional ergänzende Angaben),
 *   dann Schaltfläche "Widerruf bestätigen". Kein Login nötig.
 * - Eingangsbestätigung per E-Mail (dauerhafter Datenträger) an Kunde und Shop
 *   (Option wph_withdrawal_email, sonst support@<Domain>), mit Datum und Uhrzeit (Europe/Berlin).
 * - Passt die Bestellnummer zu einer Bestellung mit derselben Rechnungs-E-Mail:
 *   Bestellnotiz an der Bestellung, keine Statusänderung. Sonst wird der Widerruf
 *   trotzdem angenommen und in der Shop-Mail als nicht zugeordnet vermerkt.
 * - Ohne WooCommerce tut das Plugin nichts.
 */

const WPH_WITHDRAWAL_SLUG             = 'vertrag-widerrufen';
const WPH_WITHDRAWAL_QUERY_VAR        = 'wph_withdrawal';
const WPH_WITHDRAWAL_REWRITE_VERSION  = '1';
const WPH_WITHDRAWAL_RATE_LIMIT       = 5;    // bestätigte Widerrufe pro IP und Stunde
const WPH_WITHDRAWAL_MESSAGE_MAXLEN   = 2000;

/**
 * URL der Widerrufsseite (funktioniert auch ohne Permalinks).
 */
function wph_withdrawal_url( array $args = array() ): string {
    $url = get_option( 'permalink_structure' )
        ? home_url( '/' . WPH_WITHDRAWAL_SLUG . '/' )
        : add_query_arg( WPH_WITHDRAWAL_QUERY_VAR, '1', home_url( '/' ) );
    return $args ? add_query_arg( $args, $url ) : $url;
}

/**
 * Empfängeradresse des Shops: Option wph_withdrawal_email, sonst support@<Domain der Site>.
 */
function wph_withdrawal_shop_email(): string {
    $configured = sanitize_email( (string) get_option( 'wph_withdrawal_email', '' ) );
    if ( '' !== $configured ) {
        return $configured;
    }
    $host = (string) wp_parse_url( home_url(), PHP_URL_HOST );
    return 'support@' . preg_replace( '/^www\./i', '', $host );
}

// ── Endpunkt ───────────────────────────────────────────────────────────────
add_action( 'init', function () {
    if ( ! class_exists( 'WooCommerce' ) ) {
        return;
    }
    add_rewrite_rule( '^' . WPH_WITHDRAWAL_SLUG . '/?$', 'index.php?' . WPH_WITHDRAWAL_QUERY_VAR . '=1', 'top' );
} );

// Einmalig neu schreiben, erst nach init — sonst fehlen Regeln, die andere Plugins später anmelden.
add_action( 'wp_loaded', function () {
    if ( ! class_exists( 'WooCommerce' ) || WPH_WITHDRAWAL_REWRITE_VERSION === get_option( 'wph_withdrawal_rewrite_version' ) ) {
        return;
    }
    flush_rewrite_rules( false );
    update_option( 'wph_withdrawal_rewrite_version', WPH_WITHDRAWAL_REWRITE_VERSION );
} );

add_filter( 'query_vars', function ( $vars ) {
    $vars[] = WPH_WITHDRAWAL_QUERY_VAR;
    return $vars;
} );

// ── Links ──────────────────────────────────────────────────────────────────
add_action( 'wp_footer', function () {
    if ( ! class_exists( 'WooCommerce' ) ) {
        return;
    }
    echo '<div class="wph-withdrawal-link" style="text-align:center;padding:1em;font-size:1rem;line-height:1.5;">'
        . '<a href="' . esc_url( wph_withdrawal_url() ) . '" style="text-decoration:underline;">Vertrag widerrufen</a>'
        . '</div>';
} );

add_filter( 'woocommerce_account_menu_items', function ( $items ) {
    $result = array();
    foreach ( $items as $key => $label ) {
        if ( 'customer-logout' === $key ) {
            $result[ WPH_WITHDRAWAL_SLUG ] = 'Vertrag widerrufen';
        }
        $result[ $key ] = $label;
    }
    if ( ! isset( $result[ WPH_WITHDRAWAL_SLUG ] ) ) {
        $result[ WPH_WITHDRAWAL_SLUG ] = 'Vertrag widerrufen';
    }
    return $result;
}, 20 );

add_filter( 'woocommerce_get_endpoint_url', function ( $url, $endpoint ) {
    return WPH_WITHDRAWAL_SLUG === $endpoint ? wph_withdrawal_url() : $url;
}, 10, 2 );

// ── Seite ausliefern ───────────────────────────────────────────────────────
add_action( 'template_redirect', function () {
    if ( ! class_exists( 'WooCommerce' ) || ! get_query_var( WPH_WITHDRAWAL_QUERY_VAR ) ) {
        return;
    }
    global $wp_query;
    $wp_query->is_404  = false;
    $wp_query->is_home = false;
    status_header( 200 );
    // Formular trägt Nonces und persönliche Daten: nie im FastCGI-Cache ablegen.
    nocache_headers();

    $view = wph_withdrawal_controller();

    add_filter( 'pre_get_document_title', function () {
        return 'Vertrag widerrufen – ' . get_bloginfo( 'name' );
    } );
    add_filter( 'wp_robots', 'wp_robots_no_robots' );

    get_header();
    wph_withdrawal_render( $view );
    get_footer();
    exit;
} );

/**
 * Formularwerte aus POST lesen und bereinigen.
 */
function wph_withdrawal_read_post(): array {
    // phpcs:disable WordPress.Security.NonceVerification.Missing -- Nonce prüft der Controller je Stufe.
    $select = isset( $_POST['wph_order_select'] ) ? sanitize_text_field( wp_unslash( $_POST['wph_order_select'] ) ) : '';
    $typed  = isset( $_POST['wph_order'] ) ? sanitize_text_field( wp_unslash( $_POST['wph_order'] ) ) : '';
    $data   = array(
        'order_select' => $select,
        'order'        => ( '' !== $select && '__other' !== $select ) ? $select : $typed,
        'name'         => isset( $_POST['wph_name'] ) ? sanitize_text_field( wp_unslash( $_POST['wph_name'] ) ) : '',
        'email'        => isset( $_POST['wph_email'] ) ? sanitize_email( wp_unslash( $_POST['wph_email'] ) ) : '',
        'message'      => isset( $_POST['wph_message'] ) ? sanitize_textarea_field( wp_unslash( $_POST['wph_message'] ) ) : '',
    );
    // phpcs:enable
    $data['order']   = mb_substr( $data['order'], 0, 64 );
    $data['name']    = mb_substr( $data['name'], 0, 200 );
    $data['message'] = mb_substr( $data['message'], 0, WPH_WITHDRAWAL_MESSAGE_MAXLEN );
    return $data;
}

/**
 * Pflichtfelder prüfen. Liefert Fehlermeldungen (leer = gültig).
 */
function wph_withdrawal_validate( array $data ): array {
    $errors = array();
    if ( '' === $data['order'] ) {
        $errors[] = 'Bitte gib die Bestellnummer an.';
    }
    if ( '' === $data['name'] ) {
        $errors[] = 'Bitte gib deinen Namen an.';
    }
    if ( '' === $data['email'] || ! is_email( $data['email'] ) ) {
        $errors[] = 'Bitte gib eine gültige E-Mail-Adresse an, damit wir dir den Eingang bestätigen können.';
    }
    return $errors;
}

/**
 * Vorbelegung: bei eingeloggten Kunden Name, E-Mail und letzte Bestellung.
 */
function wph_withdrawal_defaults(): array {
    $data = array( 'order_select' => '', 'order' => '', 'name' => '', 'email' => '', 'message' => '' );
    if ( ! is_user_logged_in() ) {
        return $data;
    }
    $user     = wp_get_current_user();
    $customer = new WC_Customer( $user->ID );
    $name     = trim( $customer->get_billing_first_name() . ' ' . $customer->get_billing_last_name() );
    $data['name']  = '' !== $name ? $name : $user->display_name;
    $data['email'] = $customer->get_billing_email() ? $customer->get_billing_email() : $user->user_email;
    $orders        = wph_withdrawal_user_orders();
    if ( $orders ) {
        $data['order_select'] = (string) array_key_first( $orders );
    }
    return $data;
}

/**
 * Bestellungen des eingeloggten Kunden: Bestellnummer => Beschriftung.
 */
function wph_withdrawal_user_orders(): array {
    if ( ! is_user_logged_in() ) {
        return array();
    }
    $orders = wc_get_orders( array(
        'customer_id' => get_current_user_id(),
        'type'        => 'shop_order',
        'limit'       => 50,
        'orderby'     => 'date',
        'order'       => 'DESC',
    ) );
    $result = array();
    foreach ( $orders as $order ) {
        $created = $order->get_date_created();
        $result[ (string) $order->get_order_number() ] = 'Bestellung ' . $order->get_order_number()
            . ( $created ? ' vom ' . wc_format_datetime( $created, 'd.m.Y' ) : '' );
    }
    return $result;
}

/**
 * Rate-Limit pro IP (REMOTE_ADDR ist dank nginx real_ip die Besucher-IP).
 * Zählt einen Versuch und liefert true, wenn das Limit schon erreicht war.
 */
function wph_withdrawal_rate_limited(): bool {
    $ip   = isset( $_SERVER['REMOTE_ADDR'] ) ? (string) $_SERVER['REMOTE_ADDR'] : '';
    $key  = 'wph_wd_rl_' . md5( $ip . wp_salt( 'nonce' ) );
    $hits = get_transient( $key );
    if ( ! is_array( $hits ) ) {
        $hits = array( 'n' => 0, 't' => time() );
    }
    if ( $hits['n'] >= WPH_WITHDRAWAL_RATE_LIMIT ) {
        return true;
    }
    $hits['n']++;
    set_transient( $key, $hits, max( 1, HOUR_IN_SECONDS - ( time() - $hits['t'] ) ) );
    return false;
}

/**
 * Bestellung zur Nummer suchen; nur zurückgeben, wenn die Rechnungs-E-Mail passt.
 * Die Nummer läuft wie bei der WooCommerce-Sendungsverfolgung durch den Filter
 * woocommerce_shortcode_order_tracking_order_id (Plugins mit eigenen Bestellnummern).
 */
function wph_withdrawal_find_order( string $number, string $email ) {
    $order_id = ltrim( $number, '#' );
    $order    = wc_get_order( apply_filters( 'woocommerce_shortcode_order_tracking_order_id', $order_id ) );
    if ( ! $order instanceof WC_Order ) {
        return null;
    }
    if ( '' === $email || strtolower( $order->get_billing_email() ) !== strtolower( $email ) ) {
        return null;
    }
    return $order;
}

/**
 * Widerruf verarbeiten: Mails an Kunde und Shop, Bestellnotiz bei eindeutiger Zuordnung.
 * Liefert die Daten für die Bestätigungsseite.
 */
function wph_withdrawal_process( array $data ): array {
    $now      = new DateTimeImmutable( 'now', new DateTimeZone( 'Europe/Berlin' ) );
    $received = $now->format( 'd.m.Y' ) . ' um ' . $now->format( 'H:i:s' ) . ' Uhr (deutsche Zeit)';
    $shop     = wph_withdrawal_shop_email();
    $site     = wp_specialchars_decode( get_bloginfo( 'name' ), ENT_QUOTES );
    $order    = wph_withdrawal_find_order( $data['order'], $data['email'] );
    $message  = '' !== $data['message'] ? $data['message'] : '(keine)';

    $declaration = "Ich widerrufe den Vertrag zu folgender Bestellung.\n\n"
        . 'Bestellnummer: ' . $data['order'] . "\n"
        . 'Name: ' . $data['name'] . "\n"
        . 'E-Mail: ' . $data['email'] . "\n"
        . 'Ergänzende Angaben: ' . $message . "\n\n"
        . 'Eingegangen am ' . $received . "\n";

    $customer_body = 'Hallo ' . $data['name'] . ",\n\n"
        . 'wir haben deinen Widerruf über die Widerrufsfunktion von ' . $site . " erhalten.\n"
        . "Mit dieser E-Mail bestätigen wir dir den Eingang deiner Erklärung.\n\n"
        . "Inhalt deiner Erklärung:\n\n"
        . $declaration . "\n"
        . "Bitte bewahre diese E-Mail für deine Unterlagen auf.\n\n"
        . $site . "\n" . home_url( '/' ) . "\n";

    $customer_sent = wp_mail(
        $data['email'],
        'Eingangsbestätigung deines Widerrufs – Bestellung ' . $data['order'],
        $customer_body,
        array( 'Content-Type: text/plain; charset=UTF-8', 'Reply-To: ' . $shop )
    );

    $assignment = $order
        ? 'Bestellung ' . $order->get_order_number() . ' zugeordnet (Rechnungs-E-Mail passt), Bestellnotiz angelegt.'
        : 'Bestellung nicht eindeutig zugeordnet (Nummer unbekannt oder Rechnungs-E-Mail weicht ab). Bitte von Hand prüfen.';

    $shop_body = "Über die Widerrufsfunktion ist ein Widerruf eingegangen.\n\n"
        . $declaration . "\n"
        . 'Zuordnung: ' . $assignment . "\n"
        . 'Eingangsbestätigung an den Kunden: ' . ( $customer_sent ? 'versendet' : 'NICHT versendet (Mailfehler)' ) . "\n";

    wp_mail(
        $shop,
        'Widerruf eingegangen – Bestellung ' . $data['order'],
        $shop_body,
        array( 'Content-Type: text/plain; charset=UTF-8', 'Reply-To: ' . $data['email'] )
    );

    if ( $order ) {
        $order->add_order_note(
            'Widerruf über die Widerrufsfunktion eingegangen am ' . $received . '. '
            . 'Name: ' . $data['name'] . ', E-Mail: ' . $data['email'] . '. '
            . 'Ergänzende Angaben: ' . $message . '. '
            . 'Eingangsbestätigung an den Kunden: ' . ( $customer_sent ? 'versendet' : 'NICHT versendet' ) . '.'
        );
    }

    return array(
        'order'         => $data['order'],
        'name'          => $data['name'],
        'email'         => $data['email'],
        'message'       => $data['message'],
        'received'      => $received,
        'customer_sent' => (bool) $customer_sent,
    );
}

/**
 * Ablauf steuern. Liefert die anzuzeigende Stufe: form | confirm | done.
 */
function wph_withdrawal_controller(): array {
    // phpcs:disable WordPress.Security.NonceVerification -- Nonces werden je Stufe unten geprüft.
    if ( isset( $_GET['eingang'] ) ) {
        $token   = sanitize_key( wp_unslash( $_GET['eingang'] ) );
        $receipt = '' !== $token ? get_transient( 'wph_wd_receipt_' . $token ) : false;
        if ( is_array( $receipt ) ) {
            return array( 'step' => 'done', 'receipt' => $receipt );
        }
    }

    $form = array( 'step' => 'form', 'data' => wph_withdrawal_defaults(), 'errors' => array() );
    if ( 'POST' !== ( $_SERVER['REQUEST_METHOD'] ?? '' ) ) {
        return $form;
    }

    $step = isset( $_POST['wph_step'] ) ? sanitize_key( wp_unslash( $_POST['wph_step'] ) ) : '';
    $data = wph_withdrawal_read_post();
    $form['data'] = $data;

    if ( ! empty( $_POST['wph_hp'] ) ) {
        $form['errors'][] = 'Die Anfrage konnte nicht verarbeitet werden. Bitte versuche es erneut.';
        return $form;
    }
    if ( 'edit' === $step ) {
        return $form;
    }

    $nonce_action = 'confirm' === $step ? 'wph_withdrawal_confirm' : 'wph_withdrawal_review';
    $nonce        = isset( $_POST['_wph_nonce'] ) ? sanitize_text_field( wp_unslash( $_POST['_wph_nonce'] ) ) : '';
    // phpcs:enable
    if ( ! wp_verify_nonce( $nonce, $nonce_action ) ) {
        $form['errors'][] = 'Die Sitzung ist abgelaufen. Bitte prüfe deine Angaben und sende das Formular erneut ab.';
        return $form;
    }
    $form['errors'] = wph_withdrawal_validate( $data );
    if ( $form['errors'] ) {
        return $form;
    }
    if ( 'confirm' !== $step ) {
        return array( 'step' => 'confirm', 'data' => $data );
    }

    if ( wph_withdrawal_rate_limited() ) {
        $form['errors'][] = 'Von deinem Anschluss kamen in der letzten Stunde zu viele Widerrufe. Bitte versuche es später erneut oder schreibe uns an ' . wph_withdrawal_shop_email() . '.';
        return $form;
    }

    $receipt = wph_withdrawal_process( $data );
    $token   = bin2hex( random_bytes( 16 ) );
    set_transient( 'wph_wd_receipt_' . $token, $receipt, HOUR_IN_SECONDS );
    wp_safe_redirect( wph_withdrawal_url( array( 'eingang' => $token ) ), 303 );
    exit;
}

/**
 * Ausgabe der jeweiligen Stufe.
 */
function wph_withdrawal_render( array $view ): void {
    ?>
    <style>
        .wph-withdrawal{max-width:720px;margin:2.5em auto;padding:0 1.25em;line-height:1.6}
        .wph-withdrawal h1{margin-bottom:.6em}
        .wph-withdrawal label{display:block;font-weight:600;margin:1em 0 .3em}
        .wph-withdrawal input[type=text],.wph-withdrawal input[type=email],.wph-withdrawal select,.wph-withdrawal textarea{width:100%;max-width:100%;padding:.6em;font-size:1rem}
        .wph-withdrawal .wph-hint{font-size:.9em;margin:.2em 0 0}
        .wph-withdrawal .wph-errors{border-left:4px solid #b32d2e;background:#fcf0f1;padding:.8em 1em;margin:1em 0}
        .wph-withdrawal .wph-box{border-left:4px solid #2271b1;background:#f0f6fc;padding:.8em 1em;margin:1em 0}
        .wph-withdrawal button{margin:1.5em .6em 0 0;padding:.8em 1.4em;font-size:1rem;cursor:pointer}
        .wph-withdrawal .wph-hp{position:absolute;left:-10000px;width:1px;height:1px;overflow:hidden}
        .wph-withdrawal dt{font-weight:600}
        .wph-withdrawal dd{margin:0 0 .6em}
    </style>
    <div class="wph-withdrawal">
    <?php
    if ( 'done' === $view['step'] ) {
        $r = $view['receipt'];
        ?>
        <h1>Dein Widerruf ist bei uns eingegangen</h1>
        <div class="wph-box" role="status">
            <p><strong>Eingegangen am <?php echo esc_html( $r['received'] ); ?></strong></p>
            <?php if ( $r['customer_sent'] ) : ?>
                <p>Eine Eingangsbestätigung haben wir an <?php echo esc_html( $r['email'] ); ?> gesendet.</p>
            <?php else : ?>
                <p>Die Eingangsbestätigung per E-Mail konnte nicht versendet werden. Bitte speichere oder drucke diese Seite als Nachweis.</p>
            <?php endif; ?>
        </div>
        <dl>
            <dt>Bestellnummer</dt><dd><?php echo esc_html( $r['order'] ); ?></dd>
            <dt>Name</dt><dd><?php echo esc_html( $r['name'] ); ?></dd>
            <dt>E-Mail</dt><dd><?php echo esc_html( $r['email'] ); ?></dd>
            <?php if ( '' !== $r['message'] ) : ?>
                <dt>Ergänzende Angaben</dt><dd><?php echo nl2br( esc_html( $r['message'] ) ); ?></dd>
            <?php endif; ?>
        </dl>
        <p><a href="<?php echo esc_url( home_url( '/' ) ); ?>">Zur Startseite</a></p>
        </div>
        <?php
        return;
    }

    $d = $view['data'];

    if ( 'confirm' === $view['step'] ) {
        ?>
        <h1>Widerruf bestätigen</h1>
        <p>Bitte prüfe deine Angaben. Mit Klick auf „Widerruf bestätigen“ erklärst du den Widerruf des Vertrags zu dieser Bestellung.</p>
        <dl>
            <dt>Bestellnummer</dt><dd><?php echo esc_html( $d['order'] ); ?></dd>
            <dt>Name</dt><dd><?php echo esc_html( $d['name'] ); ?></dd>
            <dt>E-Mail</dt><dd><?php echo esc_html( $d['email'] ); ?></dd>
            <?php if ( '' !== $d['message'] ) : ?>
                <dt>Ergänzende Angaben</dt><dd><?php echo nl2br( esc_html( $d['message'] ) ); ?></dd>
            <?php endif; ?>
        </dl>
        <form method="post" action="<?php echo esc_url( wph_withdrawal_url() ); ?>">
            <input type="hidden" name="wph_order" value="<?php echo esc_attr( $d['order'] ); ?>">
            <input type="hidden" name="wph_name" value="<?php echo esc_attr( $d['name'] ); ?>">
            <input type="hidden" name="wph_email" value="<?php echo esc_attr( $d['email'] ); ?>">
            <input type="hidden" name="wph_message" value="<?php echo esc_attr( $d['message'] ); ?>">
            <?php wp_nonce_field( 'wph_withdrawal_confirm', '_wph_nonce', false ); ?>
            <button type="submit" name="wph_step" value="confirm">Widerruf bestätigen</button>
            <button type="submit" name="wph_step" value="edit">Angaben ändern</button>
        </form>
        </div>
        <?php
        return;
    }

    $orders = wph_withdrawal_user_orders();
    // Zurück aus der Bestätigung: Auswahl aus der übergebenen Nummer wiederherstellen.
    if ( $orders && '' === $d['order_select'] && '' !== $d['order'] ) {
        $d['order_select'] = isset( $orders[ $d['order'] ] ) ? $d['order'] : '__other';
    }
    ?>
    <h1>Vertrag widerrufen</h1>
    <p>Hier kannst du einen Vertrag widerrufen, den du mit uns geschlossen hast. Ein Login ist nicht nötig. Im nächsten Schritt bestätigst du den Widerruf.</p>
    <?php if ( ! empty( $view['errors'] ) ) : ?>
        <div class="wph-errors" role="alert">
            <?php foreach ( $view['errors'] as $error ) : ?>
                <p><?php echo esc_html( $error ); ?></p>
            <?php endforeach; ?>
        </div>
    <?php endif; ?>
    <form method="post" action="<?php echo esc_url( wph_withdrawal_url() ); ?>" novalidate>
        <?php if ( $orders ) : ?>
            <label for="wph_order_select">Bestellung *</label>
            <select id="wph_order_select" name="wph_order_select">
                <?php foreach ( $orders as $number => $label ) : ?>
                    <option value="<?php echo esc_attr( $number ); ?>" <?php selected( $d['order_select'], (string) $number ); ?>><?php echo esc_html( $label ); ?></option>
                <?php endforeach; ?>
                <option value="__other" <?php selected( $d['order_select'], '__other' ); ?>>Andere Bestellnummer (unten eingeben)</option>
            </select>
            <label for="wph_order">Andere Bestellnummer</label>
            <input type="text" id="wph_order" name="wph_order" maxlength="64" value="<?php echo esc_attr( '__other' === $d['order_select'] ? $d['order'] : '' ); ?>">
        <?php else : ?>
            <label for="wph_order">Bestellnummer *</label>
            <input type="text" id="wph_order" name="wph_order" required aria-required="true" maxlength="64" value="<?php echo esc_attr( $d['order'] ); ?>">
            <p class="wph-hint">Du findest sie in deiner Bestellbestätigung.</p>
        <?php endif; ?>

        <label for="wph_name">Name *</label>
        <input type="text" id="wph_name" name="wph_name" required aria-required="true" maxlength="200" autocomplete="name" value="<?php echo esc_attr( $d['name'] ); ?>">

        <label for="wph_email">E-Mail-Adresse *</label>
        <input type="email" id="wph_email" name="wph_email" required aria-required="true" autocomplete="email" value="<?php echo esc_attr( $d['email'] ); ?>">
        <p class="wph-hint">An diese Adresse senden wir dir die Eingangsbestätigung.</p>

        <label for="wph_message">Ergänzende Angaben (optional)</label>
        <textarea id="wph_message" name="wph_message" rows="4" maxlength="<?php echo (int) WPH_WITHDRAWAL_MESSAGE_MAXLEN; ?>"><?php echo esc_textarea( $d['message'] ); ?></textarea>
        <p class="wph-hint">Zum Beispiel, welche Artikel der Bestellung du widerrufst. Einen Grund musst du nicht angeben.</p>

        <div class="wph-hp" aria-hidden="true">
            <label for="wph_hp">Bitte leer lassen</label>
            <input type="text" id="wph_hp" name="wph_hp" tabindex="-1" autocomplete="off" value="">
        </div>

        <?php wp_nonce_field( 'wph_withdrawal_review', '_wph_nonce', false ); ?>
        <button type="submit" name="wph_step" value="review">Weiter zur Bestätigung</button>
        <p class="wph-hint">* Pflichtfeld</p>
    </form>
    </div>
    <?php
}
MUPLUGIN
    log "Must-Use Plugin: Widerrufsfunktion (§ 356a BGB, /vertrag-widerrufen/)"

    # Clarity maskiert auf Konto, Kasse, Bestellbestätigung, Warenkorb und Widerrufsseite allen Text
    # (data-clarity-mask am body), unabhängig vom Maskierungsmodus des Clarity-Projekts.
    cat > "${SITE_PATH}/wp-content/mu-plugins/clarity-mask.php" <<'MUPLUGIN'
<?php
/**
 * Plugin Name: Clarity-Maskierung sensibler Shopseiten
 * Description: Setzt data-clarity-mask="true" auf das body-Element von Konto, Kasse, Bestellbestätigung, Warenkorb und Widerrufsseite. Microsoft Clarity maskiert dann allen Text dieser Seiten in Aufzeichnungen und Heatmaps.
 *
 * Gilt unabhängig vom Maskierungsmodus des Clarity-Projekts (Strict, Balanced, Relaxed). Das Attribut
 * steht im ausgelieferten HTML und wirkt damit vor dem ersten Snapshot. Ohne WooCommerce tut das Plugin nichts.
 */

defined( 'ABSPATH' ) || exit;

function wph_clarity_mask_applies(): bool {
    if ( is_admin() || ! class_exists( 'WooCommerce' ) ) {
        return false;
    }
    // is_checkout() schließt die Bestellbestätigung (order-received) ein.
    if ( is_account_page() || is_checkout() || is_cart() || is_order_received_page() ) {
        return true;
    }
    // Widerrufsseite aus dem mu-plugin withdrawal-function (Rewrite-Endpunkt, keine WP-Seite).
    return defined( 'WPH_WITHDRAWAL_QUERY_VAR' ) && (bool) get_query_var( WPH_WITHDRAWAL_QUERY_VAR );
}

// Priorität 1: vor Plugins, die in template_redirect selbst ausgeben und mit exit enden
// (withdrawal-function). Offene Puffer leert PHP auch nach exit, der Filter greift also.
add_action( 'template_redirect', function () {
    if ( ! wph_clarity_mask_applies() ) {
        return;
    }
    ob_start( function ( $html ) {
        if ( ! is_string( $html ) || false !== stripos( $html, 'data-clarity-mask' ) ) {
            return $html;
        }
        return preg_replace( '/<body\b([^>]*)>/i', '<body$1 data-clarity-mask="true">', $html, 1 );
    } );
}, 1 );
MUPLUGIN
    log "Must-Use Plugin: Clarity-Maskierung sensibler Shopseiten"

    # Löschanträge: sperren statt löschen (Sperrvermerk an den Bestellungen, FSLM-Inhaber leeren,
    # Kundenkonto löschen). Gesperrte und anonymisierte Bestellungen gehen nicht an BaseSend
    # (Filter basend_skip_order ab 1.7.0, davor Ersatz von außen). Nur bestätigte Einzelanträge.
    cat > "${SITE_PATH}/wp-content/mu-plugins/privacy-erasure.php" <<'MUPLUGIN'
<?php
/**
 * Plugin Name: Löschanträge: sperren statt löschen
 * Description: Ergänzt den WordPress-Löschlauf (Werkzeuge > Personenbezogene Daten löschen) für einen einzelnen, vom Kunden bestätigten Antrag: Sperrvermerk an jeder Bestellung, Inhaberfelder der Lizenzschlüssel leeren, Kundenkonto löschen (Bestellungen bleiben als Gast). Gesperrte Bestellungen gehen nicht mehr an BaseSend.
 *
 * Ablauf: Der Hook wp_privacy_personal_data_erased feuert einmal je Antrag, nachdem alle Löschroutinen
 * gelaufen sind. WooCommerce lässt die Bestellungen dabei stehen (Option "Bestellungen bei Löschanfragen
 * entfernen" = nein); dieses Plugin sperrt sie. Nur bestätigte Anträge (Kunde hat den Link in der
 * Bestätigungsmail geklickt), jeder Antrag nur einmal. Nie massenhaft: kein eigener Lauf über Bestände.
 */

defined( 'ABSPATH' ) || exit;

const WPH_ERASURE_META = 'wph_erasure_blocked';

add_action( 'wp_privacy_personal_data_erased', 'wph_erasure_block', 10, 1 );

function wph_erasure_log( string $message ): void {
    if ( function_exists( 'wc_get_logger' ) ) {
        wc_get_logger()->info( $message, array( 'source' => 'wph-privacy' ) );
    }
}

function wph_erasure_block( $request_id ): void {
    if ( ! class_exists( 'WooCommerce' ) ) {
        return;
    }
    $request_id = (int) $request_id;
    $request    = wp_get_user_request( $request_id );
    if ( ! $request || 'remove_personal_data' !== $request->action_name ) {
        return;
    }
    if ( get_post_meta( $request_id, '_wph_erasure_done', true ) ) {
        return;
    }
    if ( ! get_post_meta( $request_id, '_wp_user_request_confirmed_timestamp', true ) ) {
        wph_erasure_log( "Löschantrag #{$request_id}: nicht vom Kunden bestätigt, keine Sperre gesetzt." );
        return;
    }
    $email = strtolower( trim( (string) $request->email ) );
    if ( ! is_email( $email ) ) {
        return;
    }

    // Alle Bestellungen des Kunden: per Rechnungs-E-Mail und per Kundenkonto.
    $user     = get_user_by( 'email', $email );
    $statuses = array_keys( wc_get_order_statuses() );
    $ids      = wc_get_orders( array( 'type' => 'shop_order', 'billing_email' => $email, 'status' => $statuses, 'limit' => -1, 'return' => 'ids' ) );
    if ( $user ) {
        $ids = array_merge( $ids, wc_get_orders( array( 'type' => 'shop_order', 'customer_id' => $user->ID, 'status' => $statuses, 'limit' => -1, 'return' => 'ids' ) ) );
    }
    $ids = array_values( array_unique( array_map( 'intval', $ids ) ) );

    // 1. Sperrvermerk (interne Notiz + Meta); Bestellungen vom Konto lösen, sie bleiben als Gast.
    $date = wp_date( 'd.m.Y' );
    $note = sprintf(
        'Löschantrag vom %1$s (Antrag #%2$d): Die personenbezogenen Daten dieser Bestellung sind gesperrt. Verwendung nur noch zur Erfüllung gesetzlicher Aufbewahrungspflichten; Löschung nach Ablauf der Aufbewahrungsfrist.',
        $date,
        $request_id
    );
    foreach ( $ids as $id ) {
        $order = wc_get_order( $id );
        if ( ! $order || '' !== (string) $order->get_meta( WPH_ERASURE_META, true ) ) {
            continue;
        }
        $order->update_meta_data( WPH_ERASURE_META, wp_date( 'Y-m-d' ) . ' #' . $request_id );
        if ( $user && (int) $order->get_customer_id() === (int) $user->ID ) {
            $order->set_customer_id( 0 );
        }
        $order->save();
        $order->add_order_note( $note, 0, false );
    }

    // 2. Lizenzschlüssel (FS License Manager): Inhaberfelder leeren, Schlüssel und Bestellbezug bleiben.
    global $wpdb;
    $keys  = 0;
    $table = $wpdb->prefix . 'wc_fs_product_licenses_keys';
    if ( $table === $wpdb->get_var( $wpdb->prepare( 'SHOW TABLES LIKE %s', $table ) ) ) {
        $where = $wpdb->prepare( 'LOWER(owner_email_address) = %s', $email );
        if ( $ids ) {
            $where .= ' OR order_id IN (' . implode( ',', $ids ) . ')';
        }
        $keys = (int) $wpdb->query( "UPDATE {$table} SET owner_first_name = '', owner_last_name = '', owner_email_address = '' WHERE {$where}" ); // phpcs:ignore WordPress.DB.PreparedSQL
    }

    // 3. Kundenkonto löschen, nur reine Kundenkonten (nie Admin, Shop-Manager, Redakteur).
    $account = 'kein Konto';
    if ( $user ) {
        $allowed = array( 'customer', 'subscriber' );
        if ( array_diff( (array) $user->roles, $allowed ) || user_can( $user, 'manage_woocommerce' ) ) {
            $account = 'Konto behalten (Rolle ' . implode( ',', (array) $user->roles ) . ')';
        } else {
            require_once ABSPATH . 'wp-admin/includes/user.php';
            $account = wp_delete_user( $user->ID ) ? 'Konto gelöscht' : 'Konto NICHT gelöscht';
        }
    }

    update_post_meta( $request_id, '_wph_erasure_done', time() );
    wph_erasure_log( sprintf( 'Löschantrag #%d: %d Bestellungen gesperrt, %d Lizenzschlüssel geleert, %s.', $request_id, count( $ids ), $keys, $account ) );
}

/*
 * Gesperrte und anonymisierte Bestellungen gehen nicht an BaseSend.
 * Gesperrt: Meta wph_erasure_blocked (Löschantrag, siehe oben). Anonymisiert: Meta wph_retention_anonymized
 * (Frist-Anonymisierung durch order-anonymize.sh) oder _anonymized = yes (WooCommerce-Löschroutine). Sonst käme
 * eine anonymisierte Bestellung beim nächsten Abgleich ohne E-Mail zurück und würde in BaseSend neu angelegt.
 *
 * BaseSend ab 1.7.0: Filter basend_skip_order, gilt für Push und Abruf.
 * BaseSend vor 1.7.0 (kein Filter): Ersatz von außen, siehe wph_erasure_legacy_basend_block().
 */
function wph_order_is_blocked( $order ): bool {
    return is_object( $order ) && method_exists( $order, 'get_meta' ) && (
        '' !== (string) $order->get_meta( WPH_ERASURE_META, true )
        || '' !== (string) $order->get_meta( 'wph_retention_anonymized', true )
        || 'yes' === (string) $order->get_meta( '_anonymized', true )
    );
}

add_filter( 'basend_skip_order', function ( $skip, $order = null ) {
    return $skip || wph_order_is_blocked( $order );
}, 10, 2 );

// mu-plugins laden vor den Plugins: die Version von BaseSend steht erst bei plugins_loaded fest.
function wph_erasure_basend_needs_legacy_block( bool $has_class, string $version ): bool {
    return $has_class && ( '' === $version || version_compare( $version, '1.7.0', '<' ) );
}

add_action( 'plugins_loaded', function () {
    if ( wph_erasure_basend_needs_legacy_block( class_exists( 'Basend_Orders' ), defined( 'BASEND_PLUGIN_VERSION' ) ? (string) BASEND_PLUGIN_VERSION : '' ) ) {
        wph_erasure_legacy_basend_block();
    }
}, 20 );

/*
 * Ersatz für BaseSend vor 1.7.0:
 * - Push (Action basend_push_order): für eine gesperrte Bestellung den BaseSend-Callback für diesen
 *   einen Aufruf aushängen und danach wieder einhängen.
 * - Abruf (REST basend/v1/orders, wc_get_orders): während dieser Anfrage gesperrte Bestellungen per
 *   meta_query ausschließen.
 */
function wph_erasure_legacy_basend_block(): void {
    add_action( 'basend_push_order', 'wph_erasure_legacy_push_guard', 9 );
    add_filter( 'rest_request_before_callbacks', 'wph_erasure_legacy_pull_guard', 10, 3 );
}

function wph_erasure_legacy_push_guard( $order_id ) {
    if ( ! class_exists( 'Basend_Orders' ) ) {
        return;
    }
    $order = wc_get_order( (int) $order_id );
    if ( $order && wph_order_is_blocked( $order ) ) {
        remove_action( 'basend_push_order', array( 'Basend_Orders', 'push' ), 10 );
        add_action( 'basend_push_order', 'wph_erasure_restore_basend_push', 11 );
    }
}

function wph_erasure_restore_basend_push(): void {
    remove_action( 'basend_push_order', 'wph_erasure_restore_basend_push', 11 );
    add_action( 'basend_push_order', array( 'Basend_Orders', 'push' ), 10, 1 );
}

function wph_erasure_legacy_pull_guard( $response, $handler, $request ) {
    if ( $request instanceof WP_REST_Request && 0 === strpos( $request->get_route(), '/basend/v1/orders' ) ) {
        add_filter( 'woocommerce_order_query_args', 'wph_erasure_exclude_blocked' );
    }
    return $response;
}

function wph_erasure_exclude_blocked( $args ) {
    $meta_query         = isset( $args['meta_query'] ) && is_array( $args['meta_query'] ) ? $args['meta_query'] : array();
    $meta_query[]       = array( 'key' => WPH_ERASURE_META, 'compare' => 'NOT EXISTS' );
    $meta_query[]       = array( 'key' => 'wph_retention_anonymized', 'compare' => 'NOT EXISTS' );
    $meta_query[]       = array( 'key' => '_anonymized', 'compare' => 'NOT EXISTS' );
    $args['meta_query'] = $meta_query;
    return $args;
}
MUPLUGIN
    log "Must-Use Plugin: Löschanträge sperren statt löschen"
fi

# ── Must-Use Plugin: Maintenance Mode ────────────────────────────────────
cat > "${SITE_PATH}/wp-content/mu-plugins/maintenance-mode.php" <<'MUPLUGIN'
<?php
/**
 * Maintenance Mode — Platzhalterseite mit HTTP 503.
 *
 * Aktivieren:   touch wp-content/.maintenance-active
 * Deaktivieren: rm wp-content/.maintenance-active
 *
 * Jeder Pfad liefert 503 mit Retry-After und noindex, damit Suchmaschinen den Platzhalter nicht
 * als Inhalt der Adressen aufnehmen. Uptime-Monitore auf 503 plus Stichwort "Gleich geht's los"
 * stellen. Ausnahmen mit 200: /robots.txt, Impressum, Datenschutz (wp_page_for_privacy_policy)
 * und /kontakt/, siehe _wph_legal_pages(). Keine Tracker, auf keiner dieser Seiten.
 * Die Platzhalterseite darf nie im nginx-FastCGI-Cache landen, sonst sehen Besucher sie nach
 * dem Freischalten weiter (WPHO-201). Deshalb
 * X-Accel-Expires: 0 (nginx cacht dann nie) plus Cache-Control: no-store und
 * DONOTCACHEPAGE fuer Cache-Plugins. maintenance.sh leert zusaetzlich bei jedem
 * Wechsel die Cache-Eintraege der Domain (alte Live-Seiten beim Einschalten).
 *
 * Eingeloggte User (Admin) sehen die Seite immer normal — geprueft von WordPress selbst
 * (is_user_logged_in, also mit validiertem Auth-Cookie), nie am Cookie-Namen (WHS-22).
 * Durchlaesse (WHS-22, Review):
 *  - wp-login.php und /wp-admin/* (inkl. admin-ajax.php) nach SCRIPT_NAME (dem PHP-Skript, das
 *    nginx wirklich ausfuehrt), nicht nach REQUEST_URI; Anfragen mit ".." oder "%2e" bekommen
 *    keinen Durchlass.
 *  - base send (/basend/*) nur, wenn WordPress nach parse_request genau diese REST-Route
 *    ausfuehren wuerde ($wp->query_vars['rest_route']). WordPress nimmt rest_route aus POST vor
 *    GET vor Pfad — eine Pruefung am Pfad liess "/wp-json/basend/x?rest_route=/wp/v2/users"
 *    oder einen POST-Body rest_route=… jede Route ohne Anmeldung ausfuehren.
 *  - Jede andere REST-Anfrage bekommt 503 als JSON, alles uebrige die Platzhalterseite.
 * Der nginx-Cache-Bypass fuer Login-Cookies bleibt: so landen auch gefaelschte Cookies bei
 * PHP und bekommen hier die Platzhalterseite.
 *
 * Marken-CI (optional): Liegt neben diesem Plugin der Ordner maintenance-brand/ mit logo.svg,
 * zeigt die Seite Logo, Kopflinie (4 px, erstes Sechstel Akzent), Hausschrift und Favicons.
 * Erwartete Dateien: logo.svg, favicon.ico, favicon.svg, apple-touch-icon.png,
 * font-400.woff, font-600.woff; Farben per brand.css (CSS-Variablen, optional).
 * /favicon.ico liefert im Wartungsmodus dann diese Datei (sonst kaeme die HTML-Seite).
 * Ohne Ordner: neutrales Aussehen wie bisher.
 */

// CLI und Cron nie blockieren — sonst sind wp-cli-Wartungsskripte (update-wp,
// db-cleanup, health-check, rotate-keys …) auf einer Site im Maintenance-Mode
// unbrauchbar, weil sie statt eines Ergebnisses die HTML-Platzhalterseite erhielten.
if ( ( defined( 'WP_CLI' ) && WP_CLI ) || ( defined( 'DOING_CRON' ) && DOING_CRON ) ) {
    return;
}

$_wph_flag = dirname( __FILE__ ) . '/../.maintenance-active';

if ( ! file_exists( $_wph_flag ) ) {
    return;
}

$_wph_uri    = (string) ( $_SERVER['REQUEST_URI'] ?? '' );
$_wph_script = '/' . ltrim( str_replace( '\\', '/', (string) ( $_SERVER['SCRIPT_NAME'] ?? '' ) ), '/' );
// Pfad-Tricks (Punkt-Segmente, kodierte Punkte) bekommen nie einen Durchlass
$GLOBALS['_wph_clean'] = strpos( $_wph_uri, '..' ) === false && stripos( $_wph_uri, '%2e' ) === false
    && strpos( $_wph_script, '..' ) === false;

// Moegliche REST-Anfrage: Entscheidung erst nach parse_request (siehe unten)
$_wph_rest_param = isset( $_GET['rest_route'] ) || isset( $_POST['rest_route'] );
$_wph_rest_ish   = $_wph_rest_param || strpos( (string) parse_url( $_wph_uri, PHP_URL_PATH ), '/wp-json' ) === 0;

// wp-login.php und /wp-admin/* (auch admin-ajax.php): WordPress leitet Ausgeloggte dort selbst
// auf den Login um. Diese Skripte laufen ohne wp(), also ohne REST-Routing und Template.
// Kein Durchlass bei Pfad-Tricks oder mitgeschicktem rest_route.
$_wph_script_admin = $_wph_script === '/wp-login.php' || strpos( $_wph_script, '/wp-admin/' ) === 0;
$_wph_script_ok    = $_wph_script_admin && $GLOBALS['_wph_clean'] && ! $_wph_rest_param;

// 1) init: nach den Pluggables, vor allen Request-Handlern (wc-ajax, add-to-cart …)
add_action( 'init', function () use ( $_wph_script_ok, $_wph_script_admin, $_wph_rest_ish ) {
    if ( is_user_logged_in() || $_wph_script_ok ) {
        return;
    }
    if ( $_wph_rest_ish ) {
        if ( $_wph_script_admin ) {
            _wph_maintenance_rest(); // rest_route an wp-admin/wp-login: nie
        }
        return; // Frontend: nach parse_request entscheiden
    }
    _wph_maintenance_render();
}, 0 );

// 2) parse_request: WordPress hat rest_route aus POST/GET/Pfad bestimmt. base send (signierte
//    REST-Abfragen und Webhooks, Echtheit prueft das Plugin per HMAC, real 2026-10-18) kommt nur
//    durch, wenn genau eine /basend/-Route ausgefuehrt wuerde und kein weiterer Query-Var
//    (z. B. wc-api) einen anderen Handler davor ausloesen koennte.
add_action( 'parse_request', function ( $wp ) {
    if ( is_user_logged_in() ) {
        return;
    }
    $route = (string) ( $wp->query_vars['rest_route'] ?? '' );
    if ( $route === '' ) {
        return; // kein REST: init oder template_redirect entscheiden
    }
    $others = array_filter( $wp->query_vars, function ( $v, $k ) {
        return $k !== 'rest_route' && $v !== '' && $v !== null;
    }, ARRAY_FILTER_USE_BOTH );
    if ( $GLOBALS['_wph_clean'] && strpos( $route, '/basend/' ) === 0 && ! $others ) {
        return;
    }
    _wph_maintenance_rest();
}, PHP_INT_MIN );

// 3) template_redirect: zurueckgestellte Anfragen, die doch kein REST waren (z. B. leeres rest_route)
add_action( 'template_redirect', function () {
    if ( ! is_user_logged_in() ) {
        _wph_maintenance_render();
    }
}, PHP_INT_MIN );

function _wph_nocache_headers() {
    if ( ! defined( 'DONOTCACHEPAGE' ) ) {
        define( 'DONOTCACHEPAGE', true );
    }
    header( 'X-Accel-Expires: 0' );
    // no-transform: Cloudflare fuegt sonst selbst den Web-Analytics-Beacon in die Seite ein
    header( 'Cache-Control: no-store, no-cache, must-revalidate, max-age=0, no-transform' );
}

function _wph_maintenance_rest() {
    http_response_code( 503 );
    header( 'Retry-After: 3600' );
    header( 'Content-Type: application/json; charset=UTF-8' );
    _wph_nocache_headers();
    echo '{"code":"maintenance","message":"Wartungsmodus","data":{"status":503}}';
    exit;
}

// Rechtstexte, die auch im Wartungsmodus lesbar sein muessen: Pfad => [Titel, HTML].
// Das Plugin gibt den Seiteninhalt selbst aus (ohne Theme, wp_head, Shortcodes und damit ohne
// Tracker); WordPress bekommt die Anfrage nie, der Durchlass aus WHS-22 bleibt unveraendert zu.
// Unveroeffentlichte, leere und noch nicht ausgefuellte Seiten ("[… einfuegen]") zaehlen nicht:
// kein Link, kein 200.
function _wph_legal_pages() {
    $out = array();
    foreach ( array(
        'Impressum'   => get_page_by_path( 'impressum' ),
        'Datenschutz' => get_post( (int) get_option( 'wp_page_for_privacy_policy' ) ?: -1 ),
    ) as $label => $page ) {
        if ( ! $page || $page->post_type !== 'page' || $page->post_status !== 'publish' || $page->post_password !== '' ) {
            continue;
        }
        $html = strip_shortcodes( $page->post_content );
        if ( trim( wp_strip_all_tags( $html ) ) === '' || preg_match( '/\[[^\]]*einf(ü|ue)gen[^\]]*\]/iu', $html ) ) {
            continue;
        }
        $html = has_blocks( $html ) ? $html : wpautop( $html );
        $out[ '/' . trim( get_page_uri( $page ), '/' ) . '/' ] = array( $label, get_the_title( $page ), wp_kses_post( $html ) );
    }
    // Kontakt: feste Angabe statt der Shop-Seite, weil Formulare hier nicht laufen
    $domain = preg_replace( '/^www\./', '', (string) parse_url( home_url(), PHP_URL_HOST ) );
    $mail   = esc_html( 'support@' . $domain );
    $out['/kontakt/'] = array( 'Kontakt', 'Kontakt', '<p>Du hast eine Frage? Schreib uns an <a href="mailto:' . $mail . '">' . $mail . '</a>.</p>' );
    return $out;
}

function _wph_maintenance_render() {
$_wph_bdir  = __DIR__ . '/maintenance-brand';
$_wph_brand = is_file( $_wph_bdir . '/logo.svg' );
$_wph_path  = rawurldecode( (string) parse_url( (string) ( $_SERVER['REQUEST_URI'] ?? '' ), PHP_URL_PATH ) );
// /favicon.ico liefe sonst durch WordPress und bekaeme die HTML-Seite
if ( $_wph_brand && $_wph_path === '/favicon.ico' && is_file( $_wph_bdir . '/favicon.ico' ) ) {
    http_response_code( 200 );
    header( 'Content-Type: image/x-icon' );
    header( 'Cache-Control: public, max-age=86400' );
    readfile( $_wph_bdir . '/favicon.ico' );
    exit;
}
$_wph_read = $GLOBALS['_wph_clean'] && in_array( $_SERVER['REQUEST_METHOD'] ?? '', array( 'GET', 'HEAD' ), true );
// robots.txt muss 200 liefern: bei 503 stellt Google das Crawlen der ganzen Domain ein und
// sieht das noindex nicht. Bewusst ohne Sitemap-Zeile (die Sitemap ist im Wartungsmodus zu).
if ( $_wph_read && $_wph_path === '/robots.txt' ) {
    http_response_code( 200 );
    header( 'Content-Type: text/plain; charset=UTF-8' );
    _wph_nocache_headers();
    echo "User-agent: *\nDisallow:\n";
    exit;
}
$_wph_legal = _wph_legal_pages();
$_wph_page  = $_wph_read ? ( $_wph_legal[ rtrim( $_wph_path, '/' ) . '/' ] ?? null ) : null;

$_wph_burl = ( defined( 'WPMU_PLUGIN_URL' ) ? WPMU_PLUGIN_URL : '/wp-content/mu-plugins' ) . '/maintenance-brand';
$_wph_burl = htmlspecialchars( (string) wp_make_link_relative( $_wph_burl ), ENT_QUOTES, 'UTF-8' );
$_wph_bv   = $_wph_brand ? (string) filemtime( $_wph_bdir . '/logo.svg' ) : '';
if ( $_wph_page ) {
    http_response_code( 200 );
} else {
    http_response_code( 503 );
    header( 'Retry-After: 3600' );
}
header( 'Content-Type: text/html; charset=UTF-8' );
header( 'X-Robots-Tag: noindex' );
// Nie cachen: nginx (X-Accel-Expires/Cache-Control), Browser/Proxies, Cache-Plugins (WPHO-201)
_wph_nocache_headers();

$_wph_host = htmlspecialchars( $_SERVER['HTTP_HOST'] ?? '', ENT_QUOTES, 'UTF-8' );
$_wph_name = trim( (string) get_option( 'wph_brand_name', '' ) );
$_wph_name = esc_html( $_wph_name !== '' ? $_wph_name : get_bloginfo( 'name' ) );
// Kein Tracking auf diesen Seiten: hier gibt es kein Einwilligungs-Banner.
?><!DOCTYPE html>
<html lang="de">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex">
<title><?php echo $_wph_page ? esc_html( $_wph_page[1] ) . ' – ' . $_wph_name : $_wph_host; ?></title>
<?php if ( $_wph_brand ) : ?>
<link rel="icon" href="<?php echo $_wph_burl; ?>/favicon.ico?v=<?php echo $_wph_bv; ?>" sizes="any">
<link rel="icon" type="image/svg+xml" href="<?php echo $_wph_burl; ?>/favicon.svg?v=<?php echo $_wph_bv; ?>">
<link rel="apple-touch-icon" href="<?php echo $_wph_burl; ?>/apple-touch-icon.png?v=<?php echo $_wph_bv; ?>">
<?php if ( is_file( $_wph_bdir . '/brand.css' ) ) : ?>
<link rel="stylesheet" href="<?php echo $_wph_burl; ?>/brand.css?v=<?php echo $_wph_bv; ?>">
<?php endif; ?>
<style>
  @font-face { font-family: "IBM Plex Sans"; src: url("<?php echo $_wph_burl; ?>/font-400.woff") format("woff"); font-weight: 400; font-display: swap; }
  @font-face { font-family: "IBM Plex Sans"; src: url("<?php echo $_wph_burl; ?>/font-600.woff") format("woff"); font-weight: 600; font-display: swap; }
  *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: var(--schrift, "IBM Plex Sans", system-ui, sans-serif);
    background: var(--grund, #F4F7F8);
    color: var(--text, #1D2A33);
    min-height: 100vh; display: flex; align-items: center; justify-content: center; padding: 2rem;
  }
  body::before {
    content: ""; position: fixed; top: 0; left: 0; right: 0; height: var(--kopflinie, 4px);
    background: linear-gradient(to right, var(--indigo, #4F46E5) 0 16.6667%, var(--navy, #00354D) 16.6667% 100%);
  }
  .card { max-width: 480px; width: 100%; text-align: center; }
  .logo { display: block; height: 48px; width: auto; max-width: 100%; margin: 0 auto 2.25rem; }
  h1 { font-size: 1.75rem; font-weight: 600; color: var(--navy, #00354D); margin-bottom: .75rem; letter-spacing: -.01em; }
  p  { color: var(--text-leise, #4A6573); line-height: 1.65; font-size: 1rem; }
  @media (max-width: 400px) { .logo { height: 40px; } h1 { font-size: 1.5rem; } }
</style>
<?php else : ?>
<style>
  :root { --link: #38bdf8; }
  *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
    background: #0f172a;
    color: #e2e8f0;
    min-height: 100vh;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 2rem;
  }
  .card { max-width: 460px; width: 100%; text-align: center; }
  .icon { font-size: 3rem; margin-bottom: 1.5rem; }
  h1   { font-size: 1.8rem; font-weight: 700; margin-bottom: .75rem; letter-spacing: -.02em; }
  p    { color: #94a3b8; line-height: 1.65; font-size: .95rem; }
  .domain { color: #38bdf8; font-size: .85rem; margin-top: 2rem; opacity: .8; }
</style>
<?php endif; ?>
<style>
  body { flex-direction: column; }
  .card { margin: auto; }
  .text { max-width: 720px; text-align: left; overflow-wrap: anywhere; }
  .text .logo { margin-left: 0; }
  .text h2, .text h3, .text h4 { margin: 1.75rem 0 .5rem; line-height: 1.3; }
  .text h2 { font-size: 1.25rem; } .text h3 { font-size: 1.1rem; } .text h4 { font-size: 1rem; }
  .text p, .text ul, .text ol, .text table { margin-bottom: .75rem; line-height: 1.65; }
  .text ul, .text ol { padding-left: 1.25rem; }
  a { color: var(--link, var(--navy, #00354D)); text-underline-offset: 2px; }
  footer { margin-top: 2.5rem; text-align: center; font-size: .875rem; line-height: 1.65; }
  footer a { display: inline-block; padding: .35rem .6rem; }
</style>
</head>
<body>
<main class="card<?php echo $_wph_page ? ' text' : ''; ?>">
<?php if ( $_wph_brand ) : ?>
  <img class="logo" src="<?php echo $_wph_burl; ?>/logo.svg?v=<?php echo $_wph_bv; ?>" alt="<?php echo $_wph_name; ?>">
<?php elseif ( ! $_wph_page ) : ?>
  <div class="icon">✨</div>
<?php endif; ?>
<?php if ( $_wph_page ) : ?>
  <h1><?php echo esc_html( $_wph_page[1] ); ?></h1>
  <!--email_off-->
  <?php echo $_wph_page[2]; ?>
  <!--/email_off-->
<?php else : /* "Gleich geht's los" ist das Stichwort der Uptime-Monitore (503 + Stichwort) */ ?>
  <h1>Gleich geht's los.</h1>
  <p>Noch schrauben wir hier – bald ist alles startklar.</p>
<?php endif; ?>
</main>
<footer>
  <nav aria-label="Rechtliches"><?php
foreach ( $_wph_legal as $_wph_href => $_wph_l ) {
    echo '<a href="' . esc_url( $_wph_href ) . '">' . esc_html( $_wph_l[0] ) . '</a> ';
}
?></nav>
  <p>&copy; <?php echo esc_html( wp_date( 'Y' ) ); ?> <?php echo $_wph_name; ?> ist ein Brand der Janzin Holding, Inh. Danijel Janzin</p>
</footer>
</body>
</html>
<?php
die();
}
MUPLUGIN
log "Must-Use Plugin: Maintenance Mode erstellt"

# ── WP-Cron ────────────────────────────────────────────────────────────────
# DISABLE_WP_CRON=true (wp-config) → kein Cron bei jedem Seitenaufruf.
# KEIN lokaler System-Cron mehr: der WP-Cron wird zentral über provision-endpoint.sh
# in cron-job.org angelegt (HTTP-GET auf wp-cron.php), direkt nach diesem Install
# ausgelöst. So kann es keinen doppelten Cron (lokal + extern) geben.
log "WP-Cron: wird zentral in cron-job.org angelegt (provision-endpoint.sh) — kein lokaler Cron"

# ── Berechtigungen setzen ─────────────────────────────────────────────────
chown -R "${SYSTEM_USER}:${SYSTEM_USER}" "$SITE_PATH"
find "$SITE_PATH" -type d -exec chmod 750 {} \;
find "$SITE_PATH" -type f -exec chmod 640 {} \;
chmod 600 "${SITE_PATH}/wp-config.php"
log "Berechtigungen gesetzt"

# ── Maintenance Mode aktivieren ───────────────────────────────────────────
touch "${SITE_PATH}/wp-content/.maintenance-active"
chown "${SYSTEM_USER}:${SYSTEM_USER}" "${SITE_PATH}/wp-content/.maintenance-active"
chmod 640 "${SITE_PATH}/wp-content/.maintenance-active"
log "Maintenance Mode aktiviert (→ sudo bash maintenance.sh zum Freischalten)"

# ── Services neu laden ────────────────────────────────────────────────────
# restart (nicht reload): nginx-Master muss neu starten, damit der www-data-Worker die
# frisch hinzugefügte Site-Gruppenmitgliedschaft (usermod -aG oben) übernimmt.
nginx -t && systemctl restart nginx
systemctl reload php8.3-fpm
log "Nginx neu gestartet (Gruppenübernahme) und PHP-FPM neu geladen"

# ── Filebrowser User anlegen ─────────────────────────────────────────────
FB_DB="/etc/filebrowser/database.db"
FB_PASS=$(cat /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 20) || true
FB_USER="${DOMAIN_SAFE:0:32}"

if [[ -f "$FB_DB" ]] && command -v filebrowser &>/dev/null; then
    # Die Bolt-Datenbank von Filebrowser erlaubt nur EINEN Writer: solange der Dienst
    # läuft, scheitert jeder CLI-Schreibzugriff mit "Error: timeout". Deshalb den Dienst
    # um den Aufruf herum kurz stoppen und danach wieder starten.
    # Fehler werden NICHT mehr verschluckt: vorher lief alles in `|| true` und das Script
    # meldete "User angelegt", obwohl keiner existierte — das Passwort landete trotzdem in
    # der Cred-Datei (und von dort in 1Password), ohne dass es dazu je einen User gab.
    FB_WAS_ACTIVE=false
    if systemctl is-active --quiet filebrowser 2>/dev/null; then FB_WAS_ACTIVE=true; fi
    $FB_WAS_ACTIVE && { systemctl stop filebrowser 2>/dev/null || true; }

    FB_OK=false
    # Bewusste Abweichung: filebrowser nimmt das Passwort nur als argv entgegen (kein stdin,
    # kein env) — es ist für die Laufzeit des Aufrufs (< 1 s) in der Prozessliste sichtbar.
    # Scope ist RELATIV zum Filebrowser-Root (/var/www, setup-web.sh): Filebrowser haengt ihn an
    # den Root an. Ein absoluter Pfad ergab /var/www/var/www/<domain> — leerer Ordner, der
    # User sah seine Site nicht (WHS-24).
    if filebrowser users add "$FB_USER" "$FB_PASS" \
            --scope "/${DOMAIN}" \
            --database "$FB_DB" \
            --perm.create \
            --perm.rename \
            --perm.modify \
            --perm.delete \
            --perm.download >/dev/null 2>&1 \
       || filebrowser users update "$FB_USER" \
            --password "$FB_PASS" \
            --scope "/${DOMAIN}" \
            --database "$FB_DB" >/dev/null 2>&1; then
        # Erfolg erst glauben, wenn der User wirklich in der Datenbank steht.
        if filebrowser users ls --database "$FB_DB" 2>/dev/null \
             | awk '{print $2}' | grep -qxF "$FB_USER"; then
            FB_OK=true
        fi
    fi

    $FB_WAS_ACTIVE && { systemctl start filebrowser 2>/dev/null || true; }

    if $FB_OK; then
        log "Filebrowser User angelegt: ${FB_USER}"
    else
        warn "Filebrowser-User ${FB_USER} konnte NICHT angelegt werden (DB gesperrt?) — manuell nachholen:"
        warn "  systemctl stop filebrowser && filebrowser users add <user> <pass> --scope /${DOMAIN} --database ${FB_DB} && systemctl start filebrowser"
        FB_PASS="n/a"
    fi
else
    warn "Filebrowser nicht gefunden — User manuell anlegen"
    FB_PASS="n/a"
fi

# ── SFTP Chroot einrichten ────────────────────────────────────────────────
SFTP_PASS=$(cat /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 20) || true
SFTP_CHROOT="/var/sftp/${SYSTEM_USER}"

# sftpusers Gruppe sicherstellen (falls setup-web.sh noch nicht gelaufen)
groupadd --system sftpusers 2>/dev/null || true

# User zur SFTP-Gruppe hinzufügen und Passwort setzen
usermod -aG sftpusers "$SYSTEM_USER"
echo "${SYSTEM_USER}:${SFTP_PASS}" | chpasswd

# Chroot-Verzeichnis (muss root:root 755 sein — SSH-Anforderung)
mkdir -p "${SFTP_CHROOT}"
chown root:root "${SFTP_CHROOT}"
chmod 755 "${SFTP_CHROOT}"

# site/-Unterverzeichnis als Bind-Mount-Ziel
mkdir -p "${SFTP_CHROOT}/site"
chown "${SYSTEM_USER}:${SYSTEM_USER}" "${SFTP_CHROOT}/site"
chmod 750 "${SFTP_CHROOT}/site"

# Bind-Mount (idempotent)
if ! mountpoint -q "${SFTP_CHROOT}/site"; then
    mount --bind "${SITE_PATH}" "${SFTP_CHROOT}/site"
fi

# fstab-Eintrag (idempotent)
FSTAB_ENTRY="${SITE_PATH} ${SFTP_CHROOT}/site none bind 0 0"
if ! grep -qF "$FSTAB_ENTRY" /etc/fstab; then
    echo "$FSTAB_ENTRY" >> /etc/fstab
fi

log "SFTP Chroot eingerichtet: ${SFTP_CHROOT}"

# ── Zugangsdaten speichern ────────────────────────────────────────────────
CRED_FILE="/etc/wp-hosting/sites/${DOMAIN}.txt"
cat > "$CRED_FILE" <<EOF
Domain:        https://${DOMAIN}
Typ:           ${SITE_TYPE}
Sprache:       ${WP_LOCALE}
Installiert:   $(date '+%Y-%m-%d %H:%M')

── WordPress ─────────────────────────────────
WP-Admin URL:  https://${DOMAIN}/wp-admin
Admin-User:    ${WP_ADMIN_USER}
Admin-Pass:    ${WP_ADMIN_PASS}
Admin-E-Mail:  ${WP_ADMIN_EMAIL}

── Datenbank ─────────────────────────────────
DB-Host:       ${DB_HOST}
DB-Name:       ${DB_NAME}
DB-User:       ${DB_USER}
DB-Pass:       ${DB_PASS}

── Filebrowser ───────────────────────────────
FB-User:       ${FB_USER}
FB-Pass:       ${FB_PASS}

── SFTP ──────────────────────────────────────
SFTP-Host:     $(hostname -I | awk '{print $1}')
SFTP-Port:     22
SFTP-User:     ${SYSTEM_USER}
SFTP-Pass:     ${SFTP_PASS}
SFTP-Pfad:     /site

── Server ────────────────────────────────────
Site-Pfad:     ${SITE_PATH}
PHP-Pool:      ${PHP_POOL}
Nginx-Vhost:   ${NGINX_VHOST}
System-User:   ${SYSTEM_USER}
Admin-IP:      ${ADMIN_IP:-unbeschränkt}
EOF

chmod 600 "$CRED_FILE"
_INSTALL_DONE=true  # Cleanup-Trap deaktivieren

# ── Ausgabe ───────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗"
echo -e "║   ${SITE_TYPE^} installiert ✓"
echo -e "╚══════════════════════════════════════════════╝${NC}"
echo ""
# Bewusst OHNE Passwörter: stdout landet in Logs, Terminal-Scrollback, CI- und
# Session-Mitschnitten. Die Geheimnisse stehen ausschließlich in $CRED_FILE (chmod 600)
# und werden von dort nach 1Password übernommen (provision-endpoint.sh, ensure_credentials).
echo -e "  URL:           ${BOLD}https://${DOMAIN}${NC}"
echo -e "  WP-Admin:      ${BOLD}https://${DOMAIN}/wp-admin${NC}"
echo -e "  Admin-User:    ${BOLD}${WP_ADMIN_USER}${NC}"
echo ""
echo -e "  DB-Name:       ${BOLD}${DB_NAME}${NC}"
echo -e "  DB-User:       ${BOLD}${DB_USER}${NC}"
echo ""
echo -e "  FB-User:       ${BOLD}${FB_USER}${NC}"
echo ""
echo -e "  SFTP-Host:     ${BOLD}$(hostname -I | awk '{print $1}')${NC}"
echo -e "  SFTP-User:     ${BOLD}${SYSTEM_USER}${NC}"
echo -e "  SFTP-Pfad:     ${BOLD}/site${NC}"
echo ""
echo -e "${YELLOW}  → Passwörter stehen NUR in ${CRED_FILE} (chmod 600) — nicht in dieser Ausgabe.${NC}"
echo -e "${YELLOW}     Auslesen: sudo cat ${CRED_FILE}${NC}"
echo -e "${YELLOW}  → Site ist im Maintenance Mode — freischalten: sudo bash maintenance.sh${NC}"
echo -e "${YELLOW}  → Endpunkt via provision-endpoint.sh einrichten (Caddy-Block + DNS + Cron + Matomo).${NC}"
if [[ "$SITE_TYPE" == "woocommerce" ]]; then
echo -e "${YELLOW}  → Rechtliche Seiten sind ENTWÜRFE (Impressum, Datenschutz, AGB, Widerruf, Lieferung):${NC}"
echo -e "${YELLOW}     befüllen und VOR dem Livegang veröffentlichen — sonst fehlen Impressum und AGB-Link.${NC}"
echo -e "${YELLOW}     Empfehlung: https://www.it-recht-kanzlei.de (Digital-Paket)${NC}"
fi
echo ""
