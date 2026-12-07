package Slim::Utils::Timers;
# Timer stub. Nothing fires by itself: setTimer records each timer in
# @timers (killTimers removes them) so tests can check what was scheduled
# and fire it by hand.

use strict;
use warnings;

our @timers;   # each: [ $obj, $when, $code ]

sub setTimer {
    my ($obj, $when, $code) = @_;
    push @timers, [ $obj, $when, $code ];
    return 1;
}

sub killTimers {
    my ($obj, $code) = @_;
    @timers = grep { $_->[2] != $code } @timers;
    return 1;
}

sub killSpecific { 1 }

1;
