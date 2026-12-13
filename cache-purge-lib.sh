# shellcheck shell=bash
# Gemeinsame FastCGI-Cache-Logik für maintenance.sh und wp-cache-purge.sh (WHS-26).
# Wird gesourct, nicht ausgeführt. Installiert nach /usr/local/lib/wp-hosting/cache-purge-lib.sh.
#
# Jeder Cache-Eintrag beginnt mit einem binären Kopf, danach eine Zeile "KEY: …", dann die
# HTTP-Antwort. Gewertet wird NUR die erste KEY-Zeile je Datei (innerhalb der ersten 32 Zeilen);
# eine "KEY: …"-Zeile im Seiteninhalt zählt nicht. Key-Format (install-wp.sh):
#   "$scheme$http_x_forwarded_proto$request_method$host$request_uri"  → KEY: httphttpsGETexample.com/…
# Ältere Vhosts ohne X-Forwarded-Proto (KEY: httpGETexample.com/…) passen ebenso. Verglichen wird
# exakt dieser Host (mit/ohne www.), keine Subdomain, kein Host, der nur so anfängt.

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
    dom_re="${dom//./[.]}"
    # Ein grep-Lauf für viele Dateien (find … -exec … +): -m1 liest je Datei nur bis zur
    # ersten KEY-Zeile (die Kopfzeile), der Seiteninhalt zählt nicht. grep macht nach einer
    # unterwegs verschwundenen Datei weiter (mawk bräche ab). -a/LC_ALL=C: Kopf ist binär.
    # find folgt keinen Symlinks (Standard -P). Cache-Dateinamen sind md5-Hashes ohne ':'.
    local line key re="^KEY: [a-z]*(GET|HEAD)(www[.])?${dom_re}/"
    while IFS= read -r line; do
        f="${line%%:KEY: *}"; key="${line#"$f":}"
        [[ "$key" =~ $re ]] && files+=("$f")
    done < <(LC_ALL=C find "$dir" -type f -exec grep -a -m1 -H '^KEY: ' {} + 2>/dev/null || true)
    for f in "${files[@]+"${files[@]}"}"; do
        # nur reguläre Dateien unterhalb des Cache-Pfads
        [[ "$f" == "$dir"/* && -f "$f" && ! -L "$f" ]] || continue
        rm -f -- "$f" && n=$((n + 1))
    done
    printf '%s\n' "$n"
}
