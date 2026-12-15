#!/bin/bash
# Einmalige Einrichtung einer WordPress-Web-VM (Nginx, PHP 8.3, Redis, phpMyAdmin, Filebrowser)
# Voraussetzung: Ubuntu 24.04 LTS, als root ausführen

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
info() { echo -e "${BLUE}[i]${NC} $1"; }

[[ $EUID -ne 0 ]] && err "Als root ausführen: sudo bash setup-web.sh"
[[ ! -f /etc/os-release ]] || ! grep -q "24.04" /etc/os-release && warn "Skript optimiert für Ubuntu 24.04"

# ── Optionaler Config-Modus (reproduzierbarer, non-interaktiver Aufbau) ─────
# Usage: sudo bash setup-web.sh --config setup-web.conf
# Die Config setzt die unten abgefragten Variablen vorab; gesetzte Werte werden
# NICHT erneut erfragt. Fehlende Pflichtfelder brechen wie gewohnt mit Fehler ab.
NONINT=false
CONFIG_FILE=""
_ARGS=("$@")
_i=0
while [[ $_i -lt ${#_ARGS[@]} ]]; do
    case "${_ARGS[$_i]}" in
        --config) _i=$((_i+1)); CONFIG_FILE="${_ARGS[$_i]:-}" ;;
        --yes|--non-interactive) NONINT=true ;;
        --help|-h) echo "Usage: sudo bash setup-web.sh [--config <datei>] [--yes]"; exit 0 ;;
    esac
    _i=$((_i+1))
done
if [[ -n "$CONFIG_FILE" ]]; then
    [[ -f "$CONFIG_FILE" ]] || err "Config-Datei nicht gefunden: ${CONFIG_FILE}"
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    NONINT=true
    info "Config-Modus: ${CONFIG_FILE} (non-interaktiv)"
fi

# ask VAR "Prompt"  — fragt nur interaktiv und nur wenn VAR noch leer ist.
# Im Config-Modus bleibt ein nicht gesetzter Wert leer (Pflichtprüfung folgt beim Aufrufer).
ask() {
    local __var="$1" __prompt="$2"
    [[ -n "${!__var:-}" ]] && return 0
    if $NONINT; then printf -v "$__var" '%s' ""; return 0; fi
    read -rp "$__prompt" "$__var"
}
ask_secret() {
    local __var="$1" __prompt="$2"
    [[ -n "${!__var:-}" ]] && return 0
    if $NONINT; then printf -v "$__var" '%s' ""; return 0; fi
    read -rsp "$__prompt" "$__var"; echo ""
}
# confirm "Prompt"  — im Config/NONINT-Modus automatisch ja.
confirm_or_die() {
    $NONINT && return 0
    local ans; read -rp "$1" ans
    [[ "$ans" != "j" && "$ans" != "J" ]] && err "Abgebrochen."
}

# clear scheitert ohne TERM (z.B. non-interaktiv über SSH) und würde mit set -e
# das ganze Skript killen → non-fatal machen.
clear 2>/dev/null || true
echo -e "${BOLD}"
echo "╔══════════════════════════════════════════════╗"
echo "║   WordPress Web-VM Setup — Ubuntu 24.04      ║"
echo "╚══════════════════════════════════════════════╝"
echo -e "${NC}"

# ── VM-Typ ─────────────────────────────────────────────────────────────────
# Es gibt nur noch WooCommerce-Web-VMs: die Blog-Rolle (WordPress-Blogs) ist seit 2026-11-03
# abgeschafft, Blogs laufen auf Astro + Cloudflare. VM_TYPE bleibt als Variable erhalten,
# weil install-wp.sh und die Config-Datei ihn lesen.
VM_TYPE="${VM_TYPE:-woocommerce}"
[[ "$VM_TYPE" == "woocommerce" ]] || err "Ungültiger VM_TYPE: ${VM_TYPE} (nur woocommerce — die WordPress-Blog-Rolle gibt es nicht mehr)"

# ── Konfiguration abfragen (interaktiv oder aus --config) ──────────────────
echo ""
DB_HOST="${DB_HOST:-}";           ask DB_HOST          "IP-Adresse der Datenbank-VM (z.B. 192.168.1.100): "
[[ -z "$DB_HOST" ]] && err "DB-Host darf nicht leer sein (Config: DB_HOST)."

DB_ADMIN_USER="${DB_ADMIN_USER:-}"; ask DB_ADMIN_USER  "DB-Admin-Benutzer (von setup-db.sh ausgegeben): "
[[ -z "$DB_ADMIN_USER" ]] && err "DB-Admin-Benutzer darf nicht leer sein (Config: DB_ADMIN_USER)."

DB_ADMIN_PASS="${DB_ADMIN_PASS:-}"; ask_secret DB_ADMIN_PASS "DB-Admin-Passwort (von setup-db.sh ausgegeben): "
[[ -z "$DB_ADMIN_PASS" ]] && err "DB-Admin-Passwort darf nicht leer sein (Config: DB_ADMIN_PASS)."

# Admin-E-Mail wird von install-wp.sh pro Site aus der Domain abgeleitet
# (admin_dany@<domain>). Dieses Feld ist daher optional (Alt-Wert, ungenutzt).
WP_ADMIN_EMAIL="${WP_ADMIN_EMAIL:-}"; ask WP_ADMIN_EMAIL "Standard-Admin-E-Mail (optional, wird pro Site abgeleitet): "

# Reverse-Proxy-IP (Caddy): aus Config (NPM_IP) übernehmen, sonst interaktiv erfragen.
# Die Variable heißt aus Kompatibilitätsgründen weiter NPM_IP. Der frühere NPM lief
# unter Port 81 (Auto-Detect); Caddy hat keinen solchen Admin-Port → kein Scan mehr.
if [[ -z "${NPM_IP:-}" ]]; then
    if $NONINT; then
        err "NPM_IP ist im --config-Modus Pflicht (IP des Reverse-Proxy/Caddy, z.B. 192.168.1.50) — sonst ist Real-IP kaputt und ufw sperrt den Proxy von phpMyAdmin/Filebrowser aus."
    else
        read -rp "IP-Adresse des Reverse-Proxy (Caddy, z.B. 192.168.1.50, für Real-IP): " NPM_IP
        [[ -z "$NPM_IP" ]] && NPM_IP="127.0.0.1"
    fi
fi

# SSH-Quellen (WPHO-16): kommagetrennte IPs/Netze, aus denen Port 22 offen ist
# (Admin-Netz, Fernzugang). Keine Standardwerte im Repo, das Repo ist öffentlich.
if [[ -z "${SSH_ALLOW_FROM:-}" ]]; then
    if $NONINT; then
        err "SSH_ALLOW_FROM ist im --config-Modus Pflicht (kommagetrennte IPs/Netze für Port 22)."
    else
        read -rp "SSH erlauben aus (kommagetrennte IPs/Netze, z.B. 192.168.1.0/24,192.168.2.15): " SSH_ALLOW_FROM
        [[ -z "$SSH_ALLOW_FROM" ]] && err "SSH_ALLOW_FROM darf nicht leer sein (sonst wäre 22 für alle offen)."
    fi
fi
IFS=',' read -ra SSH_SRCS <<< "${SSH_ALLOW_FROM// /}"
for SRC in "${SSH_SRCS[@]}"; do
    [[ "$SRC" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]] || err "SSH_ALLOW_FROM: '${SRC}' ist keine IPv4-Adresse oder kein Netz"
done

# Optionale Felder (leer erlaubt) — nur interaktiv erfragen wenn nicht in Config gesetzt.
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}";  $NONINT || read -rp "Slack Incoming Webhook-URL für Alerts (leer = deaktiviert): " SLACK_WEBHOOK_URL
SEOPRESS_KEY="${SEOPRESS_KEY:-}"; $NONINT || { read -rsp "SEOpress Pro Lizenz-Key (leer = überspringen): " SEOPRESS_KEY; echo ""; }
# Fluent Forms Pro: Lizenz-Key wird pro Site in die WP-Option geschrieben UND aktiviert
# (install-wp ruft dazu die Aktivierungsmethode des Plugins auf). Lifetime-Lizenz ohne
# Site-Limit → unbedenklich fuer jede Site.
FLUENTFORM_KEY="${FLUENTFORM_KEY:-}"; $NONINT || { read -rsp "Fluent Forms Pro Lizenz-Key (leer = überspringen): " FLUENTFORM_KEY; echo ""; }
# Zentrale Matomo-Instanz (Host ohne https:// und ohne Slash, z.B. analytics.example.com).
# Nur informativ in /etc/wp-hosting/config — Matomo-Site-Anlage + SEOpress-Tracking
# laufen zentral über provision-endpoint.sh (der Matomo-Token bleibt dort, nicht auf der VM).
MATOMO_URL="${MATOMO_URL:-}"; $NONINT || read -rp "Matomo-Host (z.B. analytics.example.com, leer = überspringen): " MATOMO_URL
# Defensiv: evtl. mitkopiertes Schema/Slash entfernen
MATOMO_URL="${MATOMO_URL#https://}"; MATOMO_URL="${MATOMO_URL#http://}"; MATOMO_URL="${MATOMO_URL%%/}"

echo ""
echo -e "${BOLD}Remote-Backup für WordPress-Dateien (wp-content) — PFLICHT${NC}"
echo "  1) Cloudflare R2"
echo "  2) S3-kompatibel (AWS, MinIO, etc.)"
echo "  3) SFTP"
echo ""

# Hostname für eindeutigen Pfad (verhindert Kollisionen mehrerer Web-VMs auf gleichem Bucket)
WEB_HOSTNAME=$(hostname -s)

RCLONE_REMOTE="${RCLONE_REMOTE:-}"
if [[ -n "$RCLONE_REMOTE" ]]; then
    # ── Config-Modus: Remote-Backup vorab gesetzt ──
    # Erwartet aus Config: RCLONE_REMOTE (r2|s3backup|sftpbackup) + RCLONE_CHOICE (1|2|3)
    # + die jeweiligen Felder (R2_* / S3_* / SFTP_*). RCLONE_DEST wird hier abgeleitet.
    case "$RCLONE_REMOTE" in
        r2)
            [[ -z "${R2_ACCOUNT_ID:-}" || -z "${R2_KEY_ID:-}" || -z "${R2_KEY_SECRET:-}" || -z "${R2_BUCKET:-}" ]] && \
                err "R2-Config unvollständig (R2_ACCOUNT_ID/R2_KEY_ID/R2_KEY_SECRET/R2_BUCKET)."
            RCLONE_CHOICE=1
            RCLONE_DEST="r2:${R2_BUCKET}/${WEB_HOSTNAME}"
            ;;
        s3backup)
            [[ -z "${S3_BUCKET:-}" || -z "${S3_KEY_ID:-}" || -z "${S3_KEY_SECRET:-}" ]] && \
                err "S3-Config unvollständig (S3_BUCKET/S3_KEY_ID/S3_KEY_SECRET)."
            S3_REGION="${S3_REGION:-}"; S3_ENDPOINT="${S3_ENDPOINT:-}"
            RCLONE_CHOICE=2
            RCLONE_DEST="s3backup:${S3_BUCKET}/${WEB_HOSTNAME}"
            ;;
        sftpbackup)
            [[ -z "${SFTP_HOST:-}" || -z "${SFTP_USER:-}" || -z "${SFTP_PATH:-}" ]] && \
                err "SFTP-Config unvollständig (SFTP_HOST/SFTP_USER/SFTP_PATH)."
            SFTP_PORT="${SFTP_PORT:-22}"
            RCLONE_CHOICE=3
            RCLONE_DEST="sftpbackup:${SFTP_PATH}/${WEB_HOSTNAME}"
            ;;
        *) err "Ungültiger RCLONE_REMOTE: ${RCLONE_REMOTE} (erlaubt: r2, s3backup, sftpbackup)." ;;
    esac
