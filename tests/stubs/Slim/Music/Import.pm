package Slim::Music::Import;
# Scan state stub: set $scanning to make stillScanning() report a scan, and
# $lastScanTime to 0 for a library whose wipe-and-rescan never finished.

use strict;
use warnings;

our $scanning = 0;
our $lastScanTime = 1700000000;

sub stillScanning { return $scanning }
sub lastScanTime  { return $lastScanTime }

1;
