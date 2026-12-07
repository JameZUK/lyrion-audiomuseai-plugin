package Slim::Schema;
use strict;
use warnings;

sub find { return undef }

# Tests that need a database set $dbh (an in-memory SQLite handle).
our $dbh;
sub dbh { return $dbh || die "no database
" }

1;
