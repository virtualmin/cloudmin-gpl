use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use CloudminTest;
use WebminCore;
use Test::More;
use File::Temp qw(tempdir);

# Run each editor submission as a separate CGI request.
BEGIN { *CORE::GLOBAL::exit = sub { die bless({}, 'LoginExit') }; }
our (%in, %text, %config, %access, $module_name, $remote_user, $root_directory,
     $config_directory, $module_root_directory, $module_var_directory);
$root_directory = $CloudminTest::webmin_root;
$module_root_directory = "$Bin/..";
$config_directory = $module_var_directory = tempdir(CLEANUP => 1);
$module_name = 'server-manager';
mkdir("$config_directory/$module_name") or die $!;
$remote_user = 'fixture-admin';
require "$module_root_directory/server-manager-lib-funcs.pl";
require "$module_root_directory/cloudmin-lib.pl";
require "$module_root_directory/lib/Cloudmin/CLI.pm";
require "$module_root_directory/cloudmin-pages.pl";
$INC{'./server-manager-lib.pl'} = 1;
$INC{"$module_root_directory/cloudmin-status-lib.pl"} = 1;
open(my $lang, '<', "$Bin/../lang/en") or die $!;
while (<$lang>) { chomp; $text{$1} = $2 if /^([^=]+)=(.*)$/; }
close($lang);

# Exercise Webmin widgets, signed forms and the account lock with a stopped
# guest and an in-memory account store. The guest has no agent.
no warnings qw(redefine once);
my $uuid = '11111111-2222-3333-4444-555555555555';
my $job = 'a' x 32;
my $vm = { uuid => $uuid, name => 'stopped & offline', active => 0,
	   state => 'shutoff', cloudmin => { job => $job } };
my $request = { uuid => $uuid, plan => 'b' x 32 };
my $plan = { id => $request->{'plan'}, allow_webmin_login => 1 };
my $default = { id => 'c' x 32, allow_webmin_login => 0 };
my $name = 'fixture-customer';
my $password = Cloudmin::Images::generate_id();
my (%users, %policies, %global, @log, @signouts, @events);
my ($busy, $readonly, $fail_acl);
$config{'webmin_login'} = 1;
local *main::get_libvirt = sub { bless {}, 'LoginInventory' };
local *LoginInventory::get_domain = sub { $_[1] eq $uuid ? $vm : undef };
local *main::get_vm_jobs = sub { bless {}, 'LoginJobs' };
local *LoginJobs::lock = sub { $_[2]->() };
local *LoginJobs::assert_guest_available = sub { die "VM busy\n" if $busy };
local *LoginJobs::get = sub { $_[1] eq $job ? { request => $request } : undef };
local *main::get_presets = sub { bless {}, 'LoginPlans' };
local *LoginPlans::list = sub { +{ default => $default->{'id'}, entries => [ $plan, $default ] } };
local *main::read_file = sub { 1 };
local *main::foreign_require =
	local *main::reload_miniserv = local *main::ReadParse = local *main::error_setup =
	local *main::ui_print_header = local *main::ui_print_footer = sub {};
local *main::is_readonly_mode = sub { $readonly };
local *main::error = sub { die "$_[0]\n" };
local *main::has_ssh_key_manager = sub { 0 };
local *main::guest_login_accounts = sub { [] };
local *main::get_miniserv_config = sub { $_[0]->{'session'} = 1 };
local *main::webmin_log = sub { push(@log, [ @_ ]) };
local *main::read_acl = sub { $_[1]->{$_} = $users{$_}->{'modules'} for keys %users };
local *main::get_module_acl = sub { %{$policies{$_[0]} || {}} };
local *main::save_module_acl = sub {
	die "Missing Webmin ACL lock\n" unless -e "$config_directory/$_[2]/$_[1].acl.lock";
	die "Cannot save VM assignment\n" if $fail_acl && $_[2];
	if ($_[2]) { $policies{$_[1]} = { %{$_[0]} }; }
	else { %global = %{$_[0]}; }
	};
local *acl::get_user = sub { $users{$_[0]} && { %{$users{$_[0]}} } };
local *acl::create_user = sub { $users{$_[0]->{'name'}} = { %{$_[0]} } };
{
	package acl;
	use WebminCore qw(lock_file write_file_contents unlock_file);
	# modify_user(name, user) exercises file history in Webmin's ACL
	# package.
	sub modify_user
	{
	my $file = "$config_directory/fixture.users";
	lock_file($file) or die "Cannot lock fixture";
	write_file_contents($file, $_[0]."\n");
	unlock_file($file);
	$users{$_[0]} = { %{$_[1]} };
	}
}
local *acl::delete_user = sub { delete $users{$_[0]}; delete $policies{$_[0]} };
local *acl::delete_session_user = sub { push(@signouts, $_[1]) };
local *acl::check_password_restrictions = sub { return };
local *acl::generate_random_id = sub { Cloudmin::Images::generate_id() };
local *acl::encrypt_password = sub { $_[1].'fixture' };

# Provisioning uses the same account store as the editor.
my $new_login = { uuid => $uuid, webmin_user => $name, webmin_user_hash => '$6$fixture' };
{
	local *acl::modify_user = sub {
		ok($users{$name}->{'pass'} =~ /^!/ && $policies{$name}->{'vms'} eq $uuid,
		   'login stays locked until the assignment is saved');
		$users{$name} = $_[1];
		};
	create_vm_login($new_login, $job);
}
is_deeply($users{$name}->{'modules'}, [ $module_name ], 'only Cloudmin access');
ok(!exists($global{'api_only'}) && !$global{'rpc'}, 'interactive login without RPC');
is($global{'negative'}, 1, 'a missing Cloudmin ACL uses restricted defaults');
is_deeply([ @global{qw(uedit_mode gedit_mode fileunix)} ], [ 1, 1, 'nobody' ],
	  'Webmin hides host users and groups and browses files as nobody');
my $root = $global{'root'} // '';
ok($root =~ m{^\Q$module_var_directory\E/[^/]+$} && -d $root && !-l $root &&
   !((stat($root))[2] & 0077), 'the file chooser uses a private Cloudmin directory');
opendir(my $dir, $root) or die $!;
is_deeply([ grep { !/^\.\.?$/ } readdir($dir) ], [], 'the file chooser directory is empty');
closedir($dir);
my $access = Cloudmin::Access->new($policies{$name});
is_deeply([ grep { $access->allows($_, $uuid) }
	    qw(view power console terminal force password manage host) ],
	  [ qw(view power console) ], 'customer permissions');
eval { create_vm_login($new_login, $job) };
like($@, qr/already in use/, 'worker rejects a username taken while queued');
remove_vm_login($uuid, 'c' x 32);
ok($users{$name}, 'another creation cannot remove the customer');
remove_vm_login($uuid, $job);
remove_vm_login($uuid, $job);
ok(!$users{$name}, 'matching deletion removes the login and is safe to retry');
$users{$name} = { name => $name, modules => [ $module_name ] };
remove_vm_login($uuid, $job);
ok($users{$name}, 'a replacement login survives cleanup');
done_testing();
