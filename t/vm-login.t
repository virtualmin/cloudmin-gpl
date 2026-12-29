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
# guest and an in-memory account store. The VM has no guest agent.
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
local *main::plugin_server_event = sub { push(@events, [ @_ ]) };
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
my $pro = 0;
local *main::has_ssh_key_manager = sub { $pro };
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

# check_customer_grants(source, [grants]) checks the assigned VM and the
# complete set of permissions, using the shipped defaults when omitted.
sub check_customer_grants
{
my ($source, $grants) = @_;
my $policy = Cloudmin::Access->new($policies{$name});
my @allowed = qw(power force console terminal password);
push(@allowed, 'guest_keys') if $pro;
push(@allowed, 'edit_description');
is_deeply([ grep { $policy->allows($_, $uuid) }
	    ('view', Cloudmin::Access::grants(), 'manage', 'host') ],
	  [ 'view', @{$grants || \@allowed} ], "$source applies only the expected grants");
ok(!$policy->allows('edit', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'),
   "$source restricts editing to the assigned VM");
}

# page() opens the real nested tabs, with a separate guest password token.
sub page
{
return show_vm_access($vm, 'guest-token', { vm_access_tabs => 'webmin_password' });
}

# fields(html) extracts the hidden values from the login or confirmation form.
sub fields
{
my ($html) = @_;
my ($form) = grep { /name="action"[^>]*value="webmin_login"/ } split(/<\/form>/, $html);
die "Missing login form\n" unless $form;
my %fields = $form =~ /<input\b(?=[^>]*type=['"]hidden['"])[^>]*name="([^"]+)"[^>]*value="([^"]*)"/g;
return \%fields;
}

# submit(form, [changes], [method]) captures the redirect or confirmation.
sub submit
{
my ($form, $changes, $method) = @_;
local %in = (%$form, %{$changes || {}});
local $ENV{'REQUEST_METHOD'} = $method || 'POST';
my ($url, $html) = ('', '');
local *main::redirect = sub { $url = $_[0] };
open(local *STDOUT, '>', \$html) or die $!;
do './edit_machine.cgi';
my $error = $@;
return $error if $error && ref($error) ne 'LoginExit';
return $url || $html;
}

my $page = page();
ok($page =~ /Password.*?SSH Keys.*?Webmin password/s, 'Webmin password follows SSH Keys');
ok($page =~ /name="vm_access_tabs"[^>]*value="webmin_password"/, 'login tab is selected');
ok($page =~ /name="webmin_user"/ && $page =~ /name="webmin_user_password"/,
   'stopped guest offers login creation');
my $create = fields($page);
my %new = ( webmin_login => 1, webmin_user => $name, webmin_user_password => $password );
like(submit($create, \%new, 'GET'), qr/Use POST/, 'GET cannot change the login');
like(submit($create, { %new, token => 'guest-token' }), qr/expired/, 'guest form cannot create a login');
{
	local %access = ( admin => 0, vms => $uuid, password => 1 );
	ok(page() !~ /Webmin password/, 'a guest password grant alone does not expose the host login');
	like(submit($create, \%new), qr/permissions/, 'the same grant cannot submit the form');
}
$readonly = 1;
ok(page() !~ /Webmin password/, 'read-only administrators have no login form');
like(submit($create, \%new), qr/read-only/, 'read-only administrator cannot submit');
$readonly = 0;
for my $flag (\$config{'webmin_login'}, \$plan->{'allow_webmin_login'}) {
	$$flag = 0;
	ok(page() !~ /Webmin password/, 'disabled feature or plan hides creation');
	like(submit($create, \%new), qr/unavailable/, 'current permission is rechecked on save');
	$$flag = 1;
	}
{
	local $request->{'plan'} = '';
	ok(page() !~ /Webmin password/, 'an omitted plan uses the default plan permission');
	local $default->{'allow_webmin_login'} = 1;
	like(page(), qr/Webmin password/, 'the default plan can allow a login');
	$request->{'plan'} = 'f' x 32;
	unlike(page(), qr/Webmin password/, 'deleting the original plan does not switch the VM to the default plan');
	like(submit($create, \%new), qr/unavailable/, 'a deleted plan also blocks login creation on save');
}
$busy = 1;
like(submit($create, \%new), qr/VM busy/, 'pending VM changes block creation');
$busy = 0;
like(submit($create, { %new, webmin_user_password => 'short' }), qr/12 characters/,
     'password validated before creating the account');
$fail_acl = 1;
like(submit($create, \%new), qr/Cannot save VM assignment/, 'failed assignment is reported');
ok(!keys(%users), 'no partially created user remains');
ok(!-e "$config_directory/$module_name/$name.acl.lock", 'a failed assignment releases its lock');
$fail_acl = 0;
local %WebminCore::gconfig = ( lockmode => 0, log => 1, logfullfiles => 1 );
local %main::orig_file_data;
acl::modify_user('history-control', {});
ok(exists($main::orig_file_data{"$config_directory/fixture.users"}), 'file history enabled');
delete $users{'history-control'};
%main::orig_file_data = ();
like(submit($create, \%new), qr/vm_edit_tabs=access&vm_access_tabs=webmin_password&login_saved=create$/,
     'creation returns to the login tab');
is($policies{$name}->{'login_job'}, $job, 'new login uses the original VM identity');
is($policies{$name}->{'vms'}, $uuid, 'new login belongs to this VM only');
check_customer_grants('GPL editor');
is(scalar(@{feature_machines({ key => 'webmin_login' }, [ $vm ])}), 1, 'the count includes logins added after VM creation');
like(submit($create, \%new), qr/expired/, 'a repeated create cannot become a reset');
is(scalar(keys %users), 1, 'only one login exists');
for my $lock ('*LK*', '!'.$users{$name}->{'pass'}) {
	local $users{$name} = { %{$users{$name}}, pass => $lock };
	like(submit(fields(page()), { webmin_user_password => $password }), qr/locked/,
	     'a reset cannot unlock a disabled Webmin user');
	ok($users{$name}->{'pass'} eq $lock, 'the Webmin lock is unchanged');
	}

# Both administrators opened their form before the first reset.
$policies{$name}->{'force'} = 0;
$policies{$name}->{'edit_cpus'} = 1;
$config{'webmin_login'} = $plan->{'allow_webmin_login'} = 0;
my $existing = page();
ok($existing =~ /\Q$name\E.*?Reset Password.*?Remove Webmin Login/s &&
   $existing !~ /name="webmin_user"/, 'existing login stays manageable with a fixed username');
ok(index($existing, $users{$name}->{'pass'}) < 0, 'the stored password hash stays on the host');
my $first = fields($existing);
my $second = fields(page());
my $old = $users{$name}->{'pass'};
like(submit($first, { webmin_user_password => 'short' }), qr/12 characters/, 'short reset rejected');
ok($users{$name}->{'pass'} eq $old, 'invalid reset left the old password in place');
like(submit($first, { webmin_user_password => $password }), qr/login_saved=reset$/, 'password reset');
my $changed = $users{$name}->{'pass'};
ok($changed ne $old, 'new password saved');
is_deeply([ @{$policies{$name}}{qw(force edit_cpus)} ], [ 0, 1 ],
	  'a password reset preserves revoked and added permissions');
is_deeply(\@signouts, [ $name ], 'reset signs out only the customer');
ok(!exists($main::orig_file_data{"$config_directory/fixture.users"}),
   'creation and reset keep the Webmin user file out of history');
like(submit($second, { webmin_user_password => $password }), qr/expired/, 'overlapping reset rejected');
ok($users{$name}->{'pass'} eq $changed, 'stale form preserved the newer password');
my $remove = fields(page());
like(submit($remove, { remove_login => 1, confirm => 1 }), qr/expired/,
     'the reset form cannot skip the removal confirmation');
my $prompt = submit($remove, { remove_login => 1 });
ok($prompt =~ /\Q$name\E.*?stopped &amp; offline/ && $users{$name}, 'confirmation names the login and guest');
my $confirm = fields($prompt);
like(submit($confirm, { confirm => 1 }), qr/login_saved=remove$/, 'confirmed removal');
ok(!keys(%users) && !@{feature_machines({ key => 'webmin_login' }, [ $vm ])}, 'removal clears usage');
is_deeply([ map { $_->[0] } @log ], [ qw(create_webmin_login reset_webmin_login remove_webmin_login) ],
	  'only completed changes are logged');
is_deeply([ map { $_->[0] } @events ], [ qw(create_webmin_login reset_webmin_login remove_webmin_login) ],
	  'only completed login changes reach plugins');
is_deeply($events[1]->[1], { uuid => $uuid, webmin_user => $name }, 'login event omits credentials');
is_deeply($log[1]->[3], { name => $vm->{'name'}, username => $name }, 'log omits credentials');

$config{'webmin_login'} = $plan->{'allow_webmin_login'} = 1;
{
	local $plan->{webmin_permissions} = { console => 1, edit_memory => 1 };
	like(submit(fields(page()), \%new), qr/login_saved=create$/, 'the user can be created again');
	}
check_customer_grants('Replacement login', [qw(console edit_memory)]);
like(submit($confirm, { confirm => 1 }), qr/expired/, 'an old confirmation cannot remove the replacement');
ok($users{$name}, 'replacement still exists');
{
	local $users{'fixture-clone'} = { %{$users{$name}}, name => 'fixture-clone' };
	local $policies{'fixture-clone'} = { %{$policies{$name}} };
	remove_vm_login($uuid, $job);
	ok($users{$name} && $users{'fixture-clone'} && page() !~ /vm-webmin-login-form/,
	   'a manually cloned login leaves both accounts untouched and blocks editing');
}
{
	local $users{$name}->{'modules'} = [ $module_name, 'another-module' ];
	remove_vm_login($uuid, $job);
	ok($users{$name} && page() !~ /Remove Webmin Login/,
	   'an account granted other modules is left alone');
}
remove_vm_login($uuid, $job);
ok(!keys(%users), 'deleting the VM also removes the login created later');

# Exercise the named operations through both JSON dispatch paths, using
# the same account store, revision tokens and VM as the browser editor.
for my $remote (0, 1) {
	local $main::api_account = $remote ? { api_id => 'd' x 32, vms => $uuid,
		api_actions => 'get_webmin_login create_webmin_login reset_webmin_password delete_webmin_login' } : undef;
	local *main::require_cloudmin_license = sub { 1 };
	my $token = get_image_jobs()->form_token(api_job_owner());
	# request(action, fields) submits public parameter names.
	my $request = sub {
		my ($action, %fields) = @_;
		my $input = { id => $uuid, %fields };
		$input = Cloudmin::CLI::api_input($action, $input, 0) unless $remote;
		return call_vm_api(1, $action, $input);
		};
	# Read the current state before each separate change.
	my $read = sub { $request->('get_webmin_login') };
	my $login = $read->();
	ok($login->{'available'} && !$login->{'webmin_user'}, 'login can be created');
	my %create = ( token => $token, revision => $login->{'revision'},
		'webmin-user' => $name, 'webmin-password' => $password );
	eval { $request->('create_webmin_login', %create, token => 'bad') };
	like($@, qr/expired/, 'creation checks the request token');
	{
		local $plan->{'allow_webmin_login'} = 0;
		ok(!$read->()->{'available'}, 'plan disallows new logins');
		eval { $request->('create_webmin_login', %create) };
		like($@, qr/unavailable/, 'save rechecks plan permission');
		}
	local $plan->{webmin_permissions} = { terminal => 1, edit_boot => 1, guest_keys => 1 };
	is($request->('create_webmin_login', %create)->{'webmin_user'}, $name, 'created a login');
	check_customer_grants($remote ? 'API' : 'CLI', [qw(terminal edit_boot)]);
	my $original = $users{$name}->{'pass'};
	eval { $request->('create_webmin_login', %create) };
	like($@, qr/expired/, 'a repeated creation cannot reset a password');
	$login = $read->();
	is($login->{'webmin_user'}, $name, 'read returns the current username');
	ok(!grep({ /pass|hash/ } keys %$login), 'login response contains no password fields');
	eval { $request->('create_webmin_login', %create, revision => $login->{'revision'}) };
	like($@, qr/already exists/, 'creation grant never becomes a reset');
	local $config{'webmin_login'} = 0;
	my %reset = ( token => $token, revision => $login->{'revision'}, 'webmin-password' => $password );
	if ($remote) {
		local $main::api_account->{'api_actions'} = 'reset_password webmin_login create';
		eval { $request->('reset_webmin_password', %reset) };
		like($@, qr/Action not allowed/, 'guest and provisioning grants cannot reset an existing login');
		}
	$readonly = 1;
	my $info = $read->();
	ok($info->{'webmin_user'} eq $name && !exists $info->{'revision'},
	   'read-only callers see the login but receive no revision for changes');
	eval { $request->('reset_webmin_password', %reset) };
	ok($@ && $users{$name}->{'pass'} eq $original, 'read-only mode protects the login');
	$readonly = 0;
	{
		local $users{$name}->{'pass'} = '*LK*';
		my $locked = $read->();
		ok($locked->{'locked'}, 'read reports a locked login');
		eval { $request->('reset_webmin_password', %reset, revision => $locked->{'revision'}) };
		like($@, qr/locked/, 'API reset cannot unlock the account');
		}
	is($request->('reset_webmin_password', %reset)->{'action'}, 'reset', 'reset after disabling new logins');
	ok($users{$name}->{'pass'} ne $original, 'Webmin password changed');
	eval { $request->('reset_webmin_password', %reset) };
	like($@, qr/expired/, 'reset cannot replay against a changed login');
	my %delete = ( token => $token, revision => $read->()->{'revision'} );
	eval { $request->('delete_webmin_login', %delete) };
	ok($@ && $users{$name}, 'removal requires explicit confirmation');
	is($request->('delete_webmin_login', %delete, yes => 1)->{'action'}, 'remove',
	   'confirmed removal works after disabling new logins');
	ok(!keys(%users), 'customer login removed');
	}
# Provisioning uses the same account store as the editor.
@events = ();
$pro = 1;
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
check_customer_grants('Pro provisioning');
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
is_deeply([ map { $_->[0] } @events ], [ qw(create_webmin_login remove_webmin_login) ],
	  'provisioning and cleanup report each successful change once');
delete $users{$name};
for my $permissions ({}, { guest_keys => 1, edit_link => 1 }) {
	create_vm_login({ %$new_login, webmin_permissions => $permissions }, $job);
	check_customer_grants('Pro provisioning with saved permissions', [grep { $permissions->{$_} } Cloudmin::Access::grants()]);
	remove_vm_login($uuid, $job);
	}

# Older single-VM logins have a creation job ID but no separate login ID.
$pro = 0;
my $other = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
my $other_job = 'd' x 32;
my $third = '00000000-2222-3333-4444-555555555555';
my $third_job = 'e' x 32;
create_vm_login({ %$new_login, uuid => $other,
		  webmin_permissions => { terminal => 1 } }, $other_job);
delete $policies{$name}->{'login_id'};
my $form = page();
my ($choice) = $form =~ /value="([^"]+)">\Q$name\E<\/option>/;
ok($choice && $form =~ /Use an existing login/, 'editor offers the customer login');
my %share = ( %new, webmin_login => 2, webmin_choice => $choice );
{
	local $users{'manual'} = { name => 'manual', modules => [ $module_name ] };
	local $policies{'manual'} = { admin => 0, vms => $third };
	unlike(page(), qr/>manual<\/option>/, 'ordinary Webmin users are omitted');
	like(submit(fields($form), { %share, webmin_choice => "manual:$other_job" }),
	     qr/Select an existing/, 'only Cloudmin logins can be shared');
	local $users{$name}->{'modules'} = [ $module_name, 'another' ];
	unlike(page(), qr/name="webmin_choice"/, 'accounts with other modules are omitted');
	like(submit(fields($form), \%share), qr/Select an existing/, 'save checks the modules again');
}
{
	local $plan->{'allow_webmin_login'} = 0;
	like(submit(fields($form), \%share), qr/unavailable/, 'the plan can block an existing login');
}
like(submit(fields($form), \%share), qr/login_saved=create$/, 'assign an existing login');
like(submit(fields($form), \%share), qr/expired/, 'a repeated assignment cannot reset the password');
is($users{$name}->{'pass'}, $new_login->{'webmin_user_hash'}, 'hidden password is ignored');
my $policy = Cloudmin::Access->new($policies{$name});
ok($policy->allows('terminal', $uuid) && $policy->allows('terminal', $other) &&
   !$policy->allows('power', $uuid) && !$policy->allows('view', $third),
   'the same grants apply to both assigned VMs');
my @guests = ($vm, { uuid => $other, cloudmin => { job => $other_job } },
	      { uuid => $third, cloudmin => { job => $third_job } });
my $assigned = sub { feature_machines({ key => 'webmin_login' }, \@guests) };
my @both = @guests[0, 1];
is_deeply($assigned->(), \@both, 'each VM that shares the login counts once');
like(page(), qr/affects all assigned machines/, 'password reset explains the shared login');
my $shared_pass = $users{$name}->{'pass'};
like(submit(fields(page()), { webmin_user_password => $password }), qr/login_saved=reset$/,
     'a host administrator can reset the shared password');
isnt($users{$name}->{'pass'}, $shared_pass, 'shared password changed');
is_deeply($assigned->(), \@both, 'reset keeps both assignments');
my $unlink = submit(fields(page()), { remove_login => 1 });
like($unlink, qr/keeps the login/, 'the confirmation describes removal from one machine');
like(submit(fields($unlink), { confirm => 1 }), qr/login_saved=remove$/, 'remove one assignment');
is_deeply($assigned->(), [ $guests[1] ], 'only the original assignment remains');

# A queued assignment must keep working if another VM is added first.
my $queued = prepare_vm_login(undef, undef, { existing_webmin_user => $name });
$queued->{'uuid'} = $third;
{
	local $main::api_account = { api_id => 'f' x 32, vms => $uuid,
		api_actions => 'get_webmin_login create_webmin_login reset_webmin_password' };
	local *main::require_cloudmin_license = sub { 1 };
	my $token = get_image_jobs()->form_token(api_job_owner());
	my $read = sub { call_vm_api(1, 'get_webmin_login', { id => $uuid }) };
	my %params = ( id => $uuid, revision => $read->()->{'revision'}, token => $token,
		       'existing-webmin-user' => $name );
	eval { call_vm_api(1, 'create_webmin_login', { %params }) };
	like($@, qr/all virtual machines/,
	     'an API account limited to specific VMs cannot share a login');
	{
		local $main::api_account->{'api_all_vms'} = 1;
		eval { call_vm_api(1, 'create_webmin_login', { %params, 'webmin-password' => $password }) };
		like($@, qr/Do not supply/, 'assigning an existing login rejects a new password');
		is(call_vm_api(1, 'create_webmin_login', { %params })->{'webmin_user'}, $name,
		   'the remote API can assign an existing login');
	}
	my $info = $read->();
	ok($info->{'shared'}, 'the API marks a shared login');
	eval { call_vm_api(1, 'reset_webmin_password', { id => $uuid, token => $token,
		revision => $info->{'revision'}, 'webmin-password' => $password }) };
	like($@, qr/all virtual machines/,
	     'resetting a shared password requires access to all VMs');
}
create_vm_login($queued, $third_job);
is_deeply($assigned->(), \@guests, 'the worker preserves both earlier assignments');
remove_vm_login($third, $third_job);
remove_vm_login($third, $third_job);
is_deeply($assigned->(), \@both, 'rollback and retry remove only the new assignment');
my $before = fields(submit(fields(page()), { remove_login => 1 }));
remove_vm_login($other, $other_job);
is_deeply($assigned->(), [ $vm ], 'deleting the original VM keeps the login');
like(submit($before, { confirm => 1 }), qr/expired/,
     'an old confirmation cannot delete a login that is no longer shared');
remove_vm_login($uuid, $job);
ok(!$users{$name}, 'deleting the last VM removes the login');
create_vm_login({ %$new_login, uuid => $other }, $other_job);
eval { create_vm_login($queued, $third_job) };
like($@, qr/Select an existing/, 'a queued assignment cannot attach a replacement account');
is_deeply($assigned->(), [ $guests[1] ], 'the replacement keeps its own VM');
remove_vm_login($other, $other_job);
done_testing();
