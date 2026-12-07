#!/usr/bin/env perl
# Align after a full rescan: when a Lyrion scan ends with every track
# renumbered (Clear library and rescan), the plugin asks AudioMuse-AI to run
# "Align music servers"; a normal scan, an empty library or the setting
# turned off sends nothing. Failed requests are retried a few times.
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

my $A      = 'Plugins::AudioMuseAI::Align';
my $prefs  = preferences('plugin.audiomuseai');
my $posts  = \@Slim::Networking::SimpleAsyncHTTP::captured_posts;
my $timers = \@Slim::Utils::Timers::timers;
my $OK     = '{"enqueued": true, "task_id": "t-1"}';

# The library's id range as the next comparison will see it.
my $range;
*Plugins::AudioMuseAI::Align::trackIdRange = sub { return $range };

sub reset_all {
    my (%o) = @_;
    Slim::Networking::SimpleAsyncHTTP::reset_captures();
    $Slim::Networking::SimpleAsyncHTTP::next_response_body = $o{reply} // $OK;
    @$timers = ();
    $prefs->set('align_after_rescan', $o{enabled} // 1);
    $prefs->set('align_id_range', $o{saved} // '');
    $prefs->set('align_pending', 0);
    $prefs->set('server_name', '');
    $range = $o{now};
}
sub retry_timers { scalar grep { $_->[2] == \&Plugins::AudioMuseAI::Align::_align } @$timers }

# --- renumbered(): only when no old id can still be in use ---
check('ranges overlap',        $A->can('renumbered')->([100, 200], [150, 260]), 0);
check('same range',            $A->can('renumbered')->([100, 200], [100, 200]), 0);
check('touching ranges',       $A->can('renumbered')->([100, 200], [200, 300]), 0);
check('new ids above old',     $A->can('renumbered')->([100, 200], [201, 300]), 1);
check('new database from 1',   $A->can('renumbered')->([500, 900], [1, 400]),   1);
check('nothing saved yet',     $A->can('renumbered')->(undef,      [1, 400]),   0);
check('empty library now',     $A->can('renumbered')->([100, 200], undef),      0);

# --- the request ---
reset_all();
Plugins::AudioMuseAI::API::align_servers(sub {}, sub {});
check('align: one POST',       scalar @$posts, 1);
check('align: endpoint',       $posts->[0]{url}, 'http://localhost:8000/api/servers/align');

# --- a normal scan: ids kept, nothing sent, range updated ---
reset_all(saved => '100-200', now => [150, 260]);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('normal scan: no POST',  scalar @$posts, 0);
check('normal scan: saved',    $prefs->get('align_id_range'), '150-260');

# --- first scan after install: just remember the range ---
reset_all(saved => '', now => [1, 500]);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('first scan: no POST',   scalar @$posts, 0);
check('first scan: saved',     $prefs->get('align_id_range'), '1-500');

# --- empty library (failed or aborted scan): keep the old range ---
reset_all(saved => '100-200', now => undef);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('empty: no POST',        scalar @$posts, 0);
check('empty: range kept',     $prefs->get('align_id_range'), '100-200');

# --- full rescan: align once ---
reset_all(saved => '334005-454010', now => [513763, 573481]);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('wipe: one POST',        scalar @$posts, 1);
check('wipe: endpoint',        $posts->[0]{url} // '', 'http://localhost:8000/api/servers/align');
check('wipe: range saved',     $prefs->get('align_id_range'), '513763-573481');
check('wipe: not pending',     $prefs->get('align_pending'), 0);
check('wipe: no retry',        retry_timers(), 0);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('next scan: no 2nd POST', scalar @$posts, 1);

# --- full rescan with the setting off ---
reset_all(enabled => 0, saved => '100-200', now => [300, 400]);
Plugins::AudioMuseAI::Align::_onRescanDone();
check('off: no POST',          scalar @$posts, 0);
check('off: range saved',      $prefs->get('align_id_range'), '300-400');

# --- AudioMuse refuses: retried, then given up ---
reset_all(saved => '100-200', now => [300, 400], reply => '{"error": "A cleaning task is running."}');
Plugins::AudioMuseAI::Align::_onRescanDone();
check('refused: pending',      $prefs->get('align_pending'), 1);
check('refused: retry set',    retry_timers(), 1);
for (2 .. Plugins::AudioMuseAI::Align::MAX_TRIES()) {
    my ($t) = grep { $_->[2] == \&Plugins::AudioMuseAI::Align::_align } @$timers;
    $t->[2]->();
}
check('refused: all tries',    scalar @$posts, Plugins::AudioMuseAI::Align::MAX_TRIES());
check('refused: one timer max', retry_timers(), 0);
check('refused: gave up',      $prefs->get('align_pending'), 0);

# --- refused, then accepted on the retry ---
reset_all(saved => '100-200', now => [300, 400], reply => '{"error": "busy"}');
Plugins::AudioMuseAI::Align::_onRescanDone();
$Slim::Networking::SimpleAsyncHTTP::next_response_body = $OK;
my ($t) = grep { $_->[2] == \&Plugins::AudioMuseAI::Align::_align } @$timers;
$t->[2]->();
check('retry ok: two POSTs',   scalar @$posts, 2);
check('retry ok: done',        $prefs->get('align_pending'), 0);
check('retry ok: no timer',    retry_timers(), 0);

# --- a reply without a task id is not success ---
reset_all(saved => '100-200', now => [300, 400], reply => '{"enqueued": false}');
Plugins::AudioMuseAI::Align::_onRescanDone();
check('no task id: pending',   $prefs->get('align_pending'), 1);
check('no task id: retry set', retry_timers(), 1);

# --- an AudioMuse-AI without the endpoint: stop at once ---
reset_all(saved => '100-200', now => [300, 400],
    reply => '{"error": "The requested URL was not found on the server."}');
Plugins::AudioMuseAI::Align::_onRescanDone();
check('no endpoint: one POST', scalar @$posts, 1);
check('no endpoint: no retry', retry_timers(), 0);
check('no endpoint: dropped',  $prefs->get('align_pending'), 0);

# --- startup: compare, unless a scan is still running ---
reset_all(saved => '100-200', now => [300, 400]);
{
    local $Slim::Music::Import::scanning = 'SETUP_WIPEDB';
    Plugins::AudioMuseAI::Align::_startupCheck();
}
check('startup, scanning: no POST', scalar @$posts, 0);
check('startup, scanning: range kept', $prefs->get('align_id_range'), '100-200');
Plugins::AudioMuseAI::Align::_startupCheck();
check('startup, wiped meanwhile: POST', scalar @$posts, 1);
check('startup: range saved',  $prefs->get('align_id_range'), '300-400');

# --- startup with a request still pending from before a restart ---
reset_all(saved => '300-400', now => [300, 400]);
$prefs->set('align_pending', 1);
Plugins::AudioMuseAI::Align::_startupCheck();
check('pending at startup: sent', scalar @$posts, 1);
check('pending at startup: done', $prefs->get('align_pending'), 0);

# --- init / shutdown ---
reset_all();
Plugins::AudioMuseAI::Align::init();
check('init: startup check set',
    scalar(grep { $_->[2] == \&Plugins::AudioMuseAI::Align::_startupCheck } @$timers), 1);
Plugins::AudioMuseAI::Align::shutdown();
check('shutdown: timers gone', scalar @$timers, 0);

print "\n$pass passed, $fail failed\n";
exit($fail ? 1 : 0);
