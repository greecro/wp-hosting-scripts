#!/bin/bash
# wp-cache-purge.sh — leert den FastCGI-Cache einer Site, wenn ihr mu-plugin einen Marker legt (WHS-26).
#
# Ablauf: Das mu-plugin cache-purge-marker.php (läuft als Site-User) legt bei Inhaltsänderungen
# /var/lib/wp-cache-purge/<domain>/purge an. wp-cache-purge@<domain>.path startet daraufhin diesen
# Dienst als root. Er nimmt aus dem Marker NICHTS außer seiner Existenz: Domain = Ordnername,
# geprüft gegen Regex, Allowlist (/etc/wp-hosting/sites/<domain>.txt) und Besitzer
# (= System-User aus der Site-Datei). Der Inhalt wird nie gelesen.
#
# Jeder gefundene Marker wird in jedem Fall entfernt, auch bei Ablehnung oder Fehler — sonst
# triggerte die Path-Unit endlos. Exit immer 0; Probleme gehen per logger ins Journal.
#
# Installiert von setup-web.sh nach /usr/local/sbin/wp-cache-purge.sh.
set -uo pipefail

SPOOL="${WPH_PURGE_SPOOL:-/var/lib/wp-cache-purge}"
SITES_DIR="${WPH_SITES_DIR:-/etc/wp-hosting/sites}"
LIB="${WPH_CACHE_LIB:-/usr/local/lib/wp-hosting/cache-purge-lib.sh}"

say() { logger -t wp-cache-purge -- "$1" 2>/dev/null || true; echo "$1"; }

# --watchdog (wp-cache-purge-watchdog.service): je gültigem Spool-Ordner die Instanz
# wp-cache-purge@<domain>.path sicherstellen; Fehlerzustand des Dienstes zurücksetzen.
# Domain-Regex wie unten — der Name landet als Instanz in systemctl (kein Escaping nötig,
# erlaubt sind nur a-z 0-9 . -).
if [[ "${1:-}" == "--watchdog" ]]; then
    if [[ "$(systemctl is-failed wp-cache-purge.service 2>/dev/null)" == failed ]]; then
        say "Watchdog: wp-cache-purge.service im Fehlerzustand — reset-failed"
        systemctl reset-failed wp-cache-purge.service 2>/dev/null || true
    fi
    [[ -d "$SPOOL" && ! -L "$SPOOL" ]] || exit 0
    shopt -s nullglob
    for d in "$SPOOL"/*/; do
        d="${d%/}"; dom="${d##*/}"
        [[ ! -L "$d" && "$dom" =~ ^[a-z0-9][a-z0-9.-]*$ && "$dom" != *..* ]] || continue
        [[ -f "${SITES_DIR}/${dom}.txt" ]] || continue
        u="wp-cache-purge@${dom}.path"
        systemctl is-active --quiet "$u" && continue
        say "Watchdog: ${u} nicht aktiv ($(systemctl is-active "$u" 2>/dev/null)) — reset-failed und Start"
        systemctl reset-failed "$u" 2>/dev/null || true
        systemctl enable --now "$u" >/dev/null 2>&1 || say "FEHLER: Watchdog: ${u} ließ sich nicht starten"
    done
    exit 0
fi

if [[ ! -r "$LIB" ]]; then
    say "FEHLER: ${LIB} fehlt — Marker werden verworfen, kein Purge"
    LIB=""
else
    # shellcheck source=cache-purge-lib.sh
    . "$LIB"
fi
[[ -n "$LIB" ]] && CACHE_DIR=$(wph_cache_dir) || CACHE_DIR=""

