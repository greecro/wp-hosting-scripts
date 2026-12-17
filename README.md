# WP Hosting Scripts

![Shell](https://img.shields.io/badge/shell-bash-121011?logo=gnu-bash&logoColor=white)
![Platform](https://img.shields.io/badge/platform-Ubuntu%2024.04%20%2F%20Proxmox-E95420?logo=ubuntu&logoColor=white)
![WordPress](https://img.shields.io/badge/WordPress-WooCommerce-21759B?logo=wordpress&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-blue)

Vollautomatisiertes **WordPress-** und **WooCommerce-Hosting** auf Ubuntu 24.04 LTS mit Proxmox.
Ein Satz Bash-Scripts richtet die komplette Infrastruktur ein und legt produktionsfertige Sites
in Minuten an. Jede Site bekommt einen **eigenen PHP-FPM-Pool, Systemuser, Datenbank, SFTP-Zugang
und Filebrowser-User** — sauber voneinander isoliert.

**Was es kann (Kurzfassung):**

- 🚀 **Eine VM-Vorlage, beliebig viele VMs** — Cloud-init-Template + Klon-Script für Proxmox
- 🌐 **Multi-Tenant-Web-Stack** — Nginx + FastCGI-Cache, PHP 8.3-FPM (pro Site eigener Pool), Redis Object Cache
- 🛍️ **WooCommerce-DE-ready** — rechtliche Seiten, Widerrufsrecht-Checkbox (§356/§312j BGB), 4 Payment-Gateways, PDF-Rechnungen
- 📊 **Tracking lean & DSGVO-konform** — Matomo (cookieless) + GA4 (via Pixel Manager; Measurement-ID setzt das Provisioning) + Pixel Manager (alle Ad-Plattformen + CAPI) + FAZ Consent. Kein GTM.
- 🔒 **Härtung out-of-the-box** — fail2ban, Rate-Limits, 2FA, Chroot-SFTP, Vhost-Hardening, `/proc` mit `hidepid=invisible` (Site-User sehen keine fremden Prozesse; Gruppe `proc` für polkitd)
- 💾 **Backups + Monitoring** — täglich Files & DB, 7-Tage-Mirror nach R2/S3/SFTP (optional age-verschlüsselt), Backup-Verify, Disk-/SSL-Alerts
- 🔁 **Reproduzierbar** — config-getriebener, non-interaktiver Modus für Ansible/Automation

## Inhaltsverzeichnis

- [Architektur](#architektur)
- [Scripts](#scripts)
- [Komplette Einrichtung — Schritt für Schritt](#komplette-einrichtung--schritt-für-schritt)
- [Was wird pro Site installiert](#was-wird-pro-site-installiert)
- [Monitoring & Alerts](#monitoring--alerts)
- [Backup](#backup)
- [Zugangsdaten](#zugangsdaten)
- [Site-Zugangsdaten rotieren](#site-zugangsdaten-rotieren)
- [SFTP-Zugang pro Site](#sftp-zugang-pro-site)
- [Maintenance Mode](#maintenance-mode)
- [Voraussetzungen](#voraussetzungen)
- [Lizenz & Haftungsausschluss](#lizenz--haftungsausschluss)

## Architektur

```
Internet → Cloudflare → Caddy (SSL)
                       ↓ HTTP intern
                 Web-VM (WooCommerce)
                 Nginx + FastCGI
                 PHP 8.3-FPM 512M
                 Redis 512mb
                 phpMyAdmin :8080
                 Filebrowser :8090
                       ↓
                 Datenbank-VM (gemeinsam)
                    MariaDB
```

---

## Scripts

| Script | Ausführen auf | Zweck | Wann |
|---|---|---|---|
| `proxmox-create-template.sh` | Proxmox Host | Ubuntu 24.04 Cloud-init Template erstellen | Einmalig |
| `proxmox-create-vm.sh` | Proxmox Host | VM aus Template klonen & konfigurieren | Pro neue VM |
| `setup-db.sh` | Datenbank-VM | MariaDB, Backups, Monitoring, SSH-Hardening | Einmalig pro VM |
| `setup-web.sh` | Web-VM | Nginx, PHP, Redis, Tools, Monitoring, Backups | Einmalig pro VM |
| `install-wp.sh` | Web-VM | Neue WooCommerce-Site anlegen | Pro neue Site |
| `delete-wp.sh` | Web-VM | Site vollständig entfernen | Bei Bedarf |
| `maintenance.sh` | Web-VM | Maintenance Mode ein-/ausschalten | Bei Bedarf |
| `wp-cache-purge.sh` | Web-VM | FastCGI-Cache einer Site leeren, wenn ihr mu-plugin einen Marker legt (systemd-Path-Unit) | Automatisch |
| `update-wp.sh` | Web-VM | Manuelles CLI-Update einzelner Sites (mit Pre-Update-Snapshots) — Updates laufen manuell über dieses Script | Bei Bedarf |
| `list-sites.sh` | Web-VM | Alle Sites mit Status anzeigen | Bei Bedarf |
| `clone-site.sh` | Web-VM | Bestehende Site auf neue Domain klonen | Bei Bedarf |
| `migrate-wp.sh` | Web-VM | Externe WordPress-Site importieren | Bei Bedarf |
| `health-check.sh` | Web-VM | HTTP, PHP-FPM, DB aller Sites prüfen | Bei Bedarf |
| `reset-wp-admin.sh` | Web-VM | WordPress-Admin-Passwort zurücksetzen | Bei Bedarf |
| `rotate-keys.sh` | Web-VM | WordPress Security Keys rotieren (über `wp-shuffle-salts.sh`) | Alle 3–6 Monate |
| `rotate-site-creds.sh` | Web-VM | Zugangsdaten einer Site rotieren (WP-Admin, DB-Passwort in wp-config, Filebrowser, SFTP), danach Sessions und Salts; Werte per stdin, siehe [Site-Zugangsdaten rotieren](#site-zugangsdaten-rotieren) | Bei Verdacht auf Leck |
| `rotate-db-user-pass.sh` | Datenbank-VM | Passwort eines Site-DB-Users setzen (Gegenstück zu `rotate-site-creds.sh`, Wert per stdin, ohne General-/Binlog) | Bei Verdacht auf Leck |
| `wp-shuffle-salts.sh` | Web-VM | Salts einer Site rotieren und die FluentSMTP-Zugangsdaten dabei neu verschlüsseln (sonst sind sie nach der Rotation unlesbar); von `setup-web.sh` nach `/usr/local/sbin` gelegt, PHP-Teil `fluentsmtp-keep.php` | Von den Rotations-Scripts aufgerufen |
| `restore-wp.sh` | Web-VM | WordPress-Site aus Backup wiederherstellen (mit HTTP-Test + Auto-Rollback) | Bei Bedarf |
| `backup-verify.sh` | Web-VM | Backup vorhanden und plausibel groß (ohne Entschlüsseln) | Wöchentlich (Cron) |
| `pre-update-purge.sh` | Web-VM | Pre-Update-Snapshots spätestens nach 30 Tagen löschen | Täglich (Cron) |
| `verify-backups-central.sh` | Admin-Host | Datei- und DB-Backups entschlüsseln und prüfen (Web-VMs, `--db-vm`) | Manuell oder launchd |
| `status.sh` | Web-VM | Dashboard: Sites, Disk, Load, SSL, Updates, Backups | Bei Bedarf |
| `tail-logs.sh` | Web-VM | Live-Logs einer Site (Nginx + PHP, farblich getrennt) | Bei Bedarf |
| `audit-plugins.sh` | Web-VM | Plugin-/Site-Audit: veraltete/inaktive Plugins, Admin-User, DB-Bloat | Monatlich |
| `sync-plugins.sh` | Web-VM | Private Plugin-ZIPs (SEOpress Pro etc.) aus Plugin-Bucket nachladen | Bei Plugin-Update |
| `db-backup.sh` | Datenbank-VM | Manueller MariaDB-Dump (Encryption + Remote-Mirror wie Auto-Cron, flock-protected) | Bei Bedarf |
| `db-cleanup.sh` | Web-VM | DB-Cleanup aller Sites: Transients, Papierkorb, Spam, Action Scheduler, OPTIMIZE TABLE | Wöchentlich (Cron So 05:00) |
| `order-ip-purge.sh` | Web-VM | IP-Adresse und Browserkennung in Bestellungen 120 Tage nach Bestelldatum leeren (Standard: nur zählen, `--apply` schreibt) | Täglich (Cron 03:30) |
| `order-anonymize.sh` | Web-VM | Bestellungen nach Ablauf der Aufbewahrungsfrist anonymisieren, Zählung je Bezugsjahr, `--apply` verlangt `--max-year` | Jährlich, von Hand |
| `setup-dashy-access.sh` | Web-VM | Zugang für ein Management-Dashboard: User `dashy`, restriktiver Key, ForceCommand-Gate (`dashy-gate`), Read-only-wp-cli-Wrapper (`dashy-wp`), Read-only-WooCommerce-Reports mit fester SQL (`dashy-wc`: Tagesumsatz, Status, Top-Produkte) und Site-Registry als JSON (`dashy-sites`) und Einzel-Update eines Plugins/Themes/des Cores mit Snapshot und Rollback, wahlweise mit DB-Import (`dashy-wp-update`, Snapshots unter `/var/backups/wp-hosting/<domain>/`); wird von `setup-web.sh` aufgerufen, wenn `DASHY_PUB_KEY`/`DASHY_FROM` gesetzt sind | Einmalig pro VM |
| `check-dns.sh` | beliebig | DNS-/Mail-Readiness prüfen (A, www, SPF, DMARC, SES-DKIM) — eine oder mehrere Domains | Vor Anlage |

---

## Komplette Einrichtung — Schritt für Schritt

> **📥 Scripts laden — zwei Wege.** Das Repo ist öffentlich, also ist kein Token/Login nötig.
>
> **Variante A — ganzes Repo klonen (empfohlen).** Auf jeder Maschine (Proxmox-Host, DB-VM, Web-VMs)
> einmal klonen, dann das jeweils benötigte Script ausführen:
> ```bash
> git clone https://github.com/greecro/wp-hosting-scripts.git
> cd wp-hosting-scripts
> ```
>
> **Variante B — einzelnes Script per `curl`.** Wenn `git` nicht installiert ist, lädst du nur das
> Script, das du gerade brauchst (die Befehle in jedem Schritt unten sind genau dafür da):
> ```bash
> curl -fsSLO https://raw.githubusercontent.com/greecro/wp-hosting-scripts/main/<script>.sh
> ```
> `-fsSL` bricht bei HTTP-Fehler **laut** ab (statt eine Fehlerseite zu speichern) und folgt Redirects.
> **Tipp:** nach dem Download `head -3 <script>` prüfen — muss mit `#!/bin/bash` beginnen.

### Schritt 1 — Template erstellen (Proxmox Host, einmalig)

```bash
curl -fsSLO https://raw.githubusercontent.com/greecro/wp-hosting-scripts/main/proxmox-create-template.sh
bash proxmox-create-template.sh
```

Erstellt ein Ubuntu 24.04 Cloud-init Template (Standard-ID: 9000).

---

### Schritt 2 — VMs anlegen (Proxmox Host)

```bash
curl -fsSLO https://raw.githubusercontent.com/greecro/wp-hosting-scripts/main/proxmox-create-vm.sh
bash proxmox-create-vm.sh   # Datenbank-VM
bash proxmox-create-vm.sh   # WooCommerce-VM
```

**Empfohlene Ressourcen:**

| VM | vCPU | RAM | Disk |
|---|---|---|---|
| Datenbank | 4 | 8 GB | 50 GB |
| WordPress | 2 | 4 GB | 30 GB |
| WooCommerce | 4 | 8 GB | 40 GB |

---

### Schritt 3 — Datenbank-VM einrichten

```bash
ssh ubuntu@<DB-VM-IP>
curl -fsSLO https://raw.githubusercontent.com/greecro/wp-hosting-scripts/main/setup-db.sh
sudo bash setup-db.sh
```

Gibt DB-Admin-Zugangsdaten aus → für Schritt 4 notieren.

---

### Schritt 4 — Web-VMs einrichten (je VM wiederholen)

```bash
ssh ubuntu@<WEB-VM-IP>
curl -fsSLO https://raw.githubusercontent.com/greecro/wp-hosting-scripts/main/setup-web.sh
sudo bash setup-web.sh
```

Fragt nach: VM-Typ, DB-VM-IP, DB-Zugangsdaten, Admin-E-Mail, Reverse-Proxy-IP (Caddy, Config-Key `NPM_IP`), Slack-Incoming-Webhook-URL (optional), SEOpress-Key, Remote-Backup-Ziel.

> **Reproduzierbar/non-interaktiv:** `setup-web.conf.example` kopieren, ausfüllen, dann
> `sudo bash setup-web.sh --config setup-web.conf`. Alle gesetzten Werte werden nicht
> mehr abgefragt — ideal für mehrere identische Web-VMs.

---

### Schritt 5 — Neue Site anlegen

> **Tipp:** DNS/Mail vorab prüfen mit `bash check-dns.sh <domain> --ip <ip> --dkim <ses-token>`
> (siehe [`docs/dns-mail-setup.md`](docs/dns-mail-setup.md)) — dann läuft der Pre-Flight-Check glatt durch.

```bash
curl -fsSLO https://raw.githubusercontent.com/greecro/wp-hosting-scripts/main/install-wp.sh
sudo bash install-wp.sh
```

Fragt nach der Domain (Typ ist immer WooCommerce).
Danach Endpunkt provisionieren (`provision-endpoint.sh` im privaten `homelab-provisioning`): legt den Caddy-Block `https://domain.de → http://<WEB-VM-IP>:80` an, Cloudflare-DNS, cron-job.org-WP-Cron und Matomo.

> **SEOpress Pro:** Lade die ZIP einmal nach `r2:wp-plugins/seopress-pro.zip` hoch (oder welcher Plugin-Bucket bei Setup angegeben wurde). Beim ersten `setup-web.sh`-Lauf wird sie automatisch nach `/etc/wp-hosting/plugins/` synchronisiert. Spätere Updates: ZIP in R2 ersetzen, dann `sudo bash sync-plugins.sh`.

> **Tipp:** Bei abgebrochener Installation (z.B. Netzwerkfehler beim Plugin-Download) kann mit `sudo bash install-wp.sh --resume` ein sauberer Neustart erzwungen werden — Reste der vorherigen Installation werden vor dem Neuversuch automatisch entfernt.

> **Non-Interactive (für Automation/Ansible):**
> ```bash
> sudo bash install-wp.sh --domain shop.de --type woocommerce --shop-name "Mein Shop" --admin-ip 1.2.3.4 --locale de_DE --yes
> ```
>
> `--locale` setzt die WordPress-Sprache (Standard `en_US`). Bei einer anderen Locale werden Core-Paket, WPLANG und die Sprachpakete aller wordpress.org-Plugins und -Themes installiert; WooCommerce wird erst nach dem Sprachpaket aktiviert, damit Warenkorb/Kasse/Mein Konto gleich in der Zielsprache angelegt werden.

---

### Schritt 6 — Site freischalten

Jede neue Site startet im **Maintenance Mode**:

```bash
sudo maintenance.sh        # von setup-web.sh nach /usr/local/bin installiert
```

Einzeln geladen braucht `maintenance.sh` die Datei `cache-purge-lib.sh` daneben
(oder unter `/usr/local/lib/wp-hosting/`), sonst bricht das Umschalten mit Meldung ab.

→ Domain auswählen → freischalten → Site ist live.

---

## Was wird pro Site installiert

### Infrastruktur
- Eigener **Systemuser** (`wp_domain_com`) — PHP-FPM läuft unter diesem User
- Eigener **PHP-FPM-Pool** (dynamic für WP, static für WooCommerce, Slow Log ab 5s)
- Eigener **Nginx-Vhost** mit FastCGI-Cache und WebP-Serving (kein Cache für Warenkorb, Kasse, Konto — englische und deutsche Slugs —, REST-API `/wp-json`, eingeloggte User und POST)
- Eigene **MariaDB-Datenbank** + User mit 32-stelligem Passwort
- **WP-Cron** extern via cron-job.org (GET `wp-cron.php` alle 5 Min, angelegt durch `provision-endpoint.sh` im privaten `homelab-provisioning`) — lokal `DISABLE_WP_CRON=true`, kein System-Cron, kein Frontend-Overhead
- **SFTP-Zugang** (Chroot-Jail, Passwort-Auth, landet direkt im Site-Verzeichnis)
- **Filebrowser-User** mit Scope auf das Site-Verzeichnis

### WordPress-Konfiguration
- Sprache: `en_US` (oder per `--locale`, z.B. `de_DE`), Zeitzone: `Europe/Berlin`, Datum: `Y-m-d H:i`
- Permalinks: `/%category%/%postname%/`
- Admin-Profil: Danijel Janzin, Spitzname Dany
- **Vhost-Härtung:** `xmlrpc.php`, `wp-config.php`, `readme.html`, PHP in `/uploads/` blockiert
- **Rate-Limit:** `wp-login.php` 1 r/s, Burst 3 (verhindert Brute-Force)
- **fail2ban-Jails:** wp-login Brute-Force (5 Versuche → 2h Ban), xmlrpc (2 Hits → 24h Ban)
- **OPcache-Status:** `https://<domain>/opcache-status` (Basic-Auth, gleiches Passwort wie phpMyAdmin)
- **PHP-FPM Pool-Status:** `https://<domain>/fpm-status` (Basic-Auth) zeigt aktive/idle Worker, Queue-Tiefe, peak children
- `DISALLOW_FILE_EDIT`, `FORCE_SSL_ADMIN`, `WP_DEBUG false`
- `WP_MEMORY_LIMIT 256M` / `WP_MAX_MEMORY_LIMIT 512M`
- `WP_POST_REVISIONS 5`, `EMPTY_TRASH_DAYS 7`, `AUTOSAVE_INTERVAL 120`
- `WP_CACHE true` (FastCGI + Redis Object Cache)
- X-Forwarded-Proto-Fix für HTTPS hinter Caddy

### Plugins (automatisch installiert & konfiguriert)
| Plugin | Zweck |
|---|---|
| Redis Object Cache | Object-Caching via Redis |
| Nginx Helper | installiert, eigener Purge aus (siehe „Cache-Leerung je Site“) |
| FluentSMTP | SMTP-E-Mail-Versand |
| Antispam Bee | Kommentar-Spam filtern |
| Simple Cloudflare Turnstile | Bot-Schutz für Formulare |
| WebP Converter for Media | Bilder bei Upload in WebP konvertieren |
| Two Factor | 2FA für WP-Admin |
| SEOpress + SEOpress Pro | SEO (Pro-ZIP + Lizenz-Key aus Config) |
| FAZ Cookie Manager | DSGVO-konformes Cookie Consent (GitHub) |
| Fluent Forms + Pro | Formulare (Free-Basis aus Repo + Pro-ZIP `fluentformpro.zip` aus Bucket) |

> **DB-Cleanup statt WP-Optimize:** Statt eines Plugins läuft `db-cleanup.sh` wöchentlich (So 05:00) per Cron über alle Sites — expired Transients, Papierkorb, Spam-Kommentare, Action-Scheduler-Cleanup (nur Woo-Shops), `wp db optimize`. Kein Frontend-Risiko, kein Cache-Konflikt.

### Bloat-Entfernung
- Plugins: `hello`, `akismet` gelöscht
- Themes: `twentytwentyone` bis `twentytwentyfour` gelöscht
- Inhalte: Hello-World-Post, Sample-Page, Standard-Kommentar gelöscht
- Dateien: `readme.html`, `license.txt`, `wp-config-sample.php` gelöscht
- Pingbacks + Trackbacks deaktiviert

### Must-Use Plugins (automatisch, nicht deaktivierbar)
| Datei | Funktion |
|---|---|
| `server-cache.php` | Site-Health-Cache-Warnung unterdrücken |
| `performance.php` | Heartbeat drosseln, Admin-Bar ausblenden, Author-Enumeration blockieren |
| `maintenance-mode.php` | Maintenance Mode (Flag-Datei `/wp-content/.maintenance-active`) |
| `eazyanalytics-pixel.php` | eazyanalytics-Tracking, sobald das Provisioning Pixel-Host + Key als Optionen gesetzt hat; vom Cookie-Consent (Kategorie `analytics`) bis zum Opt-in blockiert; beim Widerruf löscht FAZ die Local-Storage-Einträge des Trackers (Muster `__<Key>_*` über den Filter `faz_store_data`) |
| `digital-checkout.php` | Widerrufsrecht-Checkbox bei WooCommerce (nur wenn virtuelle oder downloadbare Produkte im Warenkorb) |

### WooCommerce (zusätzlich)
- Land: Deutschland, Währung: EUR
- Gastbestellung aktiviert, Checkout-Login-Erinnerung aktiviert
- Tracking, Marketplace-Vorschläge, Remote-Logging deaktiviert
- **Rechtliche Seiten** automatisch als **Entwurf** angelegt: Impressum, Datenschutzerklärung, AGB, Widerrufsbelehrung, Lieferung & Download. Platzhaltertexte stehen so nie öffentlich; vor dem Livegang befüllen und veröffentlichen (bis dahin führen AGB-Link und Impressum-Link der Mail-Fußzeile ins Leere, der Link zur Widerrufsbelehrung an der Kasse fehlt)
- AGB als Terms-Page, Datenschutz als Privacy-Page zugewiesen
- **E-Mail-Absender**: Shop-Name + `noreply@domain.de` + Footer mit Impressum-Link
- **Widerrufsrecht-Checkbox** beim Checkout (§ 356 Abs. 5 BGB) — nur bei digitalen (virtuellen oder downloadbaren) Produkten, server-seitig validiert, Zustimmung mit Zeitstempel in Bestellung gespeichert
- **Button-Lösung** (§ 312j Abs. 3 BGB): Bestell-Button = „Zahlungspflichtig bestellen" (via `digital-checkout.php`, anpassbar)
- **AGB-Checkbox** am Checkout automatisch (WooCommerce zeigt sie, da AGB als Terms-Page gesetzt)
- **Kein WooCommerce Germanized** — Rechtskonformität wird nativ + per mu-Plugin gelöst. (Grundpreise/PAngV bei Digital-Produkten nicht pflichtig.)
- **Rechnungen** kommen nicht mehr aus einem WordPress-Plugin, sondern aus dem externen Rechnungsdienst (eigenes Plugin je Shop, wird separat angebunden).
- **Payment Gateways** automatisch installiert + aktiviert (API-Keys je Shop manuell): Mollie, PayPal Payments, Stripe, Amazon Pay
- **E-Mail-Marketing** (Newsletter, Warenkorbabbruch, Nachkauf-Mails) übernimmt der externe Newsletter-Dienst über sein eigenes Plugin, kein FunnelKit mehr.
- **Weitere Pro-Plugins aus dem Bucket** (je Shop, Lizenz von Hand): Advanced Database Cleaner Premium, Permalink Manager Pro, HappyFiles Pro (Medienordner) und `tp-byok-bridge` (eigene AI-Übersetzungs-Engines für TranslatePress, braucht dessen Free-Basis). GP Premium liegt zwar im Bucket, wird aber nicht installiert: Es braucht das GeneratePress-Theme als aktives Theme.
- **Produktfeeds + Tracking (Lean-Architektur)** — ein Feed-Tool, ein Pixel-Tool:
  - **Product Feed Manager** (`best-woocommerce-feed`, Free) — erzeugt **alle** Kataloge/Feeds: Google (Content-API-Auto-Sync), Meta, TikTok, Pinterest, Bing Shopping, Idealo/Preisvergleiche. 24h-Schedule, Custom Fields, Varianten als Zeilen (Limit 200 Produkte/Feed → Pro-Lizenz manuell auf großen Shops)
  - **Pixel Manager** (`woocommerce-google-adwords-conversion-tracking-tag`, Free + `pixel-manager-pro.zip`) — **ein** Pixel-Tool für alle Ad-Plattformen (Google Ads, Meta, TikTok, Pinterest, Bing) + Server-Side CAPI. Ersetzt Google Tag Manager. Consent-gated über FAZ.
  - **Analytics = Matomo** via SEOpress-Modul (cookieless, consent-frei) **plus GA4** (seit 2026-10-15 über den Pixel Manager; die Measurement-ID trägt `provision-endpoint.sh` ein, FAZ blockt bis zum Opt-in). **Kein GTM.**
  - Keine offiziellen Channel-Plugins (redundant durch PMW+PFM), kein buggy Pinterest-Plugin.

### Aufbewahrungsfristen für Bestellungen (WooCommerce, HPOS)
- **IP und Browserkennung:** `order-ip-purge.sh` leert `ip_address`/`user_agent` und die gleichwertigen Meta-Felder (Order Attribution, Matomo) 120 Tage nach Bestelldatum (Chargeback-Fenster). Die Bestellung bleibt.
- **Anonymisierung:** `order-anonymize.sh` anonymisiert über `WC_Privacy_Erasers`, wenn das Bezugsjahr (jüngstes Datum aus Bestellung, Zahlung, Abschluss, Erstattung, Rechnung) ≤ laufendes Jahr − 9 ist. `--max-year` senkt die Grenze, ohne `--apply` wird nur gezählt. Ausgenommen: Meta `wph_retention_hold`, Bestellungen mit Rechnungsnummer und die IDs in `/etc/wp-hosting/retention-hold-<domain>.txt`. Dazu werden die FSLM-Inhaberfelder dieser Bestellungen geleert.
- Beide schreiben nur Zahlen ins Protokoll (`/var/log/wp-order-retention.log`), nie Personendaten, und überspringen Sites ohne HPOS, solange sie keine Bestellungen haben.
- Wer ein Plugin dranhängen will: Action `wph_order_retention_anonymize( $order_id )` (nur mit `--basend`).

> 📡 **Tracking/Consent-Details + Pro-Shop-Checkliste:** siehe [`docs/tracking-consent.md`](docs/tracking-consent.md)

> ⚠️ Rechtliche Texte müssen manuell befüllt werden. Empfehlung: [IT-Recht Kanzlei](https://www.it-recht-kanzlei.de) (Digital-Paket).
> 💳 Payment Gateways werden nur installiert — API-Keys/Modus konfigurierst du pro Shop in WooCommerce → Zahlungen.
> 📡 **Feed-/Pixel-/Consent-Setup je Shop:** im PFM-GUI je Plattform einen Feed anlegen (Template, Schedule „daily"); im Pixel Manager die Pixel-IDs + CAPI eintragen; in SEOpress Matomo aktivieren (cookieless); FAZ als einzige CMP (Consent Mode v2). Vollständige Schritt-für-Schritt-Checkliste: [`docs/tracking-consent.md`](docs/tracking-consent.md).

---

## Monitoring & Alerts

| Alert | Trigger | Kanal |
|---|---|---|
| 🟡 Disk Warnung | Partition > 80% belegt (Web- und DB-VM) | Slack (stündlich geprüft) |
| 🔴 Disk Kritisch | Partition > 90% belegt (Web- und DB-VM) | Slack (stündlich geprüft) |
| 🟢 Disk OK | Partition wieder < 80% | Slack (Recovery) |
| 🔴 SSL Fehler | Zertifikat läuft in < 2 Tagen ab (Erneuerung fehlgeschlagen) | Slack (alle 6h geprüft) |
| 🟢 SSL OK | Zertifikat nach Fehler erfolgreich erneuert | Slack (Recovery) |
| 🔴 Backup fehlgeschlagen | Datei-Backup (Web-VM) oder MariaDB-Dump (DB-VM) inkl. Remote-Sync | Slack (täglich nach dem Lauf) |
| 🔴 Backup defekt | tar-Integrität oder age-Decrypt fehlgeschlagen | Slack (sonntags 04:00) |
| 🔴 DB-Cleanup mit Fehlern | `db-cleanup.sh --notify` | Slack (sonntags 05:00) |
| 🔴 Key-Rotation / Update mit Fehlern | `rotate-keys.sh`, `rotate-keys-auto.sh` (Cron), `update-wp.sh` | Slack (je Lauf mit Fehler) |
| 🔴 Health-Check | `health-check.sh` findet Probleme (mit `--notify` auch ohne) | Slack (je Lauf) |
| fail2ban | wp-login Brute-Force, xmlrpc, PHP in Uploads | IP-Ban (1h–24h) |

Disk- und SSL-Alerts nutzen state-tracking — kein Spam, nur bei Zustandsänderung; Backup- und Cleanup-Alerts kommen je fehlgeschlagenem Lauf.
Kanal: **Slack Incoming Webhook** (`notify()` aus `/usr/local/lib/wp-hosting-notify.sh`, POST JSON `{text}`).
Die URL kommt aus `SLACK_WEBHOOK_URL` (Setup-Abfrage bzw. `*.conf`) und liegt danach in
`/etc/wp-hosting/slack-webhook.txt` (600). Ohne URL ist `notify()` ein No-Op, die Alerts bleiben lokal im Log.

---

## Backup

### WordPress-Dateien (Web-VM)
- Täglich 02:00: `wp-content/` als `.tar.gz` nach `/var/backups/wp-files/`
- **7 Tage Aufbewahrung — lokal UND remote** (rclone sync = Mirror, Remote spiegelt Lokal)
- Remote-Backup ist **Pflicht** (Cloudflare R2, S3 oder SFTP — Setup fragt ab)
- Bandbreiten-Limit: 8 MB/s tagsüber (08–22), unbegrenzt nachts
- Optional: **age-Verschlüsselung** vor Upload (`.tar.gz.age`)

### Datenbank (DB-VM)
- Täglich 02:00: **Pro Datenbank** ein eigener komprimierter SQL-Dump nach `/var/backups/mysql/<dbname>_<datum>.sql.gz`
- **7 Tage Aufbewahrung — lokal UND remote** (rclone sync = Mirror)
- Remote-Backup ist **Pflicht** (R2/S3/SFTP)
- Bandbreiten-Limit wie bei Files-Backup
- Optional: **age-Verschlüsselung** vor Upload (`.sql.gz.age`)
- **Manuelle Backups (`db-backup.sh`)** verwenden denselben Code-Pfad: Encryption + Remote-Mirror identisch zum Auto-Cron, `flock`-Lock auf `/var/lock/mysql-backup.lock` verhindert parallele Läufe

### Bucket-Layout
Empfohlen: **4 Buckets** in derselben R2/S3-Storage:

```
r2:wp-backups/                          ← Web-Datei-Backups (7-Tage-Mirror)
├── <web-vm-1-hostname>/
└── <web-vm-2-hostname>/

r2:db-backups/                          ← Datenbank-Backups (7-Tage-Mirror)
└── <db-vm-hostname>/

r2:wp-plugins/                          ← private/Pro-Plugin-ZIPs
├── blocksy-companion-pro.zip
├── fluentformpro.zip                   ← Fluent Forms Pro (alle Sites)
├── pixel-manager-pro.zip               ← alle Ad-Pixel + Server-Side CAPI (Woo)
├── advanced-database-cleaner-premium.zip ← DB-Bereinigung (Woo)
├── permalink-manager-pro.zip           ← Permalinks (Woo), wird nicht mehr installiert (WPHO-202)
├── happyfiles-pro.zip                  ← Medienordner (Woo)
├── tp-byok-bridge.zip                  ← AI-Übersetzung für TranslatePress (Woo)
└── seopress-pro.zip

r2:wp-themes/                           ← private/Pro-Theme-ZIPs
├── blocksy.zip                         ← Parent-Theme
└── blocksy-child.zip                   ← Child-Theme (für Anpassungen)
```

**Warum 4 Buckets:** Backups haben kurze Retention (7-Tage-Mirror), Plugin/Theme-ZIPs
haben dauerhafte Aufbewahrung. Trennung erleichtert Lifecycle-Rules und
verhindert versehentliches Löschen durch Backup-Sync.

Bei der Setup-Abfrage gibst du alle drei Bucket-Namen einmal ein. ZIPs werden
beim Setup automatisch heruntergeladen:
- Plugins → `/etc/wp-hosting/plugins/`
- Themes → `/etc/wp-hosting/themes/`

**Welche Plugins/Themes werden aktiviert (nur noch Shops, Blogs gibt es seit 2026-11-03 nicht mehr):**

| Plugin/Theme | Shop (woocommerce) |
|---|:---:|
| Blocksy + Child Theme | ✓ |
| Blocksy Companion Pro | ✓ |
| SEOpress Pro | ✓ |
| Redis Object Cache, FluentSMTP, Two Factor, Nginx Helper | ✓ |
| WebP Converter, Antispam Bee, Turnstile, FAZ Cookie Manager | ✓ |
| Fluent Forms + Pro (Formulare) | ✓ |
| **Advanced Database Cleaner Premium, Permalink Manager Pro, HappyFiles Pro** (Pro-ZIPs, Lizenz je Shop) | ✓ |
| **tp-byok-bridge** (AI-Übersetzung für TranslatePress, eigenes Plugin) | ✓ |
| **Payment Gateways** (Mollie, PayPal, Stripe, Amazon Pay) | ✓ |
| **Product Feed Manager** (Free, alle Feeds: Google/Meta/TikTok/Pinterest/Bing/Idealo) | ✓ |
| **Pixel Manager** (Free + Pro-ZIP, alle Ad-Pixel + CAPI, ersetzt GTM) | ✓ |
| WooCommerce | ✓ |

**Plugin-/Theme-Updates:** Nach Upload einer neuen ZIP-Version in den jeweiligen Bucket:
```bash
sudo bash sync-plugins.sh             # Plugins UND Themes synchronisieren
sudo bash sync-plugins.sh --plugins   # nur Plugins
sudo bash sync-plugins.sh --themes    # nur Themes
sudo bash sync-plugins.sh --list      # Inventar (lokal + remote)
```
Bestehende Sites müssen danach manuell mit `wp plugin install ... --force` aktualisiert werden.

### Backup-Verifikation
- Wöchentlich (Sonntag 04:00): `backup-verify.sh` prüft auf der Web-VM Existenz und Größe (die VMs haben nur den öffentlichen age-Schlüssel)
- Slack-Alert bei beschädigten Backups
- Alle Backup-Crons mit `flock` geschützt (kein paralleler Lauf bei langlaufenden Backups)

**Zentrale Entschlüsselungsprüfung** (`verify-backups-central.sh`, auf einem Host mit 1Password-Zugriff):

```bash
./verify-backups-central.sh <web-vm-ip> [<web-vm-ip> …] --db-vm <db-vm-ip> [--notify]
```

- Web-VM: jüngstes Datei-Backup entschlüsseln, tar-Struktur prüfen
- DB-VM: je Datenbank der jüngste Dump: entschlüsseln, `gzip -t`, SQL am Anfang, `-- Dump completed` am Ende; jüngster Lauf älter als `MAX_AGE_H` (Standard 36 h) = Fehler, eine DB ohne Dump im jüngsten Lauf nur Warnung
- Zugriff per ssh als `SSH_USER` (Standard `ubuntu`, Root-Login ist gesperrt), Lesen per `cat`, ohne Leserecht per `sudo -n cat`; entschlüsselte Daten landen nie auf der Platte
- Exit `0` = alles OK, `1` = mindestens eine Prüfung fehlgeschlagen (Alarm), `2` = Aufruf oder Voraussetzung fehlt

Für einen launchd-Job (macOS) braucht das Script in der Umgebung:

| Variable | Zweck |
|----------|-------|
| `PATH` | muss `op`, `age`, `jq` enthalten (z. B. `/opt/homebrew/bin:/usr/bin:/bin`) |
| `OP_SERVICE_ACCOUNT_TOKEN` | Service-Account mit Lesezugriff auf den Vault des age-Schlüssels; aus einer 600-Datei lesen, nicht in die plist schreiben |
| `SLACK_WEBHOOK_URL` | nur mit `--notify`: bei Exit 1 geht eine Zusammenfassung nach Slack; der Wert wird nie ausgegeben und steht nicht in der Prozessliste |
| `SSH_USER`, `MAX_AGE_H` | optional |

Die plist ruft am besten einen kleinen Wrapper auf, der die Werte aus Dateien lädt:

```bash
#!/bin/bash
OP_SERVICE_ACCOUNT_TOKEN=$(cat "$HOME/.config/wp-hosting/op-token") || exit 2
SLACK_WEBHOOK_URL=$(cat "$HOME/.config/wp-hosting/slack-webhook") || exit 2
export OP_SERVICE_ACCOUNT_TOKEN SLACK_WEBHOOK_URL PATH=/opt/homebrew/bin:/usr/bin:/bin
exec /pfad/zu/verify-backups-central.sh <web-vm-ip> --db-vm <db-vm-ip> --notify
```

Der ssh-Key für `SSH_USER` muss ohne Passphrase-Abfrage nutzbar sein (`BatchMode=yes`).

Auf einem Linux-Ops-Host ohne `op` (z. B. per systemd-Timer):

| Variable | Zweck |
|----------|-------|
| `AGE_KEY_FILE` | privater age-Schlüssel als Datei (root, `600`); ersetzt `op`, die Datei wird nur gelesen |
| `SSH_IDENTITY` | ssh-Key-Datei für `SSH_USER` (setzt `-i … -o IdentitiesOnly=yes`) |

```bash
#!/bin/bash
# /usr/local/sbin/wp-verify-backups-run.sh — healthchecks start + Exitcode,
# Ping-URL per stdin an curl (nie in argv)
set -u
set -a; . /etc/wp-verify-backups/env; set +a   # AGE_KEY_FILE, SSH_IDENTITY, HC_URL, VMS, DB_VM (600)
hc() { printf 'url = "%s/%s"\n' "$HC_URL" "$1" | curl -fsS -m 10 -o /dev/null -K - || true; }
hc start
# shellcheck disable=SC2086
/usr/local/sbin/verify-backups-central.sh $VMS --db-vm "$DB_VM"; rc=$?
hc "$rc"; exit "$rc"
```

```ini
# /etc/systemd/system/wp-verify-backups.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/wp-verify-backups-run.sh

# /etc/systemd/system/wp-verify-backups.timer
[Timer]
OnCalendar=Sun *-*-* 06:30:00
Persistent=true
[Install]
WantedBy=timers.target
```

### Pre-Update-Snapshots
- Vor jedem WordPress-Update wird automatisch ein Schnell-Snapshot (Files + DB) angelegt
- Speicherort: `/var/backups/wp-pre-update/<domain>_<timestamp>.{tar.gz,sql.gz}`
- Retention: 5 letzte Snapshots pro Site, spätestens nach 30 Tagen gelöscht (`pre-update-purge.sh`, täglich 03:45; ohne `--apply` Trockenlauf)
- PBS sichert die ganze VM samt Snapshots und Dumps und hält 3 Stände: Fristen in Datenschutztexten immer als Summe rechnen (Dump-Frist + 3 Tage)
- Manueller Restore: `sudo bash restore-wp.sh` → SQL-/Tar-Datei aus diesem Verzeichnis wählen

---

## Zugangsdaten

| Datei | Inhalt |
|---|---|
| `/etc/wp-hosting/config` | VM-Typ, DB-Zugangsdaten, SEOpress-Key (Web-VM) |
| `/etc/wp-hosting/slack-webhook.txt` | Slack Incoming Webhook für Alerts (Web- und DB-VM, optional) |
| `/etc/wp-hosting/db-credentials.txt` | DB-Admin-Zugangsdaten (DB-VM) |
| `/etc/wp-hosting/db-backup.conf` | rclone-Remote-Ziel — geteilt von Auto-Cron + `db-backup.sh` (DB-VM) |
| `/etc/wp-hosting/sites/<domain>.txt` | WP-Admin, DB, Filebrowser, SFTP pro Site |
| `/etc/wp-hosting/deleted/<domain>.<datum>.txt` | Archivierte Zugangsdaten gelöschter Sites |

### Salt-Rotation auf bestehenden VMs nachziehen

Seit `wp-shuffle-salts.sh` rotiert kein Script mehr direkt mit `wp config shuffle-salts`
(das macht die FluentSMTP-Zugangsdaten unlesbar). Auf einer VM, die vor dieser Änderung
eingerichtet wurde, in dieser Reihenfolge:

1. `sudo bash setup-web.sh --config setup-web.conf` aus dem aktuellen Repo — legt
   `wp-shuffle-salts.sh`, `fluentsmtp-keep.php`, `rotate-site-creds.sh` und `set-user-pass.php` ab.
2. `sudo bash rotate-keys.sh` einmal ausführen (eine einzelne Site zu wählen genügt). Erst dieser Lauf schreibt
   `/usr/local/bin/rotate-keys-auto.sh` neu; bis dahin ruft der bestehende Cron die alte
   Fassung auf, die direkt `shuffle-salts` nutzt.

Ohne Schritt 1 verweigert `rotate-keys.sh` die Rotation, statt SMTP zu brechen.

### Site-Zugangsdaten rotieren

Bei Verdacht auf ein Leck alle Zugangsdaten einer Site neu setzen. Beide Scripts lesen die neuen
Werte **nur per stdin** (nie als Argument, nie im Klartext ausgegeben, nur gekürzte SHA256 zum
Abgleich) und bieten `--dry-run`. Reihenfolge:

1. **Passwort-Manager zuerst:** neue Werte erzeugen und dort speichern (WP-Admin 28, DB 32,
   Filebrowser 20, SFTP 20 Zeichen, nur `A-Za-z0-9`). Erst danach etwas ändern.
2. **Datenbank-VM:** `rotate-db-user-pass.sh <db-user> <web-vm-host>` mit dem DB-Passwort als einziger
   stdin-Zeile. Prüft, dass genau dieser User@Host existiert, setzt das Passwort ohne General-/Binlog
   und belegt das Ergebnis per Hash-Vergleich.
3. **Web-VM:** `rotate-site-creds.sh <domain>` mit den vier Werten als stdin-Zeilen (Admin, DB,
   Filebrowser, SFTP). Trägt das DB-Passwort in `wp-config.php` ein und prüft die Verbindung —
   deshalb nach Schritt 2. Danach Admin-Passwort, Filebrowser, SFTP, Site-Datei, Sessions und Salts
   (über `wp-shuffle-salts.sh`, FluentSMTP bleibt lesbar), zum Schluss Admins, Application Passwords
   und Checksummen zur Kontrolle.

Werte nie über `ssh host "cmd <wert>"` übergeben, sondern als stdin der ssh-Verbindung.

**Bekannte Grenze Filebrowser:** Die Filebrowser-CLI nimmt ein Passwort nur als Argument
(`--password`, kein stdin, keine Umgebungsvariable); es ist für die Laufzeit des Aufrufs (< 1 s)
in der Prozessliste sichtbar. `rotate-site-creds.sh` setzt das Passwort deshalb über die lokale
Filebrowser-API (Body per stdin, Admin-Token in einer Datei auf tmpfs) und fällt nur dann auf die
CLI zurück, wenn der Dienst nicht läuft oder `FB_ADMIN_PASS` nicht in `/etc/wp-hosting/config`
steht. Die Neuanlage in `install-wp.sh`, `clone-site.sh` und `migrate-wp.sh` nutzt weiter die CLI.
Beide Scripts enden mit Exit ≠ 0 und einer Liste, wenn ein Teilschritt scheitert; in die
Site-Datei kommen nur Werte, deren Setzen belegt ist.

---

## SFTP-Zugang pro Site

```
Host:     <Web-VM-IP>
Port:     22
User:     wp_domain_com
Passwort: <aus /etc/wp-hosting/sites/domain.txt>
Pfad:     /site  (entspricht /var/www/domain.com)
```

Chroot-Jail — kein Zugriff auf andere Sites möglich.

---

## Maintenance Mode

```bash
sudo bash maintenance.sh
```

- Zeigt alle Sites mit Status `[LIVE]` oder `[MAINTENANCE]`
- Besucher sehen auf jedem Pfad eine Platzhalterseite mit HTTP 503, `Retry-After` und `noindex`,
  ohne Tracker, mit Links auf Impressum, Datenschutz und Kontakt
- Mit HTTP 200 erreichbar: `/robots.txt`, Impressum (Seite `impressum`), Datenschutz (in WordPress
  gewählte Datenschutzseite) und `/kontakt/` (feste Angabe `support@<domain>`). Seiten mit
  Platzhaltertext (`[… einfügen]`) werden weder verlinkt noch ausgeliefert
- wp-login.php bleibt immer erreichbar
- Uptime-Monitor im Wartungsmodus auf Status 503 plus Stichwort „Gleich geht's los“ stellen,
  beim Go-Live zurück auf 200. Wird der Monitor per 66uptime-API angelegt, „Noch schrauben wir hier“ nehmen:
  die API speichert den Apostroph als `&#39;`, das Stichwort träfe nie
- Admins können sich einloggen und normal arbeiten
- Neue Sites starten automatisch im Maintenance Mode

---

## Cache-Leerung je Site

nginx cacht Seiten eine Stunde (FastCGI-Cache, eine Zone für alle Sites). Der Cache gehört
`www-data` (Dateien 0600, Ordner 0700), PHP läuft je Site als eigener User — WordPress kann
ihn also nicht selbst leeren, und der Purge des Plugins Nginx Helper ist deshalb aus.

Stattdessen:

1. Das mu-plugin `cache-purge-marker.php` legt bei Inhaltsänderungen (Beiträge, Seiten,
   Produkte, Lagerbestand, Kommentare, Menüs, Widgets, Customizer, Theme) am Ende des Requests
   einmal `/var/lib/wp-cache-purge/<domain>/purge` an. Bestellungen und Revisionen zählen nicht.
2. Je Site beobachtet `wp-cache-purge@<domain>.path` (systemd, `PathExists`) diesen Marker und startet
   `wp-cache-purge.service` als root. Kein `PathExistsGlob` auf `…/*/purge`: einen Platzhalter im
   Ordnerteil beobachtet systemd nicht per inotify, er greift nur beim Start der Unit.
3. `/usr/local/sbin/wp-cache-purge.sh` nimmt aus dem Marker nur seine Existenz: Domain =
   Ordnername (Regex), Site-Datei `/etc/wp-hosting/sites/<domain>.txt` muss existieren, der Ordner
   muss dem `System-User:` daraus gehören, Marker und Ordner dürfen keine Symlinks sein. Dann
   löscht es die Cache-Einträge genau dieser Domain (mit/ohne `www.`; gewertet wird nur die erste
   `KEY:`-Zeile jeder Cache-Datei), dieselbe Logik wie `maintenance.sh` (`cache-purge-lib.sh`).
   Jeder Marker wird in jedem Fall entfernt (vorher setzt root den Spool-Ordner auf 0700, damit
   ein Sticky-Bit des Site-Users nicht stört); lässt er sich trotzdem nicht entfernen, wandert der
   Ordner nach `/var/lib/wp-cache-purge/.quarantine-<domain>-<zeit>` und die Site hat bis zur
   Prüfung keinen Purge. Exit immer 0.
4. Path-Units ohne Grenze (`TriggerLimitIntervalSec=0`), der Dienst mit großzügiger Startgrenze
   (120 in 60 s, die Rate begrenzt er selbst mit 1 s Pause je Lauf). `wp-cache-purge-watchdog.timer`
   (`wp-cache-purge.sh --watchdog`) startet alle 5 Minuten für jeden gültigen Spool-Ordner die
   Instanz, falls sie nicht aktiv ist, und setzt einen Fehlerzustand zurück (Meldung im Journal).

| Ort | Besitzer | Rechte | Angelegt von |
|-----|----------|--------|--------------|
| `/var/lib/wp-cache-purge/` | root | 0755 | `setup-web.sh` |
| `/var/lib/wp-cache-purge/<domain>/` | Site-User | 0700 | `install-wp.sh`, `clone-site.sh`, `migrate-wp.sh` (entfernt: `delete-wp.sh`) |
| `wp-content/mu-plugins/cache-purge-marker.php` | Site-User | 0640 | dieselben, Vorlage `/usr/local/lib/wp-hosting/` |

Prüfen: `journalctl -t wp-cache-purge -n 20` zeigt je Lauf Domain und Anzahl bzw. den Grund
einer Ablehnung; `systemctl list-units 'wp-cache-purge@*' wp-cache-purge-watchdog.timer`.
PHP muss den Spool schreiben können: ein `open_basedir` im FPM-Pool müsste
`/var/lib/wp-cache-purge/<domain>` enthalten (die Scripts setzen keinen). Der Dienst darf nur unter
`/var/cache/nginx` und `/var/lib/wp-cache-purge` schreiben — wer `fastcgi_cache_path` woanders
hinlegt, muss `ReadWritePaths` in der Unit anpassen.

---

## Voraussetzungen

- Proxmox VE 8.x oder 9.x
- Caddy (SSL-Terminierung)
- Cloudflare (empfohlen, für Real-IP-Header)
- VMs können sich gegenseitig per IP erreichen
- Für Alerts (optional): Slack Incoming Webhook URL (`https://hooks.slack.com/services/…`)

---

## Lizenz & Haftungsausschluss

Veröffentlicht unter der **MIT-Lizenz** — siehe [`LICENSE`](LICENSE). Nutzung auf eigene Verantwortung.

> ⚠️ **Hinweis:** Diese Scripts richten Server produktiv ein, ändern Firewall-/Nginx-/DB-Konfiguration
> und legen Cronjobs an. Vor dem Einsatz auf Produktivsystemen **auf einer Wegwerf-VM testen**.
> Die im Repo enthaltenen IPs (`192.168.1.x`) sind Platzhalter-Defaults und werden bei der Einrichtung
> abgefragt — keine echten Hosts. Pro/Premium-Plugin-ZIPs (SEOpress Pro, Blocksy Pro, Wow-Suite,
> Pixel Manager Pro etc.) sind **nicht** Teil des Repos; sie werden zur Laufzeit aus einem privaten
> Object-Storage-Bucket nachgeladen und erfordern eigene Lizenzen.
