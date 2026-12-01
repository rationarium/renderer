package Renderer::Version;
use strict;
use warnings;

use Exporter 'import';
our @EXPORT_OK = qw(pg_version pg_describe pg_sha renderer_version renderer_sha renderer_release);

# PG version: PGcore sets $ENV{PG_VERSION} at module load from lib/PG/VERSION.
# 'unknown' before PGcore is loaded, which shouldn't happen in request paths
# but is defensible as a cold-start value.
sub pg_version { return $ENV{PG_VERSION} // 'unknown' }

# PG checkout identity, baked at build from PG_DESCRIBE and PG_SHA. pg_version names
# only the release; these name the exact commit, hotfixes and local commits included.
sub pg_describe { return _baked($ENV{PG_DESCRIBE}) }
sub pg_sha      { return _baked($ENV{PG_SHA}) }

sub _baked {
	my $v = shift;
	return (defined $v && length $v) ? $v : 'unknown';
}

# Renderer version: no built-in $VERSION; deployments set it via env from
# `git describe` at build (baked). This is the BUILD identity — the exact
# commit — and is what audit, telemetry, and federation registration report as
# the provenance of the running code. Falls back to 'unknown'.
sub renderer_version { return $ENV{VERSION} // 'unknown' }

# Full commit SHA, baked at build from GIT_SHA. `git describe` on an exactly
# tagged commit is the bare tag and names no commit; this always does.
sub renderer_sha {
	my $s = $ENV{GIT_SHA};
	return (defined $s && length $s) ? $s : 'unknown';
}

# Release label (LTC-078): named at promote and injected at runtime via
# RELEASE_VERSION on the task def. Deploy is ecrpromote (retag, no rebuild), so
# the release is NOT known at build and cannot be baked — hence a runtime env,
# not $VERSION. undef until the promote step sets it. Reported on /health only;
# NOT used for audit/telemetry/federation, which want the exact commit.
# Treat empty-string as unset: compose/CFN pass RELEASE_VERSION="" (present but
# empty) when no release is named, and a bare `//` would take "" over the commit.
sub renderer_release {
	my $r = $ENV{RELEASE_VERSION};
	return (defined $r && length $r) ? $r : undef;
}

1;
