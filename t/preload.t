package server_manager;
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use CloudminTest;
use WebminCore;
use Test::More;
use Cwd qw(abs_path);
use File::Temp qw(tempdir);

our ($module_root_directory, $module_name, %access, %in);
my $dir = abs_path("$Bin/..");
# MiniServ loads the module before it knows the user or their settings.
do "$dir/cloudmin-core.pl" or die $@ || $!;
ok(defined(&get_vm_service) && defined(&can_access),
   'core libraries provide VM and access functions');
ok(!defined(&Cloudmin::Storage::new), 'core mode skips the storage library');
ok(!defined($module_root_directory), 'preloading leaves the module path unset');
{
	local %access = ( admin => 0 );
	ok(!can_access('manage'), 'a customer has no host management access');
	}
{
	local %access = ( admin => 1 );
	ok(can_access('manage'), 'the next admin request can manage the host');
	}

# Exercise Webmin's preload parser and file locking with temporary settings.
my $tmp = tempdir(CLEANUP => 1);
my $root = $CloudminTest::webmin_root;
local @ENV{qw(WEBMIN_CONFIG WEBMIN_VAR MINISERV_CONFIG)} =
	($tmp, $tmp, "$tmp/miniserv.conf");
local $main::error_must_die = 1;
local $main::webmin_script_type = 'cmd';
local @WebminCore::root_directories = ($root);
local $WebminCore::root_directory = $root;
local $WebminCore::config_directory = $tmp;
local $WebminCore::var_directory = $tmp;
write_file_contents("$tmp/config", "os_type=generic-linux\nlang=en\n");
my $other = 'virtual-server=virtual-server/site.pl server-manager=custom.pl';
my %base = ( root => $root, preload => $other, premodules => 'WebminCore',
	     sessiononly => '/server-manager/api.cgi' );
put_miniserv_config(\%base);
$module_name = 'server-manager';
$module_root_directory = $dir;
local $INC{'server-manager-lib.pl'} = __FILE__;
require "$dir/config_info.pl";
my $restarts = 0;
{
	no warnings 'redefine';
	# Count restart requests without restarting Webmin.
	local *restart_miniserv = sub { $restarts++ };
	local %in;
	config_post_save({ preload_mode => 1 }, { });
	is($restarts, 0, 'saving another section leaves Webmin running');
	$in{'preload_mode'} = 1;
	config_post_save(\%in, { }) for 1..2;
	my %server;
	get_miniserv_config(\%server);
	is($server{'preload'}, "$other server-manager=server-manager/cloudmin-core.pl",
	   'preloading core libraries preserves other startup entries');
	is($restarts, 1, 'saving the same setting twice restarts Webmin once');
	$in{'preload_mode'} = 2;
	config_post_save(\%in, { });
	get_miniserv_config(\%server);
	is($server{'preload'}, "$other server-manager=server-manager/preload-all.pl",
	   'switching to all libraries replaces the core entry');
	do "$dir/preload-all.pl" or die $@ || $!;
	ok(defined(&Cloudmin::Storage::new) && defined(&Cloudmin::Networks::new),
	   'preloading all libraries includes storage and networking');
	$in{'preload_mode'} = 0;
	config_post_save(\%in, { });
	get_miniserv_config(\%server);
	is_deeply(\%server, \%base,
		  'disabling preloading restores the original settings');
	is($restarts, 3, 'each change restarts Webmin');

	delete $base{'preload'};
	put_miniserv_config(\%base);
	update_cloudmin_preloads(2);
	config_post_save(\%in, { });
	my %without;
	get_miniserv_config(\%without);
	is_deeply(\%without, \%base,
		  'removing the last preload entry removes the setting');
	}

{
	# Stop at the first service call, before touching any host resources.
	no warnings qw(once redefine);
	require "$dir/uninstall.pl";
	local $INC{'./cloudmin-statistics-lib.pl'} = __FILE__;
	local *install_statistics_service = sub { die "collector remove=$_[0]\n" };
	local *restart_miniserv = sub { fail('no restart after lock failure') };
	update_cloudmin_preloads(2);
	local $WebminCore::gconfig{'lockmode'} = 1;
	my $warning = '';
	local $SIG{__WARN__} = sub { $warning .= shift };
	eval { module_uninstall() };
	is($@, "collector remove=1\n",
	   'uninstall tries to remove the collector even if locking fails');
	like($warning, qr/locking enabled/, 'uninstall reports the lock failure');
	}
done_testing();
