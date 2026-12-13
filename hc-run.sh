#!/bin/bash
# hc-run.sh <url-datei> <befehl...>
# Führt einen Cron-Job aus und meldet ihn an healthchecks: /start vorher, danach /<exitcode>
# (0 = success, sonst fail). Die Ping-URL liegt in einer root-only Datei (600), nie in
# /etc/cron.d (644, für alle lesbar). Fehlt die Datei, läuft der Job trotzdem.
f="$1"; shift
url="$(cat "$f" 2>/dev/null)"
[ -n "$url" ] && curl -fsS -m 10 --retry 3 -o /dev/null "$url/start" || true
"$@"; rc=$?
[ -n "$url" ] && curl -fsS -m 10 --retry 3 -o /dev/null "$url/$rc" || true
exit "$rc"