# Marker entfernen, ohne Symlinks zu folgen. Vorher den Spool-Ordner normalisieren: der
# Site-User besitzt ihn und könnte ihn auf 1700 (Sticky) setzen — dann dürfte root ohne
# CAP_FOWNER den Marker nicht löschen, und die Path-Unit triggerte endlos (Review WHS-26).
# chmod auf den Ordner selbst (kein Symlink, geprüft; der Elternordner gehört root, er kann
# nicht ausgetauscht werden). Ein Nicht-Datei-Marker (Ordner) wird samt Inhalt entfernt;
# find und rm -r folgen keinen Symlinks, --one-file-system bleibt auf diesem Dateisystem.
# Rückgabe 1, wenn der Marker danach noch existiert.
drop_marker() {
    local d="$1" m="$1/purge"
    chmod 0700 -- "$d" 2>/dev/null || true
    if [[ -L "$m" || -f "$m" ]]; then
        rm -f -- "$m" 2>/dev/null
    elif [[ -d "$m" ]]; then
        # kein chmod im Baum: find … -exec chmod ließe sich per Symlink-Tausch umlenken;
        # rm -rf braucht es nicht (CAP_DAC_OVERRIDE + CAP_FOWNER, fts folgt keinen Symlinks)
        rm -rf --one-file-system -- "$m" 2>/dev/null
    elif [[ -e "$m" ]]; then
        rm -f -- "$m" 2>/dev/null
    fi
    [[ ! -e "$m" && ! -L "$m" ]]
}

# Marker, der sich nicht entfernen lässt: Ordner beiseite stellen (.quarantine-…, der Glob der
# Watchdog übergeht Punkt-Ordner) — sonst Dauerschleife. Die Site hat dann keinen Purge,
# bis ein Admin den Ordner prüft und neu anlegt (install -d -m 700 -o <user>).
quarantine() {
    local d="$1" dom="$2" q
    q="${SPOOL}/.quarantine-${dom}-$(date +%Y%m%d%H%M%S)"
    if mv -T -- "$d" "$q" 2>/dev/null; then
        say "FEHLER: ${dom}: Marker nicht entfernbar — Spool-Ordner nach ${q} verschoben, kein Purge für diese Site bis zur Prüfung"
    else
        say "FEHLER: ${dom}: Marker nicht entfernbar und Ordner nicht verschiebbar — bitte sofort prüfen"
    fi
}

[[ -d "$SPOOL" && ! -L "$SPOOL" ]] || exit 0
shopt -s nullglob
for d in "$SPOOL"/*/; do
    d="${d%/}"; dom="${d##*/}"; m="$d/purge"
    [[ -e "$m" || -L "$m" ]] || continue

    # 1) Ordner selbst kein Symlink, Name eine Domain
    if [[ -L "$d" ]]; then
        say "abgelehnt: ${dom} ist ein Symlink"; rm -f -- "$d"; continue
    fi
    if [[ ! "$dom" =~ ^[a-z0-9][a-z0-9.-]*$ || "$dom" == *..* ]]; then
        say "abgelehnt: ungültiger Ordnername"
        drop_marker "$d" || quarantine "$d" "invalid"
        continue
    fi
    # 2) Marker zuerst entfernen (neue Änderungen während des Purge legen einen neuen an).
    #    Lässt er sich nicht entfernen: Ablehnung ohne Purge, Ordner in Quarantäne.
    marker_regular=true
    [[ -f "$m" && ! -L "$m" ]] || marker_regular=false
    if ! drop_marker "$d"; then
        quarantine "$d" "$dom"; continue
    fi
    if ! $marker_regular; then
        say "abgelehnt: ${dom}: Marker ist keine reguläre Datei"; continue
    fi
    # 3) Allowlist: nur Domains mit Site-Datei
    sf="${SITES_DIR}/${dom}.txt"
    if [[ ! -f "$sf" || -L "$sf" ]]; then
        say "abgelehnt: ${dom} ist keine Site (keine Site-Datei)"; continue
    fi
    # 4) Besitzer des Ordners = System-User der Site
    su=$(sed -nE 's/^System-User:[[:space:]]*//p' "$sf" | sed -n '1{s/[[:space:]]*$//;p;}')
    owner=$(stat -c %U -- "$d" 2>/dev/null || true)
    if [[ -z "$su" || "$owner" != "$su" ]]; then
        say "abgelehnt: ${dom}: Ordner gehört '${owner:-?}', erwartet '${su:-?}'"; continue
    fi
    # 5) Purge
    if [[ -z "$LIB" ]]; then continue; fi
    rc=0; n=$(wph_purge_domain_cache "$dom" "$CACHE_DIR") || rc=$?
    case "$rc" in
        0) say "${dom}: ${n} Cache-Eintrag/Einträge entfernt" ;;
        1) say "FEHLER: ${dom}: Cache-Verzeichnis ${CACHE_DIR:-?} fehlt" ;;
        *) say "FEHLER: ${dom}: Domain ungültig" ;;
    esac
done
exit 0
