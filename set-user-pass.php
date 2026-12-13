<?php
/**
 * Passwort eines WordPress-Users setzen (Teil von rotate-site-creds.sh, WPHO-21).
 * Aufruf: wp eval-file set-user-pass.php  mit ENV WP_ADMIN_LOGIN und WP_NEW_PASS
 * (per sudo --preserve-env, nie argv). Installiert von setup-web.sh nach
 * /usr/local/lib/wp-hosting/ (644). Gibt nie den Wert aus.
 */
$login = getenv('WP_ADMIN_LOGIN'); $pass = getenv('WP_NEW_PASS');
if (!$login || !$pass) { WP_CLI::error('ENV fehlt'); }
$u = get_user_by('login', $login);
if (!$u) { WP_CLI::error('User unbekannt'); }
wp_set_password($pass, $u->ID);
WP_CLI::success('admin-pass gesetzt (ID ' . $u->ID . ')');
