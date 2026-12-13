#!/usr/bin/env bash
# Zugangsdaten einer Site auf der Web-VM rotieren (WPHO-21, WPHO-66): WP-Admin, DB-Passwort in
# wp-config.php, Filebrowser, SFTP/Unix; danach Sessions beenden, Salts rotieren und prüfen.
# Reihenfolge: 1Password, dann rotate-db-user-pass.sh auf der DB-VM, dann dieses Script
# (README, Abschnitt „Site-Zugangsdaten rotieren“).
#
# Aufruf (root, Web-VM):  rotate-site-creds.sh <domain> [--dry-run]
# stdin:                  GENAU 4 Zeilen, nur A-Za-z0-9
#   1 WP-Admin-Pass (28)  2 DB-Pass (32)  3 Filebrowser-Pass (20)  4 SFTP/Unix-Pass (20)
# Installiert von setup-web.sh nach /usr/local/sbin (700 root), braucht
# /usr/local/lib/wp-hosting/set-user-pass.php und /usr/local/sbin/wp-shuffle-salts.sh.
# Gibt nie einen Wert aus, nur Status und gekuerzte SHA256 der Werte.
set +x; set -euo pipefail
DOMAIN="${1:?domain}"; DRY="${2:-}"
# Wie delete-wp.sh: aus der Domain wird der Pfad der Site-Datei gebildet — keine Schrägstriche, kein ".."
[[ "$DOMAIN" =~ ^[a-z0-9][a-z0-9.-]*$ && "$DOMAIN" != *..* ]] || { echo "FAIL: ungueltige Domain"; exit 1; }
[[ -z "$DRY" || "$DRY" == "--dry-run" ]] || { echo "FAIL: unbekanntes Argument (nur --dry-run)"; exit 1; }
F="/etc/wp-hosting/sites/${DOMAIN}.txt"
[ -r "$F" ] || { echo "FAIL: $F fehlt"; exit 1; }
IFS= read -r NEW_ADMIN || true; IFS= read -r NEW_DB || true; IFS= read -r NEW_FB || true; IFS= read -r NEW_SFTP || true
chk(){ local v="${!1}"; [ "${#v}" -eq "$2" ] || { echo "FAIL: $1 Laenge ${#v} != $2"; exit 1; }; [[ "$v" =~ ^[A-Za-z0-9]+$ ]] || { echo "FAIL: $1 Sonderzeichen"; exit 1; }; }
chk NEW_ADMIN 28; chk NEW_DB 32; chk NEW_FB 20; chk NEW_SFTP 20
h(){ printf '%s' "$1" | sha256sum | cut -c1-16; }
field(){ { grep -E "^$1:" "$F" || true; } | sed -n "1{s/^$1:[[:space:]]*//;p;}"; }
AU=$(field Admin-User); SU=$(field System-User); FBU=$(field FB-User); P=$(field Site-Pfad)
for x in AU SU FBU P; do [ -n "${!x}" ] || { echo "FAIL: Feld $x leer"; exit 1; }; done
[ -d "$P" ] || { echo "FAIL: Pfad $P fehlt"; exit 1; }
id "$SU" >/dev/null 2>&1 || { echo "FAIL: User $SU fehlt"; exit 1; }
echo "recv-sha256 admin=$(h "$NEW_ADMIN") db=$(h "$NEW_DB") fb=$(h "$NEW_FB") sftp=$(h "$NEW_SFTP")"
echo "felder: admin-user=$AU system-user=$SU fb-user=$FBU pfad=$P"
[ -f /usr/local/lib/wp-hosting/set-user-pass.php ] || { echo "FAIL: set-user-pass.php fehlt"; exit 1; }
# Salts nur über wp-shuffle-salts.sh: es erhält die FluentSMTP-Zugangsdaten (WPHO-31)
[ -x /usr/local/sbin/wp-shuffle-salts.sh ] || { echo "FAIL: wp-shuffle-salts.sh fehlt (setup-web.sh erneut ausfuehren)"; exit 1; }
# Geklonte/migrierte Sites tragen dort "(identisch mit Quell-Site)" o. ä. statt eines Logins:
# vor jeder Änderung abfangen, sonst stünde das neue DB-Passwort schon drin, der Rest nicht.
[[ "$AU" =~ ^[A-Za-z0-9._@-]+$ ]] || { echo "FAIL: Admin-User in $F ist kein Login — Feld zuerst korrigieren"; exit 1; }
if [ "$DRY" = "--dry-run" ]; then echo "DRY-RUN: keine Aenderung"; exit 0; fi

# Teilfehler ab hier sammeln statt still weiterzulaufen: am Ende Exit 4 mit Liste (Review WPHO-21)
ERRORS=()
# Filebrowser nach Abbruch immer wieder starten (Trap wird unten um die Token-Datei erweitert)
FB_WAS=$(systemctl is-active filebrowser || true)
trap '[ "$FB_WAS" = active ] && systemctl start filebrowser >/dev/null 2>&1 || true' EXIT

