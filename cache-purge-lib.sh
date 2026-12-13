# shellcheck shell=bash
# Gemeinsame FastCGI-Cache-Logik für maintenance.sh und wp-cache-purge.sh (WHS-26).
# Wird gesourct, nicht ausgeführt. Installiert nach /usr/local/lib/wp-hosting/cache-purge-lib.sh.
#
# Jeder Cache-Eintrag trägt seinen Key in einer Zeile "KEY: …". Key-Format (install-wp.sh):
#   "$scheme$http_x_forwarded_proto$request_method$host$request_uri"  → KEY: httphttpsGETexample.com/…
# Ältere Vhosts ohne X-Forwarded-Proto (KEY: httpGETexample.com/…) passen ebenso. Gesucht wird
# nur in dieser Zeile und nur nach exakt diesem Host (mit/ohne www.), nicht im Seiteninhalt —
# sonst träfe es auch Seiten anderer Domains, die die Domain erwähnen, oder Subdomains.

# Cache-Pfad: FASTCGI_CACHE_DIR aus der Umgebung, sonst aus der nginx-Konfiguration
# (setup-web.sh schreibt fastcgi_cache_path dorthin), sonst der Standard.
wph_cache_dir() {
    local d="${FASTCGI_CACHE_DIR:-}"
    if [[ -z "$d" && -f /etc/nginx/conf.d/fastcgi-cache.conf ]]; then
        d=$(awk '$1 == "fastcgi_cache_path" { sub(/;$/, "", $2); print $2; exit }' \
            /etc/nginx/conf.d/fastcgi-cache.conf)
    fi
    d="${d:-/var/cache/nginx/wp}"
    printf '%s\n' "${d%/}"
}

# wph_purge_domain_cache <domain> <cache-dir>
# Löscht die Cache-Einträge genau dieser Domain. Gibt die Anzahl auf stdout aus.
# Rückgabe: 0 = gelaufen (auch 0 Treffer), 1 = Verzeichnis fehlt/unzulässig, 2 = Domain ungültig.
wph_purge_domain_cache() {
    local dom="$1" dir="$2" dom_re files=() f n=0
    [[ -n "$dir" && "$dir" == /?* && "$dir" != *..* && -d "$dir" && ! -L "$dir" ]] || return 1
    [[ "$dom" =~ ^[a-z0-9][a-z0-9.-]*$ && "$dom" != *..* ]] || return 2
    dom_re="${dom//./\\.}"
    # grep -r folgt keinen Symlinks (anders als -R); -a: Cache-Dateien sind binär
    while IFS= read -r f; do files+=("$f"); done < <(grep -rlaE -- "^KEY: [a-z]*(GET|HEAD)(www\\.)?${dom_re}/" \
        "$dir" 2>/dev/null || true)
    for f in "${files[@]+"${files[@]}"}"; do
        # nur reguläre Dateien unterhalb des Cache-Pfads
        [[ "$f" == "$dir"/* && -f "$f" && ! -L "$f" ]] || continue
        rm -f -- "$f" && n=$((n + 1))
    done
    printf '%s\n' "$n"
}