else
    $NONINT && err "RCLONE_REMOTE ist im --config-Modus Pflicht (r2 | s3backup | sftpbackup)."
    while [[ -z "$RCLONE_REMOTE" ]]; do
        read -rp "Auswahl [1-3]: " RCLONE_CHOICE
        case "$RCLONE_CHOICE" in
            1)
                read -rp "R2 Account-ID: " R2_ACCOUNT_ID
                read -rp "R2 Access Key ID: " R2_KEY_ID
                read -rsp "R2 Access Key Secret: " R2_KEY_SECRET; echo ""
                read -rp "R2 Bucket-Name: " R2_BUCKET
                [[ -z "$R2_ACCOUNT_ID" || -z "$R2_KEY_ID" || -z "$R2_KEY_SECRET" || -z "$R2_BUCKET" ]] && \
                    { warn "Alle R2-Felder sind Pflicht — bitte erneut eingeben."; continue; }
                RCLONE_REMOTE="r2"
                RCLONE_DEST="r2:${R2_BUCKET}/${WEB_HOSTNAME}"
                ;;
            2)
                read -rp "S3 Region (z.B. eu-central-1): " S3_REGION
                read -rp "S3 Bucket-Name: " S3_BUCKET
                read -rp "S3 Access Key ID: " S3_KEY_ID
                read -rsp "S3 Access Key Secret: " S3_KEY_SECRET; echo ""
                read -rp "S3 Endpoint (leer = AWS Standard): " S3_ENDPOINT
                [[ -z "$S3_BUCKET" || -z "$S3_KEY_ID" || -z "$S3_KEY_SECRET" ]] && \
                    { warn "Bucket, Key-ID und Secret sind Pflicht — bitte erneut eingeben."; continue; }
                RCLONE_REMOTE="s3backup"
                RCLONE_DEST="s3backup:${S3_BUCKET}/${WEB_HOSTNAME}"
                ;;
            3)
                read -rp "SFTP Host: " SFTP_HOST
                read -rp "SFTP User: " SFTP_USER
                read -rp "SFTP Pfad-Präfix (z.B. /backups): " SFTP_PATH
                read -rp "SFTP Port [22]: " SFTP_PORT; SFTP_PORT=${SFTP_PORT:-22}
                [[ -z "$SFTP_HOST" || -z "$SFTP_USER" || -z "$SFTP_PATH" ]] && \
                    { warn "Host, User und Pfad sind Pflicht — bitte erneut eingeben."; continue; }
                RCLONE_REMOTE="sftpbackup"
                RCLONE_DEST="sftpbackup:${SFTP_PATH}/${WEB_HOSTNAME}"
                ;;
            *) warn "Ungültig — Remote-Backup ist Pflicht. Bitte 1, 2 oder 3 wählen." ;;
        esac
    done
fi

info "Remote-Backup-Pfad: ${BOLD}${RCLONE_DEST}${NC}"

# Optionale Buckets (leer erlaubt) — interaktiv erfragen, sonst aus Config übernehmen.
PLUGIN_BUCKET="${PLUGIN_BUCKET:-}"; $NONINT || read -rp "Bucket-Name für Plugin-ZIPs (z.B. wp-plugins, leer = überspringen): " PLUGIN_BUCKET
[[ -n "$PLUGIN_BUCKET" ]] && info "Plugin-Bucket: ${BOLD}${RCLONE_REMOTE}:${PLUGIN_BUCKET}${NC}"

THEME_BUCKET="${THEME_BUCKET:-}";   $NONINT || read -rp "Bucket-Name für Theme-ZIPs (z.B. wp-themes, leer = überspringen): " THEME_BUCKET

# media-Bucket: pro Site ein Unterordner (media/<domain>/), gezielter Pull statt
# Full-Mirror — siehe sync-media.sh. Anders als Plugin/Theme kein globaler Stack.
MEDIA_BUCKET="${MEDIA_BUCKET:-}";   $NONINT || read -rp "Bucket-Name für Logo/Favicon (z.B. media, leer = überspringen): " MEDIA_BUCKET

# R2-Layout ist fix — im Config-Modus ohne gesetzten Bucket auf wp-plugins/wp-themes/media
# defaulten, statt den Pro-Plugin/Theme-Sync still zu überspringen (Live-Bug 2026-07).
if [[ "$RCLONE_REMOTE" == "r2" ]]; then
    [[ -z "$PLUGIN_BUCKET" ]] && { PLUGIN_BUCKET="wp-plugins"; info "PLUGIN_BUCKET nicht gesetzt → Default r2:wp-plugins"; }
    [[ -z "$THEME_BUCKET"  ]] && { THEME_BUCKET="wp-themes";   info "THEME_BUCKET nicht gesetzt → Default r2:wp-themes"; }
    [[ -z "$MEDIA_BUCKET"  ]] && { MEDIA_BUCKET="media";       info "MEDIA_BUCKET nicht gesetzt → Default r2:media"; }
fi
[[ -n "$THEME_BUCKET"  ]] && info "Theme-Bucket:  ${BOLD}${RCLONE_REMOTE}:${THEME_BUCKET}${NC}"
[[ -n "$MEDIA_BUCKET"  ]] && info "Media-Bucket:  ${BOLD}${RCLONE_REMOTE}:${MEDIA_BUCKET}${NC}"
[[ -z "$PLUGIN_BUCKET" ]] && warn "PLUGIN_BUCKET leer — Pro-Plugins werden NICHT synchronisiert."
[[ -z "$THEME_BUCKET"  ]] && warn "THEME_BUCKET leer — Blocksy-Theme wird NICHT synchronisiert."
[[ -z "$MEDIA_BUCKET"  ]] && warn "MEDIA_BUCKET leer — Logo/Favicon-Sync (sync-media.sh) läuft ins Leere."

# age-Verschlüsselung: Config-Variable ENABLE_AGE (true/false) oder interaktiv.
if [[ -z "${ENABLE_AGE:-}" ]]; then
    if $NONINT; then
        ENABLE_AGE=false
    else
        echo ""
        read -rp "Backups mit age verschlüsseln? [j/N]: " ENABLE_AGE_CHOICE
        ENABLE_AGE=false
        [[ "$ENABLE_AGE_CHOICE" == "j" || "$ENABLE_AGE_CHOICE" == "J" ]] && ENABLE_AGE=true
    fi
fi
# ENABLE_AGE strikt auf true/false normalisieren — sonst würde ein Config-Wert wie
# "yes" bei `$ENABLE_AGE && …` als Kommando ausgeführt (Hänger).
case "${ENABLE_AGE,,}" in true|1|yes|y|j) ENABLE_AGE=true ;; *) ENABLE_AGE=false ;; esac

# AGE_RECIPIENT (optionaler Stack-Public-Key): ist er gesetzt, wird gegen ihn
# verschlüsselt und KEIN lokales Keypair erzeugt — der Secret-Key bleibt zentral
# (Passwort-Manager), nicht auf der Web-VM. Konsistent mit setup-db.sh.
AGE_RECIPIENT="${AGE_RECIPIENT:-}"
[[ -n "$AGE_RECIPIENT" && ! "$AGE_RECIPIENT" =~ ^age1 ]] && err "Ungültiger age Public-Key (muss mit 'age1' beginnen)."

echo ""
info "VM-Typ: ${BOLD}${VM_TYPE}${NC}"
info "DB-Host: ${BOLD}${DB_HOST}${NC}"
$ENABLE_AGE && info "Backup-Verschlüsselung: ${BOLD}aktiv (age)${NC}"
echo ""
confirm_or_die "Einrichtung starten? [j/N]: "

# ── System aktualisieren ───────────────────────────────────────────────────
info "System wird aktualisiert..."
# Robustheit auf frischen cloud-init-VMs: ein evtl. unterbrochenes dpkg heilen
# (z.B. nach hartem Reboot mitten in einer dpkg-Transaktion → "dpkg was interrupted")
# und apt großzügig auf den dpkg-Lock warten lassen (unattended-upgrades hält ihn
# beim ersten Boot, sonst scheitert apt mit einem Lock-Fehler).
dpkg --configure -a 2>/dev/null || true
APT_OPTS=(-o DPkg::Lock::Timeout=300)
apt-get "${APT_OPTS[@]}" update -q
DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" upgrade -yq
DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" install -yq --no-install-recommends \
    curl wget unzip git jq ca-certificates gnupg age qemu-guest-agent \
    fail2ban ufw mysql-client \
    unattended-upgrades apt-listchanges \
    nginx redis-server \
    php8.3-fpm php8.3-mysql php8.3-redis php8.3-curl php8.3-gd \
    php8.3-mbstring php8.3-xml php8.3-zip php8.3-intl \
    php8.3-soap php8.3-bcmath php8.3-imagick php8.3-opcache
log "Pakete installiert"

# QEMU-Guest-Agent aktivieren — Proxmox erwartet ihn (agent: enabled=1):
# graceful shutdown, IP-Report und fstrim laufen erst darüber. Cloud-Image
# bringt ihn nicht mit, daher oben in der Paketliste + hier scharfschalten.
systemctl enable --now qemu-guest-agent 2>/dev/null || true

# ── rclone installieren & konfigurieren ───────────────────────────────────
if [[ -n "$RCLONE_REMOTE" ]]; then
    if command -v rclone &>/dev/null; then
        log "rclone bereits installiert ($(rclone --version 2>/dev/null | head -1))"
    else
        # paketsigniert via apt (Ubuntu-Repo) statt 'curl | bash' — Version genügt für R2/S3
        apt-get install -y rclone 2>&1 | tail -3
        command -v rclone &>/dev/null || err "rclone-Installation fehlgeschlagen (apt)."
        log "rclone installiert ($(rclone --version 2>/dev/null | head -1))"
    fi

    mkdir -p /root/.config/rclone
    # rclone.conf frisch schreiben (nicht anhängen) — idempotent bei Re-Run,
    # sonst doppelte [r2]/[s3backup]-Sektionen.
    case "$RCLONE_CHOICE" in
        1) cat > /root/.config/rclone/rclone.conf <<EOF

[r2]
type = s3
provider = Cloudflare
access_key_id = ${R2_KEY_ID}
secret_access_key = ${R2_KEY_SECRET}
endpoint = https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com
acl = private
# R2: Token ist auf ein Prefix beschraenkt (kein Bucket-Check erlaubt), und rclone 1.60
# fragt nach jedem Upload per HEAD mit versionId nach -> R2 "NotImplemented", Versuch 1
# scheitert jedes Mal. Integritaet sichert Content-MD5 beim PUT (real 2026-11-09).
no_check_bucket = true
no_head = true
EOF
            ;;
        2) cat > /root/.config/rclone/rclone.conf <<EOF

[s3backup]
type = s3
provider = AWS
access_key_id = ${S3_KEY_ID}
secret_access_key = ${S3_KEY_SECRET}
region = ${S3_REGION}
${S3_ENDPOINT:+endpoint = ${S3_ENDPOINT}}
acl = private
EOF
            ;;
        3) cat > /root/.config/rclone/rclone.conf <<EOF

