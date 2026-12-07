#!/usr/bin/env perl
# Align after a scan: when a Lyrion scan that changed the library has run to
# its end (Lyrion's last scan time moved on), the plugin asks AudioMuse-AI to
# run "Align music servers". A scan that found nothing new, an aborted scan,
# the first run or the setting turned off sends nothing. Failed requests are
# retried a few times.
#
# Run via tests/run-all.sh or:
#   PERL5LIB=tests/stubs perl tests/11-align.pl

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/stubs";

package main;
use constant WEBUI => 0;

require Plugins::AudioMuseAI::Plugin;
use Slim::Utils::Prefs;
no warnings qw(once redefine);

my ($pass, $fail) = (0, 0);
sub check {
    my ($desc, $got, $want) = @_;
    $got  //= 'undef';
    $want //= 'undef';
    if ($got eq $want) { print "PASS  $desc\n"; $pass++; }
    else { print "FAIL  $desc\n      got '$got', want '$want'\n"; $fail++; }
}

my $prefs  = preferences('plugin.audiomuseai');
my $posts  = \@Slim::Networking::SimpleAsyncHTTP::captured_posts;
my $timers = \@Slim::Utils::Timers::timers;
my $OK     = '{"enqueued": true, "task_id": "t-1"}';

# saved: the scan time the plugin remembers; now: Lyrion's last scan time
# (0 = never scanned, or wiped and not scanned to the end yet).
sub reset_all {
    my (%o) = @_;
    Slim::Networking::SimpleAsyncHTTP::reset_captures();
    $Slim::Networking::SimpleAsyncHTTP::next_response_body = $o{reply} // $OK;
    @$timers = ();
    $prefs->set('align_after_rescan', $o{enabled} // 1);
    $prefs->set('align_scan_time', $o{saved} // '');
    $prefs->set('align_pending', $o{pending} // 0);
    $prefs->set('server_name', '');
    $Slim::Music::Import::lastScanTime = $o{now} // 0;
    $Slim::Music::Import::scanning = 0;
}
sub retry_timers { scalar grep { $_->[2] == \&Plugins::AudioMuseAI::Align::_align } @$timers }
sub fire_retry {
    my ($t) = grep { $_->[2] == \&Plugins::AudioMuseAI::Align::_align } @$timers;
    $t->[2]->();
}

# --- the request ---
reset_all();
Plugins::AudioMuseAI::API::align_servers(sub {}, sub {});
check('align: one POST',       scalar @$posts, 1);
check('align: endpoint',       $posts->[0]{url}, 'http://localhost:8000/api/servers/align');

# --- a scan that changed the library: align once ---
reset_all(saved => 1000, now => 2000);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('changed: one POST',     scalar @$posts, 1);
check('changed: endpoint',     $posts->[0]{url} // '', 'http://localhost:8000/api/servers/align');
check('changed: time saved',   $prefs->get('align_scan_time'), 2000);
check('changed: not pending',  $prefs->get('align_pending'), 0);
check('changed: no retry',     retry_timers(), 0);

# --- the next scan finds nothing new: Lyrion leaves the time alone ---
Plugins::AudioMuseAI::Align::_onRescanDone();
check('unchanged: no 2nd POST', scalar @$posts, 1);
check('unchanged: time kept',  $prefs->get('align_scan_time'), 2000);

# --- first run: only remember the time ---
reset_all(saved => '', now => 2000);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('first run: no POST',    scalar @$posts, 0);
check('first run: time saved', $prefs->get('align_scan_time'), 2000);

# --- never scanned ---
reset_all(saved => '', now => 0);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('never scanned: no POST', scalar @$posts, 0);
check('never scanned: nothing saved', $prefs->get('align_scan_time'), '');

# --- wipe and rescan, aborted or crashed: the time is 0 until a scan runs
#     to its end; that scan aligns ---
reset_all(saved => 1000, now => 0);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('aborted wipe: no POST', scalar @$posts, 0);
check('aborted wipe: time kept', $prefs->get('align_scan_time'), 1000);
Plugins::AudioMuseAI::Align::_startupCheck();
check('aborted wipe, restart: no POST', scalar @$posts, 0);
$Slim::Music::Import::lastScanTime = 3000;
Plugins::AudioMuseAI::Align::_onRescanDone();
check('completing scan: one POST', scalar @$posts, 1);
check('completing scan: time saved', $prefs->get('align_scan_time'), 3000);

# --- 'rescan done' sent on abort while the scanner is still running ---
reset_all(saved => 1000, now => 2000);
$Slim::Music::Import::scanning = 'SETUP_WIPEDB';
Plugins::AudioMuseAI::Align::_onRescanDone();
check('done while scanning: no POST', scalar @$posts, 0);
check('done while scanning: time kept', $prefs->get('align_scan_time'), 1000);
$Slim::Music::Import::scanning = 0;
Plugins::AudioMuseAI::Align::_onRescanDone();
check('scanner gone: one POST', scalar @$posts, 1);

# --- the setting off: remember the time, send nothing ---
reset_all(enabled => 0, saved => 1000, now => 2000);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('off: no POST',          scalar @$posts, 0);
check('off: time saved',       $prefs->get('align_scan_time'), 2000);
check('off: not pending',      $prefs->get('align_pending'), 0);

# --- AudioMuse refuses: retried, then given up ---
reset_all(saved => 1000, now => 2000, reply => '{"error": "Could not enqueue the alignment; check container logs."}');
Plugins::AudioMuseAI::Align::_onRescanDone();
check('refused: pending',      $prefs->get('align_pending'), 1);
check('refused: retry set',    retry_timers(), 1);
fire_retry() for 2 .. Plugins::AudioMuseAI::Align::MAX_TRIES();
check('refused: all tries',    scalar @$posts, Plugins::AudioMuseAI::Align::MAX_TRIES());
check('refused: one timer max', retry_timers(), 0);
check('refused: gave up',      $prefs->get('align_pending'), 0);

# --- refused, then accepted on the retry ---
reset_all(saved => 1000, now => 2000, reply => '{"error": "busy"}');
Plugins::AudioMuseAI::Align::_onRescanDone();
$Slim::Networking::SimpleAsyncHTTP::next_response_body = $OK;
fire_retry();
check('retry ok: two POSTs',   scalar @$posts, 2);
check('retry ok: done',        $prefs->get('align_pending'), 0);
check('retry ok: no timer',    retry_timers(), 0);

# --- an unchanged scan while retries run leaves them alone ---
reset_all(saved => 1000, now => 2000, reply => '{"error": "busy"}');
Plugins::AudioMuseAI::Align::_onRescanDone();
Plugins::AudioMuseAI::Align::_onRescanDone();
check('retrying, unchanged scan: no extra POST', scalar @$posts, 1);
check('retrying, unchanged scan: one timer', retry_timers(), 1);

# --- the setting turned off while retries run: they stop ---
$prefs->set('align_after_rescan', 0);
fire_retry();
check('off while retrying: no POST', scalar @$posts, 1);
check('off while retrying: dropped', $prefs->get('align_pending'), 0);
check('off while retrying: no timer', retry_timers(), 0);

# --- a reply without a task id is not success ---
reset_all(saved => 1000, now => 2000, reply => '{"enqueued": false}');
Plugins::AudioMuseAI::Align::_onRescanDone();
check('no task id: pending',   $prefs->get('align_pending'), 1);
check('no task id: retry set', retry_timers(), 1);

# --- an AudioMuse-AI without the endpoint: stop at once ---
reset_all(saved => 1000, now => 2000,
    reply => '{"error": "The requested URL was not found on the server."}');
Plugins::AudioMuseAI::Align::_onRescanDone();
check('no endpoint: one POST', scalar @$posts, 1);
check('no endpoint: no retry', retry_timers(), 0);
check('no endpoint: dropped',  $prefs->get('align_pending'), 0);

# --- startup: compare, unless a scan is still running ---
reset_all(saved => 1000, now => 2000);
$Slim::Music::Import::scanning = 'SETUP_WIPEDB';
Plugins::AudioMuseAI::Align::_startupCheck();
check('startup, scanning: no POST', scalar @$posts, 0);
check('startup, scanning: time kept', $prefs->get('align_scan_time'), 1000);
$Slim::Music::Import::scanning = 0;
Plugins::AudioMuseAI::Align::_startupCheck();
check('startup, scanned meanwhile: POST', scalar @$posts, 1);
check('startup: time saved',   $prefs->get('align_scan_time'), 2000);
Plugins::AudioMuseAI::Align::_startupCheck();
check('startup, nothing new: no 2nd POST', scalar @$posts, 1);

# --- startup with a request still pending from before a restart ---
reset_all(saved => 2000, now => 2000, pending => 1);
Plugins::AudioMuseAI::Align::_startupCheck();
check('pending at startup: sent', scalar @$posts, 1);
check('pending at startup: done', $prefs->get('align_pending'), 0);

# --- pending and a scan that finished while Lyrion was down: one request ---
reset_all(saved => 1000, now => 2000, pending => 1);
Plugins::AudioMuseAI::Align::_startupCheck();
check('pending + changed at startup: one POST', scalar @$posts, 1);

# --- pending at startup with the setting off: dropped ---
reset_all(enabled => 0, saved => 2000, now => 2000, pending => 1);
Plugins::AudioMuseAI::Align::_startupCheck();
check('pending, setting off: no POST', scalar @$posts, 0);
check('pending, setting off: dropped', $prefs->get('align_pending'), 0);

# --- init / shutdown ---
reset_all();
Plugins::AudioMuseAI::Align::init();
check('init: startup check set',
    scalar(grep { $_->[2] == \&Plugins::AudioMuseAI::Align::_startupCheck } @$timers), 1);
Plugins::AudioMuseAI::Align::shutdown();
check('shutdown: timers gone', scalar @$timers, 0);

print "\n$pass passed, $fail failed\n";
exit($fail ? 1 : 0);
