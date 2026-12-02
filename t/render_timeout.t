use strict;
use warnings;

use File::Path qw(make_path);
use Test::More;
use Time::HiRes qw(time);

BEGIN {
	eval { require Future::AsyncAwait; 1; }
		or plan skip_all => 'Future::AsyncAwait not available (Docker-only) — skipping render_timeout tests';
}

use Test::Mojo;

# Loose posture: raw problemSource on the ungrounded lane (STRICT_JWT unset).
$ENV{problemJWTsecret} //= 'test-problem-secret';
$ENV{webworkJWTsecret} //= 'test-session-secret';
$ENV{SITE_HOST}        //= 'https://test.example.com';

my $t           = Test::Mojo->new('Renderer');
my $render_root = $ENV{RENDER_ROOT};
make_path("$render_root/private") unless -d "$render_root/private";
make_path("$render_root/logs")    unless -d "$render_root/logs";

my $loop = <<'PG';
DOCUMENT();
loadMacros("PGstandard.pl", "PGML.pl");
my $n = 0; while (1) { $n++ }
BEGIN_PGML
never reached
END_PGML
ENDDOCUMENT();
PG

subtest 'RENDER_TIMEOUT stops a looping problem with an error page' => sub {
	local $ENV{RENDER_TIMEOUT} = 2;
	my $start = time;
	$t->post_ok('/render-api' => form => { problemSource => $loop, problemSeed => 1 })
		->status_is(200)
		->content_like(qr/data-render-error="1"/, 'the page reports a render error')
		->content_like(qr/Timeout after processing this problem for 2 seconds/, 'the error names the timeout');
	cmp_ok(time - $start, '<', 10, 'the response arrives within the limit');
};

subtest 'a normal problem renders under RENDER_TIMEOUT' => sub {
	local $ENV{RENDER_TIMEOUT} = 2;
	$t->post_ok('/render-api' => form => { problemSource => "DOCUMENT();\nloadMacros('PGstandard.pl','PGML.pl');\nBEGIN_PGML\nHello timeout\nEND_PGML\nENDDOCUMENT();\n", problemSeed => 1 })
		->status_is(200)->content_like(qr/Hello timeout/);
};

done_testing;
