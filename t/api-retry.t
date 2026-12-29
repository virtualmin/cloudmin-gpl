use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use CloudminTest;
use Test::More;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
our $module_root_directory = abs_path("$Bin/..");
our $module_var_directory = tempdir(CLEANUP => 1);
our $remote_user = 'fixture';
require "$module_root_directory/cloudmin-lib.pl";
require "$module_root_directory/lib/Cloudmin/CLI.pm";

{
	package RetryImages;

	# check_token(self, owner, token) Accepts only this
	# fixture's submitted token.
	sub check_token
	{
	die 'Bad token' if ($_[2] ne 'fixture-token');
	}
	package RetryJobs;

	# lock(self, resource, callback) lets the request enter immediately.
	sub lock
	{
	return $_[2]->();
	}

	# get(self, id, owner) Models an already completed
	# creation owned by this user.
	sub get
	{
	return { id => $_[1], owner => $_[2], state => 'complete',
		 events => [ ],
		 request => { name => 'Existing VM', image => 'a' x 32 } };
	}
	}

# Repeated submission never needs a real libvirt or systemd connection.
{
	no warnings qw(redefine once);
	local *main::is_readonly_mode = sub { return 0; };
	local *main::get_vm_service = sub { return {
		jobs => bless({ }, 'RetryJobs'),
		images => bless({ }, 'RetryImages') }; };
	my $input = { token => 'fixture-token', name => 'Existing VM',
		      image => 'a' x 32 };
	my $result = call_vm_api(1, 'create', { %$input });
	is($result->{'state'}, 'complete',
	   'an identical retry returns the existing job');
	my $normalized = call_vm_api(1, 'create', { %$input,
						    name => ' Existing VM ',
						    image =>
							    ' '.('a' x 32).' ' });
	is($normalized->{'id'}, $result->{'id'},
	   'retry normalization matches initial validation');
	# A reused token cannot change the guest, image or installation mode.
	for my $change ( { name => 'Other VM' }, { image => 'b' x 32 },
			 { image => [ ] }, { install_source => 'iso' },
			 { webmin_user => 'different' } ) {
		ok(!eval { call_vm_api(1, 'create',
				       { %$input, %$change }); 1 },
		   'a different VM cannot silently reuse a completed form');
		like($@, qr/Reload the page/,
		     'the rejected retry explains how to submit a new VM');
		}
	}
# Preset selection is part of the retry identity, not a new settings lookup.
{
	no warnings qw(redefine once);
	# is_readonly_mode() permits the fixture's retry submission.
	local *main::is_readonly_mode = sub { 0 };
	# get_vm_service() supplies stores without connecting to libvirt.
	local *main::get_vm_service = sub { return {
		jobs => bless({ }, 'RetryJobs'), images =>
							 bless({ },
							       'RetryImages') }; };
	# get(self, id, owner) supplies a completed job with
	# resolved preset values.
	local *RetryJobs::get = sub { return { id => $_[1], owner => $_[2],
					       state => 'complete',
					       events => [ ],
					       request =>
						       { name => 'Preset VM',
							 image => 'a' x 32,
							 install_source => 'iso',
							 template => 'b' x 32,
							 plan => 'c' x 32 } }; };
	# get_presets() fails if reconnection reads current preset values.
	local *main::get_presets =
		sub { die "Preset files must not be read on retry\n" };
	# Completed jobs keep resolved settings even after their presets change.
	my $fields =
		{ token => 'fixture-token', name => 'Preset VM', template =>
									 'b' x 32, plan => 'c' x 32 };
	is(call_vm_api(1, 'create', { %$fields })->{'state'}, 'complete',
	   'preset retry uses the resolved job after preset deletion or modification');
	foreach my $kind (qw(template plan)) {
		# Reject a different preset on an existing attempt.
		ok(!eval { call_vm_api(1, 'create',
				       { %$fields, $kind => 'd' x 32 }); 1 },
		   "retry cannot change $kind selection");
		like($@, qr/Reload the page/,
		     'changed selection requires a fresh token');
		}
	# A script can lose the first reply and retry after its defaults change.
	local *main::require_cloudmin_license = sub {};
	local $main::api_account = { api_id => 'a' x 32, api_actions => 'create',
		api_templates => '*', api_plans => '*',
		api_template => 'b' x 32, api_plan => 'd' x 32 };
	my $retry = { token => $fields->{'token'}, name => $fields->{'name'} };
	for my $request ($retry, $fields) {
		my $job = eval { call_vm_api(1, 'create', { %$request }) };
		is($job->{'state'}, 'complete',
		   'API retry keeps saved presets after a default change or deletion') or diag $@;
		}
	eval { call_vm_api(1, 'create', { %$retry, plan => 'd' x 32 }) };
	like($@, qr/Reload the page/, 'an explicit change still needs a new attempt');

	# A second request can arrive before the first saves the job and
	# consumes the reviewed password. It gets the lock only after that save.
	my $saved = \&RetryJobs::get;
	my $available;
	local *RetryJobs::get = sub { $available ? $saved->(@_) : undef };
	local *RetryJobs::lock = sub { $available = 1; return $_[2]->() };
	my $job = eval { call_vm_api(1, 'create', { %$retry }) };
	is($job->{'state'}, 'complete',
	   'an overlapping retry reuses the job without preparing another VM') or diag $@;
	$available = 0;
	eval { call_vm_api(1, 'create', { %$retry, name => 'Other VM' }) };
	like($@, qr/Reload the page/, 'an overlapping request cannot change the VM name');
	}

