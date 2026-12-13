<?php
/**
 * Plugin Name: Cache-Purge-Marker
 * Description: Legt bei Inhaltsänderungen einen Marker, auf den der Root-Dienst wp-cache-purge
 *              den FastCGI-Cache dieser Domain leert (WHS-26). Einmal je Request, am Ende.
 *
 * Der Marker ist nur ein Signal: Der Dienst liest weder Inhalt noch Pfade daraus, er nimmt die
 * Domain aus dem Ordnernamen und prüft sie gegen die Site-Liste und den Ordnerbesitzer.
 * Fehlt der Ordner (Site ohne Spool), passiert nichts.
 *
 * Quelle: wp-hosting-scripts/cache-purge-marker.php, installiert nach
 * /usr/local/lib/wp-hosting/cache-purge-marker.php und je Site nach wp-content/mu-plugins/.
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

/** Merkt den Purge für das Request-Ende vor. */
function wph_cpm_request() {
	static $queued = false;
	if ( $queued ) {
		return;
	}
	$queued = true;
	add_action( 'shutdown', 'wph_cpm_touch', 0 );
}

/** Legt den Marker (einmal je Request). */
function wph_cpm_touch() {
	$host = strtolower( (string) wp_parse_url( home_url(), PHP_URL_HOST ) );
	if ( 0 === strpos( $host, 'www.' ) ) {
		$host = substr( $host, 4 );
	}
	if ( ! preg_match( '/^[a-z0-9][a-z0-9.-]*$/', $host ) || false !== strpos( $host, '..' ) ) {
		return;
	}
	$dir = '/var/lib/wp-cache-purge/' . $host;
	if ( @is_dir( $dir ) ) { // phpcs:ignore WordPress.PHP.NoSilencedErrors
		@touch( $dir . '/purge' ); // phpcs:ignore WordPress.PHP.NoSilencedErrors
	}
}

/** Nur Inhalte, die im Frontend erscheinen können (keine Bestellungen, Revisionen, Menüposten). */
function wph_cpm_post_relevant( $post ) {
	$post = get_post( $post );
	if ( ! $post ) {
		return false;
	}
	if ( wp_is_post_revision( $post ) || wp_is_post_autosave( $post ) || 'auto-draft' === $post->post_status ) {
		return false;
	}
	return is_post_type_viewable( $post->post_type );
}

add_action(
	'save_post',
	function ( $post_id, $post ) {
		if ( defined( 'DOING_AUTOSAVE' ) && DOING_AUTOSAVE ) {
			return;
		}
		if ( wph_cpm_post_relevant( $post ) ) {
			wph_cpm_request();
		}
	},
	10,
	2
);

add_action(
	'transition_post_status',
	function ( $new_status, $old_status, $post ) {
		if ( $new_status !== $old_status && ( 'publish' === $new_status || 'publish' === $old_status )
			&& wph_cpm_post_relevant( $post ) ) {
			wph_cpm_request();
		}
	},
	10,
	3
);

foreach ( array( 'deleted_post', 'trashed_post' ) as $wph_cpm_hook ) {
	add_action(
		$wph_cpm_hook,
		function ( $post_id ) {
			// deleted_post: Beitrag ist schon weg — Typ steht dann nicht mehr fest, im Zweifel leeren
			$type = get_post_type( $post_id );
			if ( false === $type || is_post_type_viewable( $type ) ) {
				wph_cpm_request();
			}
		}
	);
}

add_action(
	'comment_post',
	function ( $comment_id, $approved ) {
		if ( 1 === $approved || '1' === $approved ) {
			wph_cpm_request();
		}
	},
	10,
	2
);

foreach ( array(
	'wp_set_comment_status',
	'edit_comment',
	'edited_term',
	'wp_update_nav_menu',
	'customize_save_after',
	'switch_theme',
	'update_option_sidebars_widgets',
	'woocommerce_update_product',
	'woocommerce_product_set_stock',
	'woocommerce_variation_set_stock',
) as $wph_cpm_hook ) {
	add_action( $wph_cpm_hook, 'wph_cpm_request' );
}
unset( $wph_cpm_hook );
