package Plugins::AudioMuseAI::Align;

# Re-align AudioMuse-AI after Lyrion renumbers its library.
#
# AudioMuse-AI knows each Lyrion track by its Lyrion id. "Clear library and
# rescan everything" gives every track a new id, so all of AudioMuse's ids go
# stale: mixes lose songs, and AudioMuse's next analysis takes the whole
# library for new and downloads and fingerprints every track again (hours to
# days on a big library). AudioMuse's "Align music servers" re-matches the
# tracks by their tags and paths in about a minute, without downloading
# anything. This runs it when a scan ends with none of the previous track ids
# left, so nobody has to remember to.
#
# A normal "look for new and changed" scan keeps the ids, so the old and new
# id ranges overlap and nothing is sent.
#
# A new database (library.db deleted, cache folder cleared) starts again at
# id 1, and so did the old one unless it had been wiped before: the ranges
# overlap although the ids now belong to other files. So a few tracks spread
# over the library are remembered too (id and url hash), and the library also
# counts as renumbered when fewer than half of them still have their id.
#
# Lyrion sends 'rescan done' for an aborted or crashed scan as well. Aligning
# a half-built library would leave the rest of it unmatched for good, so
# nothing is compared until a scan has run to its end.

use strict;
use warnings;

use Slim::Control::Request;
use Slim::Music::Import;
use Slim::Schema;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::AudioMuseAI::API;

use constant {
	# Wait after startup before comparing ids, so the server is fully up.
	STARTUP_DELAY => 30,
	# Retry a failed align request this often, this many times in all.
	RETRY_DELAY   => 600,
	MAX_TRIES     => 6,
	# How many tracks to remember for the new-database check.
	SAMPLES       => 16,
};

my $log   = logger('plugin.audiomuseai');
my $prefs = preferences('plugin.audiomuseai');

our $tries = 0;   # (package var so tests can inspect it)

sub init {
	Slim::Control::Request::subscribe(\&_onRescanDone, [['rescan'], ['done']]);
	# A wipe can also happen while Lyrion or this plugin isn't running (or
	# before this version was installed): compare once after startup too.
	Slim::Utils::Timers::setTimer(undef, time() + STARTUP_DELAY, \&_startupCheck);
}

sub shutdown {
	Slim::Control::Request::unsubscribe(\&_onRescanDone);
	Slim::Utils::Timers::killTimers(undef, \&_startupCheck);
	Slim::Utils::Timers::killTimers(undef, \&_align);
}

# [lowest, highest] id of the library's audio tracks, or undef when the
# library is empty or can't be read.
sub trackIdRange {
	my ($min, $max) = eval {
		Slim::Schema->dbh->selectrow_array('SELECT MIN(id), MAX(id) FROM tracks WHERE audio = 1');
	};
	if ($@) {
		$log->warn("Could not read the track id range: $@");
		return;
	}
	return unless defined $min && defined $max;
	return [ $min + 0, $max + 0 ];
}

# True when none of the old ids can still be in use: the new range lies
# wholly above the old one (a wipe keeps counting up) or wholly below it (a
# new database starts again at 1).
sub renumbered {
	my ($old, $new) = @_;
	return 0 unless $old && $new;
	return ($new->[0] > $old->[1] || $new->[1] < $old->[0]) ? 1 : 0;
}

# { id => url hash } of up to SAMPLES local tracks spread evenly over the id
# range, or undef when the library can't be read.
sub trackSample {
	my $range = shift or return;
	my ($min, $max) = @$range;
	my %sample;
	eval {
		my $sth = Slim::Schema->dbh->prepare_cached(
			'SELECT id, urlmd5 FROM tracks WHERE audio = 1 AND (remote IS NULL OR remote = 0) '
			. 'AND id >= ? ORDER BY id LIMIT 1');
		for my $i (0 .. SAMPLES - 1) {
			$sth->execute($min + int(($max - $min) * $i / (SAMPLES - 1)));
			my ($id, $md5) = $sth->fetchrow_array;
			$sth->finish;
			$sample{$id} = $md5 if defined $id && defined $md5 && $md5 =~ /\A[0-9a-f]+\z/i;
		}
	};
	if ($@) {
		$log->warn("Could not read sample tracks: $@");
		return;
	}
	return \%sample;
}

