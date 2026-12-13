<?php
/**
 * FluentSMTP-Zugangsdaten ueber eine Salt-Rotation retten (WPHO-31, WPHO-66).
 *
 * FluentSMTP verschluesselt Passwoerter und API-Keys der Verbindungen mit LOGGED_IN_KEY und
 * LOGGED_IN_SALT aus wp-config.php (fluentMailEncryptDecrypt, ausser FLUENTMAIL_ENCRYPT_KEY/
 * _SALT sind gesetzt). Nach `wp config shuffle-salts` entschluesseln sie zu false, der
 * Versand scheitert. Deshalb: vorher entschluesselt sichern, nachher mit den neuen Salts
 * neu speichern. Aufruf nur ueber wp-shuffle-salts.sh.
 *
 *   FSMTP_KEEP=export  wp eval-file fluentsmtp-keep.php > datei
 *       Schreibt eine Zeile "FSMTP-KEEP:<base64(json)>" nach STDOUT (der Aufrufer filtert
 *       sie in eine Datei mit umask 077), Status nach STDERR.
 *   FSMTP_KEEP=import  wp eval-file fluentsmtp-keep.php < datei
 *       Liest diese Zeile von STDIN, speichert ueber fluentMailSetSettings() (verschluesselt
 *       mit den jetzt gueltigen Salts) und prueft den Rueckweg.
 *
 * Gibt NIE Werte aus, nur Anzahlen. Exit != 0 bei jedem Zweifel.
 */

$mode = getenv('FSMTP_KEEP');
$err  = function ($msg) { fwrite(STDERR, "fluentsmtp-keep: FEHLER: $msg\n"); exit(1); };
$say  = function ($msg) { fwrite(STDERR, "FluentSMTP: $msg\n"); };

if (!function_exists('fluentMailGetSettings') || !function_exists('fluentMailSetSettings')) {
    $err('FluentSMTP nicht geladen (fluentMailGetSettings/fluentMailSetSettings fehlen).');
}

// Vergleichsform: Verbindungen ohne sender_name (wird beim Lesen HTML-dekodiert und kann
// sich darum beim Rueckweg formal aendern, ohne dass ein Zugangswert betroffen ist).
$norm = function ($settings) {
    $out = [];
    $conns = (is_array($settings) && isset($settings['connections']) && is_array($settings['connections']))
        ? $settings['connections'] : [];
    foreach ($conns as $k => $c) {
        $ps = isset($c['provider_settings']) && is_array($c['provider_settings']) ? $c['provider_settings'] : [];
        unset($ps['sender_name']);
        ksort($ps);
        $out[$k] = $ps;
    }
    ksort($out);
    return $out;
};

if ($mode === 'export') {
    $raw = get_option('fluentmail-settings');
    if (!$raw) {
        $say('keine Einstellungen gespeichert, nichts zu sichern.');
        echo "FSMTP-KEEP:EMPTY\n";
        exit(0);
    }
    $settings = fluentMailGetSettings([], false);
    $n = 0;
    foreach ($norm($settings) as $ps) {
        $n++;
        foreach ($ps as $v) {
            if ($v === false) {
                // Entschluesselung schon jetzt gescheitert: nichts sichern, nichts rotieren.
                $err('Eine Verbindung laesst sich schon VOR der Rotation nicht entschluesseln — Zugang in FluentSMTP neu setzen, dann erneut rotieren.');
            }
        }
    }
    $json = wp_json_encode($settings);
    if (!is_string($json) || $json === '') {
        $err('Einstellungen nicht serialisierbar.');
    }
    echo 'FSMTP-KEEP:' . base64_encode($json) . "\n"; // phpcs:ignore
    $say("$n Verbindung(en) gesichert.");
    exit(0);
}

if ($mode === 'import') {
    $line = trim((string) stream_get_contents(STDIN));
    if (strpos($line, 'FSMTP-KEEP:') !== 0) {
        $err('Sicherung fehlt oder ist unvollstaendig.');
    }
    $payload = substr($line, strlen('FSMTP-KEEP:'));
    if ($payload === 'EMPTY') {
        $say('0 Verbindungen neu verschluesselt (keine Einstellungen).');
        exit(0);
    }
    $settings = json_decode((string) base64_decode($payload, true), true); // phpcs:ignore
    if (!is_array($settings)) {
        $err('Sicherung nicht lesbar.');
    }
    fluentMailSetSettings($settings);
    $saved = fluentMailGetSettings([], false);
    if ($norm($saved) !== $norm($settings)) {
        $err('Rueckweg-Vergleich nach dem Neu-Speichern fehlgeschlagen.');
    }
    $say(count($norm($settings)) . ' Verbindung(en) neu verschluesselt, Rueckweg geprueft.');
    exit(0);
}

$err('FSMTP_KEEP muss export oder import sein.');