# 2) DB-Pass in wp-config.php (perl liest ENV, genau 1 Treffer), DB-Verbindung beweisen
NEWDB="$NEW_DB" perl -pi -e '$n += s/define\(\s*\x27DB_PASSWORD\x27\s*,\s*\x27[^\x27]*\x27\s*\)/define( \x27DB_PASSWORD\x27, \x27$ENV{NEWDB}\x27 )/; END { exit($n == 1 ? 0 : 3) }' "$P/wp-config.php" \
  || { echo "db-pass: FAIL (wp-config Ersetzung traf nicht genau 1x)"; exit 3; }
chown "$SU:$SU" "$P/wp-config.php"; chmod 600 "$P/wp-config.php"
if sudo -u "$SU" wp --path="$P" db query "SELECT 1" >/dev/null 2>&1; then echo "db-pass: OK (wp db query)"; else echo "db-pass: FAIL (wp db query)"; exit 3; fi

# 1) WP-Admin-Pass (env -> PHP, nie argv); Scheitern bricht ab, bevor FB/SFTP angefasst werden
WP_ADMIN_LOGIN="$AU" WP_NEW_PASS="$NEW_ADMIN" sudo -u "$SU" --preserve-env=WP_ADMIN_LOGIN,WP_NEW_PASS \
  wp --path="$P" eval-file /usr/local/lib/wp-hosting/set-user-pass.php >/dev/null 2>&1 || { echo "admin-pass: FAIL (eval-file)"; exit 2; }
r=$(WP_ADMIN_LOGIN="$AU" WP_NEW_PASS="$NEW_ADMIN" sudo -u "$SU" --preserve-env=WP_ADMIN_LOGIN,WP_NEW_PASS \
  wp --path="$P" eval 'echo wp_check_password(getenv("WP_NEW_PASS"), get_user_by("login", getenv("WP_ADMIN_LOGIN"))->user_pass) ? "OK" : "FAIL";' 2>/dev/null || echo FAIL)
echo "admin-pass: $r"; [ "$r" = OK ] || exit 2

# 3) Filebrowser. Bevorzugt über die HTTP-API: neues Passwort nur im Request-Body per stdin,
#    Admin-Token nur in einer Header-Datei auf tmpfs — nichts davon in argv/ps (Review WPHO-21).
#    Die CLI kennt das Passwort nur als --password (argv, kein stdin, keine Env-Variable — im
#    Quelltext cmd/users_update.go geprüft); sie bleibt Rückfall, wenn kein Admin-Passwort in
#    /etc/wp-hosting/config steht (VMs vor dessen Ablage) oder der Dienst nicht läuft.
FB_URL="http://127.0.0.1:8090"
FB_HDR=""
trap '[ "$FB_WAS" = active ] && systemctl start filebrowser >/dev/null 2>&1 || true; [ -n "$FB_HDR" ] && { shred -u "$FB_HDR" 2>/dev/null || rm -f "$FB_HDR"; } || true' EXIT
fb_api_set() {  # 0 = gesetzt, 1 = API-Fehler, 2 = API nicht nutzbar (Rückfall CLI)
  local adm tok id code
  [ "$FB_WAS" = active ] && command -v jq >/dev/null && command -v curl >/dev/null || return 2
  adm=$(sed -n 's/^FB_ADMIN_PASS=//p' /etc/wp-hosting/config 2>/dev/null | sed -n '1p')   # nur dieser Schlüssel
  [[ "$adm" =~ ^[A-Za-z0-9]{12,}$ ]] || return 2
  tok=$(printf '{"username":"admin","password":"%s"}' "$adm" \
        | curl -sf -H 'Content-Type: application/json' -X POST --data-binary @- "$FB_URL/api/login") || return 2
  [ -n "$tok" ] || return 2
  FB_HDR=$(umask 077; mktemp /dev/shm/fb-auth.XXXXXX)
  printf 'X-Auth: %s\n' "$tok" > "$FB_HDR"
  id=$(curl -sf -H @"$FB_HDR" "$FB_URL/api/users" | jq -r --arg u "$FBU" '.[] | select(.username == $u) | .id') || return 1
  [[ "$id" =~ ^[0-9]+$ ]] || return 1
  code=$(printf '{"what":"user","which":["password"],"current_password":"%s","data":{"id":%s,"password":"%s"}}' "$adm" "$id" "$NEW_FB" \
        | curl -s -o /dev/null -w '%{http_code}' -H @"$FB_HDR" -H 'Content-Type: application/json' \
               -X PUT --data-binary @- "$FB_URL/api/users/$id") || true
  [ "$code" = 200 ] || return 1
}
FB_OK=false
set +e; fb_api_set; rc=$?; set -e
if [ "$rc" = 0 ]; then
  echo "fb-pass: gesetzt (API)"; FB_OK=true
elif [ "$rc" = 1 ]; then
  echo "fb-pass: FAIL (API)"; ERRORS+=("filebrowser-update")