# How many of the remembered tracks still have the same id, or undef when
# the library can't be read.
sub tracksKept {
	my $sample = shift;
	my @ids = grep { /\A\d+\z/ } keys %{ $sample || {} } or return 0;
	my $kept = 0;
	eval {
		my $rows = Slim::Schema->dbh->selectall_arrayref(
			'SELECT id, urlmd5 FROM tracks WHERE id IN (' . join(',', @ids) . ')');
		$kept = grep { lc($sample->{ $_->[0] } // '') eq lc($_->[1] // '') } @$rows;
	};
	if ($@) {
		$log->warn("Could not look up the sample tracks: $@");
		return;
	}
	return $kept;
}

# True when fewer than half of the remembered tracks kept their id: the ids
# were handed out again (a new database), whatever the ranges say.
sub rebuilt {
	my ($total, $kept) = @_;
	return 0 unless $total && defined $kept;
	return $kept * 2 < $total ? 1 : 0;
}

sub _parseSample {
	my $s = shift // '';
	return { map { /\A(\d+):([0-9a-f]+)\z/i ? ($1 => $2) : () } split /,/, $s };
}

sub _parseRange {
	my $s = shift // '';
	return $s =~ /\A(\d+)-(\d+)\z/ ? [ $1 + 0, $2 + 0 ] : undef;
}

sub _startupCheck {
	if ($prefs->get('align_pending')) {
		$log->info('Retrying the AudioMuse-AI alignment that was still pending at shutdown');
		$tries = 0;
		_align();
	}
	# The scan's own 'rescan done' compares when it finishes; comparing a
	# half-wiped library now would record a partial range.
	return if Slim::Music::Import->stillScanning;
	_check();
}

sub _onRescanDone {
	# An aborted scan sends 'rescan done' while the scanner is still
	# winding down.
	return if Slim::Music::Import->stillScanning;
	_check();
}

# Compare the library's id range with the one saved after the last scan, save
# the new one, and align if the library was renumbered.
sub _check {
	# A wipe zeroes the last scan time and only a scan that ran to its end
	# sets it again: an aborted or crashed wipe leaves a partial library,
	# which the scan that completes it will compare.
	return unless Slim::Music::Import->lastScanTime;

	my $new = trackIdRange() or return;   # empty library: keep the old range
	my $old = _parseRange($prefs->get('align_id_range'));
	my $oldSample = _parseSample($prefs->get('align_id_sample'));
	my $total = scalar keys %$oldSample;
	my $kept  = $total ? tracksKept($oldSample) : undef;

	$prefs->set('align_id_range', "$new->[0]-$new->[1]");
	my $sample = trackSample($new) || {};
	$prefs->set('align_id_sample', join(',', map { "$_:$sample->{$_}" } sort { $a <=> $b } keys %$sample));

	return unless renumbered($old, $new) || ($old && rebuilt($total, $kept));

	my $was = "$old->[0]-$old->[1]";
	my $now = "$new->[0]-$new->[1]";
	$now .= ", $kept of $total checked tracks kept their id" if defined $kept;
	unless ($prefs->get('align_after_rescan')) {
		$log->info("Lyrion renumbered its tracks (ids $was -> $now). Not aligning AudioMuse-AI: "
			. "the setting is off. Run 'Align music servers' in AudioMuse-AI yourself.");
		return;
	}
	$log->info("Lyrion renumbered its tracks (ids $was -> $now): asking AudioMuse-AI to align its music servers");
	$prefs->set('align_pending', 1);
	$tries = 0;
	_align();
}

sub _align {
	Slim::Utils::Timers::killTimers(undef, \&_align);
	$tries++;
	my $failed = sub {
		my $err = shift // 'unknown error';
		# AudioMuse answers an unknown route with a JSON 404 ("The requested
		# URL was not found..."), which API.pm passes on as the error text.
		if ($err =~ /\b404\b|not found/i) {
				$prefs->set('align_pending', 0);
			$log->warn("This AudioMuse-AI has no 'Align music servers' ($err). "
				. 'Update AudioMuse-AI, or turn off "Align AudioMuse-AI after a full rescan".');
			return;
		}
		if ($tries < MAX_TRIES) {
			$log->warn("AudioMuse-AI alignment request failed ($err); trying again in "
				. (RETRY_DELAY / 60) . " minutes ($tries of " . MAX_TRIES . ')');
			Slim::Utils::Timers::setTimer(undef, time() + RETRY_DELAY, \&_align);
			return;
		}
		$prefs->set('align_pending', 0);
		$log->error("AudioMuse-AI alignment request failed $tries times ($err). "
			. "Run 'Align music servers' in AudioMuse-AI yourself.");
	};

	Plugins::AudioMuseAI::API::align_servers(
		sub {
			my $d = shift;
			# Lyrion hands any HTTP status to the success callback; only a
			# queued task counts as done.
			my $id = ref($d) eq 'HASH' ? $d->{task_id} : undef;
			return $failed->('no task id in the reply') unless defined $id && length $id;
			$prefs->set('align_pending', 0);
			$log->info("AudioMuse-AI alignment queued (task $id)");
		},
		$failed,
	);
}

1;
