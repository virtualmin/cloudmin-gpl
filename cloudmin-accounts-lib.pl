# Webmin user operations shared by customer logins and dedicated API accounts.
use strict;
use warnings;
no warnings 'once';
use Fcntl qw(O_WRONLY O_CREAT O_NOFOLLOW LOCK_EX);
our ($module_name, $module_var_directory, $config_directory, %config);

# lock_cloudmin_accounts(callback) serializes changes to Webmin's shared files.
# Webmin locks individual files. Hold one lock across all files so two
# requests cannot both claim the same username.
sub lock_cloudmin_accounts
{
my ($callback) = @_;
sysopen(my $lock, "$module_var_directory/api-accounts.lock",
	O_WRONLY | O_CREAT | O_NOFOLLOW, 0600) or die "Cannot open account lock: $!\n";
flock($lock, LOCK_EX) or die "Cannot lock accounts: $!\n";
# Webmin rewrites its global configuration when saving a user. Read the
# latest settings under the lock so we preserve other users' changes.
local %main::read_file_cache;
local %main::read_file_missing;
local %main::acl_hash_cache;
local %main::acl_array_cache;
local %acl::gconfig;
# Keep Webmin's password file out of the change log and undo copies.
local $acl::no_log_file_changes = 1;
my $file = "$config_directory/config";
return with_data_lock($file, 1, sub {
	read_file($file, \%acl::gconfig) || die "Cannot read Webmin configuration\n";
	return $callback->();
	});
}

# valid_cloudmin_login(name) checks names for API and customer accounts.
sub valid_cloudmin_login
{
my ($name) = @_;
return defined($name) && !ref($name) && $name =~ /\A[a-z][a-z0-9_-]{0,63}\z/ &&
       $name !~ /\A(?:root|admin|sysadm|webmin)\z/;
}

# cloudmin_login_hash(name, password, minimum) checks the minimum length in
# characters and Webmin's password rules before hashing the password.
sub cloudmin_login_hash
{
my ($name, $password, $minimum) = @_;
# Count characters even when the form supplied UTF-8 bytes.
$password //= '';
utf8::decode($password) unless ref($password) || utf8::is_utf8($password);
die "Use a password of at least $minimum characters without line breaks\n"
	if ref($password) || length($password) < $minimum || $password =~ /[\0\r\n]/;
# Webmin checks password history and hashes the bytes used at login.
utf8::encode($password) if utf8::is_utf8($password);
my $error = acl::check_password_restrictions($name, $password);
die "$error\n" if $error;
my $salt = acl::generate_random_id() || die "Cannot generate password salt\n";
my $hash = acl::encrypt_password($password, '$6$'.substr($salt, 0, 16).'$');
die "SHA-512 password hashing is unavailable\n" unless $hash =~ /^\$6\$/;
return $hash;
}

# save_cloudmin_acl(policy, name, module) takes the same lock as
# acl/save_acl.cgi.
sub save_cloudmin_acl
{
my ($policy, $name, $module) = @_;
with_data_lock("$config_directory/$module/$name.acl", 1, sub {
	save_module_acl($policy, $name, $module, 1);
	});
}

# create_cloudmin_login(user, policy) keeps the login locked until Webmin
# and Cloudmin permissions are saved. The caller holds the account lock.
sub create_cloudmin_login
{
my ($user, $policy) = @_;
my $id = $policy->{'api_id'} || $policy->{'login_job'};
my $name = $user->{'name'};
my $hash = $user->{'pass'};
my %global = ( rpc => 0, fileunix => 'nobody' );
if ($policy->{'api_id'}) {
	# Dedicated API accounts can use only the Cloudmin API endpoint.
	$global{'api_only'} = 'server-manager/api.cgi';
	}
else {
	# Use restricted defaults if the customer's Cloudmin ACL goes missing.
	$global{'negative'} = 1;
	# Hide host users and groups and limit the file chooser to an empty
	# directory.
	$global{'uedit_mode'} = $global{'gedit_mode'} = 1;
	$global{'root'} = "$module_var_directory/empty";
	make_dir($global{'root'}, 0700, 1) or
		die "Cannot create the Webmin file chooser directory\n";
	}
$user->{'modules'} = [ $module_name ];
$user->{'pass'} = '!'.$id;
my $created;
my $saved = eval {
	acl::create_user($user);
	$created = 1;
	save_cloudmin_acl(\%global, $name, '');
	save_cloudmin_acl($policy, $name, $module_name);
	$user->{'pass'} = $hash;
	acl::modify_user($name, $user);
	1;
	};
if (!$saved) {
	my $error = $@;
	eval {
		# Webmin can fail after writing the locked account. The
		# temporary password marker identifies the account created by
		# this request.
		my $partial = !$created && acl::get_user($name);
		acl::delete_user($name) if $created ||
			($partial && $partial->{'pass'} eq '!'.$id);
		};
	$error .= "Cloudmin could not remove the new Webmin login. Check the account before trying again.\n" if $@;
	die $error;
	}
}

