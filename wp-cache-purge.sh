#!/bin/bash
# wp-cache-purge.sh — leert den FastCGI-Cache einer Site, wenn ihr mu-plugin einen Marker legt (WHS-26).
#
# Ablauf: Das mu-plugin cache-purge-marker.php (läuft als Site-User) legt bei Inhaltsänderungen
# /var/lib/wp-cache-purge/<domain>/purge an. wp-cache-purge.path startet daraufhin diesen
# Dienst als root. Er nimmt aus dem Marker NICHTS außer seiner Existenz: Domain = Ordnername,
# geprüft gegen Regex, Allowlist (/etc/wp-hosting/sites/<domain>.txt) und Besitzer
# (= System-User aus der Site-Datei). Der Inhalt wird nie gelesen.
#
# Jeder gefundene Marker wird in jedem Fall entfernt, auch bei Ablehnung oder Fehler — sonst
# triggerte PathExistsGlob endlos. Exit immer 0; Probleme gehen per logger ins Journal.
#
# Installiert von setup-web.sh nach /usr/local/sbin/wp-cache-purge.sh.
set -uo pipefail

SPOOL="${WPH_PURGE_SPOOL:-/var/lib/wp-cache-purge}"
SITES_DIR="${WPH_SITES_DIR:-/etc/wp-hosting/sites}"
LIB="${WPH_CACHE_LIB:-/usr/local/lib/wp-hosting/cache-purge-lib.sh}"

say() { logger -t wp-cache-purge -- "$1" 2>/dev/null || true; echo "$1"; }

if [[ ! -r "$LIB" ]]; then
    say "FEHLER: ${LIB} fehlt — Marker werden verworfen, kein Purge"
    LIB=""
else
    # shellcheck source=cache-purge-lib.sh
    . "$LIB"
fi
[[ -n "$LIB" ]] && CACHE_DIR=$(wph_cache_dir) || CACHE_DIR=""

# Marker entfernen, ohne Symlinks zu folgen. Ein Nicht-Datei-Marker (Ordner o. ä.) wird mit
# entfernt; rm -r folgt keinen Symlinks und bleibt per --one-file-system auf diesem Dateisystem.
drop_marker() {
    local m="$1"
    if [[ -L "$m" || -f "$m" ]]; then
        rm -f -- "$m"
    elif [[ -e "$m" ]]; then
        rm -rf --one-file-system -- "$m"
    fi
    [[ ! -e "$m" && ! -L "$m" ]] || say "FEHLER: Marker ${m} ließ sich nicht entfernen"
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
        say "abgelehnt: ungültiger Ordnername"; drop_marker "$m"; continue
    fi
    # 2) Marker zuerst entfernen (neue Änderungen während des Purge legen einen neuen an)
    marker_regular=true
    [[ -f "$m" && ! -L "$m" ]] || marker_regular=false
    drop_marker "$m"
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
