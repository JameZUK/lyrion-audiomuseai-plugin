package Plugins::AudioMuseAI::Align;

# Keep AudioMuse-AI's track ids in step with Lyrion's.
#
# AudioMuse-AI knows each Lyrion track by its Lyrion id. "Clear library and
# rescan everything" gives every track a new id, and so does a new database
# or, for the files concerned, moving or renaming them. AudioMuse's ids then
# go stale: mixes lose songs, and AudioMuse's next analysis takes those tracks
# for new and downloads and fingerprints them again (hours to days after a
# full rescan of a big library). AudioMuse's "Align music servers" re-matches
# the tracks by their tags and paths in about a minute, without downloading
# anything. This runs it after every scan that changed the library, so nobody
# has to remember to.
#
# Lyrion keeps the time of the last scan that ran to its end and changed
# something (lastRescanTime): a wipe sets it to 0, a scan that found nothing
# new leaves it alone, and so does an aborted or crashed scan. So the plugin
# remembers that time and asks for an alignment whenever it has moved on.
# An alignment that wasn't needed costs AudioMuse one read of the track list.

use strict;
use warnings;

use Slim::Control::Request;
use Slim::Music::Import;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::AudioMuseAI::API;

use constant {
	# Wait after startup before comparing, so the server is fully up.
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
	# A scan can also finish while this plugin isn't loaded: compare once
	# after startup too.
	Slim::Utils::Timers::setTimer(undef, time() + STARTUP_DELAY, \&_startupCheck);
}

sub shutdown {
	Slim::Control::Request::unsubscribe(\&_onRescanDone);
	Slim::Utils::Timers::killTimers(undef, \&_startupCheck);
	Slim::Utils::Timers::killTimers(undef, \&_align);
}

# True when a scan has changed the library since the last call. Remembers
# Lyrion's last scan time; the first call only remembers it.
sub _scanChanged {
	# 0: never scanned, or wiped and not scanned to the end yet.
	my $now = Slim::Music::Import->lastScanTime or return 0;
	my $was = $prefs->get('align_scan_time');
	$prefs->set('align_scan_time', $now);
	return 0 unless $was;
	return $was ne $now ? 1 : 0;
}

sub _startupCheck {
	# A request still owed from before the restart goes out now.
	_check('at startup', $prefs->get('align_pending'));
}

sub _onRescanDone {
	_check('after the scan');
}

sub _check {
	my ($when, $owed) = @_;
	# Lyrion sends 'rescan done' for an aborted scan too, while the scanner
	# is still winding down; and at startup a scan may be under way. The
	# scan's own 'rescan done' comes back here when it finishes.
	return if Slim::Music::Import->stillScanning;

	my $changed = _scanChanged();
	return unless $changed || $owed;

	unless ($prefs->get('align_after_rescan')) {
		$prefs->set('align_pending', 0);
		return;
	}
	$log->info($changed
		? "A scan changed the Lyrion library: asking AudioMuse-AI to align its music servers ($when)"
		: "Sending the AudioMuse-AI alignment that was still pending ($when)");
	$prefs->set('align_pending', 1);
	$tries = 0;
	_align();
}

sub _align {
	Slim::Utils::Timers::killTimers(undef, \&_align);
	# The setting was turned off while retries were running.
	unless ($prefs->get('align_after_rescan')) {
		$prefs->set('align_pending', 0);
		return;
	}
	$tries++;
	my $failed = sub {
		my $err = shift // 'unknown error';
		# AudioMuse answers an unknown route with a JSON 404 ("The requested
		# URL was not found..."), which API.pm passes on as the error text.
		if ($err =~ /\b404\b|not found/i) {
			$prefs->set('align_pending', 0);
			$log->warn("This AudioMuse-AI has no 'Align music servers' ($err). "
				. 'Update AudioMuse-AI, or turn off "Align AudioMuse-AI after a scan".');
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