# prepare_vm_login(name, password) validates the login and returns only the
# password hash.
sub prepare_vm_login
{
my ($name, $password) = @_;
die "Webmin login creation is disabled\n" unless ($config{'webmin_login'} // 0) eq '1';
die "Use up to 64 characters for the username. Start with a lowercase letter and use only a-z, digits, underscores or hyphens. The names root, admin, sysadm and webmin are reserved.\n"
	unless valid_cloudmin_login($name);
foreign_require('acl', 'acl-lib.pl');
die "This username is already in use by a Webmin or Unix account\n" if acl::get_user($name) || defined(getpwnam($name));
return cloudmin_login_hash($name, $password, 12);
}

# add_vm_login(uuid, job, name, hash) assigns the same initial permissions
# during VM creation and later. The caller holds the account lock.
sub add_vm_login
{
my ($uuid, $job, $name, $hash) = @_;
create_cloudmin_login({ name => $name, pass => $hash },
	{ admin => 0, noconfig => 1, vms => $uuid, login_job => $job,
	  power => 1, console => 1, force => 0, terminal => 0, password => 0 });
}

# create_vm_login(request, job) grants access only to the VM just defined.
sub create_vm_login
{
my ($request, $job) = @_;
my $name = $request->{'webmin_user'};
local $main::error_must_die = 1;
foreign_require('acl', 'acl-lib.pl');
lock_cloudmin_accounts(sub {
	# Another job or Webmin administrator may have taken the name.
	die "This username is already in use by a Webmin or Unix account\n"
		if acl::get_user($name) || defined(getpwnam($name));
	add_vm_login($request->{'uuid'}, $job, $name, $request->{'webmin_user_hash'});
	});
reload_miniserv();
plugin_server_event('create_webmin_login', { uuid => $request->{'uuid'}, webmin_user => $name });
}

# vm_login_assignments() indexes logins by creation job and UUID.
# A replacement VM can reuse a UUID, so both values must match.
sub vm_login_assignments
{
my (%users, %logins);
read_acl(undef, \%users);
foreach my $name (keys %users) {
	next unless grep { $_ eq $module_name } @{$users{$name}};
	my %policy = get_module_acl($name, $module_name, 1, 1);
	next unless $policy{'login_job'} && $policy{'vms'};
	push(@{$logins{$policy{'login_job'}}{$policy{'vms'}}},
	     { name => $name, admin => $policy{'admin'}, api_id => $policy{'api_id'} });
	}
return \%logins;
}

# vm_login_user(uuid, job, [cleanup]) returns the VM's dedicated account.
# If a login was copied or given other modules, refuse edits and skip
# automatic removal so we never delete an account we cannot identify.
sub vm_login_user
{
my ($uuid, $job, $cleanup) = @_;
my $logins = vm_login_assignments()->{$job}->{$uuid} || return;
my $login = $logins->[0];
if (@$logins == 1 && valid_cloudmin_login($login->{'name'}) &&
    ($login->{'admin'} // '') eq '0' && !$login->{'api_id'}) {
	foreign_require('acl', 'acl-lib.pl');
	my $user = acl::get_user($login->{'name'});
	return $user if $user && join(' ', @{$user->{'modules'} || []}) eq $module_name;
	}
die "Cloudmin cannot identify a dedicated login for this machine. Check its Webmin user permissions.\n" unless $cleanup;
return;
}

# remove_vm_login(uuid, job) removes the current login when the VM is deleted.
sub remove_vm_login
{
my ($uuid, $job) = @_;
local $main::error_must_die = 1;
foreign_require('acl', 'acl-lib.pl');
my $removed = lock_cloudmin_accounts(sub {
	my $user = vm_login_user($uuid, $job, 1) || return;
	acl::delete_user($user->{'name'});
	return $user->{'name'};
	});
if ($removed) {
	reload_miniserv();
	plugin_server_event('remove_webmin_login', { uuid => $uuid, webmin_user => $removed });
	}
}

# vm_login_editor(vm) returns the local VM and login details needed for edits.
# Host and plan permissions apply only when adding a login.
sub vm_login_editor
{
my ($vm) = @_;
my $job = ($vm->{'cloudmin'} || {})->{'job'} // '';
return unless ($config{'libvirt_uri'} || 'qemu:///system') eq 'qemu:///system' &&
	      $job =~ /\A[a-f0-9]{32}\z/;
my $uuid = $vm->{'uuid'};
my $user = vm_login_user($uuid, $job);
if (!$user) {
	return unless ($config{'webmin_login'} // 0) eq '1';
	my $creation = get_vm_jobs()->get($job) || return;
	my $request = $creation->{'request'};
	return unless ($request->{'uuid'} // '') eq $uuid;
	# A VM created without a plan uses the current default plan's
	# permission.
	my $plans = get_presets(1)->list('plan');
	my $id = $request->{'plan'} || $plans->{'default'};
	my ($plan) = grep { $_->{'id'} eq $id } @{$plans->{'entries'}};
	return unless $plan && $plan->{'allow_webmin_login'};
	}
return { job => $job, uuid => $uuid, user => $user };
}

# vm_login_scope(editor, [removing]) ties a token to the caller, VM and login.
# A password change invalidates open forms. Removal needs separate confirmation.
sub vm_login_scope
{
my ($editor, $removing) = @_;
my $user = $editor->{'user'} || {};
return join("\0", api_job_owner(), 'vm-login', @$editor{qw(uuid job)},
	    $user->{'name'} // '', $user->{'pass'} // '', $removing ? 'remove' : 'edit');
}

# vm_login_locked(user) recognizes Webmin's disabled and pending logins.
sub vm_login_locked
{
my ($user) = @_;
return $user->{'pass'} eq '*LK*' || $user->{'pass'} =~ /^!/;
}

# call_vm_login_api(action, input, vm_grant) handles one VM's customer login.
# The revision prevents a stale request from changing a replacement login.
sub call_vm_login_api
{
my ($action, $input, $vm_grant) = @_;
my $id = $input->{'id'};
require_access('view', $id);
if ($action eq 'get_webmin_login') {
	my $vm = get_libvirt()->get_domain($id, 1);
	die "Virtual machine not found\n" unless $vm && $vm->{'uuid'} eq $id;
	my $editor = vm_login_editor($vm);
	my $result = { id => $id, name => $vm->{'name'}, available => $editor ? 1 : 0 };
	if ($editor) {
		# Issuing a revision requires a write lock on the signing key.
		$result->{'revision'} = get_image_jobs()->form_token(vm_login_scope($editor))
			unless is_readonly_mode();
		if (my $user = $editor->{'user'}) {
			$result->{'webmin_user'} = $user->{'name'};
			$result->{'locked'} = vm_login_locked($user) ? 1 : 0;
			}
		}
	return $result;
	}
get_image_jobs()->check_token(api_job_owner(), $input->{'token'});
die "Confirmation requires yes=1\n" if $action eq 'delete_webmin_login' && !$input->{'confirm'};
return save_vm_login($input, $action, $vm_grant);
}

# save_vm_login(input, [action, vm_grant]) rechecks the VM and its login
# under lock before applying a browser or API request.
sub save_vm_login
{
my ($input, $operation, $vm_grant) = @_;
my $password = delete $input->{'webmin_user_password'};
if ($vm_grant) {
	die "Virtual machine changes are disabled in read-only mode\n" if is_readonly_mode();
	require_cloudmin_license();
	}
else {
	require_access('manage');
	}
my $uuid = $input->{'id'} // '';
die "Invalid virtual machine ID\n"
	unless $uuid =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i;
local $main::error_must_die = 1;
my $jobs = get_vm_jobs();
my $result = $jobs->lock('create-host', sub {
	$jobs->assert_guest_available($uuid);
	my $vm = get_libvirt()->get_domain($uuid, 1);
	die "Virtual machine not found\n" unless $vm && $vm->{'uuid'} eq $uuid;
	foreign_require('acl', 'acl-lib.pl');
	return lock_cloudmin_accounts(sub {
		my $editor = vm_login_editor($vm) ||
			die "Webmin login is unavailable for this virtual machine\n";
		my $forms = get_image_jobs();
		my $user = $editor->{'user'};
		my $remove = $operation ? $operation eq 'delete_webmin_login' : $input->{'remove_login'};
		my $confirmed = $remove && $input->{'confirm'};
		# API requests send yes=1 with the current revision. The browser
		# receives a separate token with the removal prompt.
		$forms->check_token(vm_login_scope($editor, !$operation && $confirmed),
			$operation ? $input->{'revision'} : $input->{'token'});
		# An API request to create a login must never reset an existing
		# password, even if another request created the login first.
		if ($operation) {
			die "A Webmin login already exists for this machine\n"
				if $user && $operation eq 'create_webmin_login';
			die "No Webmin login for this machine\n"
				if !$user && $operation ne 'create_webmin_login';
			}
		my ($action, $name);
		if ($remove) {
			die "No Webmin login to remove\n" unless $user;
			$name = $user->{'name'};
			return { name => $name, vm => $vm->{'name'},
				 token => $forms->form_token(vm_login_scope($editor, 1)) }
				unless $confirmed;
			acl::delete_user($name);
			$action = 'remove';
			}
		elsif ($user) {
			$name = $user->{'name'};
			die "This Webmin login is locked. Unlock it before resetting the password.\n"
				if vm_login_locked($user);
			$user->{'pass'} = cloudmin_login_hash($name, $password, 12);
			acl::modify_user($name, $user);
			my %mini;
			get_miniserv_config(\%mini);
			acl::delete_session_user(\%mini, $name) if $mini{'session'};
			$action = 'reset';
			}
		else {
			$name = $input->{'webmin_user'};
			my $hash = prepare_vm_login($name, $password);
			add_vm_login($uuid, $editor->{'job'}, $name, $hash);
			$action = 'create';
			}
		webmin_log($action.'_webmin_login', 'vm', $uuid,
			   { name => $vm->{'name'}, username => $name });
		return { action => $action, id => $uuid, webmin_user => $name };
		});
	});
if ($result->{'action'}) {
	reload_miniserv();
	plugin_server_event($result->{'action'}.'_webmin_login',
			    { uuid => $uuid, webmin_user => $result->{'webmin_user'} });
	}
return $result;
}
1;
