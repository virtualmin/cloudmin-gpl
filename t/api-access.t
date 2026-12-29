use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use CloudminTest;
use WebminCore qw(get_module_acl read_acl write_file write_file_contents);
use Test::More;
use File::Copy qw(copy);
use File::Temp qw(tempdir);
our (%access, $api_account, $api_scope, $module_name, $remote_user,
     $module_root_directory, $module_var_directory);
$module_root_directory = "$Bin/..";
$module_var_directory = tempdir(CLEANUP => 1);
$module_name = 'server-manager';
$remote_user = 'automation';
require "$module_root_directory/cloudmin-lib.pl";
require "$module_root_directory/lib/Cloudmin/CLI.pm";
require "$module_root_directory/api-access-admin-lib.pl";

my $endpoint = 'server-manager/api.cgi';
# Upgrades must retain other API endpoints and reload MiniServ only once.
{
	no warnings qw(redefine once);
	local $INC{'server-manager-lib.pl'} = __FILE__;
	require "$module_root_directory/postinstall.pl";
	my %server = ( session => 1, sessiononly => '/virtual-server/remote.cgi',
		       pidfile => "$module_var_directory/miniserv.pid" );
	my ($writes, @reloads);
	local *main::get_miniserv_config_file = sub { 'miniserv.conf' };
	local *main::lock_file = sub {};
	local *main::unlock_file = sub {};
	local *main::get_miniserv_config = sub { %{$_[0]} = %server; 1 };
	local *main::put_miniserv_config = sub { %server = %{$_[0]}; $writes++ };
	local *main::write_file_contents = sub { push(@reloads, $_[0]) };
	setup_cloudmin_api_auth() for 1..2;
	is($server{'sessiononly'}, "/virtual-server/remote.cgi /$endpoint",
		'only the API requires HTTP authentication');
	is($writes, 1, 'reinstall skips an unchanged configuration');
	is_deeply(\@reloads, [ "$module_var_directory/reload-flag" ],
		  'one reload is queued even when the PID file is missing');
	$server{'reloadflag'} = "$module_var_directory/custom-reload";
	delete $server{'sessiononly'};
	setup_cloudmin_api_auth();
	is($reloads[1], $server{'reloadflag'}, 'honours a custom MiniServ reload flag');
}
my $account = 'a' x 32;
my $vm = 'aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa';
my $other = 'bbbbbbbb-1111-4111-8111-bbbbbbbbbbbb';
our %saved = ( admin => 0, noconfig => 1, api_id => $account, api_disabled => 0,
	       api_actions => 'start', vms => $vm, power => 1,
	       api_templates => '', api_plans => '' );
{
	no warnings qw(redefine once);
	local *main::webmin_user_api_only = sub { $endpoint };
	local *main::get_module_acl = sub {
		die unless $_[2] && $_[3];
		return %saved;
		};
	is_deeply(request_api_account(), \%saved,
	          'reads explicit permissions without defaults');
	{
		local $saved{'admin'} = 1;
		ok(!eval { request_api_account(); 1 },
		   'refuses administrator fallback');
	}
	{
		local $saved{'api_disabled'} = 1;
		ok(!eval { request_api_account(); 1 },
		   'disabled account cannot request even options');
	}
	{
		local %saved;
		ok(!eval { request_api_account(); 1 },
		   'missing ACL denies the whole endpoint');
	}
	{
		local $access{'api_id'} = $account;
		$endpoint = 'virtual-server/remote.cgi';
		ok(!eval { request_api_account(); 1 },
		   'another endpoint is denied');
	}
	foreach my $user (qw(root operator)) {
		local $remote_user = $user;
		local %access = ( admin => $user eq 'root' ? 1 : 0 );
		# Webmin returns undef when the user has no api_only setting.
		$endpoint = $user eq 'root' ? undef : '';
		eval { request_api_account() };
		like($@, qr/Only dedicated API accounts/,
		     "ordinary Webmin login $user cannot use the remote API");
		}
}
{
	no warnings qw(redefine once);
	local $api_account = \%saved;
	local *main::is_readonly_mode = sub { 0 };
	local *main::get_vm_jobs = sub { bless {}, 'FixtureJobs' };
	local *FixtureJobs::creation_ids = sub { +{} };
	local *main::get_libvirt = sub { die "unexpected guest lookup\n" };
	my $options = call_vm_api(1, 'options', {});
	is_deeply($options,
		  { actions => [ 'start' ], templates => [ ], plans => [ ] },
		  'options contains the account policy only');
	for my $action (qw(shutdown unknown)) {
		eval { call_vm_api(1, $action, { id => $vm }) };
		like($@, qr/Action not allowed/, "start does not grant $action");
		}
	eval { call_vm_api(1, 'start', {}) };
	like($@, qr/Missing required field: id/, 'an allowed action reports missing fields');
	eval { call_vm_api(1, 'start', { id => $other }) };
	like($@, qr/Access denied/, 'start on an unassigned VM is denied');
	local $api_scope = Cloudmin::Access->new(\%saved);
	ok(eval { check_api_action('start', { id => $vm }); 1 },
	   'assigned start reaches power controls');

	local $saved{'api_actions'} = 'create delete';
	local $saved{'api_templates'} = 'c' x 32;
	local $saved{'api_plans'} = 'd' x 32;
	local *main::api_account_presets = sub {
		+{ entries => [ { id => $saved{'api_'.$_[0].'s'} } ] };
		};
	my %create = ( template => $saved{'api_templates'},
		       plan => $saved{'api_plans'}, name => 'guest' );
	ok(eval { check_api_presets('create', \%create); 1 },
	   'approved template and plan');
	foreach my $action (qw(review create)) {
		foreach my $field (qw(pool network cpus saved-key saved_ssh_keys start username api_id
				      software serial-number-file license-key-file)) {
			eval { call_vm_api(1, $action, { %create, $field => 1 }) };
			like($@, qr/Unsupported field/, "$action refuses $field overrides");
			}
	}
	eval { call_vm_api(1, 'options', { id => $vm }) };
	like($@, qr/deletion is not allowed/,
	     'assignment alone cannot review deletion');
	my %deletion = ( id => $vm, 'confirm-name' => 'guest', revision => 'rev', yes => 1 );
	for my $targets ('vda', [ 'vda' ]) {
		eval { call_vm_api(1, 'delete', { %deletion, disk => $targets }) };
		like($@, qr/requires the delete_disks permission/,
		     'selecting a disk needs the extra grant');
		}
	ok(eval { check_api_action('delete', { %deletion, disk => [] }); 1 },
	   'deleting a VM and keeping its disks needs only delete');
	{
		local $saved{'api_actions'} = 'delete delete_disks';
		ok(eval { check_api_action('delete', { %deletion, disk => [ 'vda' ] }); 1 },
		   'both grants allow requesting disk removal');
		eval { call_vm_api(1, 'delete_disks', { id => $vm }) };
		like($@, qr/Action not allowed/, 'an extra grant is not a command');
		}
	my $old_owner = api_job_owner();
	local $saved{'api_id'} = 'b' x 32;
	isnt(api_job_owner(), $old_owner,
	     'recreating a username separates tokens and jobs');
}
# Compare grants with the real commands, including their review requests.
{
	no warnings qw(redefine once);
	local $api_account = { %saved, api_actions => '' };
	local *main::is_readonly_mode = sub { 0 };
	local *main::get_vm_jobs = sub { bless {}, 'FixtureJobs' };
	local *FixtureJobs::creation_ids = sub { +{} };
	my %catalog = map { $_->{'id'} => $_ } api_action_catalog();
	is($_->{'scope'}, 'host', "$_->{'id'} can exceed the plan size and requires All")
		for @catalog{qw(update grow_disk)};
	my %previews = ( clone_options => 'clone', image_options => 'capture_image',
		pool_review => 'unregister_pool', volume_review => 'delete_volume',
		bridge_remove_review => 'bridge_remove', review => 'create' );
	my %actions;
	foreach my $command (@{Cloudmin::CLI::commands()}) {
		next if $command->{'name'} eq 'api';
		my $action = $command->{'action'};
		my $id = $action eq 'options' ? $command->{'subset'} : $action;
		ok($catalog{$id}, "$command->{'name'} has a grant");
		$actions{$_} = 1 for grep { defined } $action, $command->{'prepare'},
			@{$command->{'additional_actions'} || []},
			map { $_->{'action'} } values %{$command->{'options'}};
		}
	# Check the HTTP help against the complete command and review list.
	local *main::cloudmin_pro = sub { 1 };
	local %main::text;
	open(my $lang, '<', "$module_root_directory/lang/en") or die $!;
	while (<$lang>) { chomp; $main::text{$1} = $2 if /^([^=]+)=(.*)$/; }
	close($lang);
	{
		local $api_account->{'api_all_vms'} = 1;
		local $api_account->{'api_actions'} = join(' ', keys %catalog);
		my $help = api_action_help()->{'actions'};
		is_deeply([ sort keys %$help ], [ sort keys %actions ],
			  'help lists every callable action and no permission-only names');
		my %read = map { $_ => 1 } Cloudmin::CLI::read_actions();
		for my $name (sort keys %actions) {
			my $entry = $help->{$name};
			ok(length($entry->{'description'}) &&
			   $entry->{'method'} eq ($read{$name} ? 'GET' : 'POST') &&
			   ($entry->{'parameters'} =~ /^token\b/ ? !$read{$name} : $read{$name}),
			   "$name has help with the correct method and token requirement");
			}
		like($help->{update}->{parameters}, qr/\bmemory=MiB\b/, 'help shows memory units');
		like($help->{clone}->{parameters}, qr/\bnew-name\b/, 'help uses the clone option');
		like($help->{delete}->{parameters}, qr/\bdisk\b/, 'disk grant exposes disk selection');
		unlike($help->{create}->{parameters}, qr/\b(memory|disk|password-file)\b/,
			'HTTP creation is limited to presets and inline credentials');
		unlike($help->{create}->{parameters}, qr/webmin-user/, 'disabled feature stays out of help');
		local $main::config{'webmin_login'} = 1;
		like(api_action_help('review')->{'parameters'}, qr/webmin-password.*webmin-user/,
		     'help lists enabled customer login options with both grants');
		for my $action (qw(create review create_webmin_login)) {
			like(api_action_help($action)->{'parameters'}, qr/existing-webmin-user/,
			     "$action lists existing-webmin-user with access to all VMs");
			local $api_account->{'api_all_vms'} = 0;
			unlike(api_action_help($action)->{'parameters'}, qr/existing-webmin-user/,
			       "$action hides existing-webmin-user with limited VM access");
			}
		local $api_account->{'api_actions'} = 'create';
		unlike(api_action_help('create')->{'parameters'}, qr/webmin-user/,
		       'create alone has no customer login fields');
		like($help->{create}->{parameters}, qr/ssh-key\.\.\./, 'multiple keys are supported');
		like($help->{create}->{parameters}, qr/\[license-key\].*\[serial-number\]/,
		     'creation help lists the per-VM license fields');
		local $api_account->{'api_actions'} = 'host_statistics delete';
		like(api_action_help('statistics')->{'parameters'}, qr/id=host/,
		     'host-only monitoring documents the host selector');
		unlike(api_action_help('delete')->{'parameters'}, qr/\bdisk\b/,
		       'deleting disks needs a separate grant');
		local $api_account->{'api_actions'} = 'create guest_ssh_keys';
		local *main::cloudmin_pro = sub { 0 };
		is_deeply([ sort keys %{api_action_help()->{'actions'}} ],
			  [ qw(create options review) ], 'creation includes review and GPL hides Pro actions');
		local *main::is_readonly_mode = sub { 1 };
		is_deeply([ keys %{api_action_help()->{'actions'}} ], ['options'],
			  'read-only mode omits changes and the corresponding POST reviews');
	}
	{
		local $api_account->{'api_actions'} = 'statistics host_statistics';
		like(api_action_help('statistics')->{'parameters'}, qr/^id=UUID /,
		     'restricted monitoring requires an assigned VM');
	}
	my $fields = Cloudmin::CLI::api_options(1);
	for my $action (sort keys %actions) {
		next if $action eq 'options';
		eval { call_vm_api(1, $action, {}) };
		like($@, qr/Action not allowed/, "$action requires its grant before field validation");
		my $id = $previews{$action} // $action;
		if ($catalog{$id}->{'scope'} eq 'host') {
			local $api_account->{'api_actions'} = $id;
			eval { call_vm_api(1, $action, { id => $vm }) };
			like($@, qr/require all virtual machines/, "$action requires All");
			local $api_account->{'api_all_vms'} = 1;
			local $api_scope = Cloudmin::Access->new($api_account);
			is(api_action_grant($action, { id => $vm })->{'id'}, $id,
				"All and $id authorize $action");
			}
		elsif ($catalog{$id}->{'scope'} eq 'vm') {
			local $api_account->{'api_actions'} = $id;
			# Supply required fields so each action reaches the assignment check.
			my %request = map { $_ => 1 } grep { $fields->{$action}->{$_}->{required} }
				keys %{$fields->{$action}};
			eval { call_vm_api(1, $action, { %request, id => $other }) };
			like($@, qr/Access denied/, "$action refuses an unassigned VM");
			}
		}
	local *main::get_vm_service = sub { bless { jobs => get_vm_jobs() }, 'FixtureService' };
	local *FixtureService::options = sub { +{ capabilities => { cpus => 4 },
		images => [{ id => 'image', url => 'private' }], catalogue_images => [],
		domains => [$other] } };
	local $api_account->{'api_actions'} = 'capabilities';
	ok(!exists call_vm_api(1, 'options', {})->{'capabilities'}, 'restricted inventory stays private');
	local $api_account->{'api_all_vms'} = 1;
	my $opts = call_vm_api(1, 'options', {});
	is_deeply($opts->{'capabilities'}, { cpus => 4 }, 'host grant adds only its inventory');
	ok(!exists($opts->{'images'}) && !exists($opts->{'domains'}), 'other inventory stays private');
	$api_account->{'api_actions'} = 'images';
	my $image = call_vm_api(1, 'options', {})->{'images'}->[0];
	is($image->{'id'}, 'image', 'image inventory includes its selector');
	ok(!exists $image->{'url'}, 'image inventory omits private download URLs');
	$api_account->{'api_actions'} = 'clone backup save_notification_rule';
	eval { call_vm_api(1, 'backup', { id => $vm, schedule => 'external' }) };
	like($@, qr/Unsupported field/, 'manual backup cannot change a retention group');
	eval { call_vm_api(1, 'save_notification_rule', { rule => {}, target => {} }) };
	like($@, qr/save_notification_target permission/, 'inline destination needs its own grant');
	local $api_account->{'api_actions'} = 'settings update';
	local *main::get_vm_manager = sub { bless {}, 'FixtureManager' };
	local *FixtureManager::settings = sub { +{ id => $vm, disks => [], volumes => ['other'] } };
	my $settings = call_vm_api(1, 'settings', { id => $vm });
	is($settings->{'id'}, $vm, 'settings reads the assigned guest');
	ok(!exists($settings->{'volumes'}), 'settings omits host volumes');
	eval { call_vm_api(1, 'update', { id => $vm, changes => [] }) };
	like($@, qr/Unsupported field/, 'hardware updates cannot substitute for device grants');
	{
		local $api_scope = Cloudmin::Access->new($api_account);
		local $api_account->{'api_actions'} = 'add_guest_ssh_key clone';
		my %guest = ( id => $vm, user => 'example' );
		is(check_api_action('add_guest_ssh_key', { %guest, 'public-key' => 'key' })
			->{'id'}, 'add_guest_ssh_key', 'pasted public keys need no library');
		eval { call_vm_api(1, 'add_guest_ssh_key', { %guest, key => 'saved' }) };
		like($@, qr/ssh_keys permission/, 'adding a saved key needs library access');
		eval { call_vm_api(1, 'clone', { id => $vm, 'new-name' => 'copy',
			revision => 'rev', 'saved-key' => 'saved' }) };
		like($@, qr/ssh_keys permission/,
		     'selecting a clone key needs library access');
		$api_account->{'api_actions'} .= ' ssh_keys';
		ok(check_api_action('add_guest_ssh_key', { %guest, key => 'saved' }),
		   'the library grant allows using a saved public key');
		}
	local $api_account->{'api_actions'} = 'cancel';
	local *main::is_readonly_mode = sub { 1 };
	eval { call_vm_api(1, 'cancel', { job => 'e' x 32 }) };
	like($@, qr/read-only/, 'job control respects read-only mode');
	}
