# Preload the core and the feature libraries normally loaded on demand.
use strict;
use warnings;
use File::Basename ();
my $dir = File::Basename::dirname(__FILE__);
require "$dir/cloudmin-core.pl";
foreach my $lib (qw(Backups BackupTransport HostNetwork Networks SerialLog
		    Statistics Storage VMStartup)) {
	require "$dir/lib/Cloudmin/$lib.pm";
	}
foreach my $lib (qw(SSHKeys GuestSSH VMImages)) {
	require "$dir/pro/$lib.pm" if -r "$dir/pro/$lib.pm";
	}
Cloudmin::Software::require_scripts() if Cloudmin::Software::has_scripts();

1;
