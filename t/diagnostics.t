use strict;
use warnings;

use File::Path qw(make_path);
use Test::More;

# Render.pm uses -async_await which requires Future::AsyncAwait.
BEGIN {
	eval { require Future::AsyncAwait; 1; }
		or plan skip_all => 'Future::AsyncAwait not available — skipping diagnostics tests';
}

use Crypt::JWT qw(encode_jwt);
use Test::Mojo;

use lib 't/lib';
use TestHelper qw(launch_verdict stage_fixture_problems);

# Who sees PG's warning and error text (LTW-110). On the play lanes (challenge,
# review) it is released only under the signed `debug` grant; otherwise it is
# absent from the response, not hidden in it. On the problem lane it is always
# sent, and the integrator hides what it wants with hideElements.

$ENV{problemJWTsecret} //= 'test-problem-secret';
$ENV{webworkJWTsecret} //= 'test-session-secret';
$ENV{CONTENT_ADDRESSED} = 1;
delete $ENV{OPL_API_URL};
delete $ENV{STRICT_JWT};
delete $ENV{RENDERER_DEBUG_FORMAT};

my $t           = Test::Mojo->new('Renderer');
my $render_root = $ENV{RENDER_ROOT};
make_path("$render_root/private", "$render_root/logs");
unless (-f "$render_root/logs/resource_usage.log") {
	open my $fh, '>>', "$render_root/logs/resource_usage.log" or die $!;
	close $fh;
}

my $play_id = '11111111-1111-1111-1111-111111111111';
my $load    = 'DOCUMENT(); loadMacros("PGstandard.pl", "MathObjects.pl", "PGML.pl"); $ans = Real(5);' . "\n";
my $body    = "\nBEGIN_PGML\nWhat is it? [_]{\$ans}\nEND_PGML\n";
my $end     = "ENDDOCUMENT();\n";

# Each source carries the marker text DIAG through one channel.
my %source = (
	'warn'               => $load . 'warn "DIAG";' . $body . $end,
	'WARN_MESSAGE'       => $load . 'WARN_MESSAGE("DIAG");' . $body . $end,
	'die'                => $load . $body . 'die "DIAG";' . $end,
	'subprocess failure' => $load . $body . 'install_problem_grader(sub { die "DIAG" });' . $end,
);
my %hash_of = map { my $name = $_; $name => 'sha256:ltw110' . ($name =~ s/\W//gr) } keys %source;
stage_fixture_problems(map { ($hash_of{$_} => $source{$_}) } keys %source);

sub sign {
	my (%claims) = @_;
	return encode_jwt(
		payload => { aud => $ENV{SITE_HOST}, %claims },
		key     => $ENV{problemJWTsecret},
		alg     => 'HS256'
	);
}

sub sidecar { return (revealJWT => sign(play_id => $play_id, grants => [@_], exp => time + 60)) }

my %play_lane = (
	challenge => sub {
		my ($name) = @_;
		return (
			challengeJWT => sign(
				iss                => 'https://ww3.example.edu',
				version            => '1',
				play_id            => $play_id,
				challenge_id       => 'sha256:abcdef',
				chain_student_id   => 'cafebabe',
				shape              => 'closed',
				problems           => [ { position => 0, pg_hash => $hash_of{$name}, seed => 1 } ],
				mode               => { selection => 'student_picks' },
				render_permissions => { showHints => 1 },
				answer_url         => 'http://127.0.0.1:9/answer',
			),
			verdict_signed => launch_verdict(),
			position       => 0,
		);
	},
	review => sub {
		my ($name) = @_;
		return (
			submissionJWT => sign(
				iss               => $ENV{SITE_HOST},
				play_id           => $play_id,
				challenge_id      => 'sha256:abcdef',
				chain_student_id  => 'cafebabe',
				position          => 0,
				pg_hash           => $hash_of{$name},
				seed              => 1,
				submitted_answers => { AnSwEr0001 => '5' },
				part_scores       => [1],
				score             => 1,
				submitted_at      => '2026-05-04T12:00:00Z',
			)
		);
	},
);

for my $lane (sort keys %play_lane) {
	for my $name (sort keys %source) {
		my $status = $name eq 'subprocess failure' ? 500 : 200;

		subtest "$lane lane, $name: withheld from a student" => sub {
			$t->post_ok('/render-api', form => { $play_lane{$lane}->($name) })
				->status_is($status)
				->content_unlike(qr/DIAG/)
				->content_unlike(qr/caught by Translator/)
				->element_exists_not('.Warnings');
		};

		subtest "$lane lane, $name: no unsigned or lesser request releases it" => sub {
			$t->post_ok('/render-api',
				form => { $play_lane{$lane}->($name), view_problem_debugging_info => 1, isInstructor => 1 })
				->content_unlike(qr/DIAG/, 'raw form fields');
			$t->post_ok('/render-api', form => { $play_lane{$lane}->($name), sidecar('reveal') })
				->content_unlike(qr/DIAG/, 'a reveal grant');
		};

		subtest "$lane lane, $name: released under the debug grant" => sub {
			$t->post_ok('/render-api', form => { $play_lane{$lane}->($name), sidecar('debug') })
				->status_is($status)
				->content_like(qr/DIAG/);
		};
	}
}

for my $name (sort keys %source) {
	subtest "problem lane, $name: always sent" => sub {
		for my $claims ({ isInstructor => 1 }, { isInstructor => 0, view_problem_debugging_info => 0 }) {
			$t->post_ok('/render-api',
				form =>
					{ problemJWT => sign(webwork => { problemSource => $source{$name}, problemSeed => 1, %$claims }) })
				->content_like(qr/DIAG/, "isInstructor $claims->{isInstructor}");
		}
	};
}

subtest 'withheld text is logged' => sub {
	my @log;
	my $cb    = $t->app->log->on(message => sub { my ($log, $level, @lines) = @_; push @log, "@lines" });
	my $level = $t->app->log->level;
	$t->app->log->level('info');
	$t->post_ok('/render-api', form => { $play_lane{challenge}->('warn') });
	$t->app->log->level($level);
	$t->app->log->unsubscribe(message => $cb);
	ok((grep {/PG diagnostics withheld.*DIAG/s} @log), 'the operator can read it');
};

subtest 'telemetry counts warn() as a warning' => sub {
	my @renders;
	no warnings qw(redefine once);
	local *Renderer::Telemetry::record_render = sub { push @renders, {@_} };
	$t->post_ok('/render-api', form => { $play_lane{challenge}->('warn') });
	is($renders[0]{warnings}, 1);
};

done_testing();