# New submissions take host-key policy from module configuration only.
{
	package KeySettingJobs;

	# get(self, id, owner) models a fresh request with no previous job.
	sub get
	{
	return undef;
	}

	# submit(self, id, owner, resource, request) retains
	# normalized settings.
	sub submit
	{
	return { id => $_[1], state => 'queued',
		 request => $_[4] };
	}

	# delete_credential(self, id, owner) needs no disk
	# state in this fixture.
	sub delete_credential
	{
	}

	# spawn(self, id, callback) prevents creation of a
	# real background process.
	sub spawn
	{
	}
	package KeySettingVMs;

	# prepare(self, input, [options], [hash]) Keeps the template's installer
	# without probing a real host.
	sub prepare
	{
	return { name => 'fixture', image => 'a' x 32,
		 install_source => $_[1]->{'install_source'},
		 software => $_[1]->{'software'} };
	}
	package main;
	no warnings qw(redefine once);
	local *KeySettingJobs::lock = sub { $_[2]->(); };
	our %config;
	local *main::is_readonly_mode = sub { 0 };
	local *main::get_vm_password_hash = sub { undef };
	my $saved;
	local *KeySettingJobs::submit = sub { $saved = $_[4];
		return { id => $_[1], state => 'queued', request => $saved }; };
	local *main::get_vm_service = sub { bless({ jobs => bless({ },
								  'KeySettingJobs'),
						    images => bless({ },
								    'RetryImages') }, 'KeySettingVMs') };
	for my $enabled ( 0, 1 ) {
		local $config{'machine_host_ssh_key'} = $enabled;
		call_vm_api(1, 'create',
			    { token => 'fixture-token',
			      host_ssh_key => !$enabled });
		is($saved->{'host_ssh_key'}, $enabled,
		   'creation input cannot override module key policy');
		}
	my $store = Cloudmin::Presets->new(directory => tempdir(CLEANUP => 1),
		access => sub {}, lock => sub { 1 }, unlock => sub {}, log => sub {});
	local *main::get_presets = sub { $store };
	local *main::foreign_require = sub {};
	local *acl::get_user = sub { undef };
	local *acl::check_password_restrictions = sub { undef };
	local *acl::generate_random_id = sub { 'c' x 32 };
	local *acl::encrypt_password = sub { '$6$fixture' };
	my $blocked = $store->save('plan', { name => 'No customer accounts',
		settings => { cpus => 1, memory_mib => 1024, disk_gib => 20 },
		allow_webmin_login => 0 });
	{
		my %fields = ( token => 'fixture-token', webmin_user => 'fixture-customer',
			       webmin_user_password => 'x' x 12 );
		eval { call_vm_api(1, 'create', { %fields }) };
		like($@, qr/login creation is disabled/, 'creation checks the host feature');
		local $config{'webmin_login'} = 1;
		$saved = undef;
		for my $action (qw(review create)) {
			my $input = Cloudmin::CLI::api_input($action, {
				token => 'fixture-token', name => 'fixture', plan => $blocked->{'id'},
				'webmin-user' => $fields{'webmin_user'}, 'webmin-password' => 'x' x 12 }, 0);
			eval { call_vm_api(1, $action, $input) };
			like($@, qr/plan does not allow/, "local $action respects the saved plan");
			}
		$store->update('plan', 'default', [ $blocked->{'id'} ]);
		eval { call_vm_api(1, 'create', { %fields, allow_webmin_login => 1 }) };
		like($@, qr/plan does not allow/, 'omitting the plan cannot override its permission');
		ok(!$saved, 'denied login never submits a job');
		call_vm_api(1, 'create', { token => 'fixture-token', plan => $blocked->{'id'} });
		ok($saved && !$saved->{'webmin_user'}, 'the same plan still permits creation without a login');
		$store->update('plan', 'default', [ Cloudmin::Presets::default_id() ]);
		my $default = $store->get('plan', Cloudmin::Presets::default_id());
		$default->{webmin_permissions}->{force} = 0;
		$default->{webmin_permissions}->{edit_memory} = 1;
		$store->save('plan', $default);
		eval { call_vm_api(1, 'review', { %fields, webmin_user_password => 'short' }) };
		like($@, qr/at least 12/, 'review checks the minimum Webmin password length');
		{
			local *acl::get_user = sub { +{ name => $_[0] } };
			eval { call_vm_api(1, 'create', { %fields }) };
			like($@, qr/already in use/, 'existing users are never assigned or replaced');
			}
		my $review = call_vm_api(1, 'review', { %fields });
		ok(!exists($review->{'webmin_user_hash'}), 'review omits the customer hash');
		require "$module_root_directory/cloudmin-progress.pl";
		local $ENV{'REQUEST_METHOD'} = 'POST';
		local *main::error_setup = local *main::show_machine_progress = sub {};
		local *main::error_message = sub { $_[0] };
		for my $enabled (0, 1) {
			local %main::in = ( %fields, vm_operation => 'create', webmin_login => $enabled );
			submit_machine('create');
			is(exists($saved->{'webmin_user'}) ? 1 : 0, $enabled,
			   'the form sends customer credentials only when a login is requested');
			}
		$fields{webmin_permissions} = { admin => 1, force => 1 };
		my $job = call_vm_api(1, 'create', \%fields);
		is_deeply($saved->{webmin_permissions}, $default->{webmin_permissions},
			  'an omitted plan uses the host default and ignores submitted grants');
		is($saved->{'webmin_user'}, 'fixture-customer', 'job stores the new login name');
		is($saved->{'webmin_user_hash'}, '$6$fixture', 'worker receives only a hash');
		ok(!exists($fields{'webmin_user_password'}) &&
		   !exists($saved->{'webmin_user_password'}) &&
		   !exists($job->{'webmin_user_hash'}), 'credentials stay private');
		# Browsers can autofill hidden username and password fields.
		local $main::module_name = 'server-manager';
		local *main::read_acl = sub { $_[1]->{customer} = [ $main::module_name ] };
		local *main::get_module_acl = sub { ( admin => 0, login_job => 'a' x 32,
			vms => '11111111-2222-3333-4444-555555555555' ) };
		local *acl::get_user = sub { +{ name => 'customer', modules => [ $main::module_name ] } };
		local %main::in = ( token => 'fixture-token', vm_operation => 'create', webmin_login => 2,
			webmin_choice => 'customer:'.('a' x 32), webmin_user => 'unused',
			webmin_user_password => 'hidden' );
		submit_machine('create');
		is($saved->{'webmin_user'}, 'customer', 'the selected login overrides the hidden username');
		is($saved->{'webmin_login_id'}, 'a' x 32, 'the job identifies the selected account');
		ok(!exists $saved->{'webmin_user_hash'} && !exists $saved->{'webmin_permissions'},
		   'the job omits the hidden password and the plan permissions');
		local *KeySettingJobs::get = sub { +{ id => $_[1], state => 'complete',
			request => { %$saved, name => 'guest', image => 'a' x 32 } } };
		my %repeat = ( token => 'fixture-token', name => 'guest', image => 'a' x 32 );
		is(call_vm_api(1, 'create', { %repeat, existing_webmin_user => 'customer' })->{'state'},
		   'complete', 'repeating an assignment reuses the original job');
		eval { call_vm_api(1, 'create', { %repeat, webmin_user => 'customer' }) };
		like($@, qr/Reload the page/, 'a retry cannot switch from sharing to creating a login');
	}
	# Even an enabled module policy cannot add managed SSH
	# keys to an ISO install.
	local $config{'machine_host_ssh_key'} = 1;
	call_vm_api(1, 'create',
		    { token => 'fixture-token', install_source => 'iso' });
	is($saved->{'host_ssh_key'}, 0,
	   'installer never enables managed host access');
	{
		# Use the account's default Pro template and the remote field names.
		local *main::require_cloudmin_license = sub {};
		local $main::api_account = { api_id => 'b' x 32, api_actions => 'create',
			api_templates => '*', api_plans => '*',
			api_template => sprintf('%032x', 3), api_plan => Cloudmin::Presets::default_id() };
		my %vm = ( token => 'fixture-token', name => 'pro.example.test' );
		$saved = undef;
		eval { call_vm_api(1, 'create', { %vm }) };
		like($@, qr/Enter the Virtualmin Pro serial number and license key/,
		     'a Pro creation without a license reports the missing fields');
		ok(!$saved, 'no job was queued');
		my %login = ( 'webmin-user' => 'fixture-client', 'webmin-password' => 'x' x 12 );
		eval { call_vm_api(1, 'create', { %vm, %login }) };
		like($@, qr/webmin_login permission/, 'a VM creation grant alone cannot create host users');
		local $main::api_account->{'api_actions'} = 'create webmin_login';
		local $config{'webmin_login'} = 1;
		eval { call_vm_api(1, 'review', { %vm, 'existing-webmin-user' => 'customer' }) };
		like($@, qr/all virtual machines/,
		     'an API account limited to specific VMs cannot reuse a login');
		{
			local $main::api_account->{'api_plan'} = $blocked->{'id'};
			for my $action (qw(review create)) {
				eval { call_vm_api(1, $action, { %vm, %login }) };
				like($@, qr/plan does not allow/, "API $action checks the account's default plan");
				}
			ok(!$saved, 'an API login grant cannot override the plan');
			}
		my $job = call_vm_api(1, 'create', { %vm, %login,
			'serial-number' => '123', 'license-key' => 'fixture-key' });
		is($saved->{'webmin_user'}, 'fixture-client', 'API permission allows a customer login');
		is_deeply([ @{$saved->{webmin_permissions}}{qw(force edit_memory)} ], [ 0, 1 ],
			  'the API account plan supplies the permissions stored with the job');
		is_deeply([ @$saved{qw(virtualmin_serial virtualmin_key)} ],
			  [ '123', 'fixture-key' ], 'the corrected request supplies the installer license');
		ok(!exists($job->{'virtualmin_serial'}) && !exists($job->{'virtualmin_key'}),
		   'the public job omits the license');
		}
	# Non-root creators must not inherit stored host logins from shared
	# templates. prepare(self, input, [options], [password_hash]) enables
	# template registration.
	local *KeySettingVMs::prepare =
		sub { return { name => 'fixture', image => 'a' x 32,
			       software => 'virtualmin-gpl',
			       auth_type => 'password',
			       webmin_register => 1 }; };
	my $registrations = 0;
	# require_webmin_registration() records permission checks
	# without native writes.
	local *main::require_webmin_registration = sub { $registrations++; };
	call_vm_api(1, 'create',
		    { token => 'fixture-token', password => 'fixture-secret' });
	is($saved->{'webmin_register'}, 0,
	   'non-root creation disables template registration');
	ok(!exists($saved->{'webmin_password'}),
	   'non-root creation retains no proxy password');
	is($registrations, 0,
	   'non-root creation does not need Servers Index grants');
	# Root may use the same template only after checking native
	# registration grants.
	local $remote_user = 'root';
	call_vm_api(1, 'create',
		    { token => 'fixture-token', password => 'fixture-secret' });
	is($saved->{'webmin_register'}, 1,
	   'root keeps the template registration setting');
	is($saved->{'webmin_password'}, 'fixture-secret',
	   'root retains the submitted login for registration');
	is($registrations, 1,
	   'root still needs native registration permissions');
	}
