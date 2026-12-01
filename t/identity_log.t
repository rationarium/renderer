use strict;
use warnings;

use Test::More;

use MIME::Base64 qw(encode_base64);
use File::Temp   qw(tempdir);
use File::Spec;

# A generated keypair logs its public key; the private key stays in its file.
delete @ENV{qw(IDENTITY_PUBLIC_KEY_B64 IDENTITY_PRIVATE_KEY_B64 LOG_FORMAT)};

my $dir = tempdir(CLEANUP => 1);
my $log = '';
{
	local *STDERR;
	open(STDERR, '>', \$log) or die "Cannot capture STDERR: $!";
	require Renderer::Identity;
	ok(Renderer::Identity::init($dir), 'Identity init generated a keypair');
}

my $key_file = File::Spec->catfile($dir, '.identity', 'ed25519.key');
open(my $fh, '<:raw', $key_file) or die "Cannot read $key_file: $!";
my $private = do { local $/; <$fh> };

is(length $private, 64, 'the private key is on disk');
like($log, qr/generated new keypair/, 'the generation is logged');
like($log, qr/\Q${\ encode_base64(Renderer::Identity::public_key(), '')}\E/, 'the public key is logged');
unlike($log, qr/\Q${\ encode_base64($private, '')}\E/, 'the private key is not logged');
unlike($log, qr/private_key/, 'no private_key line');

done_testing;
