use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use CloudminTest;
use WebminCore;
use Test::More;
use File::Temp qw(tempdir);
use Fcntl qw(LOCK_EX LOCK_NB);

our (%in, %text, $module_name, $remote_user, $root_directory,
     $module_root_directory, $module_var_directory, $config_directory, $api_account);
$root_directory = $CloudminTest::webmin_root;
$module_root_directory = "$Bin/..";
$config_directory = tempdir(CLEANUP => 1);
$module_var_directory = $config_directory;
$module_name = 'server-manager';
mkdir("$config_directory/$module_name") or die $!;
$remote_user = 'fixture-admin';
require "$module_root_directory/cloudmin-lib.pl";
require "$module_root_directory/lib/Cloudmin/CLI.pm";
require "$module_root_directory/api-access-admin-lib.pl";
require "$module_root_directory/server-manager-lib-funcs.pl";
$INC{'./server-manager-lib.pl'} = 1;
open(my $lang, '<', "$module_root_directory/lang/en") or die $!;
while (<$lang>) { chomp; $text{$1} = $2 if /^([^=]+)=(.*)$/; }
close($lang);

# Use Webmin's widgets and Cloudmin's preset store with an in-memory login.
no warnings qw(redefine once);
my $user = { name => 'automation', allow => '192.0.2.1 192.0.2.2' };
my %acl = ( api_id => 'a' x 32, api_disabled => 0, admin => 0, noconfig => 1,
	    vms => '', api_actions => '', api_templates => '', api_plans => '' );
my $store = Cloudmin::Presets->new(directory => $config_directory,
	access => sub {}, lock => sub { 1 }, unlock => sub {}, log => sub {});
local *main::get_presets = sub { $store };
local *main::get_vm_jobs = local *main::get_image_jobs =
	sub { bless {}, 'ApiFormJobs' };
local *ApiFormJobs::form_token = sub { 'test-token' };
local *ApiFormJobs::check_token = sub { die unless $_[2] eq 'test-token' };
local *ApiFormJobs::creation_ids = sub { +{} };
my @guests;
local *main::get_libvirt = sub { bless {}, 'ApiFormInventory' };
local *ApiFormInventory::list_domains = sub { \@guests };
local *ApiFormInventory::get_domain = sub {
	my (undef, $id) = @_;
	return (grep { $_->{'uuid'} eq $id } @guests)[0];
	};
local *main::foreign_require = sub {};
local *main::webmin_user_api_only = sub { 'server-manager/api.cgi' };
local *acl::get_user = sub { $user };
local *main::get_module_acl = sub { %acl };
local *main::save_module_acl = sub { %acl = %{$_[0]} if $_[2] };
local *acl::modify_user = sub {};
local *main::reload_miniserv = local *main::get_miniserv_config =
	local *main::webmin_log = sub {};
local *main::read_file = sub { 1 };
local *main::ReadParse = local *main::error_setup = local *main::redirect =
	local *main::ui_print_header = local *main::ui_print_footer = sub {};
local *main::error = sub { die $_[0] };

# form(script, fields) runs the list, edit or save CGI with parsed form input.
sub form
{
my ($script, $fields) = @_;
# Each form runs as the host administrator in a separate CGI request.
local $api_account;
local %in = ( name => 'automation', id => 'a' x 32, token => 'test-token',
	      enabled => 1, %$fields );
# An unchecked checkbox contributes no field to the form submission.
delete $in{'enabled'} unless $in{'enabled'};
local $ENV{'REQUEST_METHOD'} = $script eq 'save' ? 'POST' : 'GET';
my $html = '';
open(local *STDOUT, '>', \$html) or die $!;
my $file = $script eq 'list' ? 'api_access.cgi' : "${script}_api_access.cgi";
do "$module_root_directory/$file";
die $@ if $@;
return $html;
}

my $html = form('edit', {});
my @groups = $html =~ m{<div class="[^"]*\bui_form_grouped_group\b[^"]*">(.*?)</div>}gs;
is(scalar(@groups), 2, 'Save and Delete have separate button groups');
like($groups[0], qr/value="Save"/, 'Save is on the left');
like($groups[1], qr/name="delete"/, 'Delete is on the right');
like($html, qr/data-ui-multi-level="1"[^>]*>.*?value="delete_disks"/s,
     'disk deletion is shown as an extra permission');