[sftpbackup]
type = sftp
host = ${SFTP_HOST}
user = ${SFTP_USER}
port = ${SFTP_PORT}
key_file = /root/.ssh/id_rsa
EOF
            warn "SFTP: SSH-Key /root/.ssh/id_rsa muss manuell auf Ziel-Server hinterlegt werden."
            ;;
    esac
    chmod 600 /root/.config/rclone/rclone.conf
    log "rclone konfiguriert (Remote: ${RCLONE_REMOTE} → ${RCLONE_DEST})"

    # Plugin-ZIPs vom Plugin-Bucket laden
    if [[ -n "$PLUGIN_BUCKET" ]]; then
        mkdir -p /etc/wp-hosting/plugins
        info "Lade Plugin-ZIPs aus ${RCLONE_REMOTE}:${PLUGIN_BUCKET}..."
        if rclone copy "${RCLONE_REMOTE}:${PLUGIN_BUCKET}/" /etc/wp-hosting/plugins/ \
            --include "*.zip" 2>/dev/null; then
            FOUND=$(ls /etc/wp-hosting/plugins/*.zip 2>/dev/null | wc -l) || true  # leeres Glob: ls exit 2 → pipefail-Abbruch vermeiden
            log "  ${FOUND} Plugin-ZIP(s) geladen → /etc/wp-hosting/plugins/"
        else
            warn "  Plugin-Bucket leer oder nicht erreichbar — manuell befüllen"
        fi
    fi

    # Theme-ZIPs vom Theme-Bucket laden (Blocksy + Child)
    if [[ -n "$THEME_BUCKET" ]]; then
        mkdir -p /etc/wp-hosting/themes
        info "Lade Theme-ZIPs aus ${RCLONE_REMOTE}:${THEME_BUCKET}..."
        if rclone copy "${RCLONE_REMOTE}:${THEME_BUCKET}/" /etc/wp-hosting/themes/ \
            --include "*.zip" 2>/dev/null; then
            FOUND=$(ls /etc/wp-hosting/themes/*.zip 2>/dev/null | wc -l) || true  # leeres Glob: ls exit 2 → pipefail-Abbruch vermeiden
            log "  ${FOUND} Theme-ZIP(s) geladen → /etc/wp-hosting/themes/"
        else
            warn "  Theme-Bucket leer oder nicht erreichbar — manuell befüllen"
        fi
    fi
fi

# ── Automatische Sicherheitsupdates ───────────────────────────────────────
cat > /etc/apt/apt.conf.d/50unattended-upgrades-wp <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF
log "Automatische Sicherheitsupdates konfiguriert"

# ── Swap ──────────────────────────────────────────────────────────────────
if [[ ! -f /swapfile ]]; then
    TOTAL_RAM_MB=$(grep MemTotal /proc/meminfo | awk '{print int($2/1024)}')
    if   [[ $TOTAL_RAM_MB -lt 2048 ]];  then SWAP_SIZE="2G"
    elif [[ $TOTAL_RAM_MB -lt 8192 ]];  then SWAP_SIZE="${TOTAL_RAM_MB}M"
    else                                     SWAP_SIZE="4G"
    fi
    fallocate -l "$SWAP_SIZE" /swapfile
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
    echo 'vm.swappiness=10'           >> /etc/sysctl.conf
    echo 'vm.vfs_cache_pressure=50'   >> /etc/sysctl.conf
    sysctl -p &>/dev/null
    log "Swap konfiguriert (${SWAP_SIZE}, swappiness=10)"
else
    warn "Swapfile existiert bereits — übersprungen"
fi

# ── WP-CLI ────────────────────────────────────────────────────────────────
curl -fsSL -o wp-cli.phar https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
# Integrität gegen offizielle SHA512 prüfen (wp-cli liefert wp-cli.phar.sha512)
curl -fsSL -o wp-cli.phar.sha512 https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar.sha512
if ! printf '%s  wp-cli.phar\n' "$(cat wp-cli.phar.sha512)" | sha512sum -c - >/dev/null 2>&1; then
    rm -f wp-cli.phar wp-cli.phar.sha512
    err "WP-CLI Download-Verifikation (SHA512) fehlgeschlagen."
fi
rm -f wp-cli.phar.sha512
chmod +x wp-cli.phar
# Phar unter /usr/local/lib, davor ein Wrapper als /usr/local/bin/wp: er legt den
# Download-Cache nach /var/cache/wp-cli/<user> statt nach $HOME/.wp-cli. Das Home der
# Site-User ist ihr Webroot, sonst liefert nginx den Cache aus. sudo setzt die Umgebung
# zurueck, deshalb der Wrapper statt einer Umgebungsvariable. wp cli update ersetzt nur das Phar.
install -d -m 755 /usr/local/lib/wp-cli
mv wp-cli.phar /usr/local/lib/wp-cli/wp-cli.phar
cat > /usr/local/bin/wp.neu <<'WPWRAP'
#!/bin/sh
# wp-cli-Wrapper (wp-hosting-scripts): legt den Download-Cache ausserhalb des Webroots ab.
# Das Home der Site-User ist ihr Webroot, wp-cli cached sonst nach $HOME/.wp-cli/cache
# und nginx liefert das aus. Phar: /usr/local/lib/wp-cli/wp-cli.phar (wp cli update ersetzt nur das Phar).
if [ -z "${WP_CLI_CACHE_DIR:-}" ]; then
    WP_CLI_CACHE_DIR="/var/cache/wp-cli/$(id -un)"
    export WP_CLI_CACHE_DIR
fi
exec /usr/local/lib/wp-cli/wp-cli.phar "$@"
WPWRAP
chmod 755 /usr/local/bin/wp.neu
mv -f /usr/local/bin/wp.neu /usr/local/bin/wp
install -d -o root -g root -m 755 /var/cache/wp-cli
install -d -o root -g root -m 700 /var/cache/wp-cli/root
log "WP-CLI installiert (SHA512 verifiziert, Cache unter /var/cache/wp-cli)"

# ── PHP 8.3 konfigurieren ─────────────────────────────────────────────────
PHP_INI="/etc/php/8.3/fpm/php.ini"

MEM_LIMIT="512M"; UPLOAD_SIZE="128M"; MAX_EXEC="300"
MAX_INPUT_VARS="10000"; OPCACHE_MEM="768"; OPCACHE_FILES="60000"

sed -i "s/memory_limit = .*/memory_limit = ${MEM_LIMIT}/" "$PHP_INI"
sed -i "s/upload_max_filesize = .*/upload_max_filesize = ${UPLOAD_SIZE}/" "$PHP_INI"
sed -i "s/post_max_size = .*/post_max_size = ${UPLOAD_SIZE}/" "$PHP_INI"
sed -i "s/max_execution_time = .*/max_execution_time = ${MAX_EXEC}/" "$PHP_INI"
sed -i "s/max_input_time = .*/max_input_time = ${MAX_EXEC}/" "$PHP_INI"
sed -i "/max_input_vars/d" "$PHP_INI"
echo "max_input_vars = ${MAX_INPUT_VARS}" >> "$PHP_INI"

# OPcache: eigene Datei in conf.d, nie an die php.ini anhaengen. Die Debian-php.ini traegt schon einen
# [opcache]-Abschnitt (nur Kommentare), ein "grep -q '^\[opcache\]'" haette den Eintrag daher nie geschrieben,
# und es haetten die Debian-Standardwerte (128 MB, 10000 Dateien) gegolten. Die Datei wird bei jedem Lauf
# neu geschrieben (idempotent), 99- laedt nach 10-opcache.ini und gewinnt.
cat > /etc/php/8.3/fpm/conf.d/99-wp-hosting-opcache.ini <<EOF
; wp-hosting-scripts: OPcache fuer den PHP-FPM-Stack
[opcache]
opcache.enable=1
opcache.memory_consumption=${OPCACHE_MEM}
opcache.interned_strings_buffer=32
opcache.max_accelerated_files=${OPCACHE_FILES}
opcache.revalidate_freq=2
opcache.validate_timestamps=1
opcache.save_comments=1
opcache.enable_cli=0
EOF
chmod 644 /etc/php/8.3/fpm/conf.d/99-wp-hosting-opcache.ini
log "PHP 8.3 konfiguriert (${MEM_LIMIT} RAM, OPcache ${OPCACHE_MEM}MB)"

# ── Redis konfigurieren ───────────────────────────────────────────────────
REDIS_MEM="512mb"

sed -i "s/^# maxmemory .*/maxmemory ${REDIS_MEM}/" /etc/redis/redis.conf
sed -i "s/^maxmemory .*/maxmemory ${REDIS_MEM}/" /etc/redis/redis.conf
grep -q "^maxmemory " /etc/redis/redis.conf || echo "maxmemory ${REDIS_MEM}" >> /etc/redis/redis.conf

sed -i "s/^# maxmemory-policy.*/maxmemory-policy allkeys-lru/" /etc/redis/redis.conf
sed -i "s/^maxmemory-policy.*/maxmemory-policy allkeys-lru/" /etc/redis/redis.conf
grep -q "^maxmemory-policy" /etc/redis/redis.conf || echo "maxmemory-policy allkeys-lru" >> /etc/redis/redis.conf

# Persistenz deaktivieren — Redis dient nur als Cache
sed -i "s/^save /# save /" /etc/redis/redis.conf
log "Redis konfiguriert (${REDIS_MEM} RAM, allkeys-lru)"

# ── Nginx Basis-Konfiguration ─────────────────────────────────────────────
cat > /etc/nginx/nginx.conf <<'NGINXEOF'
user www-data;
worker_processes auto;
worker_rlimit_nofile 65535;
pid /run/nginx.pid;
include /etc/nginx/modules-enabled/*.conf;

events {
    worker_connections 2048;
    multi_accept on;
    use epoll;
}

http {
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 30;
    keepalive_requests 1000;
    types_hash_max_size 2048;
    server_tokens off;
    client_max_body_size 128M;
    client_body_buffer_size 128k;
    client_header_timeout 30s;
    client_body_timeout 30s;
    send_timeout 30s;

    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_comp_level 5;
    gzip_min_length 256;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml image/svg+xml;

    log_format main '$remote_addr - $remote_user [$time_local] "$request" $status $body_bytes_sent "$http_referer" "$http_user_agent"';
    access_log /var/log/nginx/access.log main;
    error_log /var/log/nginx/error.log warn;

    include /etc/nginx/conf.d/*.conf;
    include /etc/nginx/sites-enabled/*;
}
NGINXEOF

# FastCGI-Cache für alle VM-Typen (WordPress + WooCommerce)
mkdir -p /var/cache/nginx/wp
chown www-data:www-data /var/cache/nginx/wp
cat > /etc/nginx/conf.d/fastcgi-cache.conf <<'CACHEEOF'
# WordPress / WooCommerce FastCGI Page Cache
fastcgi_cache_path /var/cache/nginx/wp levels=1:2 keys_zone=WPCACHE:100m max_size=10g inactive=60m use_temp_path=off;
CACHEEOF
log "Nginx FastCGI-Cache konfiguriert"

cat > /etc/nginx/conf.d/webp.conf <<'WEBPEOF'
# WebP: $webp_suffix wird in Vhosts für try_files genutzt
map $http_accept $webp_suffix {
    default  "";
    "~*webp" ".webp";
}
WEBPEOF
log "Nginx WebP-Serving konfiguriert"

# Real-IP: vorgelagerter Reverse-Proxy + Cloudflare IP-Ranges (dynamisch von cloudflare.com)
# Mit real_ip_recursive entfernt Nginx die vertrauenswürdigen IPs aus
# X-Forwarded-For von hinten → übrig bleibt die echte Besucher-IP,
# die dann für Rate-Limiting und Logs verwendet wird.
CF_IPS_V4=$(curl -sf --max-time 10 https://www.cloudflare.com/ips-v4 || true)
CF_IPS_V6=$(curl -sf --max-time 10 https://www.cloudflare.com/ips-v6 || true)

# Fallback auf bekannte Ranges wenn Abruf fehlschlägt
if [[ -z "$CF_IPS_V4" ]]; then
    warn "Cloudflare IPv4-Ranges konnten nicht abgerufen werden — Fallback auf hardcodierte Ranges"
    CF_IPS_V4="103.21.244.0/22
103.22.200.0/22
103.31.4.0/22
104.16.0.0/13
104.24.0.0/14
108.162.192.0/18
131.0.72.0/22
141.101.64.0/18
162.158.0.0/15
172.64.0.0/13
173.245.48.0/20
188.114.96.0/20
190.93.240.0/20
197.234.240.0/22
198.41.128.0/17"
fi
if [[ -z "$CF_IPS_V6" ]]; then
    warn "Cloudflare IPv6-Ranges konnten nicht abgerufen werden — Fallback auf hardcodierte Ranges"
    CF_IPS_V6="2400:cb00::/32
2606:4700::/32
2803:f800::/32
2405:b500::/32
2405:8100::/32
2a06:98c0::/29
2c0f:f248::/32"
fi

{
    echo "# Reverse-Proxy (Caddy, interner Upstream)"
    echo "set_real_ip_from ${NPM_IP};"
    echo ""
    echo "# Cloudflare IPv4-Ranges (https://www.cloudflare.com/ips/)"
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && echo "set_real_ip_from ${ip};"
    done <<< "$CF_IPS_V4"
    echo ""
    echo "# Cloudflare IPv6-Ranges"
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && echo "set_real_ip_from ${ip};"
    done <<< "$CF_IPS_V6"
    echo ""
    echo "real_ip_header    X-Forwarded-For;"
    echo "real_ip_recursive on;"
} > /etc/nginx/conf.d/real-ip.conf

rm -f /etc/nginx/sites-enabled/default
log "Nginx konfiguriert"

# ── Log-Rotation ──────────────────────────────────────────────────────────
# Nur /var/log/php: /var/log/nginx/*.log rotiert schon /etc/logrotate.d/nginx aus dem
# Paket. Ein zweiter Eintrag dafuer laesst logrotate mit "duplicate log entry" und
# Exit 1 enden (real 2026-11-04 bis 11-11 auf vm-woo-01).
# nginx-Logs (mit IP-Adressen) hoechstens 14 Tage: das Paket behaelt 14 rotierte Dateien
# plus die laufende, also knapp 15 Tage. rotate 13 macht daraus die 14 Tage der
# Datenschutzerklaerung. Die Datei ist ein dpkg-Conffile, Paket-Updates behalten die Aenderung.
if [[ -f /etc/logrotate.d/nginx ]]; then
    sed -i -E 's/^(\s*)rotate [0-9]+$/\1rotate 13/' /etc/logrotate.d/nginx
    grep -qE '^\s*rotate 13$' /etc/logrotate.d/nginx || warn "logrotate nginx: rotate 13 nicht gesetzt"
fi
cat > /etc/logrotate.d/wordpress-hosting <<'EOF'
/var/log/php/*.slow.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    create 0640 www-data adm
    sharedscripts
    postrotate
        systemctl reload php8.3-fpm 2>/dev/null || true
    endscript
}
# Fehlerlogs gehören dem Site-User (der FPM-Worker schreibt sie): copytruncate statt create,
# sonst legte logrotate sie als www-data neu an und PHP schriebe nicht mehr hinein (WPHO-61).
/var/log/php/*.error.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
log "Log-Rotation konfiguriert (nginx und PHP je 14 Tage, täglich komprimiert)"

# ── phpMyAdmin ────────────────────────────────────────────────────────────
PMA_DIR="/var/www/phpmyadmin"

if [[ -f "${PMA_DIR}/index.php" ]]; then
    log "phpMyAdmin bereits installiert"
else
    info "phpMyAdmin wird installiert..."
    PMA_VERSION=$(curl -sf https://www.phpmyadmin.net/home_page/version.txt | head -1 | tr -d '[:space:]')
    [[ -z "$PMA_VERSION" ]] && PMA_VERSION="5.2.2" && warn "phpMyAdmin-Version konnte nicht abgerufen werden — Fallback: 5.2.2"
    info "phpMyAdmin Version: ${PMA_VERSION}"
    PMA_URL="https://files.phpmyadmin.net/phpMyAdmin/${PMA_VERSION}/phpMyAdmin-${PMA_VERSION}-all-languages.tar.gz"
    wget -q "$PMA_URL" -O /tmp/pma.tar.gz
    # Integrität prüfen — phpMyAdmin liefert .sha256 neben dem Tarball
    if wget -q "${PMA_URL}.sha256" -O /tmp/pma.sha256 2>/dev/null && [[ -s /tmp/pma.sha256 ]]; then
        PMA_EXP=$(awk '{print $1}' /tmp/pma.sha256)
        PMA_ACT=$(sha256sum /tmp/pma.tar.gz | awk '{print $1}')
        [[ "$PMA_EXP" == "$PMA_ACT" ]] || { rm -f /tmp/pma.tar.gz /tmp/pma.sha256; err "phpMyAdmin SHA256-Verifikation fehlgeschlagen."; }
        rm -f /tmp/pma.sha256
        info "phpMyAdmin SHA256 verifiziert"
    else
        warn "phpMyAdmin .sha256 nicht abrufbar — nur HTTPS-Transport-Integrität."
    fi
    tar -xzf /tmp/pma.tar.gz -C /tmp/
    rm -rf "$PMA_DIR"
    mv "/tmp/phpMyAdmin-${PMA_VERSION}-all-languages" "$PMA_DIR"
    rm -f /tmp/pma.tar.gz
fi

BLOWFISH_SECRET=$(cat /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 32) || true

cat > "${PMA_DIR}/config.inc.php" <<EOF
<?php
\$cfg['blowfish_secret'] = '${BLOWFISH_SECRET}';
\$cfg['Servers'][1]['host'] = '${DB_HOST}';
\$cfg['Servers'][1]['port'] = '3306';
\$cfg['Servers'][1]['connect_type'] = 'tcp';
\$cfg['Servers'][1]['compress'] = false;
\$cfg['Servers'][1]['AllowNoPassword'] = false;
\$cfg['UploadDir'] = '';
\$cfg['SaveDir'] = '';
\$cfg['TempDir'] = '/tmp/phpmyadmin';
\$cfg['CheckConfigurationPermissions'] = false;
EOF

mkdir -p /tmp/phpmyadmin
chown www-data:www-data /tmp/phpmyadmin
chown -R www-data:www-data "$PMA_DIR"

# Basic-Auth für phpMyAdmin (zweiter Schutzwall vor dem phpMyAdmin-Login)
PMA_AUTH_PASS=$(cat /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 20) || true
PMA_AUTH_HASH=$(printf '%s\n' "$PMA_AUTH_PASS" | openssl passwd -apr1 -stdin)
echo "admin:${PMA_AUTH_HASH}" > /etc/nginx/.pma_htpasswd
chmod 640 /etc/nginx/.pma_htpasswd
chown root:www-data /etc/nginx/.pma_htpasswd

cat > /etc/nginx/sites-available/phpmyadmin <<EOF
server {
    listen 8080;
    server_name _;
    root ${PMA_DIR};
    index index.php;

    access_log /var/log/nginx/phpmyadmin.access.log;
    error_log  /var/log/nginx/phpmyadmin.error.log;

    auth_basic "phpMyAdmin";
    auth_basic_user_file /etc/nginx/.pma_htpasswd;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~ /\.(ht|git) {
        deny all;
    }
}
EOF
ln -sf /etc/nginx/sites-available/phpmyadmin /etc/nginx/sites-enabled/
log "phpMyAdmin installiert (Port 8080 → DB: ${DB_HOST}, Basic-Auth: admin)"

# ── Filebrowser ───────────────────────────────────────────────────────────
# Sicherheit: Mindestversion 2.45.2 erzwingen — <=2.45.1 ist von GHSA-6jqf-mv7m-3q7p
# (kritische Netzwerk-Schwachstelle) betroffen. KEIN Fallback auf eine verwundbare Version;
# ein Re-Run aktualisiert eine zu alte vorhandene Installation.
FB_MIN="2.45.2"
_fb_ge_min() { [ "$(printf '%s\n%s\n' "$FB_MIN" "$1" | sort -V | head -1)" = "$FB_MIN" ]; }
FB_CUR=""
command -v filebrowser &>/dev/null && FB_CUR=$(filebrowser version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)

if [[ -n "$FB_CUR" ]] && _fb_ge_min "$FB_CUR"; then
    info "Filebrowser bereits installiert (v${FB_CUR} ≥ ${FB_MIN})"
else
    [[ -n "$FB_CUR" ]] && warn "Filebrowser v${FB_CUR} ist veraltet/verwundbar (<${FB_MIN}) — wird aktualisiert"
    info "Filebrowser wird installiert/aktualisiert..."
    FB_VERSION=$(curl -s https://api.github.com/repos/filebrowser/filebrowser/releases/latest | grep '"tag_name"' | sed 's/.*"v\([^"]*\)".*/\1/')
    # Fallback auf die gepatchte Mindestversion (NICHT auf eine verwundbare)
    [[ -z "$FB_VERSION" ]] && { FB_VERSION="$FB_MIN"; warn "GitHub-API nicht erreichbar — Fallback auf gepatchte v${FB_VERSION}"; }
    # Mindestversion hart erzwingen, falls die API doch einen alten Tag liefert
    _fb_ge_min "$FB_VERSION" || { warn "Ermittelte v${FB_VERSION} < ${FB_MIN} — erzwinge v${FB_MIN}"; FB_VERSION="$FB_MIN"; }
    if wget -q "https://github.com/filebrowser/filebrowser/releases/download/v${FB_VERSION}/linux-amd64-filebrowser.tar.gz" -O /tmp/fb.tar.gz && [[ -s /tmp/fb.tar.gz ]]; then
        tar -xzf /tmp/fb.tar.gz -C /usr/local/bin/ filebrowser
        chmod +x /usr/local/bin/filebrowser
        rm -f /tmp/fb.tar.gz
        log "Filebrowser v${FB_VERSION} installiert"
    else
        warn "Filebrowser-Download fehlgeschlagen (v${FB_VERSION}) — übersprungen (SFTP bleibt verfügbar)"
        rm -f /tmp/fb.tar.gz
    fi
fi

mkdir -p /etc/filebrowser
FB_ADMIN_PASS=$(cat /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 24) || true

cat > /etc/filebrowser/settings.json <<'EOF'
{
  "port": 8090,
  "baseURL": "",
  "address": "0.0.0.0",
  "log": "stdout",
  "database": "/etc/filebrowser/database.db",
  "root": "/var/www"
}
EOF

filebrowser config init --database /etc/filebrowser/database.db \
    --address 0.0.0.0 --port 8090 --root /var/www 2>/dev/null || true
# Admin nur anlegen, wenn noch nicht vorhanden — sonst kein wirkungsloses PW anzeigen (#6)
# Bewusste Abweichung: filebrowser nimmt das Passwort nur als argv entgegen (kein stdin,
# kein env) — für die Laufzeit des Aufrufs (< 1 s) in der Prozessliste sichtbar.
if filebrowser users add admin "$FB_ADMIN_PASS" --perm.admin --database /etc/filebrowser/database.db 2>/dev/null \
   && filebrowser users ls --database /etc/filebrowser/database.db 2>/dev/null | awk '{print $2}' | grep -qxF admin; then
    log "Filebrowser-Admin angelegt"
else
    # Bisherigen Wert aus der alten Config übernehmen (die wird unten neu geschrieben),
    # sonst ginge er beim Wiederholungslauf verloren. Leer = vor dieser Version angelegt.
    FB_ADMIN_PASS=$( FB_ADMIN_PASS=""; [[ -r /etc/wp-hosting/config ]] && source /etc/wp-hosting/config; printf '%s' "${FB_ADMIN_PASS:-}" )
    warn "Filebrowser-Admin existiert bereits (oder DB gesperrt) — Passwort NICHT geändert"
fi

cat > /etc/systemd/system/filebrowser.service <<'EOF'
[Unit]
Description=Filebrowser
After=network.target

[Service]
ExecStart=/usr/local/bin/filebrowser --config /etc/filebrowser/settings.json --database /etc/filebrowser/database.db
Restart=on-failure
User=root

# Systemd-Härtung: root auf notwendige Pfade beschränken
ProtectSystem=strict
ReadWritePaths=/var/www /etc/filebrowser /tmp
ProtectHome=true
NoNewPrivileges=yes
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable filebrowser
log "Filebrowser installiert (Port 8090)"

# ── Fail2ban ─────────────────────────────────────────────────────────────
# Filter: wp-login.php Brute-Force
cat > /etc/fail2ban/filter.d/nginx-wp-login.conf <<'EOF'
[Definition]
failregex = ^<HOST> .* "POST /wp-login\.php
ignoreregex =
EOF

# Filter: xmlrpc.php Angriffe (wir liefern 403 → jeder Hit ist verdächtig)
cat > /etc/fail2ban/filter.d/nginx-wp-xmlrpc.conf <<'EOF'
[Definition]
failregex = ^<HOST> .* "(GET|POST) /xmlrpc\.php
ignoreregex =
EOF

# Filter: PHP-Aufrufe in Uploads (typischer Webshell-Angriff)
cat > /etc/fail2ban/filter.d/nginx-wp-noscript.conf <<'EOF'
[Definition]
failregex = ^<HOST> .* "(GET|POST) /wp-content/uploads/.*\.php
            ^<HOST> .* "(GET|POST) /wp-content/.*\.php\?
ignoreregex =
EOF

# Cloudflare-IPs als ignoreip — verhindert dass fail2ban Cloudflare-Edge-IPs bant
# (würde sonst die Site für ALLE CF-User blocken). Echter X-Forwarded-For-User wird
# durch nginx real_ip_recursive korrekt extrahiert und vom richtigen Jail erfasst.
CF_IGNOREIP=$(echo "${CF_IPS_V4} ${CF_IPS_V6}" | tr '\n' ' ')

# Jails
cat > /etc/fail2ban/jail.d/wordpress.conf <<EOF
[DEFAULT]
backend = polling
# Cloudflare IPv4/IPv6 Ranges + localhost + Web-VM selbst
ignoreip = 127.0.0.1/8 ::1 ${NPM_IP} ${CF_IGNOREIP}

[nginx-wp-login]
enabled  = true
filter   = nginx-wp-login
logpath  = /var/log/nginx/*.access.log
port     = http,https
maxretry = 5
findtime = 600
bantime  = 7200

[nginx-wp-xmlrpc]
enabled  = true
filter   = nginx-wp-xmlrpc
logpath  = /var/log/nginx/*.access.log
port     = http,https
maxretry = 2
findtime = 600
bantime  = 86400

[nginx-wp-noscript]
enabled  = true
filter   = nginx-wp-noscript
logpath  = /var/log/nginx/*.access.log
port     = http,https
maxretry = 1
findtime = 600
bantime  = 86400

[sshd]
enabled  = true
maxretry = 5
bantime  = 3600
EOF
log "Fail2ban konfiguriert (wp-login, xmlrpc, noscript Jails aktiv)"

# ── SSH Hardening & SFTP ─────────────────────────────────────────────────
SSH_CONFIG="/etc/ssh/sshd_config"
# Globale Härtung per Drop-in — Ubuntu includet sshd_config.d/*.conf zuerst; ein
# 01-* gewinnt per first-match-wins über 50-cloud-init.conf (PasswordAuthentication).
SSHD_DROPIN="/etc/ssh/sshd_config.d/01-wp-hosting-hardening.conf"
{
    echo "PermitRootLogin no"
    echo "MaxAuthTries 3"
    echo "LoginGraceTime 20"
    echo "X11Forwarding no"
    echo "AllowTcpForwarding no"
    echo "PubkeyAuthentication yes"
} > "$SSHD_DROPIN"
chmod 644 "$SSHD_DROPIN"

# SFTP Subsystem auf internal-sftp umstellen (für Chroot)
if grep -q "^Subsystem\s*sftp" "$SSH_CONFIG"; then
    sed -i 's|^Subsystem\s*sftp.*|Subsystem sftp internal-sftp|' "$SSH_CONFIG"
else
    echo "Subsystem sftp internal-sftp" >> "$SSH_CONFIG"
fi

# Match-Block für chroot SFTP (nur einmal einfügen)
if ! grep -q "Match Group sftpusers" "$SSH_CONFIG"; then
    cat >> "$SSH_CONFIG" <<'SFTPEOF'

# ── Chroot SFTP pro Site ───────────────────────────────────────────────────
Match Group sftpusers
    ChrootDirectory /var/sftp/%u
    ForceCommand internal-sftp -d /site
    AllowTcpForwarding no
    X11Forwarding no
    PasswordAuthentication yes
SFTPEOF
fi

# sftpusers Gruppe und Basis-Verzeichnis
groupadd --system sftpusers 2>/dev/null || true
mkdir -p /var/sftp
chown root:root /var/sftp
chmod 755 /var/sftp
log "SFTP Chroot konfiguriert (/var/sftp)"

echo ""
SSH_PUB_KEY="${SSH_PUB_KEY:-}"; $NONINT || read -rp "SSH Public Key für ubuntu-User hinterlegen? (leer = überspringen): " SSH_PUB_KEY
if [[ -n "$SSH_PUB_KEY" ]] && id ubuntu &>/dev/null; then
    mkdir -p /home/ubuntu/.ssh
    grep -qF "$SSH_PUB_KEY" /home/ubuntu/.ssh/authorized_keys 2>/dev/null \
        || echo "$SSH_PUB_KEY" >> /home/ubuntu/.ssh/authorized_keys
    chmod 700 /home/ubuntu/.ssh
    chmod 600 /home/ubuntu/.ssh/authorized_keys
    chown -R ubuntu:ubuntu /home/ubuntu/.ssh
    echo "PasswordAuthentication no" >> "$SSHD_DROPIN"
    log "SSH Key hinterlegt — Passwort-Login global deaktiviert (SFTP-User behalten Passwort via Match-Block)"
elif [[ -n "$SSH_PUB_KEY" ]]; then
    warn "User 'ubuntu' fehlt — SSH-Key NICHT hinterlegt, Passwort-Login bleibt aktiv (kein Lockout)."
else
    warn "Kein SSH Key — Passwort-Login bleibt aktiv"
fi
if sshd -t 2>/dev/null; then
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || warn "SSH-Neustart fehlgeschlagen"
else
    warn "sshd-Config-Test (sshd -t) fehlgeschlagen — SSH NICHT neu gestartet."
fi

# ── Dashy-Zugang (optional, nur per Conf: DASHY_PUB_KEY + DASHY_FROM) ──────
# Eigener User "dashy" mit restriktivem Key, Read-only-wp-cli-Wrapper und
# Site-Registry — Details in setup-dashy-access.sh (einzeln nachrüstbar).
DASHY_PUB_KEY="${DASHY_PUB_KEY:-}"; DASHY_FROM="${DASHY_FROM:-}"
if [[ -n "$DASHY_PUB_KEY" && -n "$DASHY_FROM" ]]; then
    if [[ -f "$(dirname "$0")/setup-dashy-access.sh" ]]; then
        bash "$(dirname "$0")/setup-dashy-access.sh" --pubkey "$DASHY_PUB_KEY" --from "$DASHY_FROM" \
            || warn "setup-dashy-access.sh fehlgeschlagen — Dashy-Zugang manuell nachziehen"
    else
        warn "setup-dashy-access.sh fehlt neben setup-web.sh — Dashy-Zugang übersprungen"
    fi
elif [[ -n "${DASHY_PUB_KEY}${DASHY_FROM}" ]]; then
    warn "DASHY_PUB_KEY und DASHY_FROM nur gemeinsam setzen — Dashy-Zugang übersprungen"
else
    info "Kein Dashy-Zugang (DASHY_PUB_KEY/DASHY_FROM leer) — später: setup-dashy-access.sh"
fi

# ── UFW ───────────────────────────────────────────────────────────────────
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
for SRC in "${SSH_SRCS[@]}"; do ufw allow from "$SRC" to any port 22 proto tcp; done
# HTTP nur vom Reverse-Proxy (Caddy) — Traffic kommt immer über Cloudflare→Caddy;
# direkter :80-Zugriff würde CrowdSec/WAF umgehen.
ufw allow from "$NPM_IP" to any port 80
# phpMyAdmin + Filebrowser nur vom vorgelagerten Reverse-Proxy erreichbar
ufw allow from "$NPM_IP" to any port 8080
ufw allow from "$NPM_IP" to any port 8090
ufw --force enable
log "Firewall konfiguriert (22 aus ${SSH_ALLOW_FROM} | 80+8080+8090 nur vom Reverse-Proxy: ${NPM_IP})"

# ── /proc mit hidepid (WPHO-3) ────────────────────────────────────────────
# Jeder Site-User (PHP-FPM, SFTP) sieht sonst die Prozesse aller anderen Sites samt
# Kommandozeilen. hidepid=invisible blendet fremde Prozesse aus; Gruppe proc nimmt
# Dienste aus, die alle Prozesse sehen müssen (polkitd). Wie auf der Shop-VM umgesetzt.
getent group proc >/dev/null || groupadd --system proc
if id polkitd &>/dev/null; then usermod -aG proc polkitd; fi
if ! awk '$1 !~ /^#/ && $2 == "/proc" { f = 1 } END { exit !f }' /etc/fstab; then
    echo "proc  /proc  proc  defaults,nosuid,nodev,noexec,hidepid=invisible,gid=proc  0  0" >> /etc/fstab
    log "/etc/fstab: proc-Zeile mit hidepid=invisible ergänzt"
else
    info "/etc/fstab hat schon eine /proc-Zeile — unverändert gelassen"
fi
mount -o remount,hidepid=invisible,gid=proc /proc || warn "/proc-Remount mit hidepid fehlgeschlagen"
if systemctl cat polkit.service &>/dev/null; then systemctl restart polkit || warn "polkit-Neustart fehlgeschlagen"; fi
systemctl daemon-reload
_proc_opts=$(findmnt -no OPTIONS /proc 2>/dev/null || true)
if [[ "$_proc_opts" == *hidepid=* ]]; then
    log "/proc: hidepid aktiv (${_proc_opts})"
else
    warn "/proc: hidepid NICHT aktiv — prüfen (findmnt /proc)"
fi

# ── Verzeichnisstruktur ───────────────────────────────────────────────────
mkdir -p /var/www
mkdir -p /etc/wp-hosting/sites
chown -R www-data:www-data /var/www

# Verbindung zur DB testen
info "Datenbankverbindung wird getestet..."
if MYSQL_PWD="$DB_ADMIN_PASS" mysql -h "$DB_HOST" -u "$DB_ADMIN_USER" -e "SELECT 1;" &>/dev/null; then
    log "Datenbankverbindung erfolgreich"
else
    warn "Datenbankverbindung fehlgeschlagen — bitte nach dem Setup prüfen"
fi

# ── WordPress-Updates: manuell via update-wp.sh (kein Auto-Update-Cron) ───────────────────────────
# Bewusst KEIN unbeaufsichtigter Auto-Update-Cron — ein fehlerhaftes Update soll nicht
# viele Sites gleichzeitig zerlegen. Updates laufen kontrolliert per update-wp.sh
# (inkl. Pre-Update-Snapshots).
log "WordPress-Updates laufen manuell über update-wp.sh (kein Auto-Update-Cron)"

# ── OPcache-Status PHP-Endpoint ───────────────────────────────────────────
mkdir -p /var/lib/wp-hosting
cat > /var/lib/wp-hosting/opcache-status.php <<'PHPEOF'
<?php
// OPcache-Status — wird per-Site über Nginx-Vhost mit Basic-Auth bereitgestellt
header('Content-Type: text/plain; charset=utf-8');
if (!function_exists('opcache_get_status')) { http_response_code(503); echo "OPcache not available\n"; exit; }
$s = @opcache_get_status(false);
if (!$s) { echo "OPcache disabled in this pool\n"; exit; }
$mem   = $s['memory_usage']     ?? [];
$stats = $s['opcache_statistics'] ?? [];
$total_mem = ($mem['used_memory'] ?? 0) + ($mem['free_memory'] ?? 0) + ($mem['wasted_memory'] ?? 0);
printf("OPcache:        %s\n", !empty($s['opcache_enabled']) ? 'enabled' : 'disabled');
printf("Memory used:    %.1f / %.1f MB  (wasted: %.1f MB)\n",
    ($mem['used_memory'] ?? 0)/1048576,
    $total_mem/1048576,
    ($mem['wasted_memory'] ?? 0)/1048576);
printf("Hit rate:       %.2f%%\n", $stats['opcache_hit_rate'] ?? 0);
printf("Hits / Misses:  %d / %d\n", $stats['hits'] ?? 0, $stats['misses'] ?? 0);
printf("Cached files:   %d / %d (max keys)\n", $stats['num_cached_scripts'] ?? 0, $stats['max_cached_keys'] ?? 0);
printf("Restarts:       oom=%d  hash=%d  manual=%d\n",
    $stats['oom_restarts'] ?? 0, $stats['hash_restarts'] ?? 0, $stats['manual_restarts'] ?? 0);
printf("Last restart:   %s\n", !empty($stats['last_restart_time']) ? date('Y-m-d H:i:s', $stats['last_restart_time']) : 'never');
PHPEOF
chmod 644 /var/lib/wp-hosting/opcache-status.php
log "OPcache-Status-Endpoint angelegt (→ https://<domain>/opcache-status, Basic-Auth)"

# ── WordPress Datei-Backup Script ────────────────────────────────────────
BACKUP_LOCAL="/var/backups/wp-files"
mkdir -p "$BACKUP_LOCAL"

cat > /usr/local/bin/wp-backup-files.sh <<BACKUPEOF
#!/bin/bash
# WordPress wp-content Datei-Backup (täglich 02:00)
set -euo pipefail

SITES_DIR="/etc/wp-hosting/sites"
BACKUP_DIR="${BACKUP_LOCAL}"
RCLONE_DEST="${RCLONE_REMOTE:+${RCLONE_DEST}}"
RETENTION_DAYS=7
LOG="/var/log/wp-backup-files.log"
DATE=\$(date '+%Y-%m-%d')
ERRORS=0

mkdir -p "\$BACKUP_DIR"
echo "[\$(date '+%Y-%m-%d %H:%M')] Datei-Backup gestartet" >> "\$LOG"

# Verschlüsselung: Wenn /etc/wp-hosting/backup-recipient.txt existiert,
# wird jedes Backup mit age + Public-Key verschlüsselt (.tar.gz.age).
RECIPIENT_FILE="/etc/wp-hosting/backup-recipient.txt"
ENCRYPT=false
if [[ -f "\$RECIPIENT_FILE" ]] && command -v age &>/dev/null; then
    ENCRYPT=true
fi

for f in "\${SITES_DIR}"/*.txt; do
    [[ -f "\$f" ]] || continue
    DOMAIN=\$(basename "\$f" .txt)
    SITE_PATH="/var/www/\${DOMAIN}"
    CONTENT_PATH="\${SITE_PATH}/wp-content"

    [[ -d "\$CONTENT_PATH" ]] || continue

    # tar-Fehlermeldungen ins Log statt nach /dev/null. tar-Exit 1 = "Datei beim Lesen
    # geaendert" (laufende Site): Archiv ist vollstaendig, nur Warnung statt Fehler/Alarm.
    if \$ENCRYPT; then
        ARCHIVE="\${BACKUP_DIR}/\${DOMAIN}_\${DATE}.tar.gz.age"
        set +e
        tar -czf - \
            --exclude="\${CONTENT_PATH}/cache" \
            --exclude="\${CONTENT_PATH}/upgrade" \
            --exclude="\${CONTENT_PATH}/wflogs" \
            -C "\$SITE_PATH" wp-content 2>>"\$LOG" \
            | age -R "\$RECIPIENT_FILE" -o "\$ARCHIVE" 2>>"\$LOG"
        RC=("\${PIPESTATUS[@]}")
        set -e
        TAR_RC=\${RC[0]}; OUT_RC=\${RC[1]}; ART=", verschlüsselt"
    else
        ARCHIVE="\${BACKUP_DIR}/\${DOMAIN}_\${DATE}.tar.gz"
        set +e
        tar -czf "\$ARCHIVE" \
            --exclude="\${CONTENT_PATH}/cache" \
            --exclude="\${CONTENT_PATH}/upgrade" \
            --exclude="\${CONTENT_PATH}/wflogs" \
            -C "\$SITE_PATH" wp-content 2>>"\$LOG"
        TAR_RC=\$?
        set -e
        OUT_RC=0; ART=""
    fi
    if [[ \$OUT_RC -eq 0 && \$TAR_RC -le 1 ]]; then
        SIZE=\$(du -sh "\$ARCHIVE" 2>/dev/null | cut -f1)
        WARN=""; [[ \$TAR_RC -eq 1 ]] && WARN=" WARNUNG: Dateien beim Lesen geaendert"
        echo "[\$(date '+%Y-%m-%d %H:%M')] OK \${DOMAIN} (\${SIZE}\${ART})\${WARN}" >> "\$LOG"
    else
        echo "[\$(date '+%Y-%m-%d %H:%M')] FEHLER \${DOMAIN} (tar=\${TAR_RC}, ausgabe=\${OUT_RC})" >> "\$LOG"
        ERRORS=\$((ERRORS + 1))
    fi
done

# Erst lokale Retention durchsetzen (alte Backups löschen)
# Danach Mirror-Sync nach Remote → Remote spiegelt Local exakt → 7 Tage auch Remote
find "\$BACKUP_DIR" \( -name "*.tar.gz" -o -name "*.tar.gz.age" \) \
    -mtime +\${RETENTION_DAYS} -delete 2>/dev/null || true

# Mirror-Sync: rclone löscht auf Remote was lokal nicht mehr da ist
# → Lokale Retention (find -mtime +7) erzwingt automatisch 7-Tage-Retention auch auf Remote
# bwlimit: tagsüber (08-22) auf 8 MB/s gedrosselt, nachts unbegrenzt
if [[ -n "\${RCLONE_DEST:-}" ]] && command -v rclone &>/dev/null; then
    if rclone sync "\$BACKUP_DIR" "\$RCLONE_DEST" \
        --bwlimit "08:00,8M 22:00,off" \
        --transfers 4 --checkers 8 \
        2>>"\$LOG"; then
        REMOTE_COUNT=\$(rclone size "\$RCLONE_DEST" --json 2>/dev/null | grep -oE '"count":[0-9]+' | cut -d: -f2 || echo "?")
        echo "[\$(date '+%Y-%m-%d %H:%M')] Remote-Sync OK → \${RCLONE_DEST} (\${REMOTE_COUNT} Dateien)" >> "\$LOG"
    else
        echo "[\$(date '+%Y-%m-%d %H:%M')] Remote-Sync FEHLER" >> "\$LOG"
        ERRORS=\$((ERRORS + 1))
    fi
else
    echo "[\$(date '+%Y-%m-%d %H:%M')] WARNUNG: Remote-Sync übersprungen (RCLONE_DEST nicht konfiguriert)" >> "\$LOG"
    ERRORS=\$((ERRORS + 1))
fi

echo "[\$(date '+%Y-%m-%d %H:%M')] Datei-Backup abgeschlossen (Fehler: \${ERRORS})" >> "\$LOG"

# Slack-Alarm bei Fehler
[[ -r /usr/local/lib/wp-hosting-notify.sh ]] && . /usr/local/lib/wp-hosting-notify.sh
if [[ \${ERRORS} -gt 0 ]]; then
    command -v notify >/dev/null 2>&1 && \
        notify "WP-Datei-Backup fehlgeschlagen" "\${ERRORS} Fehler beim Datei-Backup/Remote-Sync — Details: \$LOG"
fi

# Mit Fehleranzahl beenden, damit Cron/Cronicle/Uptime einen kaputten Lauf erkennt
exit "\${ERRORS}"
BACKUPEOF

chmod +x /usr/local/bin/wp-backup-files.sh
# flock verhindert parallele Läufe wenn ein Backup länger als 24h dauert
# healthchecks-Wrapper (Ping-URL in /etc/wp-hosting/hc-*.url, 600; ohne Datei läuft der Job ungemeldet)
[[ -f "$(dirname "$0")/hc-run.sh" ]] && install -m 755 "$(dirname "$0")/hc-run.sh" /usr/local/bin/hc-run.sh
echo "0 2 * * * root /usr/local/bin/hc-run.sh /etc/wp-hosting/hc-wp-backup-files.url /usr/bin/flock -n /var/lock/wp-backup-files.lock /usr/local/bin/wp-backup-files.sh" > /etc/cron.d/wp-backup-files
log "Datei-Backup eingerichtet (täglich 02:00, flock-protected → ${BACKUP_LOCAL})"

# Wöchentliche Backup-Verifikation (Sonntag 04:00)
if [[ -f /usr/local/bin/backup-verify.sh ]] || [[ -f "$(dirname "$0")/backup-verify.sh" ]]; then
    # Script-Pfad ermitteln und installieren
    SRC_VERIFY="$(dirname "$0")/backup-verify.sh"
    if [[ -f "$SRC_VERIFY" ]]; then
        cp "$SRC_VERIFY" /usr/local/bin/backup-verify.sh
        chmod +x /usr/local/bin/backup-verify.sh
    fi
    echo "0 4 * * 0 root /usr/local/bin/hc-run.sh /etc/wp-hosting/hc-backup-verify.url /usr/local/bin/backup-verify.sh --quiet --notify" > /etc/cron.d/backup-verify
    log "Backup-Verifikation eingerichtet (sonntags 04:00, Webhook bei Fehler)"
fi

# Pre-Update-Snapshots spätestens nach 30 Tagen löschen (täglich 03:45)
if [[ -f "$(dirname "$0")/pre-update-purge.sh" ]]; then
    install -m 755 "$(dirname "$0")/pre-update-purge.sh" /usr/local/bin/pre-update-purge.sh
    echo "45 3 * * * root /usr/local/bin/hc-run.sh /etc/wp-hosting/hc-pre-update-purge.url /usr/local/bin/pre-update-purge.sh --apply >> /var/log/wp-pre-update-purge.log 2>&1" > /etc/cron.d/pre-update-purge
    log "Löschfrist für Pre-Update-Snapshots eingerichtet (täglich 03:45, höchstens 30 Tage)"
fi

# Wöchentliches DB-Cleanup (Sonntag 05:00 — nach Backup-Verify)
if [[ -f "$(dirname "$0")/db-cleanup.sh" ]]; then
    cp "$(dirname "$0")/db-cleanup.sh" /usr/local/bin/db-cleanup.sh
    chmod +x /usr/local/bin/db-cleanup.sh
    echo "0 5 * * 0 root /usr/bin/flock -n /var/lock/wp-db-cleanup.lock /usr/local/bin/db-cleanup.sh --quiet --notify" > /etc/cron.d/db-cleanup
    log "DB-Cleanup eingerichtet (sonntags 05:00 → /var/log/wp-db-cleanup.log)"
fi

# FluentSMTP-Konfigurator auf die VM legen (kein Cron — wird vom Provisioning pro Site
# aufgerufen). Credentials fliessen ausschliesslich per stdin; das Script gibt nie
# Werte aus (nur Laengen/Status).
if [[ -f "$(dirname "$0")/fluentsmtp-configure.sh" ]]; then
    install -D -m 700 "$(dirname "$0")/fluentsmtp-configure.sh" /usr/local/sbin/fluentsmtp-configure.sh
    install -D -m 644 "$(dirname "$0")/fluentsmtp-set.php" /usr/local/lib/wp-hosting/fluentsmtp-set.php
    log "fluentsmtp-configure.sh installiert (/usr/local/sbin, SMTP-Creds via stdin)"
fi

# Salt-Rotation mit Erhalt der FluentSMTP-Zugangsdaten (WPHO-31): gemeinsamer Schritt für
# rotate-keys.sh, rotate-keys-auto.sh und rotate-site-creds.sh. Ohne ihn rotiert keins davon.
if [[ -f "$(dirname "$0")/wp-shuffle-salts.sh" ]]; then
    install -D -m 700 -o root -g root "$(dirname "$0")/wp-shuffle-salts.sh" /usr/local/sbin/wp-shuffle-salts.sh
    install -D -m 644 "$(dirname "$0")/fluentsmtp-keep.php" /usr/local/lib/wp-hosting/fluentsmtp-keep.php
    log "wp-shuffle-salts.sh installiert (/usr/local/sbin, Salt-Rotation ohne SMTP-Bruch)"
fi

# Zugangsdaten einer Site rotieren (WP-Admin, DB, Filebrowser, SFTP; kein Cron — von Hand,
# neue Werte per stdin). Braucht wp-shuffle-salts.sh von oben.
if [[ -f "$(dirname "$0")/rotate-site-creds.sh" ]]; then
    install -D -m 700 -o root -g root "$(dirname "$0")/rotate-site-creds.sh" /usr/local/sbin/rotate-site-creds.sh
    install -D -m 644 "$(dirname "$0")/set-user-pass.php" /usr/local/lib/wp-hosting/set-user-pass.php
    log "rotate-site-creds.sh installiert (/usr/local/sbin, neue Zugangsdaten via stdin)"
fi

# Logo-/Favicon-Sync auf die VM legen (kein Cron — wird pro Site von Hand oder aus der
# Content-Phase heraus aufgerufen: sudo bash sync-media.sh --domain <domain>).
if [[ -f "$(dirname "$0")/sync-media.sh" ]]; then
    install -D -m 755 "$(dirname "$0")/sync-media.sh" /usr/local/bin/sync-media.sh
    install -D -m 644 "$(dirname "$0")/media-import.php" /usr/local/lib/wp-hosting/media-import.php
    log "sync-media.sh installiert (/usr/local/bin, Logo/Favicon aus media/<domain>/)"
fi

# Aufbewahrungsfristen für Bestellungen (WooCommerce-Sites, HPOS). Ohne --apply zählen beide nur.
# - order-ip-purge.sh: IP-Adresse und Browserkennung 120 Tage nach Bestelldatum leeren, täglich per Cron.
# - order-anonymize.sh: Bestellungen nach Ablauf der Buchungsbeleg-Frist anonymisieren (Jahreslauf, von Hand:
#   erst Trockenlauf mit Zählung je Bezugsjahr, dann --apply --max-year <JJJJ>). Kein Cron.
if [[ -f "$(dirname "$0")/order-ip-purge.sh" && -f "$(dirname "$0")/order-anonymize.sh" ]]; then
    install -D -m 755 "$(dirname "$0")/order-ip-purge.sh" /usr/local/bin/order-ip-purge.sh
    install -D -m 644 "$(dirname "$0")/order-ip-purge.php" /usr/local/lib/wp-hosting/order-ip-purge.php
    install -D -m 755 "$(dirname "$0")/order-anonymize.sh" /usr/local/bin/order-anonymize.sh
    install -D -m 644 "$(dirname "$0")/order-anonymize.php" /usr/local/lib/wp-hosting/order-anonymize.php
    echo "30 3 * * * root /usr/bin/flock -n /var/lock/wp-order-ip-purge.lock /usr/local/bin/order-ip-purge.sh --all --apply --quiet --notify" > /etc/cron.d/order-ip-purge
    log "Bestell-Fristen eingerichtet (IP/Browserkennung täglich 03:30 → /var/log/wp-order-retention.log; Anonymisierung von Hand)"
fi

# FastCGI-Cache je Site leeren, wenn WordPress Inhalte ändert (WHS-26). Der Cache gehört
# www-data (nginx legt 0600/0700 an), PHP läuft je Site als eigener User — PHP kann ihn also
# nicht selbst leeren. Das mu-plugin cache-purge-marker.php legt einen Marker in
# /var/lib/wp-cache-purge/<domain>/ (Ordner gehört dem Site-User, angelegt von install-wp.sh),
# wp-cache-purge@<domain>.path startet darauf den Root-Dienst, der nur diese Domain leert.
# Die Lib nutzt auch maintenance.sh (unten) — deshalb vor dessen Installation.
_sd="$(dirname "$0")"
if [[ -f "${_sd}/wp-cache-purge.sh" && -f "${_sd}/cache-purge-lib.sh" && -f "${_sd}/cache-purge-marker.php" \
      && -f "${_sd}/systemd/wp-cache-purge@.path" && -f "${_sd}/systemd/wp-cache-purge.service" \
      && -f "${_sd}/systemd/wp-cache-purge-watchdog.service" && -f "${_sd}/systemd/wp-cache-purge-watchdog.timer" ]]; then
    install -D -m 644 -o root -g root "${_sd}/cache-purge-lib.sh"      /usr/local/lib/wp-hosting/cache-purge-lib.sh
    install -D -m 644 -o root -g root "${_sd}/cache-purge-marker.php"  /usr/local/lib/wp-hosting/cache-purge-marker.php
    install -D -m 700 -o root -g root "${_sd}/wp-cache-purge.sh"       /usr/local/sbin/wp-cache-purge.sh
    install -m 644 -o root -g root "${_sd}/systemd/wp-cache-purge@.path"   /etc/systemd/system/wp-cache-purge@.path
    install -m 644 -o root -g root "${_sd}/systemd/wp-cache-purge.service" /etc/systemd/system/wp-cache-purge.service
    install -m 644 -o root -g root "${_sd}/systemd/wp-cache-purge-watchdog.service" /etc/systemd/system/wp-cache-purge-watchdog.service
    install -m 644 -o root -g root "${_sd}/systemd/wp-cache-purge-watchdog.timer"   /etc/systemd/system/wp-cache-purge-watchdog.timer
    install -d -m 755 -o root -g root /var/lib/wp-cache-purge
    # Vorgänger mit PathExistsGlob (griff nur beim Start, nicht bei neuen Markern) entfernen
    if [[ -f /etc/systemd/system/wp-cache-purge.path ]]; then
        systemctl disable --now wp-cache-purge.path >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/wp-cache-purge.path
    fi
    systemctl daemon-reload
    # Watchdog: startet je Site wp-cache-purge@<domain>.path und holt sie nach Fehlern zurück
    systemctl enable --now wp-cache-purge-watchdog.timer >/dev/null 2>&1 || warn "wp-cache-purge-watchdog.timer ließ sich nicht starten"
    /usr/local/sbin/wp-cache-purge.sh --watchdog >/dev/null 2>&1 || true
    log "Cache-Purge je Site eingerichtet (wp-cache-purge@<domain>.path, Spool /var/lib/wp-cache-purge)"
else
    warn "Cache-Purge-Dateien fehlen neben setup-web.sh — Seitenänderungen erscheinen erst nach Cache-Ablauf (1 h)"
fi

# Maintenance-Mode-Umschalter auf die VM legen (kein Cron — wird von Hand bzw. von
# deploy-site.sh --go-live aufgerufen). Ohne das lag das Script nur im Repo und der
# Wartungsmodus musste per rm auf dem Flag aufgehoben werden.
if [[ -f "$(dirname "$0")/maintenance.sh" ]]; then
    cp "$(dirname "$0")/maintenance.sh" /usr/local/bin/maintenance.sh
    chmod +x /usr/local/bin/maintenance.sh
    log "maintenance.sh installiert (/usr/local/bin/maintenance.sh, --status | --domain X --live|--maintenance --yes)"
fi

# ── Disk Space Alert Script ───────────────────────────────────────────────
cat > /usr/local/bin/disk-alert.sh <<'ALERTEOF'
#!/bin/bash
# Disk Space Alert — stündlich via Cron
# Sendet Webhook-Alert bei vollem Speicher, Recovery-Alert wenn wieder OK.
set -euo pipefail

[[ -r /usr/local/lib/wp-hosting-notify.sh ]] || exit 0
. /usr/local/lib/wp-hosting-notify.sh
[[ -r /etc/wp-hosting/slack-webhook.txt ]] || exit 0

THRESHOLD_WARN=80    # % belegt → Warnung
THRESHOLD_CRIT=90    # % belegt → Kritisch
STATE_DIR="/var/lib/wp-hosting/disk-state"
mkdir -p "$STATE_DIR"

send_webhook() {
    local status="$1" emoji="$2" level="$3" mount="$4" pct="$5" avail="$6"
    notify "Disk ${level}" "${emoji} ${mount} | ${pct}% belegt | ${avail} frei"
}

while IFS= read -r line; do
    mount=$(awk '{print $1}' <<< "$line")
    pct=$(awk '{print $2}' <<< "$line" | tr -d '%')
    avail=$(awk '{print $3}' <<< "$line")
    [[ -z "$pct" || ! "$pct" =~ ^[0-9]+$ ]] && continue

    state_file="${STATE_DIR}/$(echo "$mount" | tr '/' '_' | tr -d ' ')"
    last=$(cat "$state_file" 2>/dev/null || echo "ok")

    if   [[ $pct -ge $THRESHOLD_CRIT ]]; then
        [[ "$last" != "crit" ]] && send_webhook "down" "🔴" "KRITISCH" "$mount" "$pct" "$avail"
        echo "crit" > "$state_file"
    elif [[ $pct -ge $THRESHOLD_WARN ]]; then
        [[ "$last" == "ok"   ]] && send_webhook "down" "🟡" "WARNUNG"  "$mount" "$pct" "$avail"
        echo "warn" > "$state_file"
    else
        [[ "$last" != "ok"   ]] && send_webhook "up"   "🟢" "OK"       "$mount" "$pct" "$avail"
        echo "ok"   > "$state_file"
    fi
done < <(df --output=target,pcent,avail -h 2>/dev/null | tail -n +2 \
    | grep -Ev "tmpfs|devtmpfs|udev|overlay|squashfs|^/run|^/dev$|^/sys")
ALERTEOF

chmod +x /usr/local/bin/disk-alert.sh
echo "0 * * * * root /usr/local/bin/disk-alert.sh" > /etc/cron.d/disk-alert
mkdir -p /var/lib/wp-hosting/disk-state
log "Disk Space Alert eingerichtet (stündlich → Webhook bei >80% / >90%)"

# ── SSL Certificate Monitor ───────────────────────────────────────────────
cat > /usr/local/bin/ssl-monitor.sh <<'SSLEOF'
#!/bin/bash
# SSL Certificate Monitor — alle 6 Stunden via Cron
# Nur Alert wenn Zertifikat-Erneuerung fehlgeschlagen ist (< 2 Tage).
# Optimiert für Short-Lived Certificates am vorgelagerten Reverse-Proxy (Let's Encrypt, 6 Tage).
set -euo pipefail

[[ -r /usr/local/lib/wp-hosting-notify.sh ]] || exit 0
. /usr/local/lib/wp-hosting-notify.sh
[[ -r /etc/wp-hosting/slack-webhook.txt ]] || exit 0

CRIT_DAYS=2     # Alert wenn < 2 Tage — Erneuerung definitiv fehlgeschlagen
SITES_DIR="/etc/wp-hosting/sites"
STATE_DIR="/var/lib/wp-hosting/ssl-state"
mkdir -p "$STATE_DIR"

[[ -z "$(ls -A "$SITES_DIR" 2>/dev/null)" ]] && exit 0

send_webhook() {
    local status="$1" emoji="$2" msg="$3"
    notify "SSL-Monitor" "${emoji} ${msg}"
}

for cred_file in "${SITES_DIR}"/*.txt; do
    [[ -f "$cred_file" ]] || continue
    domain=$(basename "$cred_file" .txt)

    # Zertifikat per TLS-Handshake prüfen (Timeout 10 Sek)
    expiry_str=$(echo | timeout 10 openssl s_client \
        -servername "$domain" \
        -connect "${domain}:443" 2>/dev/null \
        | openssl x509 -noout -enddate 2>/dev/null \
        | cut -d= -f2) || continue
    [[ -z "$expiry_str" ]] && continue

    expiry_epoch=$(date -d "$expiry_str" +%s 2>/dev/null) || continue
    days_left=$(( (expiry_epoch - $(date +%s)) / 86400 ))

    state_file="${STATE_DIR}/${domain}"
    last=$(cat "$state_file" 2>/dev/null || echo "ok")

    if [[ $days_left -le $CRIT_DAYS ]]; then
        # Nur alert wenn noch nicht gemeldet (kein Spam alle 6h)
        [[ "$last" != "crit" ]] && \
            send_webhook "down" "🔴" "SSL Erneuerung fehlgeschlagen: ${domain} | Läuft ab in ${days_left} Tag(en) — sofort Reverse-Proxy prüfen!"
        echo "crit" > "$state_file"
    else
        # Recovery: Zertifikat wurde erfolgreich erneuert
        [[ "$last" == "crit" ]] && \
            send_webhook "up" "🟢" "SSL OK: ${domain} | Zertifikat erneuert, noch ${days_left} Tage gültig"
        echo "ok" > "$state_file"
    fi
done
SSLEOF

chmod +x /usr/local/bin/ssl-monitor.sh
echo "0 */6 * * * root /usr/local/bin/ssl-monitor.sh" > /etc/cron.d/ssl-monitor
mkdir -p /var/lib/wp-hosting/ssl-state
log "SSL Monitor eingerichtet (alle 6h → Alert nur bei Erneuerungsfehler <2 Tage)"

# ── Cloudflare IP Auto-Update ─────────────────────────────────────────────
cat > /usr/local/bin/cf-ip-update.sh <<'CFEOF'
#!/bin/bash
# Aktualisiert Cloudflare IP-Ranges in nginx real-ip.conf
set -euo pipefail

source /etc/wp-hosting/config 2>/dev/null || true

CF_IPS_V4=$(curl -sf --max-time 10 https://www.cloudflare.com/ips-v4 || true)
CF_IPS_V6=$(curl -sf --max-time 10 https://www.cloudflare.com/ips-v6 || true)

[[ -z "$CF_IPS_V4" || -z "$CF_IPS_V6" ]] && exit 0  # Abruf fehlgeschlagen – nichts überschreiben

{
    echo "# Reverse-Proxy (Caddy, interner Upstream)"
    echo "set_real_ip_from ${NPM_IP};"
    echo ""
    echo "# Cloudflare IPv4-Ranges (https://www.cloudflare.com/ips/)"
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && echo "set_real_ip_from ${ip};"
    done <<< "$CF_IPS_V4"
    echo ""
    echo "# Cloudflare IPv6-Ranges"
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && echo "set_real_ip_from ${ip};"
    done <<< "$CF_IPS_V6"
    echo ""
    echo "real_ip_header    X-Forwarded-For;"
    echo "real_ip_recursive on;"
} > /etc/nginx/conf.d/real-ip.conf

nginx -t 2>/dev/null && systemctl reload nginx 2>/dev/null || true
CFEOF

chmod +x /usr/local/bin/cf-ip-update.sh
echo "0 4 * * 1 root /usr/local/bin/cf-ip-update.sh" > /etc/cron.d/cf-ip-update
log "Cloudflare IP Auto-Update eingerichtet (montags 04:00 Uhr)"

# ── Backup-Verschlüsselung (age) ──────────────────────────────────────────
# Wenn am Anfang gewählt: Keypair generieren (age ist nun installiert)
if $ENABLE_AGE; then
    AGE_KEY_FILE="/etc/wp-hosting/backup-key.txt"
    AGE_PUB_FILE="/etc/wp-hosting/backup-recipient.txt"

    if [[ -n "$AGE_RECIPIENT" ]]; then
        # Stack-Recipient aus Config: nur den Public-Key hinterlegen, KEIN Keypair
        # auf der VM erzeugen. Der Secret-Key lebt zentral (Passwort-Manager), nicht
        # auf der potenziell exponierten Web-VM.
        echo "$AGE_RECIPIENT" > "$AGE_PUB_FILE"
        chmod 644 "$AGE_PUB_FILE"
        log "age-Recipient aus Config übernommen (kein Secret auf der VM)"
    elif [[ -f "$AGE_KEY_FILE" ]]; then
        warn "age-Key existiert bereits — wird beibehalten"
    else
        age-keygen -o "$AGE_KEY_FILE" 2>/dev/null
        chmod 600 "$AGE_KEY_FILE"
        grep "^# public key:" "$AGE_KEY_FILE" | awk '{print $4}' > "$AGE_PUB_FILE"
        chmod 644 "$AGE_PUB_FILE"
        log "age-Keypair generiert: ${AGE_KEY_FILE}"
    fi
fi

# Konfiguration speichern
mkdir -p /etc/wp-hosting/plugins

# Werte shell-sicher serialisieren (printf %q) — die Datei wird später per `source`
# geladen; roh geschriebene Werte mit Leerzeichen/&/$/Anführungszeichen würden sonst
# die Config zerbrechen oder Shell-Code einschleusen.
{
    printf 'VM_TYPE=%q\n'        "${VM_TYPE}"
    printf 'DB_HOST=%q\n'        "${DB_HOST}"
    printf 'DB_ADMIN_USER=%q\n'  "${DB_ADMIN_USER}"
    printf 'DB_ADMIN_PASS=%q\n'  "${DB_ADMIN_PASS}"
    printf 'WP_ADMIN_EMAIL=%q\n' "${WP_ADMIN_EMAIL}"
    printf 'NPM_IP=%q\n'         "${NPM_IP}"
    printf 'SSH_ALLOW_FROM=%q\n' "${SSH_ALLOW_FROM}"
    printf 'RCLONE_REMOTE=%q\n'  "${RCLONE_REMOTE:-}"
    printf 'RCLONE_DEST=%q\n'    "${RCLONE_DEST:-}"
    printf 'PLUGIN_BUCKET=%q\n'  "${PLUGIN_BUCKET:-}"
    printf 'THEME_BUCKET=%q\n'   "${THEME_BUCKET:-}"
    printf 'MEDIA_BUCKET=%q\n'   "${MEDIA_BUCKET:-}"
    printf 'SEOPRESS_KEY=%q\n'   "${SEOPRESS_KEY:-}"
    printf 'FLUENTFORM_KEY=%q\n' "${FLUENTFORM_KEY:-}"
    printf 'MATOMO_URL=%q\n'     "${MATOMO_URL:-}"
    printf 'PMA_AUTH_PASS=%q\n'  "${PMA_AUTH_PASS}"
    printf 'FB_ADMIN_PASS=%q\n'  "${FB_ADMIN_PASS}"
} > /etc/wp-hosting/config.tmp
chmod 600 /etc/wp-hosting/config.tmp   # enthält DB-Admin-, PMA- und Filebrowser-Admin-Passwort
mv /etc/wp-hosting/config.tmp /etc/wp-hosting/config   # nie kurz 644 lesbar

# ── Slack-Alerts (notify-Helper) ───────────────────────────────────────────
# notify() postet in einen Slack Incoming Webhook (POST JSON {text}); wird von
# wp-backup-files.sh, disk-alert.sh, ssl-monitor.sh, backup-verify.sh und
# db-cleanup.sh gesourct. Fehlt die Webhook-Datei, ist notify() ein No-Op —
# ein Alarm darf das aufrufende Script nie killen. Muster identisch zu setup-db.sh.
cat > /usr/local/lib/wp-hosting-notify.sh <<'NOTIFYEOF'
#!/bin/bash
# Zentrale Slack-Benachrichtigung für die wp-hosting Web-VM-Scripts.
# Wird gesourct (nicht direkt ausgeführt) und stellt notify() bereit.
SLACK_WEBHOOK_FILE="${SLACK_WEBHOOK_FILE:-/etc/wp-hosting/slack-webhook.txt}"

# notify <titel> <details>
notify() {
    local title="${1:-wp-hosting-web}" body="${2:-}"
    [[ -r "$SLACK_WEBHOOK_FILE" ]] || return 0
    local url
    url=$(tr -d '[:space:]' < "$SLACK_WEBHOOK_FILE") || return 0
    [[ -n "$url" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    local text
    text=":rotating_light: *${title}* auf \`$(hostname -s)\`"$'\n'"${body}"
    local payload
    payload=$(jq -nc --arg t "$text" '{text: $t}') || return 0
    curl -fsS --max-time 15 -X POST -H 'Content-Type: application/json' \
        --data "$payload" "$url" >/dev/null 2>&1 || true
    return 0
}
NOTIFYEOF
chmod 0755 /usr/local/lib/wp-hosting-notify.sh
log "Slack-Helper installiert: /usr/local/lib/wp-hosting-notify.sh"

# Slack Incoming Webhook-URL als Secret ablegen (notify() liest sie dort).
if [[ -n "${SLACK_WEBHOOK_URL:-}" ]]; then
    printf '%s\n' "$SLACK_WEBHOOK_URL" > /etc/wp-hosting/slack-webhook.txt
    chmod 600 /etc/wp-hosting/slack-webhook.txt
    log "Slack-Webhook hinterlegt — Backup-/Disk-/SSL-Alerts gehen an Slack"
else
    warn "Keine SLACK_WEBHOOK_URL gesetzt — Alerts bleiben lokal (notify() ist No-Op)"
fi

# ── Services starten ──────────────────────────────────────────────────────
systemctl restart php8.3-fpm
systemctl restart nginx
systemctl restart redis-server
systemctl restart fail2ban || warn "fail2ban-Neustart fehlgeschlagen — mit 'fail2ban-client -t' prüfen"
systemctl start filebrowser || warn "Filebrowser-Start fehlgeschlagen (evtl. nicht installiert) — übersprungen"
log "Alle Services gestartet"

# ── Zusammenfassung ───────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗"
echo -e "║   Setup abgeschlossen ✓                      ║"
echo -e "╚══════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  VM-Typ:        ${BOLD}${VM_TYPE}${NC}"
echo -e "  DB-Host:       ${BOLD}${DB_HOST}${NC}"
echo -e "  phpMyAdmin:    ${BOLD}http://$(hostname -I | awk '{print $1}'):8080${NC}"
echo -e "  PMA Benutzer:  ${BOLD}admin${NC}"
echo -e "  PMA Passwort:  ${BOLD}PMA_AUTH_PASS in /etc/wp-hosting/config${NC}  (Basic-Auth)"
echo -e "  Filebrowser:   ${BOLD}http://$(hostname -I | awk '{print $1}'):8090${NC}"
echo -e "  FB Benutzer:   ${BOLD}admin${NC}"
if [[ -n "$FB_ADMIN_PASS" ]]; then
    echo -e "  FB Passwort:   ${BOLD}FB_ADMIN_PASS in /etc/wp-hosting/config${NC}"
else
    echo -e "  FB Passwort:   ${BOLD}unverändert${NC} (Admin existierte schon; Reset: systemctl stop filebrowser && filebrowser users update admin --password … --database /etc/filebrowser/database.db)"
fi
# Passwörter bewusst nicht im Terminal (Scrollback/Mitschnitt) — Werte nur in der 600-Datei.
echo ""
echo -e "  Konfiguration: ${BOLD}/etc/wp-hosting/config${NC}"
echo -e "  Sites:         ${BOLD}/etc/wp-hosting/sites/<domain>.txt${NC}"
echo -e "  Datei-Backup:  ${BOLD}${BACKUP_LOCAL}${NC} (täglich 02:00)"
echo -e "  Disk Alert:    ${BOLD}/usr/local/bin/disk-alert.sh${NC} (stündlich, Webhook bei >80%/>90%)"
echo -e "  SSL Monitor:   ${BOLD}/usr/local/bin/ssl-monitor.sh${NC} (alle 6h, Alert nur bei Erneuerungsfehler)"
[[ -n "${RCLONE_REMOTE:-}" ]] && \
    echo -e "  Remote-Backup: ${BOLD}${RCLONE_DEST}${NC}"

# age-Key prominent ausgeben — User MUSS ihn sichern
if $ENABLE_AGE && [[ -f /etc/wp-hosting/backup-key.txt ]]; then
    echo ""
    echo -e "${YELLOW}${BOLD}╔══════════════════════════════════════════════╗${NC}"
    echo -e "${YELLOW}${BOLD}║   age-Key — JETZT SICHERN (Passwort-Manager)!║${NC}"
    echo -e "${YELLOW}${BOLD}╚══════════════════════════════════════════════╝${NC}"
    echo ""
    cat /etc/wp-hosting/backup-key.txt
    echo ""
    echo -e "${YELLOW}Ohne diesen Key sind verschlüsselte Backups NICHT wiederherstellbar!${NC}"
    echo -e "${YELLOW}Datei: /etc/wp-hosting/backup-key.txt${NC}"
fi
echo ""
echo -e "${YELLOW}  → phpMyAdmin- und Filebrowser-Passwort notieren!${NC}"
[[ -n "${SEOPRESS_KEY:-}" ]] && \
    echo -e "${YELLOW}  → SEOpress Pro ZIP hochladen: scp wp-seopress-pro-*.zip root@$(hostname -I | awk '{print $1}'):/etc/wp-hosting/plugins/seopress-pro.zip${NC}"
echo -e "${YELLOW}  → Am vorgelagerten Reverse-Proxy Hosts für Port 8080 (phpMyAdmin) und 8090 (Filebrowser) anlegen.${NC}"
echo -e "${YELLOW}  → Slack-Alerts aktiv (Backup/Disk/SSL), sofern SLACK_WEBHOOK_URL gesetzt war.${NC}"
echo ""
