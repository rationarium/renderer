use strict;
use warnings;

use File::Path qw(make_path);
use Test::More;

# Render.pm uses -async_await which requires Future::AsyncAwait.
BEGIN {
	eval { require Future::AsyncAwait; 1; }
		or plan skip_all => 'Future::AsyncAwait not available — skipping render_failed tests';
}

use Crypt::JWT qw(encode_jwt decode_jwt);
use Mojo::JSON qw(decode_json);
use Mojo::Server::Daemon;
use Mojolicious;
use Test::Mojo;

use lib 't/lib';
use TestHelper qw(launch_verdict stage_fixture_problems);

# A render that failed is not an attempt (LTW-111): it posts no grade, offers no
# submit button, and tells the embedder. PG catches most failures itself and
# returns a normal-looking object with a score of 0, so each case here is a
# subprocess that completed.

$ENV{problemJWTsecret} //= 'test-problem-secret';
$ENV{webworkJWTsecret} //= 'test-session-secret';
$ENV{CONTENT_ADDRESSED} = 1;
$ENV{RENDER_TIMEOUT}    = 2;
delete $ENV{OPL_API_URL};
delete $ENV{STRICT_JWT};

my $t           = Test::Mojo->new('Renderer');
my $render_root = $ENV{RENDER_ROOT};
make_path("$render_root/private", "$render_root/logs");
unless (-f "$render_root/logs/resource_usage.log") {
	open my $fh, '>>', "$render_root/logs/resource_usage.log" or die $!;
	close $fh;
}

# A real answer URL, so "nothing was posted" is observed on the wire.
my @posted;
my $lms = Mojolicious->new;
$lms->log->level('fatal');
$lms->routes->post('/answer')
	->to(cb => sub { my $c = shift; push @posted, $c->req->body; $c->render(json => { message => 'saved' }) });
my $daemon     = Mojo::Server::Daemon->new(app => $lms, listen => ['http://127.0.0.1'], silent => 1)->start;
my $answer_url = 'http://127.0.0.1:' . $daemon->ports->[0] . '/answer';

my $load = 'DOCUMENT(); loadMacros("PGstandard.pl", "MathObjects.pl", "PGML.pl"); $ans = Real(5);' . "\n";
my $body = "\nBEGIN_PGML\nWhat is it? [_]{\$ans}\nEND_PGML\n";
my $end  = "ENDDOCUMENT();\n";

my %failed = (
	'dies'                => $load . $body . 'die "broken";' . $end,
	'syntax error'        => $load . '$x = (1 + ;' . $body . $end,
	'never ends'          => $load . 'while (1) { $x++ }' . $body . $end,
	'missing ENDDOCUMENT' => $load . $body,
);
my %rendered = (
	'clean'      => $load . $body . $end,
	'warns'      => $load . 'warn "careful";' . $body . $end,
	'empty body' => $load . $end,
);