else
  echo "fb-pass: API nicht nutzbar — Rückfall CLI (Passwort < 1 s in argv sichtbar)"
  [ "$FB_WAS" = active ] && systemctl stop filebrowser
  if filebrowser users update "$FBU" --password "$NEW_FB" -c /etc/filebrowser/settings.json -d /etc/filebrowser/database.db >/dev/null 2>&1; then
    echo "fb-pass: gesetzt (CLI)"; FB_OK=true
  else
    echo "fb-pass: FAIL (update)"; ERRORS+=("filebrowser-update")
  fi
  [ "$FB_WAS" = active ] && systemctl start filebrowser && sleep 2
fi
if $FB_OK; then
  code=$(printf '{"username":"%s","password":"%s"}' "$FBU" "$NEW_FB" | curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -X POST --data-binary @- http://127.0.0.1:8090/api/login || true)
  if [ "$code" = 200 ]; then echo "fb-login: OK (200)"; else echo "fb-login: FAIL ($code)"; ERRORS+=("filebrowser-login"); fi
fi

# 4) SFTP = Unix-Pass des Site-Users, Beweis per crypt-Vergleich (perl, ENV)
printf '%s:%s\n' "$SU" "$NEW_SFTP" | chpasswd || true   # Ergebnis zählt nur per Beweis darunter
if NEWSFTP="$NEW_SFTP" SUSER="$SU" perl -e '$h=(getpwnam($ENV{SUSER}))[1]; exit(defined $h && crypt($ENV{NEWSFTP},$h) eq $h ? 0 : 1)'; then
  echo "sftp-pass: OK"; SFTP_OK=true
else
  echo "sftp-pass: FAIL"; ERRORS+=("sftp"); SFTP_OK=false
fi

# 5) Site-Datei nachziehen (perl liest ENV), 600 root, Rücklese per Hash. FB- und SFTP-Wert nur,
#    wenn das jeweilige Setzen belegt ist — sonst stünde dort ein Passwort, das nirgends gilt.
B=""; T=""; WANT=2
if $FB_OK;   then B="$NEW_FB";   WANT=$((WANT + 1)); fi
if $SFTP_OK; then T="$NEW_SFTP"; WANT=$((WANT + 1)); fi
if A="$NEW_ADMIN" D="$NEW_DB" B="$B" T="$T" W="$WANT" perl -pi -e '
  $n += s/^(Admin-Pass:\s+).*/$1$ENV{A}/; $n += s/^(DB-Pass:\s+).*/$1$ENV{D}/;
  $n += s/^(FB-Pass:\s+).*/$1$ENV{B}/   if length $ENV{B};
  $n += s/^(SFTP-Pass:\s+).*/$1$ENV{T}/ if length $ENV{T};
  END { exit($n == $ENV{W} ? 0 : 4) }' "$F"; then
  echo "sites-file: ${WANT} Werte geschrieben"
else
  echo "sites-file: FAIL (nicht ${WANT} Ersetzungen)"; ERRORS+=("sites-file")
fi
chmod 600 "$F"; chown root:root "$F"
echo "sites-file-sha256 admin=$(h "$(field Admin-Pass)") db=$(h "$(field DB-Pass)") fb=$(h "$(field FB-Pass)") sftp=$(h "$(field SFTP-Pass)")"

# 6) Reichweite des Leaks: Sessions beenden, Salts neu, Fremdeintraege und Checksummen pruefen
if sudo -u "$SU" wp --path="$P" user session destroy "$AU" --all >/dev/null 2>&1; then echo "sessions: destroyed"; else echo "sessions: FAIL"; ERRORS+=("sessions"); fi
if /usr/local/sbin/wp-shuffle-salts.sh "$P" 2>&1 | sed 's/^/   /'; then echo "salts: shuffled"; else echo "salts: FAIL"; ERRORS+=("salts"); fi
# Prüfausgaben: ein Fehlschlag (z. B. abweichende Checksumme) darf unter pipefail den Bericht nicht abbrechen
echo "-- Administratoren:"; sudo -u "$SU" wp --path="$P" user list --role=administrator --fields=ID,user_login,user_registered 2>/dev/null || echo "(FAIL)"
echo "-- Application-Passwords von $AU:"; sudo -u "$SU" wp --path="$P" user application-password list "$AU" --fields=name,created 2>/dev/null || echo "(keine)"
echo "-- core verify-checksums:"; { sudo -u "$SU" wp --path="$P" core verify-checksums 2>&1 || true; } | tail -3
echo "-- plugin verify-checksums:"; { sudo -u "$SU" wp --path="$P" plugin verify-checksums --all 2>&1 || true; } | tail -5
if [ ${#ERRORS[@]} -gt 0 ]; then
  echo "FAIL: ${#ERRORS[@]} Teilschritt(e) gescheitert: ${ERRORS[*]} — WP-Admin und DB sind rotiert, Rest nachholen"
  exit 4
fi
echo "DONE"