like($html, qr/\bui_chip_text">Cloudmin</, 'actions name their provider');
like($html, qr/name="allow_ips"[^>]*>192\.0\.2\.1\n192\.0\.2\.2</,
     'saved allowed addresses appear one per line');
like($html, qr/name="deny_ips"[^>]*></, 'the other list starts empty');
for my $kind (qw(template plan)) {
	like($html, qr/<select\b[^>]*name="${kind}_mode"/,
	     "$kind has an All or Selected switch");
	}
my $id = Cloudmin::Presets::default_id();
my $new = form('edit', { name => '', id => '' });
unlike($new, qr/name="delete"/, 'a new account cannot be deleted');
my $checked = qr/<input\b(?=[^>]*name="enabled")(?=[^>]*type="checkbox")[^>]*\bchecked\b/;
like($new, $checked, 'new accounts start with Enabled switched on');
{
	local $main::readonly_mode_cache = 1;
	eval { form('save', { enabled => 0 }) };
	like($@, qr/Host administrator access is required/,
	     'read-only administrators cannot change API accounts');
	ok(api_account_record($user)->{'enabled'}, 'the refused save leaves the account enabled');
}
form('save', { enabled => 0 });
ok(!api_account_record($user)->{'enabled'}, 'an unchecked toggle disables the account');
unlike(form('edit', {}), $checked, 'the toggle reopens switched off');
form('save', { enabled => 1 });
like(form('edit', {}), $checked, 'the toggle reopens switched on after enabling');
{
	# Field help uses the same title as the label that opens it.
	my %labels = $html =~ m{href="[^"]*/(api_access_\w+)">([^<]+)</a>}g;
	is(scalar(keys %labels), 11, 'each API account field links to help');
	foreach my $topic (sort keys %labels) {
		open(my $help, '<', "$module_root_directory/help/$topic.html") or die $!;
		is(scalar(<$help>), "<header>$labels{$topic}</header>\n",
		   "$topic help matches the field label");
		}
}
{
	my ($suggestion) = $new =~ /name="password"[^>]*\bvalue="([^"]+)"/;
	ok(length($suggestion // '') == 24, 'new accounts get a generated password');
	my $another = form('edit', { name => '', id => '' });
	ok($suggestion && index($another, $suggestion) < 0,
	   'opening another new account generates a different password');
	ok($html =~ /name="password_def"[^>]*value="1"[^>]*checked/i &&
	   $html =~ /name="password"[^>]*value=""/, 'editing starts with no replacement');

	# Exercise password saving with in-memory Webmin users and hashes.
	my $hashes = 0;
	local $user->{'pass'} = 'existing hash';
	local *acl::get_user = sub { $_[0] eq $user->{'name'} ? $user : undef };
	my (%created, %global);
	local *acl::create_user = sub {};
	local *main::save_module_acl = sub {
		if ($_[2]) { %created = %{$_[0]}; }
		else { %global = %{$_[0]}; }
		};
	local *acl::check_password_restrictions = sub { undef };
	local *acl::generate_random_id = sub { 'c' x 32 };
	local *acl::encrypt_password = sub { ++$hashes; return '$6$test' };
	eval { call_vm_api(1, 'create_api_account', {
		name => 'cloudmin-test-api-help', token => 'test-token',
		password => $suggestion, ips => '192.0.2.7' }) };
	like($@, qr/allow or deny/, 'a new address list needs a restriction mode');
	form('save', { name => 'cloudmin-test-api-help', id => '', password => $suggestion });
	is($hashes, 1, 'the generated password is accepted on create');
	is_deeply(\%global, { rpc => 0, fileunix => 'nobody', api_only => 'server-manager/api.cgi' },
		  'API accounts keep their API-only permissions');
	is($created{'api_all_vms'}, 1, 'omitting VMs on create assigns all VMs');
	is($created{'api_actions'}, '', 'assigning all VMs grants no actions by itself');
	form('save', { name => 'cloudmin-test-api-help', id => '',
		       password => $suggestion, vm_mode => 'selected' });
	ok(!$created{'api_all_vms'} && $created{'vms'} eq '',
	   'an explicit empty selection on create assigns no VMs');
	form('save', { password_def => 1, password => $suggestion });
	is($user->{'pass'}, 'existing hash', 'keeping the password ignores autofill');
	eval { form('save', { password_def => 0, password => '' }) };
	like($@, qr/at least 24 characters/, 'an empty replacement is rejected');
	eval { form('save', { password_def => 0 }) };
	like($@, qr/at least 24 characters/, 'a missing replacement is rejected');
	form('save', { password_def => 0, password => $suggestion });
	is($user->{'pass'}, '$6$test', 'an explicit replacement saves the new hash');
	my $partial;
	local *acl::get_user = sub { $partial };
	local *acl::create_user = sub { $partial = $_[0]; die "Creation failed\n" };
	local *acl::delete_user = sub { undef $partial };
	eval { form('save', { name => 'cloudmin-test-api-help', id => '',
			      password => $suggestion }) };
	like($@, qr/Creation failed/, 'a partial Webmin creation is reported');
	ok(!$partial, 'the locked login is removed so creation can be retried');
}
for my $kind (qw(vm template plan)) {
	ok($new =~ /<select\b[^>]*name="${kind}_mode"[^>]*>[^<]*(?:(?!<\/select>).)*?<option value="all" selected/s,
	     "new accounts start in All $kind mode");
	}
ok($new =~ /<select\b[^>]*name="template"[^>]*>[^<]*(?:(?!<\/select>).)*?<option value="$id" selected/s,
   'the built-in template is selected with automatic storage and networking');
like($new, qr/<select\b[^>]*name="plan"[^>]*>[^<]*(?:(?!<\/select>).)*?<option value="$id" selected/s,
     'new accounts still show the default plan');
form('save', { ip_mode => 'deny', allow_ips => '192.0.2.1',
	       deny_ips => '198.51.100.1' });
is($user->{'deny'}, '198.51.100.1', 'only the selected list is saved');
ok(!exists($user->{'allow'}), 'changing modes removes the old allow rule');
form('save', { ip_mode => 'all', deny_ips => '198.51.100.1' });
ok(!exists($user->{'deny'}), 'All clears the hidden address list');
{
	my %account = ( name => 'automation', id => 'a' x 32, token => 'test-token' );
	call_vm_api(1, 'modify_api_account', { %account, ip_mode => 'allow',
		ips => '192.0.2.1' });
	eval { call_vm_api(1, 'modify_api_account', { %account, ip_mode => 'deny' }) };
	like($@, qr/addresses/, 'switching rules requires a replacement list');
	is($user->{'allow'}, '192.0.2.1', 'rejection preserves the saved rule');
	call_vm_api(1, 'modify_api_account', { %account, ips => '192.0.2.9' });
	is($user->{'allow'}, '192.0.2.9', 'a list alone updates an existing rule');
	my $before = api_account_record($user);
	eval { form('save', { enabled => 0, desc => 'Changed', ip_mode => 'allow',
		allow_ips => 'invalid-address' }) };
	like($@, qr/IPv4 or IPv6 address/, 'the form identifies an invalid address');
	is_deeply(api_account_record($user), $before, 'a rejected form saves no fields');
	eval { call_vm_api(1, 'modify_api_account', { %account, ip_mode => 'all',
		ips => '192.0.2.9' }) };
	like($@, qr/allow or deny/, 'All cannot silently discard supplied addresses');
	call_vm_api(1, 'modify_api_account', { %account, ip_mode => 'all' });
	ok(!$user->{'allow'} && !$user->{'deny'}, 'explicit All clears the rule');
	# A change that cannot save the login must not leave new grants behind.
	my %grants = %acl;
	local *acl::modify_user = sub { die "Cannot save login\n" };
	eval { call_vm_api(1, 'modify_api_account', { %account,
		actions => 'machines statistics' }) };
	like($@, qr/Cannot save login/, 'a failed login save is reported');
	is_deeply(\%acl, \%grants, 'a failed login save keeps the old grants');
}

{
	# Cloudmin account edits must preserve the login's global Webmin policy.
	my %global = ( api_only => 'server-manager/api.cgi', readonly => 1 );
	local *main::save_module_acl = sub {
		if ($_[2]) { %acl = %{$_[0]}; }
		else { %global = %{$_[0]}; }
		};
	form('save', { desc => 'Monitoring' });
	is($global{'readonly'}, 1, 'editing the description keeps global read-only mode');
}
{
	# Back can resubmit the same selections with a new description.
	my $page = form('edit', {});
	unlike($page, qr/name="revision"/, 'the editor sends no revision');
	my $hidden = qr/<input\b(?=[^>]*type=['"]hidden['"])[^>]*name="([^"]+)"[^>]*value="([^"]*)"/;
	my %fields = $page =~ /$hidden/g;
	is($fields{'id'}, $acl{'api_id'}, 'the editor identifies the original login');
	form('save', { %fields, actions => 'machines' });
	eval { form('save', { %fields, actions => 'machines', desc => 'Updated' }) };
	is($@, '', 'the same form can be saved again after Back');
	is($user->{'real'}, 'Updated', 'the second edit is saved');
	is($acl{'api_actions'}, 'machines', 'the selected permissions are retained');

	# Two administrators open the same account. An older copy of the
	# entire form must not silently restore access when editing the text.
	my $edit = form('edit', {});
	my %open = $edit =~ /$hidden/g;
	form('save', { %open, enabled => 0, actions => 'machines' });
	eval { form('save', { %open, enabled => 1, actions => 'machines', desc => 'New text' }) };
	like($@, qr/changed.*reload/i, 'a stale edit reports the conflict');
	is($acl{'api_disabled'}, 1, 'a description edit cannot re-enable a disabled login');
	is($user->{'real'}, 'Updated', 'a conflicting form writes nothing');
	form('save', { enabled => 1, actions => '' });
	eval { form('save', { %open, actions => 'machines', desc => 'New text' }) };
	like($@, qr/changed.*reload/i, 'a stale edit cannot restore a removed action');
	is($acl{'api_actions'}, '', 'the action stays revoked');
	my %fresh = form('edit', {}) =~ /$hidden/g;
	form('save', { %fresh, actions => 'machines' });
	is($acl{'api_actions'}, 'machines', 'a fresh form can grant the action again');

	# The API has no revision field for accounts either.
	ok(!exists($acl{'api_revision'}), 'no revision is stored');
	for my $action (qw(modify_api_account delete_api_account)) {
		eval { Cloudmin::CLI::api_input($action,
			{ name => 'automation', id => $fields{'id'}, revision => 1 }, 1) };
		like($@, qr/Unsupported field/, "$action accepts no revision");
		}
}
{
	# Webmin loads descriptions at request startup, before the account lock.
	open(my $other, '>>', "$config_directory/api-accounts.lock") or die $!;
	local *main::read_file = sub {
		ok(!flock($other, LOCK_EX | LOCK_NB), 'another save must wait before the first read');
		$_[1]->{'realname_automation'} = 'New name';
		return 1;
		};
	local *acl::get_user = sub { +{ %$user, real => $acl::gconfig{'realname_automation'} } };
	my $saved;
	local *acl::modify_user = sub {
		ok(!flock($other, LOCK_EX | LOCK_NB), 'the lock covers the login write');
		$saved = $_[1]->{'real'};
		};
	form('save', { actions => 'machines' });
	is($saved, 'New name', 'a partial edit keeps the newly saved description');
	ok(flock($other, LOCK_EX | LOCK_NB), 'the next save can start after the write');
}
{
	# Webmin writes the login before all its other files have been saved.
	my %stored = ( %$user, allow => '192.0.2.7', pass => 'old hash' );
	my %before = %stored;
	my %grants = %acl;
	local *acl::get_user = sub { +{ %stored } };
	local *acl::modify_user = sub {
		%stored = %{$_[1]};
		die "Webmin write failed\n";
		};
	eval { form('save', { ip_mode => 'deny', deny_ips => '192.0.2.9',
			      actions => '', desc => 'changed' }) };
	like($@, qr/Webmin write failed/, 'a later Webmin write failure is reported');
	is_deeply([ @stored{qw(allow deny pass real)} ], [ @before{qw(allow deny pass real)} ],
		  'the working login and address rule are restored');
	is_deeply(\%acl, \%grants, 'the old permissions are restored');
	{
		my $tries = 0;
		local *acl::modify_user = sub {
			%stored = %{$_[1]} unless $tries++;
			die "Webmin write failed\n";
			};
		eval { form('save', { ip_mode => 'deny', deny_ips => '192.0.2.9' }) };
		like($@, qr/login could not be restored/, 'an incomplete rollback is reported');
		is($acl{'api_disabled'}, 1, 'an uncertain login loses access');
		%acl = %grants;
	}
}
{
	my $vm = 'aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa';
	my $later = 'bbbbbbbb-1111-4111-8111-bbbbbbbbbbbb';
	ok($html =~ /<select[^>]*name="vm_mode"[^>]*>\s*<option value="selected" selected/s,
	   'editing an account with no assigned VMs keeps Selected only');
	form('save', { vm_mode => 'all', actions => 'machines statistics delete' });
	is(api_account_record($user)->{'vms'}, '*', 'All saves future VM access');
	form('save', { desc => 'Updated' });
	is(api_account_record($user)->{'vms'}, '*', 'a partial edit keeps All');
	@guests = map { { uuid => $_, name => $_, state => 'running',
			  vcpus => 1, memory_kib => 1024 } } ($vm, $later);
	like(form('edit', {}), qr/name="vm_mode"[^>]*>.*?value="all" selected/s,
	     'the saved mode is shown when the host gains a VM');

	# Send requests with the policy saved by the form.
	require "$module_root_directory/cloudmin-statistics-lib.pl";
	local *main::statistics_latest = sub { +{} };
	local *main::statistics_enabled = local *main::is_readonly_mode = sub { 0 };
	local $api_account = request_api_account();
	is_deeply([ map { $_->{'id'} } @{call_vm_api(1, 'machines', {})} ],
		  [ $vm, $later ], 'All lists VMs added after the grant');
	ok(call_vm_api(1, 'statistics', { id => $later })->{'version'},
	   'a granted action works directly on a new VM');
	eval { call_vm_api(1, 'start', { id => $later }) };
	like($@, qr/Action not allowed/, 'All does not grant another action');
	eval { call_vm_api(1, 'options', { id => $later }) };
	like($@, qr/deletion is not allowed/, 'All still requires ownership for deletion');
	ok(!Cloudmin::Access->new(\%acl)->allows('view', $later),
	   'the API assignment grants no access outside the endpoint');

	eval { form('save', { vm_mode => 'selected', vms => '*' }) };
	like($@, qr/Invalid virtual machine selection/, 'Selected accepts only individual VMs');
	form('save', { vm_mode => 'selected', vms => $vm });
	$api_account = request_api_account();
	is_deeply([ map { $_->{'id'} } @{call_vm_api(1, 'machines', {})} ],
		  [ $vm ], 'switching back narrows the next inventory request');
	eval { call_vm_api(1, 'statistics', { id => $later }) };
	like($@, qr/Access denied/, 'direct access to the other VM ends too');
	{
		my $job = 'c' x 32;
		local *ApiFormJobs::creation_ids = sub { +{ $later => $job } };
		local $guests[1]->{'cloudmin'} = { job => $job };
		ok(call_vm_api(1, 'statistics', { id => $later })->{'version'},
		   'Selected still includes a VM created by this account');
	}
	# An empty host inventory must preserve saved assignments on an unrelated edit.
	@guests = ();
	my $empty_host = form('edit', {});
	my ($assigned) = $empty_host =~ /<input\b(?=[^>]*type=['"]hidden['"])[^>]*name="vms"[^>]*value="([^"]*)"/;
	is($assigned, $vm, 'the form retains an assignment after the last VM is removed');
	form('save', { vm_mode => 'selected', vms => $assigned, desc => 'Empty host' });
	is(api_account_record($user)->{'vms'}, $vm, 'editing the description keeps the assignment');
	form('save', { vm_mode => 'selected' });
	is(api_account_record($user)->{'vms'}, '', 'an empty selection clears assignments');
	form('save', { desc => '', actions => '' });
	@guests = ();
}

{
	# A partial update can grant creation to an account with no defaults.
	my $action = 'modify_api_account';
	my %edit = ( name => 'automation', id => $acl{'api_id'}, token => 'test-token',
		     actions => 'create', templates => $id, plans => $id );
	eval { call_vm_api(1, $action, Cloudmin::CLI::api_input($action,
		{ %edit, 'default-plan' => '' }, 0)) };
	like($@, qr/Choose a default plan/, 'an explicit blank is not an omitted default');
	eval { call_vm_api(1, $action, Cloudmin::CLI::api_input($action, \%edit, 0)) };
	is($@, '', 'one allowed template and plan need no separate defaults on edit');
	is_deeply([ @acl{qw(api_template api_plan)} ], [ $id, $id ],
		  'both sole choices become the saved defaults');
}

my %create = ( actions => 'create', templates => $id, plans => $id,
	       template => $id, plan => $id );
form('save', \%create);
{
	local $api_account = \%acl;
	is(call_vm_api(1, 'options', {})->{'template'}, $id,
	   'the saved account can use the built-in template');
}
my $base = $store->get('template', $id);
$base->{'settings'}->{'pool'} = '11111111-2222-3333-4444-555555555555';
$store->save('template', $base);
form('save', \%create);
is($acl{'api_template'}, $id, 'a fixed pool allows an automatic network');
$base->{'settings'}->{'network'} = 'bridge:br0';
$store->save('template', $base);
my $child = $store->save('template', { name => 'Child', settings => {} });
my $child_id = $child->{'id'};
my $mixed = form('edit', { name => '', id => '' });
my ($defaults) = $mixed =~ /<select\b[^>]*name="template"[^>]*>(.*?)<\/select>/s;
like($defaults, qr/value="$id" selected>Default Template</,
     'a usable host default is preselected by name');
like($defaults, qr/>Child</, 'inherited templates are offered');
like($defaults, qr/>Virtualmin Pro with Apache</, 'Pro templates can be defaults');
{
	local $acl{'api_templates'} = $child_id;
	local $acl{'api_template'} = $child_id;
	my $edit = form('edit', {});
	my ($choices) = $edit =~ /<select\b[^>]*name="template"[^>]*>(.*?)<\/select>/s;
	like($choices, qr/value="$id" hidden disabled/,
	     'an unassigned template cannot be picked as the default');
	like($choices, qr/value="$child_id" selected>/,
	     'the assigned default remains selected');
}
my %before = %acl;
eval { form('save', { %create, template => $child_id }) };
like($@, qr/allowed default template/, 'an unapproved default is refused');
my $plan = $store->save('plan', { name => 'Test',
	settings => $store->get('plan', $id)->{'settings'} });
eval { form('save', { %create, plan_mode => 'selected', plans => $plan->{'id'} }) };
like($@, qr/Select an allowed default plan/,
     'saving Default Plan with only Test allowed is refused');
is_deeply(\%acl, \%before, 'a rejected default leaves permissions untouched');
form('save', { %create, templates => $child_id, template => $child_id,
	       plan => $id });
is($acl{'api_templates'}, $child_id, 'a child template inherits the default pool and network');
form('save', { actions => 'create machines' });
is($acl{'api_template'}, $child_id, 'a partial edit keeps the saved default');
local $api_account = \%acl;
my $request = resolve_creation_input({});
is_deeply([ @$request{qw(template plan)} ], [ $child_id, $id ],
	  'omitted IDs use the saved defaults');
eval { resolve_creation_input({ template => $id }) };
like($@, qr/allowed template/, 'a different explicit ID is still checked');
eval { form('save', { template => '' }) };
like($@, qr/Choose a default template/, 'creation needs an allowed default');
{
	# A missing default never makes an unassigned template available.
	local $acl{'api_template'};
	eval { resolve_creation_input({}) };
	like($@, qr/allowed template/, 'a missing default requires an explicit ID');
	ok(eval { resolve_creation_input({ template => $child_id }) },
	   'an explicitly allowed choice still works');
	}
my $pro_id = sprintf('%032x', 3);
form('save', { %create, templates => $pro_id, template => $pro_id });
is(call_vm_api(1, 'options', {})->{'template'}, $pro_id,
   'a Pro default can be granted without a license on the account');
form('save', { %create, template_mode => 'all', plan_mode => 'all' });
is($acl{'api_templates'}, '*', 'All overrides the hidden selection');
my $future = $store->save('template', { name => 'Later', settings => {} });
ok(eval { resolve_creation_input({ template => $future->{'id'} }) },
   'All includes usable templates created later');
my $static = $store->save('template',
	{ name => 'Static', settings => { address_mode => 'static' } });
eval { resolve_creation_input({ template => $static->{'id'} }) };
like($@, qr/allowed template/, 'All excludes unusable templates');
ok(eval { check_api_presets('clone', { template => $static->{'id'},
				       ipv4 => '192.0.2.9/24' }); 1 },
   'a clone can supply the address for a static template');
is(resolve_creation_input({ template => $pro_id })->{'software'},
   'virtualmin-pro', 'All includes Virtualmin Pro templates');
$base->{'settings'}->{'address_mode'} = 'static';
$store->save('template', $base);
my $empty = form('edit', { name => '', id => '' });
unlike($empty, qr/<select\b[^>]*name="template"/,
       'no default selector when no template can be used');
like($empty, qr/name="template"[^>]*value=""/, 'unusable host default is cleared');
like($empty, qr/name="templates_item" value="$id"[^>]*\bdisabled\b/,
     'a new account cannot select an unusable template');
ok($empty =~ m{Create or update a template on the <a\b[^>]*href=['"]edit_newtmpl\.cgi['"][^>]*>Machine Templates</a> page\.},
   'the empty state links to the template editor within the sentence');
{
	local $acl{'api_templates'} = $id;
	eval { resolve_creation_input({}) };
	like($@, qr/Select an allowed template/, 'creation rechecks selected templates');
	my $options = call_vm_api(1, 'options', {});
	is_deeply($options->{'templates'}, [], 'options omits a stale template');
	ok(!exists $options->{'template'}, 'options omits its unavailable default');
}
my $stale = form('edit', {});
my ($saved_default) = $stale =~ /<option value="([^"]+)" selected>Unavailable: Default Template</;
is($saved_default, $id, 'a stale saved default keeps its name and ID');
form('save', { enabled => 0, template => $saved_default, template_mode => 'all' });
is($acl{'api_template'}, $id, 'disabling the account preserves its default');
is($acl{'api_disabled'}, 1, 'a stale template cannot prevent revocation');
eval { form('save', { enabled => 1 }) };
like($@, qr/Needs a static IP address/, 're-enabling creation rechecks the presets');
eval { form('save', { actions => 'delete_disks' }) };
like($@, qr/delete_disks requires delete/, 'delete_disks needs the delete grant');
form('save', { actions => "delete\ndelete_disks" });
is($acl{'api_actions'}, 'delete delete_disks', 'both grants are saved');

# Render the list and submit its selected IDs using in-memory Webmin accounts.
{
	my %users = ( automation => $user, monitor => { name => 'monitor' } );
	my %ids = ( automation => 'a' x 32, monitor => 'b' x 32 );
	local *acl::list_users = sub { values %users };
	local *acl::delete_user = sub { delete $users{$_[0]} };
	local *main::get_module_acl = sub {
		return ( %acl, api_id => $ids{$_[0]},
			 api_actions => $_[0] eq 'automation' ? 'machines reboot' : '' );
		};
	my $list = form('list', {});
	unlike($list, qr/>Description</, 'empty descriptions occupy no column');
	like($list, qr/<summary>2<\/summary>.*?List virtual machines<br>Reboot/s,
	     'the action count expands to the editor labels');
	like($list, qr/data-order='0'><label[^>]*>0<\/label>/,
	     'zero actions have no expander');
	like($list, qr/name=['"]d['"][^>]*value=['"]$ids{automation}\b/,
	     'each checkbox submits an immutable account ID');
	$users{'monitor'}->{'real'} = 'Read <only>';
	like(form('list', {}), qr/>Description<.*?Read &lt;only&gt;/s,
	     'descriptions appear escaped when present');
	my %bulk = ( delete => 1, bulk => 1, d => join("\0", @ids{qw(automation monitor)}) );
	my $confirm = form('save', \%bulk);
	like($confirm, qr/automation, monitor/, 'confirmation names both accounts');
	is(scalar(keys %users), 2, 'opening confirmation keeps both accounts');
	eval { form('save', { %bulk, confirm => 1, token => 'wrong' }) };
	ok($@, 'bulk deletion needs a valid form token');
	eval { form('save', { %bulk, confirm => 1, d => '' }) };
	like($@, qr/Select at least one API account/, 'empty selection is rejected');
	$ids{'monitor'} = 'c' x 32;
	eval { form('save', { %bulk, confirm => 1 }) };
	like($@, qr/removed or replaced/, 'a changed ID invalidates confirmation');
	is(scalar(keys %users), 2, 'a stale selection deletes neither account');
	form('save', { %bulk, confirm => 1, d => join("\0", values %ids) });
	is(scalar(keys %users), 0, 'confirmation deletes the selected accounts');
	like(form('list', {}), qr/No API accounts.*?Create API account/s,
	     'the empty list offers creation');
	$users{'automation'} = $user;
	eval { form('save', { delete => 1, confirm => 1, id => 'f' x 32 }) };
	like($@, qr/removed or replaced/, 'a stale single-account edit is refused');
	form('save', { delete => 1, confirm => 1 });
	is(scalar(keys %users), 0, 'the edit form still deletes one account');
}
{
	local $remote_user = 'api-parent';
	my $actions = 'machines api_accounts create_api_account modify_api_account delete_api_account';
	my %users = ($remote_user => { name => $remote_user, allow => '192.0.2.1' });
	my %policies = ($remote_user => { %acl, api_id => 'a' x 32,
		api_all_vms => 1, api_disabled => 0, api_actions => $actions,
		api_templates => '', api_plans => '' });
	local $api_account = $policies{$remote_user};
	local *main::get_module_acl = sub {
		%{$policies{$_[0] // $remote_user} || {}}
		};
	local *acl::list_users = sub { values %users };
	local *main::save_module_acl = sub { $policies{$_[1]} = { %{$_[0]} } if $_[2] };
	local *acl::get_user = sub { $users{$_[0]} };
	local *acl::create_user = sub { $users{$_[0]->{'name'}} = $_[0] };
	local *acl::delete_user = sub { delete $users{$_[0]} };
	local *acl::generate_random_id = sub { 'c' x 32 };
	local *acl::check_password_restrictions = sub { undef };
	local *acl::encrypt_password = sub { '$6$test' };
	local *main::is_readonly_mode = sub { 0 };
	my %new = ( name => 'api-child', actions => 'machines', token => 'test-token',
		password => 'x' x 24 );
	for my $case ([ { actions => 'reboot' }, qr/Cannot delegate unassigned actions/ ],
		      [ { plans => '*' }, qr/Cannot delegate unassigned plans/ ],
		      [ { 'ip-mode' => 'all' }, qr/same client address/ ],
		      [ { vms => '', actions => 'create_api_account' },
			qr/require all virtual machines/ ]) {
		my ($extra, $error) = @$case;
		eval { call_vm_api(1, 'create_api_account', { %new, %$extra }) };
		like($@, $error, 'account creation enforces the delegation rules');
		ok(!$users{'api-child'}, 'rejection leaves no Webmin login');
		}
	{
		local $users{'api-child'};
		local $policies{'api-child'};
		eval { call_vm_api(1, 'create_api_account', { %new, enabled => 0,
			actions => 'reboot' }) };
		like($@, qr/Cannot delegate unassigned actions/,
		     'a creator cannot grant an unavailable action to a new disabled account');
		ok(!$users{'api-child'}, 'rejected creation leaves no login');
	}
	call_vm_api(1, 'create_api_account', { %new });
	is($policies{'api-child'}->{'api_parent'}, 'a' x 32, 'records the creating identity');
	is($users{'api-child'}->{'allow'}, '192.0.2.1', 'child inherits parent address rule');
	my %edit = ( name => 'api-child', id => 'c' x 32, token => 'test-token' );
	like(form('list', {}), qr/Created by.*?>api-parent<\/label>/s,
	     'the account list names the creator');
	my $login = sub {
		local $remote_user = $_[0] // 'api-child';
		return request_api_account();
		};
	is($login->()->{'api_actions'}, 'machines', 'child has its granted action');
	{
		local $policies{'api-child'}->{'api_actions'} = '*';
		is($login->()->{'api_actions'}, '', 'actions have no wildcard grant');
	}
	{
		local $policies{'api-child'}->{'api_parent_name'};
		ok(!eval { $login->() }, 'a grant without a creator name is refused');
	}
	{
		local $policies{'api-parent'}->{'api_disabled'} = 1;
		ok(!eval { $login->() }, 'a disabled creator blocks the child');
	}
	{
		local $policies{'api-parent'}->{'api_id'} = 'd' x 32;
		ok(!eval { $login->() }, 'reusing the creator name grants no access');
	}
	{
		local $policies{'api-parent'}->{'api_all_vms'} = 0;
		ok(!eval { $login->() }, 'removing host scope stops delegation');
	}
	{
		local $users{'api-parent'}->{'allow'} = '192.0.2.2';
		ok(!eval { $login->() }, 'changed client addresses block the child');
	}
	{
		local $policies{'api-parent'}->{'api_plans'} = 'small';
		local $policies{'api-child'}->{'api_plans'} = '*';
		local $policies{'api-child'}->{'api_actions'} = 'machines reboot';
		local $users{'api-grandchild'} = {
			name => 'api-grandchild', allow => '192.0.2.1' };
		local $policies{'api-grandchild'} = { %{$policies{'api-child'}},
			api_id => 'f' x 32, api_parent => 'c' x 32,
			api_parent_name => 'api-child' };
		my $listed = call_vm_api(1, 'api_accounts', {});
		is_deeply([ map { $_->{'name'} } @$listed ], [ 'api-child' ],
			  'a delegate lists only accounts it created directly');
		{
			local $api_account;
			my $all = call_vm_api(1, 'api_accounts', {});
			is_deeply([ sort map { $_->{'name'} } @$all ],
				  [ sort keys %users ], 'host administrators see every account');
		}
		my $active = $login->('api-grandchild');
		is($active->{'api_actions'}, 'machines', 'ancestor limits each grant');
		is($active->{'api_plans'}, 'small', 'ancestor limits future plans');
		local $policies{'api-parent'}->{'api_parent'} = 'c' x 32;
		local $policies{'api-parent'}->{'api_parent_name'} = 'api-child';
		ok(!eval { $login->() }, 'a cycle denies access');
	}
	call_vm_api(1, 'modify_api_account', { %edit, enabled => 0 });
	call_vm_api(1, 'modify_api_account', { %edit, enabled => 1 });
	ok($login->(), 'a parent can undo its own disable');
	form('save', { %edit, enabled => 0 });
	call_vm_api(1, 'modify_api_account', { %edit, enabled => 0 });
	eval { call_vm_api(1, 'modify_api_account', { %edit, enabled => 1 }) };
	like($@, qr/host administrator/, 'a parent cannot undo an admin disable');
	form('save', { %edit, enabled => 1 });
	eval { call_vm_api(1, 'modify_api_account', { %edit, actions => 'start' }) };
	like($@, qr/Cannot delegate/, 'edit cannot add an ungranted action');
	is($policies{'api-child'}->{'api_actions'}, 'machines', 'denied edit preserves grants');
	{
		local $policies{'api-child'}->{'api_parent'} = 'b' x 32;
		is_deeply(call_vm_api(1, 'api_accounts', {}), [],
			  'reusing a creator name does not restore its account list');
		for my $action (qw(modify_api_account delete_api_account)) {
			my %fields = %edit;
			$fields{'yes'} = 1 if $action eq 'delete_api_account';
			eval { call_vm_api(1, $action, \%fields) };
			like($@, qr/different administrator/, "$action refuses a different creator");
			}
		}
	eval { call_vm_api(1, 'modify_api_account', { %edit, enabled => 0,
		'ip-mode' => 'all' }) };
	like($@, qr/same client address/, 'disabling a child cannot remove the parent IP restriction');
	is($policies{'api-child'}->{'api_disabled'}, 0, 'a rejected edit leaves the child active');
	local $policies{'api-parent'}->{'api_actions'} =
		'modify_api_account delete_api_account';
	is($login->()->{'api_actions'}, '', 'removing an action revokes it');
	call_vm_api(1, 'modify_api_account', { %edit, enabled => 0 });
	is($policies{'api-child'}->{'api_disabled'}, 1,
	   'a parent can still disable its child after losing a grant');
	call_vm_api(1, 'modify_api_account', { %edit, enabled => 0 });
	eval { call_vm_api(1, 'modify_api_account', { %edit, actions => 'reboot' }) };
	like($@, qr/Cannot delegate unassigned actions/,
	     'a disabled child cannot receive a grant its parent lacks');
	is($policies{'api-child'}->{'api_actions'}, 'machines',
	   'repeating the disable request and rejecting the edit preserve the saved grants');
	eval { call_vm_api(1, 'modify_api_account', { %edit, enabled => 1 }) };
	like($@, qr/Cannot delegate unassigned actions/, 're-enabling a child rechecks its grants');
	call_vm_api(1, 'modify_api_account', { %edit, actions => '' });
	is($policies{'api-child'}->{'api_actions'}, '', 'can narrow its own child');
	call_vm_api(1, 'modify_api_account', { %edit, enabled => 1 });
	ok($login->(), 'the child is active before its creator is removed');
	{
		local $users{'api-parent'};
		eval { $login->() };
		like($@, qr/Delegating API account is unavailable/,
		     'deleting the creator blocks requests from its child');
	}
	local $policies{'api-child'}->{'api_actions'} = 'machines';
	call_vm_api(1, 'delete_api_account', { %edit, yes => 1 });
	ok(!$users{'api-child'}, 'can remove its own child');
}
done_testing();
