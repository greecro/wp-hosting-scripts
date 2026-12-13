#!/usr/bin/env bash
# Passwort eines Site-DB-Users auf der Datenbank-VM setzen — Gegenstück zu rotate-site-creds.sh
# auf der Web-VM (WPHO-21, WPHO-66). Reihenfolge: 1Password, dann dieses Script, dann
# rotate-site-creds.sh (README, Abschnitt „Site-Zugangsdaten rotieren“).
#
# Aufruf (root, DB-VM):  rotate-db-user-pass.sh <user> <host> [--dry-run]
# stdin:                 genau 1 Zeile = neues Passwort (32 Zeichen, nur A-Za-z0-9)
# Installiert von setup-db.sh nach /usr/local/sbin (700 root).
#
# Gibt nie den Wert aus, nur eine gekürzte SHA256 zum Abgleich mit der Quelle.
# Das ALTER läuft mit sql_log_off/sql_log_bin/slow_query_log aus, landet also weder im
# General- noch im Binär- oder Slow-Log; das Passwort geht per stdin an mariadb, nie in argv.
# Exit: 0 gesetzt (oder schon gesetzt) · 1 Eingabe/Vorprüfung · 3 Ergebnis nicht belegbar
set +x; set -euo pipefail

U="${1:?Aufruf: rotate-db-user-pass.sh <user> <host> [--dry-run]}"
H="${2:?Aufruf: rotate-db-user-pass.sh <user> <host> [--dry-run]}"
DRY="${3:-}"

# <user>/<host> landen in SQL: nur unkritische Zeichen (% erlaubt für Host-Muster)
[[ "$U" =~ ^[A-Za-z0-9_.%-]{1,80}$ ]] || { echo "FAIL: User enthaelt unzulaessige Zeichen"; exit 1; }
[[ "$H" =~ ^[A-Za-z0-9_.%-]{1,255}$ ]] || { echo "FAIL: Host enthaelt unzulaessige Zeichen"; exit 1; }
[[ -z "$DRY" || "$DRY" == "--dry-run" ]] || { echo "FAIL: unbekanntes Argument (nur --dry-run)"; exit 1; }
command -v mariadb >/dev/null || { echo "FAIL: mariadb-Client fehlt"; exit 1; }

IFS= read -r NEW || true
[ "${#NEW}" -eq 32 ] || { echo "FAIL: Laenge ${#NEW} != 32"; exit 1; }
[[ "$NEW" =~ ^[A-Za-z0-9]+$ ]] || { echo "FAIL: Sonderzeichen"; exit 1; }
echo "recv-sha256 db=$(printf '%s' "$NEW" | sha256sum | cut -c1-16)"

echo "logging: $(mariadb -N -e 'SELECT CONCAT("general_log=",@@general_log," log_bin=",@@log_bin," slow=",@@slow_query_log)')"
echo "audit-plugins: $(mariadb -N -e "SELECT IFNULL(GROUP_CONCAT(plugin_name),'keine') FROM information_schema.plugins WHERE plugin_name LIKE '%audit%'")"
echo "user-hosts: $(mariadb -N -e "SELECT IFNULL(GROUP_CONCAT(CONCAT(user,'@',host)),'keine') FROM mysql.user WHERE user='$U'")"

# Genau dieser User@Host muss existieren — ALTER USER auf einen fremden Host-Eintrag wäre ein
# stiller Fehlgriff (die Web-VM verbindet sich nur mit dem Host aus ihrer Anlage).
n=$(mariadb -N -e "SELECT COUNT(*) FROM mysql.user WHERE user='$U' AND host='$H'")
[ "$n" = "1" ] || { echo "FAIL: ${U}@${H} existiert nicht (Treffer: ${n})"; exit 1; }

# Fingerabdruck des gespeicherten Hashes (nur verglichen, nie ausgegeben)
auth_fp() { mariadb -N -e "SELECT SHA2(CONCAT(plugin,':',authentication_string),256) FROM mysql.user WHERE user='$U' AND host='$H'"; }
BEFORE=$(auth_fp)

if [ "$DRY" = "--dry-run" ]; then echo "DRY-RUN: keine Aenderung"; exit 0; fi

# ALTER und Prüfung in EINER Sitzung ohne Logs. Prüfung: bei mysql_native_password lässt sich
# der erwartete Hash berechnen und vergleichen; sonst bleibt nur der Vorher/Nachher-Vergleich.
CHECK=$(printf "SET SESSION sql_log_off=1; SET SESSION sql_log_bin=0; SET SESSION slow_query_log=0; ALTER USER '%s'@'%s' IDENTIFIED BY '%s'; SELECT IF(plugin='mysql_native_password', IF(authentication_string=PASSWORD('%s'),'MATCH','MISMATCH'), 'n/a') FROM mysql.user WHERE user='%s' AND host='%s';\n" \
    "$U" "$H" "$NEW" "$NEW" "$U" "$H" | mariadb -N)
AFTER=$(auth_fp)
CHANGED=$(mariadb -N -e "SELECT IFNULL(JSON_VALUE(priv,'\$.password_last_changed'),'') FROM mysql.global_priv WHERE user='$U' AND host='$H'" 2>/dev/null || true)
[ -n "$CHANGED" ] && CHANGED=" password_last_changed=$(date -d "@${CHANGED}" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$CHANGED")"

case "$CHECK" in
    MATCH)
        if [ "$BEFORE" = "$AFTER" ]; then
            echo "db-user: Passwort war bereits gesetzt fuer ${U}@${H} (Hash-Vergleich MATCH)${CHANGED}"
        else
            echo "db-user: Passwort gesetzt fuer ${U}@${H} (Hash-Vergleich MATCH)${CHANGED}"
        fi ;;
    n/a)
        if [ "$BEFORE" != "$AFTER" ]; then
            echo "db-user: Passwort gesetzt fuer ${U}@${H} (Hash geaendert, Plugin ohne Direktvergleich)${CHANGED}"
        else
            echo "db-user: FAIL — Hash unveraendert und nicht pruefbar (${U}@${H})"; exit 3
        fi ;;
    *)
        echo "db-user: FAIL — Hash-Vergleich ${CHECK:-leer} (${U}@${H})"; exit 3 ;;
esac