my %hash_of = map { my $name = $_; $name => 'sha256:ltw111' . ($name =~ s/\W//gr) } keys %failed, keys %rendered;
stage_fixture_problems(map { ($hash_of{$_} => $failed{$_} // $rendered{$_}) } keys %hash_of);

sub problem_lane {
	my ($name, %form) = @_;
	my $jwt = encode_jwt(
		payload => {
			aud     => $ENV{SITE_HOST},
			webwork => {
				problemSource => $failed{$name} // $rendered{$name},
				problemSeed   => 1,
				JWTanswerURL  => $answer_url,
			},
		},
		key => $ENV{problemJWTsecret},
		alg => 'HS256',
	);
	return { problemJWT => $jwt, %form };
}

sub challenge_lane {
	my ($name, %form) = @_;
	my $jwt = encode_jwt(
		payload => {
			aud                => $ENV{SITE_HOST},
			iss                => 'https://ww3.example.edu',
			version            => '1',
			play_id            => '11111111-1111-1111-1111-111111111111',
			challenge_id       => 'sha256:abcdef',
			chain_student_id   => 'cafebabe',
			shape              => 'closed',
			problems           => [ { position => 0, pg_hash => $hash_of{$name}, seed => 1 } ],
			mode               => { selection    => 'student_picks' },
			render_permissions => { isInstructor => 0 },
			answer_url         => $answer_url,
		},
		key => $ENV{problemJWTsecret},
		alg => 'HS256',
	);
	return { challengeJWT => $jwt, verdict_signed => launch_verdict(), position => 0, %form };
}

my %lane   = (problem    => \&problem_lane, challenge => \&challenge_lane);
my %submit = (AnSwEr0001 => 5, submitAnswers => 1);

for my $lane (sort keys %lane) {
	for my $name (sort keys %failed) {
		subtest "$lane lane, $name: submit is not graded" => sub {
			@posted = ();
			$t->post_ok('/render-api', form => $lane{$lane}->($name, %submit))->status_is(200);
			is(scalar @posted, 0, 'nothing is posted to the answer URL');
			$t->element_exists('html[data-render-error="1"]', 'the embedder is told the render failed')
				->element_exists_not('input[name="submitAnswers"]', 'no submit button')
				->element_exists_not('#problem-result-score',       'no score is broadcast')
				->element_exists('#render-failed[role="alert"]', 'the student is told');

			my $status = decode_json($t->tx->res->dom->at('#JWTanswerURLstatus')->{value} // '{}');
			cmp_ok($status->{status}, '>=', 300, 'the submit is reported as unsuccessful');
			like($status->{message}, qr/not submitted/, 'with a message the embedder can show');
		};
	}

	for my $name (sort keys %rendered) {
		subtest "$lane lane, $name: submit is graded" => sub {
			@posted = ();
			$t->post_ok('/render-api', form => $lane{$lane}->($name, %submit))->status_is(200);
			is(scalar @posted, 1, 'the grade is posted');
			$t->element_exists_not('html[data-render-error]')
				->element_exists('input[name="submitAnswers"]')
				->element_exists_not('#render-failed');
		};
	}
}

subtest 'a failed load reports the failure and no submit status' => sub {
	for my $name (sort keys %failed) {
		$t->post_ok('/render-api', form => problem_lane($name))
			->status_is(200)
			->element_exists('html[data-render-error="1"]', $name)
			->element_exists_not('input[name="submitAnswers"]')
			->element_exists_not('#JWTanswerURLstatus');
	}
};

# An embedder restores a student from the last session it saved. A failed render
# has no answers in it, so its session must not replace the good one.
subtest 'problem lane: the last good session survives a failed submit' => sub {
	my $source = $load . 'die "broken" if ($inputs_ref->{AnSwEr0001} // "") eq "7";' . $body . $end;
	local $rendered{'fails on 7'} = $source;

	$t->post_ok('/render-api', form => problem_lane('fails on 7', AnSwEr0001 => 3, submitAnswers => 1));
	my $good = $t->tx->res->dom->at('#sessionJWT')->{value};

	$t->post_ok('/render-api',
		form => problem_lane('fails on 7', sessionJWT => $good, AnSwEr0001 => 7, submitAnswers => 1))
		->element_exists('html[data-render-error="1"]')
		->element_exists_not('#sessionJWT', 'the failed render mints no session');

	$t->get_ok('/render-api', form => problem_lane('fails on 7', sessionJWT => $good))
		->element_exists('input[name="submitAnswers"]',         'reloading brings back the submit button')
		->element_exists('input[name="AnSwEr0001"][value="3"]', 'and the last answer');
};

# A play's session is navigation across its problems, so one broken problem must
# not cost the student the others.
subtest 'challenge lane: a failed problem keeps the play session' => sub {
	$t->post_ok('/render-api', form => challenge_lane('dies'))->element_exists('#sessionJWT');
	my $session = decode_jwt(token => $t->tx->res->dom->at('#sessionJWT')->{value}, key => $ENV{webworkJWTsecret});
	is_deeply($session->{state}{next_available}, [ 0, 1, 2 ], 'the other positions are still available');
};

subtest 'telemetry: a failed submit is an errored render, not an interaction' => sub {
	my (@renders, @interactions);
	no warnings qw(redefine once);
	local *Renderer::Telemetry::record_render      = sub { push @renders,      {@_} };
	local *Renderer::Telemetry::record_interaction = sub { push @interactions, {@_} };

	$t->post_ok('/render-api', form => challenge_lane('missing ENDDOCUMENT', %submit));
	is($renders[0]{errors},  1, 'counted as an error');
	is(scalar @interactions, 0, 'no interaction recorded');
};

done_testing();
