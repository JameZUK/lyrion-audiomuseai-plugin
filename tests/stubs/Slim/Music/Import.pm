package Slim::Music::Import;
# Scan state stub: set $scanning to make stillScanning() report a scan.

use strict;
use warnings;

our $scanning = 0;

sub stillScanning { return $scanning }

1;
