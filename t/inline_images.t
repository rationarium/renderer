use strict;
use warnings;

use Test::More;
use Mojo::DOM;
use Mojo::File qw(path tempdir);
use Mojo::Util qw(b64_decode);

use Renderer::InlineImages;

my $tmp = tempdir;
$tmp->child('images')->make_path;

# A generated file under the temp directory, and the src PG gives it.
sub generated {
	my ($name, $bytes) = @_;
	$tmp->child('images', $name)->spew($bytes);
	return "pg_files/tmp/images/$name";
}

sub decoded {
	my ($src) = @_;
	my ($mime, $b64) = $src =~ m{^data:([^;]+);base64,(.*)$}s or return;
	return ($mime, b64_decode($b64));
}

my $PNG = "\x89PNG\r\n\x1a\n" . ("\x00\xff" x 500);
my $SVG = qq{<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><circle r="4"/></svg>};

subtest 'generated images carry their own bytes, typed by extension' => sub {
	my $png  = generated('a___1.png', $PNG);
	my $svg  = generated('a___2.svg', $SVG);
	my $html = qq{<p><img src="$png" alt="Figure for this problem"><img src="/$svg" width="300"></p>};
	my ($out, $counts) = Renderer::InlineImages::inline_html($html, "$tmp");

	my @imgs = Mojo::DOM->new($out)->find('img')->each;
	is_deeply([ decoded($imgs[0]->attr('src')) ], [ 'image/png',     $PNG ], 'png decodes to the file');
	is_deeply([ decoded($imgs[1]->attr('src')) ], [ 'image/svg+xml', $SVG ], 'svg decodes to the file');
	is($imgs[0]->attr('alt'),    'Figure for this problem',   'other attributes kept');
	is($imgs[1]->attr('width'),  '300',                       'other attributes kept');
	is($counts->{inlined},       2,                           'both counted');
	is($counts->{inlined_bytes}, length($PNG) + length($SVG), 'bytes counted');
};

subtest 'a link to the same file is removed; other links stay' => sub {
	my $same  = generated('b___1.png', $PNG);
	my $other = generated('b___2.png', $PNG);
	my $html =
		qq{<a href="$same"><img src="$same"></a>}
		. qq{<a href="$other-large.png"><img src="$other"></a>}
		. qq{<a href="https://example.edu/page"><img src="$same"></a>};
	my ($out) = Renderer::InlineImages::inline_html($html, "$tmp");

	my $dom = Mojo::DOM->new($out);
	is($dom->find('img')->size, 3, 'every image kept');
	is_deeply(
		[ map { $_->attr('href') } $dom->find('a')->each ],
		[ "$other-large.png", 'https://example.edu/page' ],
		'only the same-file link removed'
	);
	ok(!(grep { $_->attr('src') !~ /^data:/ } $dom->find('img')->each), 'every image inlined');
};

subtest 'missing and over-cap files keep their src and are counted' => sub {
	my $big  = generated('c___big.png', 'x' x (Renderer::InlineImages::MAX_BYTES + 1));
	my $cap  = generated('c___cap.png', 'x' x Renderer::InlineImages::MAX_BYTES);
	my $gone = 'pg_files/tmp/images/c___gone.png';
	my $html = qq{<img src="$big"><img src="$gone"><img src="$cap">};
	my ($out, $counts) = Renderer::InlineImages::inline_html($html, "$tmp");

	my @src = map { $_->attr('src') } Mojo::DOM->new($out)->find('img')->each;
	is($src[0], $big,  'over-cap src kept');
	is($src[1], $gone, 'missing src kept');
	like($src[2], qr/^data:image\/png;base64,/, 'a file exactly at the cap is inlined');
	is_deeply($counts,
		{ inlined => 1, inlined_bytes => Renderer::InlineImages::MAX_BYTES, over_cap => 1, missing => 1 },
		'counts');
};

subtest 'only files under the temp directory are read' => sub {
	$tmp->child('secret.png')->spew($PNG);
	$tmp->child('images', 'notes.txt')->spew('text');
	my @srcs = (
		'pg_files/tmp/images/../secret.png',
		'pg_files/tmp/./secret.png',
		'pg_files/tmp//secret.png',
		'pg_files/tmp/images/notes.txt',
		'pg_files/tmp/images/a___1.png?x=1',
		'https://opl.example.edu/api/resources/sha256:' . ('a' x 64) . '.png',
		'https://example.edu/pg_files/tmp/images/a___1.png',
		'pg_files/images/a___1.png',
		'data:image/png;base64,AAAA',
	);
	my $html = join '', map {qq{<img src="$_">}} @srcs;
	my ($out, $counts) = Renderer::InlineImages::inline_html($html, "$tmp");

	is($out, $html, 'output is the input, byte for byte');
	is_deeply($counts, { inlined => 0, inlined_bytes => 0, over_cap => 0, missing => 0 }, 'nothing counted');
};

subtest 'empty and image-free bodies pass through' => sub {
	for my $html (undef, '', '<p>No images, but pg_files/tmp/ in the text.</p>') {
		my ($out) = Renderer::InlineImages::inline_html($html, "$tmp");
		is($out, $html, 'unchanged');
	}
};

# A problem body captured from a real library render (MathJax, answer inputs, tables, entities)
# with generated imageRow images. Inlining re-serialises the DOM, so the bytes outside the
# rewritten src values are the invariant.
subtest 'real render body: only the src values differ, byte for byte' => sub {
	my $html = path(__FILE__)->sibling('fixtures', 'alt_text', 'generated-image-row.html')->slurp;
	my @src  = $html =~ /<img\b[^>]*\bsrc="(pg_files\/tmp\/[^"]+)"/g;
	ok(@src > 0, 'fixture carries generated images');
	my %bytes = map { $_ => "$PNG $_" } @src;
	$tmp->child($_ =~ s{^pg_files/tmp/}{}r)->spew($bytes{$_}) for @src;

	my ($out, $counts) = Renderer::InlineImages::inline_html($html, "$tmp");
	is($counts->{inlined}, scalar @src, 'every generated image inlined');

	my @got = map { [ decoded($_->attr('src')) ]->[1] } Mojo::DOM->new($out)->find('img')->each;
	is_deeply(\@got, [ map { $bytes{$_} } @src ], 'each image carries its own file, in order');

	my $i = 0;
	(my $restored = $out) =~ s{src="data:[^"]*"}{'src="' . $src[ $i++ ] . '"'}ge;
	ok($restored eq $html, 'output with the original src values restored is byte-identical to the input');
};

done_testing();