# The real hashing helper must ignore cloud credentials for an ISO install.
is(get_vm_password_hash(undef,
			{ install_source => 'iso', auth_type => 'password' },
			'ignored'),
   undef,
   'installer ignores submitted cloud credentials without saving a hash');

# Existing management jobs retain fingerprints made with the previous encoder.
{
	package FingerprintJobs;

	# get(self, id, owner) returns the job captured
	# before the encoder change.
	sub get
	{
	return $_[0]->{'saved'};
	}

	# lock(self, resource, callback) needs no disk lock
	# for this saved fixture.
	sub lock
	{
	return $_[2]->();
	}
	}
{
	my $fields = { id => '11111111-2222-3333-4444-555555555555',
		       description => "Caf\x{e9} \x{65e5}\x{672c} \x{1f642}",
		       memory_mib => 950 };
	my $fingerprint =
		sha256_hex(WebminCore::convert_to_json($fields, 0, 1, 1));
	my $jobs =
		bless({ saved =>
				{ id => 'saved-job', state => 'complete',
				  events => [ ],
				  request => { fingerprint => $fingerprint } } },
		      'FingerprintJobs');
	no warnings qw(redefine once);
	local *main::is_readonly_mode = sub { 0 };
	local *main::get_vm_service = sub { return { jobs => $jobs,
						     images => bless({ },
								     'RetryImages') }; };
	my $result =
		call_vm_api(1, 'update', { %$fields,
					   token => 'fixture-token' });
	is($result->{'id'}, 'saved-job',
	   'UTF-8 retry matches the saved canonical fingerprint');
	ok(!eval { call_vm_api(1, 'update',
			       { %$fields, token => 'fixture-token',
				 memory_mib => 951 }); 1 },
	   'changed settings still reject reuse of the same token');
	like($@, qr/different settings/,
	     'changed fingerprint is reported explicitly');
	}
done_testing();
