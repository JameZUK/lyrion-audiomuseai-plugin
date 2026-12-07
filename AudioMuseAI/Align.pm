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
	_check();
}

# Compare the library's id range with the one saved after the last scan, save
# the new one, and align if the library was renumbered.
sub _check {
	my $new = trackIdRange() or return;   # empty library: keep the old range
	my $old = _parseRange($prefs->get('align_id_range'));
	$prefs->set('align_id_range', "$new->[0]-$new->[1]");

	return unless renumbered($old, $new);

	my $was = "$old->[0]-$old->[1]";
	my $now = "$new->[0]-$new->[1]";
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