SKIP: {
	skip 'SQLite job store is unavailable', 11 unless eval { Cloudmin::Jobs::dependencies(); 1 };
	no warnings qw(redefine once);
	my $jobs = Cloudmin::Jobs->new(directory => tempdir(CLEANUP => 1),
		lock_file => sub { 1 }, unlock_file => sub {}, log => sub {});
	local *main::get_vm_jobs = sub { $jobs };
	local *main::is_readonly_mode = sub { 0 };
	local *main::get_vm_service = sub { +{ jobs => $jobs, images => bless({}, 'FixtureToken') } };
	local *FixtureToken::check_token = sub { die "Wrong owner\n" unless $_[1] eq $_[2] };
	local $api_account = { %saved, api_actions => 'status recover discard cancel cancel_cleanup' };
	my $owner = api_job_owner();
	{
		# A new attempt still needs an allowed plan, as does a preview.
		local *main::require_cloudmin_license = sub {};
		local *main::api_account_presets = sub { +{ entries => [ { id => 'fixture' } ] } };
		local $api_account = { %$api_account, api_actions => 'create clone',
			api_all_vms => 1, api_templates => '*', api_plans => '*' };
		for my $action (qw(create review clone)) {
			my %fields = $action eq 'clone'
				? ( id => $vm, 'new-name' => 'copy', revision => 'rev' )
				: ( name => 'guest', template => 'fixture' );
			eval { call_vm_api(1, $action, { %fields, token => $owner, plan => 'other' }) };
			like($@, qr/allowed plan/, "$action refuses an ungranted plan");
			}
	}
	my $id = '1' x 32;
	$jobs->submit($id, $owner, 'vm:clone', { name => 'clone', uuid => $other,
		operation => 'clone', source_uuid => $vm });
	$jobs->update($id, sub { $_[0]->{'state'} = 'complete' });
	is($jobs->creation_ids($owner)->{$other}, $id, 'the clone belongs to its creator');
	is(call_vm_api(1, 'status', { job => $id })->{'id'}, $id, 'creator can inspect the clone job');
	{
		local $api_account->{'api_actions'} = 'list';
		# Give the account an unfinished job older than its 50 recent jobs.
		my $older = 'e' x 32;
		$jobs->submit($older, $owner, 'vm:older', { name => 'older' });
		my $db = $jobs->connect(1);
		$db->do('UPDATE jobs SET created = 1 WHERE id = ?', undef, $older);
		$db->disconnect();
		for my $n (1 .. 50) {
			my $recent = sprintf('%032x', $n);
			$jobs->submit($recent, $owner, "vm:recent-$n", {});
			$jobs->update($recent, sub { $_[0]->{'state'} = 'complete' });
			}
		$jobs->submit('f' x 32, 'another-owner', 'vm:other', {});
		my $list = call_vm_api(1, 'list', {});
		is_deeply([ scalar(@$list), $list->[0]->{'id'} ], [ 51, $older ],
			  'history includes the older unfinished job and only jobs owned by this account');
	}
	local $api_account->{'api_id'} = 'b' x 32;
	for my $action (qw(status recover discard cancel cancel_cleanup)) {
		my %fields = ( job => $id, token => api_job_owner() );
		$fields{'yes'} = 1 if $action eq 'cancel_cleanup';
		eval { call_vm_api(1, $action, \%fields) };
		like($@, qr/Job not found/, "replacement login cannot use $action on the old job");
		}
}
# Socket services authorize the identity stored in the session database.
{
	no warnings qw(redefine once);
	require SDBM_File;
	require Fcntl;
	# Use Cloudmin's real permission defaults for successive socket clients.
	local $main::no_miniserv_userdb = 1;
	local $WebminCore::config_directory = $module_var_directory;
	local @WebminCore::root_directories = ($module_var_directory);
	my $dir = "$module_var_directory/$module_name";
	mkdir($dir) or die $!;
	copy("$module_root_directory/$_", "$dir/$_") or die $! for qw(defaultacl negativeacl);
	write_file_contents("$module_var_directory/webmin.acl",
		"automation: $module_name\nadmin: $module_name\ncustomer: $module_name\n");
	write_file("$module_var_directory/automation.acl", { api_only => 'server-manager/api.cgi' });
	write_file("$module_var_directory/customer.acl", { negative => 1 });
	write_file("$dir/customer.acl", { vms => $vm });
	my $path = "$module_var_directory/sessions";
	local *main::foreign_require = sub {};
	local *main::get_miniserv_config = sub {};
	local *acl::hash_session_id = sub { "key:$_[0]" };
	local *acl::open_session_db = sub {
		tie(%acl::sessiondb, 'SDBM_File', $path,
		    Fcntl::O_RDWR() | Fcntl::O_CREAT(), 0600) || die $!;
		$acl::sessiondb{'key:session'} = 'automation '.time();
		$acl::sessiondb{"key:$_"} = "$_ ".time() for qw(admin customer);
		};
	ok(!session_access('session'),
	   'dedicated API login cannot use the status or relay socket');
	is(session_access('admin')->{'user'}, 'admin',
	   'ordinary module session works with a hashed lookup');
	ok(!session_access('key:session'), 'a stored key is refused as a session ID');
	ok(!session_access('missing'), 'unknown session is refused');
	ok(session_access('admin')->{'policy'}->allows('manage'), 'administrator starts with host access');
	my $customer = session_access('customer')->{'policy'};
	ok($customer->allows('view', $vm) && !$customer->allows('view', $other),
	   'customer can only see the assigned VM');
	ok(session_access('admin')->{'policy'}->allows('manage'),
	   'checking the customer leaves administrator access unchanged');
}
done_testing();
