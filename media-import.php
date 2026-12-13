<?php
/**
 * Logo/Favicon aus dem media-R2-Sync in WordPress uebernehmen.
 *
 * Aufruf: wp eval-file media-import.php <logo-pfad-oder-'-'> <favicon-pfad-oder-'-'> [force]
 * "-" als Platzhalter, wenn die jeweilige Datei nicht vorhanden ist.
 * Ohne "force" bleibt ein schon gesetztes Logo/Favicon (gueltiger Anhang) unveraendert,
 * damit ein erneuter Lauf keine doppelten Anhaenge in der Media Library erzeugt.
 *
 * Logo geht auf den WordPress-Standard-Theme-Mod 'custom_logo' (Blocksy nutzt
 * dafuer kein eigenes Feld, sondern die Core-Site-Identity — im Theme-Quellcode
 * verifiziert, nicht angenommen). Favicon geht auf die Core-Option 'site_icon'.
 *
 * Nicht-quadratische Raster-Favicons (png/jpg/webp) werden mit PHP-GD auf 512x512
 * aufgefuellt: transparent, Bild eingepasst und zentriert, als PNG (WPHO-17). WordPress
 * schneidet ein Site-Icon sonst ab oder lehnt es ab. Ohne GD: Warnung, Import unveraendert.
 */
require_once ABSPATH . 'wp-admin/includes/image.php';
require_once ABSPATH . 'wp-admin/includes/file.php';
require_once ABSPATH . 'wp-admin/includes/media.php';

$logo_path    = ( ( $args[0] ?? '-' ) === '-' ) ? '' : $args[0];
$favicon_path = ( ( $args[1] ?? '-' ) === '-' ) ? '' : $args[1];
$force        = ( ( $args[2] ?? '-' ) === 'force' );

function wph_has_attachment( $id ) {
	return $id && 'attachment' === get_post_type( (int) $id );
}

function wph_sideload_image( $path ) {
	if ( empty( $path ) || ! file_exists( $path ) ) {
		return 0;
	}
	if ( preg_match( '/\.svg$/i', $path ) ) {
		// WordPress erlaubt SVG-Uploads standardmaessig nicht (XSS-Risiko bei freien
		// Uploads durch Redakteure). Der Filter gilt nur fuer diesen einen kontrollierten
		// Import aus dem eigenen R2-Bucket, nicht dauerhaft fuer die Media Library.
		add_filter( 'upload_mimes', function ( $mimes ) {
			$mimes['svg'] = 'image/svg+xml';
			return $mimes;
		} );
		add_filter( 'wp_check_filetype_and_ext', function ( $data, $file, $filename ) {
			if ( preg_match( '/\.svg$/i', $filename ) ) {
				$data['ext']  = 'svg';
				$data['type'] = 'image/svg+xml';
			}
			return $data;
		}, 10, 3 );
	}
	$file_array = array(
		'name'     => basename( $path ),
		'tmp_name' => $path,
	);
	$id = media_handle_sideload( $file_array, 0 );
	return is_wp_error( $id ) ? 0 : $id;
}

/**
 * Nicht-quadratisches Rasterbild auf 512x512 auffuellen. Gibt den Pfad einer neuen PNG im
 * Temp-Verzeichnis zurueck oder '' (quadratisch, SVG, kein GD, nicht lesbar). Status nach
 * $GLOBALS['wph_pad_status'] fuer die Ausgabe.
 */
function wph_pad_square( $path, $size = 512 ) {
	$GLOBALS['wph_pad_status'] = '';
	if ( preg_match( '/\.svg$/i', $path ) ) {
		return '';
	}
	$info = @getimagesize( $path );
	if ( ! $info || $info[0] < 1 || $info[1] < 1 ) {
		$GLOBALS['wph_pad_status'] = 'unlesbar';
		return '';
	}
	list( $w, $h ) = $info;
	if ( $w === $h ) {
		return '';
	}
	if ( ! function_exists( 'imagecreatefromstring' ) || ! function_exists( 'imagecreatetruecolor' ) ) {
		$GLOBALS['wph_pad_status'] = "nogd {$w}x{$h}";
		return '';
	}
	$src = @imagecreatefromstring( (string) file_get_contents( $path ) );
	if ( ! $src ) {
		$GLOBALS['wph_pad_status'] = "nogd-format {$w}x{$h}";
		return '';
	}
	$scale = $size / max( $w, $h );
	$nw    = max( 1, (int) round( $w * $scale ) );
	$nh    = max( 1, (int) round( $h * $scale ) );
	$dst   = imagecreatetruecolor( $size, $size );
	imagealphablending( $dst, false );
	imagesavealpha( $dst, true );
	imagefill( $dst, 0, 0, imagecolorallocatealpha( $dst, 0, 0, 0, 127 ) );
	imagealphablending( $dst, true );
	imagecopyresampled( $dst, $src, (int) ( ( $size - $nw ) / 2 ), (int) ( ( $size - $nh ) / 2 ), 0, 0, $nw, $nh, $w, $h );
	$tmp = wp_tempnam( 'favicon-512' );
	$out = preg_replace( '/\.[^.\/]*$/', '', $tmp ) . '.png';
	if ( $out !== $tmp ) {
		@unlink( $tmp );
	}
	$ok = imagepng( $dst, $out );
	if ( ! $ok ) {
		$GLOBALS['wph_pad_status'] = 'schreibfehler';
		return '';
	}
	$GLOBALS['wph_pad_status'] = "ok {$w}x{$h}->{$size}x{$size}";
	return $out;
}

if ( $logo_path && ! $force && wph_has_attachment( get_theme_mod( 'custom_logo' ) ) ) {
	echo "logo=skip\n";
} elseif ( $logo_path ) {
	$logo_id = wph_sideload_image( $logo_path );
	if ( $logo_id ) {
		set_theme_mod( 'custom_logo', $logo_id );
		echo "logo=ok id={$logo_id}\n";
	} else {
		echo "logo=fail\n";
	}
}

if ( $favicon_path && ! $force && wph_has_attachment( get_option( 'site_icon' ) ) ) {
	echo "favicon=skip\n";
} elseif ( $favicon_path ) {
	$padded = wph_pad_square( $favicon_path );
	if ( $GLOBALS['wph_pad_status'] !== '' ) {
		echo 'favicon-pad=' . $GLOBALS['wph_pad_status'] . "\n";
	}
	if ( $padded ) {
		// Name der Quelldatei behalten (Media Library), Inhalt ist die aufgefuellte PNG
		$named = dirname( $padded ) . '/' . preg_replace( '/\.[^.]+$/', '', basename( $favicon_path ) ) . '-512.png';
		$favicon_path = @rename( $padded, $named ) ? $named : $padded;
	}
	$fav_id = wph_sideload_image( $favicon_path );
	if ( $padded && file_exists( $favicon_path ) ) {
		@unlink( $favicon_path ); // Temp-Kopie, falls der Sideload sie nicht verschoben hat
	}
	if ( $fav_id ) {
		update_option( 'site_icon', $fav_id );
		echo "favicon=ok id={$fav_id}\n";
	} else {
		echo "favicon=fail\n";
	}
}

if ( ! $logo_path && ! $favicon_path ) {
	echo "nothing-to-do\n";
}
