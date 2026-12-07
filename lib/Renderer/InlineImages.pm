package Renderer::InlineImages;

use strict;
use warnings;

use Mojo::DOM;
use Mojo::File          qw(path);
use Mojo::Util          qw(b64_encode);
use Renderer::Constants qw(TEMP_URL);

# Inline generated images as data URIs.
#
# PG writes generated images (graphs, TikZ, LaTeX images) to the rendering
# process's temporary directory and points <img src> at TEMP_URL. Those files
# exist only on the host that rendered them, so the page carries them instead:
# each <img> whose src names a readable file under TEMP_URL, no larger than
# MAX_BYTES, gets that file as a data URI. An <a> wrapping such an image and
# linking to the same file is removed, keeping the image. Images that are
# missing or over the cap keep their src.
#
# Returns ($html, \%counts). $html is returned byte-identical when nothing was
# inlined; otherwise it is the DOM re-serialised.

use constant MAX_BYTES => 256 * 1024;

my %MIME = (
	png  => 'image/png',
	gif  => 'image/gif',
	jpg  => 'image/jpeg',
	jpeg => 'image/jpeg',
	svg  => 'image/svg+xml',
	webp => 'image/webp',
);

sub inline_html {
	my ($html, $temp_dir) = @_;

	my %counts = (inlined => 0, inlined_bytes => 0, over_cap => 0, missing => 0);
	return ($html, \%counts) unless defined $html && length $html && index($html, TEMP_URL) >= 0;

	my $dom     = Mojo::DOM->new($html);
	my $changed = 0;

	for my $img ($dom->find('img[src]')->each) {
		my $src  = $img->attr('src');
		my $file = _temp_file($src, $temp_dir) or next;

		my $size = -s $file;
		unless (defined $size && -f _ && -r _) {
			$counts{missing}++;
			next;
		}
		if ($size > MAX_BYTES) {
			$counts{over_cap}++;
			next;
		}

		my ($ext) = $file =~ /\.(\w+)$/;
		$img->attr(src => "data:$MIME{lc $ext};base64," . b64_encode(path($file)->slurp, ''));
		$counts{inlined}++;
		$counts{inlined_bytes} += $size;
		$changed = 1;

		my $link = $img->parent;
		$link->strip if $link && $link->tag && $link->tag eq 'a' && ($link->attr('href') // '') eq $src;
	}

	return ($html,           \%counts) unless $changed;
	return ($dom->to_string, \%counts);
}

# The file under $temp_dir that $src names, or undef when $src is not a
# generated image under TEMP_URL.
sub _temp_file {
	my ($src, $temp_dir) = @_;
	my $prefix = TEMP_URL;
	my ($rel) = $src =~ m{^/?\Q$prefix\E([\w.\-/]+)$} or return;
	return if grep { $_ eq '..' || $_ eq '.' || $_ eq '' } split m{/}, $rel;
	my ($ext) = $rel =~ /\.(\w+)$/ or return;
	return unless $MIME{ lc $ext };
	return "$temp_dir/$rel";
}

1;
