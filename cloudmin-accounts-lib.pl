# Webmin user operations shared by customer logins and dedicated API accounts.
use strict;
use warnings;
no warnings 'once';
use Fcntl qw(O_WRONLY O_CREAT O_NOFOLLOW LOCK_EX);
our ($api_account, $module_name, $module_var_directory, $config_directory, %config);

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

# vm_login_assignments([by_name]) indexes logins by creation job and VM UUID.
# Each entry in vms matches the job at the same position in login_job.
# If supplied, by_name also receives the logins keyed by username.
sub vm_login_assignments
{
my ($by_name) = @_;
my (%users, %logins);
read_acl(undef, \%users);
foreach my $name (keys %users) {
	next unless grep { $_ eq $module_name } @{$users{$name}};
	my %policy = get_module_acl($name, $module_name, 1, 1);
	next unless $policy{'login_job'} && $policy{'vms'};
	my @vms = split(' ', $policy{'vms'});
	my @jobs = split(' ', $policy{'login_job'});
	next unless @jobs && @jobs == @vms;
	my %jobs;
	@jobs{@vms} = @jobs;
	# Older single-VM logins use the creation job ID as their login ID.
	my $login = { name => $name, jobs => \%jobs, policy => \%policy,
		      id => $policy{'login_id'} || $jobs[0] };
	$login->{'valid'} = valid_cloudmin_login($name) && @{$users{$name}} == 1 &&
		($policy{'admin'} // '') eq '0' && !$policy{'api_id'} &&
		keys(%jobs) == @vms &&
		!grep { !/\A[a-f0-9]{32}\z/ } ($login->{'id'}, @jobs);
	$by_name->{$name} = $login if $by_name;
	foreach my $uuid (@vms) {
		my $other = $logins{$jobs{$uuid}}{$uuid};
		# A manually copied account makes ownership ambiguous.
		$other->{'valid'} = $login->{'valid'} = 0 if $other;
		$logins{$jobs{$uuid}}{$uuid} = $login;
		}
	}
return \%logins;
}

# vm_login_user(login) returns the account only if a single customer login
# matches the VM and has access to Cloudmin alone.
sub vm_login_user
{
my ($login) = @_;
return unless $login && $login->{'valid'};
foreign_require('acl');
return acl::get_user($login->{'name'});
}

# existing_vm_login(name, [id], [logins]) checks the account ID when supplied.
# A replacement account with the same name must not inherit the VM.
sub existing_vm_login
{
my ($name, $id, $logins) = @_;
vm_login_assignments($logins = {}) unless $logins;
my $login = $logins->{$name};
die "Select an existing Cloudmin customer login\n"
	unless vm_login_user($login) && (!defined($id) || $login->{'id'} eq $id);
return $login;
}

# vm_login_form_input(input) ignores hidden fields the browser may autofill.
# An existing login choice includes both the username and the account ID.
sub vm_login_form_input
{
my ($input) = @_;
my $choice = $input->{'webmin_login'} // 0;
die "Invalid Webmin login choice\n" unless $choice =~ /\A[012]\z/;
my $selected = delete $input->{'webmin_choice'};
delete @{$input}{qw(existing_webmin_user webmin_login_id)};
delete @{$input}{qw(webmin_user webmin_user_password)} if $choice ne '1';
if ($choice eq '2') {
	die "Select an existing Cloudmin customer login\n"
		unless ($selected // '') =~ /\A([a-z][a-z0-9_-]*):([a-f0-9]{32})\z/;
	@{$input}{qw(existing_webmin_user webmin_login_id)} = ($1, $2);
	}
}

# prepare_vm_login(name, password, input, [logins]) checks the request and
# returns the username with a password hash or an existing login ID.
sub prepare_vm_login
{
my ($name, $password, $input, $logins) = @_;
my $existing = $input->{'existing_webmin_user'};
die "Webmin login creation is disabled\n" unless ($config{'webmin_login'} // 0) eq '1';
if (defined $existing) {
	die "Do not supply a new username or password for an existing login\n"
		if defined $name || defined $password;
	die "Sharing a Webmin login requires access to all virtual machines\n"
		if $api_account && ($api_account->{'api_all_vms'} // '') ne '1';
	my $login = existing_vm_login($existing, $input->{'webmin_login_id'}, $logins);
	return { webmin_user => $existing, webmin_login_id => $login->{'id'} };
	}
die "Use up to 64 characters for the username. Start with a lowercase letter and use only a-z, digits, underscores or hyphens. The names root, admin, sysadm and webmin are reserved.\n"
	unless valid_cloudmin_login($name);
foreign_require('acl');
die "This username is already in use by a Webmin or Unix account\n" if acl::get_user($name) || defined(getpwnam($name));
return { webmin_user => $name, webmin_user_hash => cloudmin_login_hash($name, $password, 12) };
}

# change_vm_assignment(login, uuid, [job]) grants access to a VM when given
# a job ID. Otherwise it revokes access and deletes the login if no VMs remain.
# The caller holds the account lock.
sub change_vm_assignment
{
my ($login, $uuid, $job) = @_;
my $name = $login->{'name'};
my %jobs = %{$login->{'jobs'}};
if ($job) {
	die "This login already has access to the virtual machine\n" if exists $jobs{$uuid};
	$jobs{$uuid} = $job;
	}
else {
	delete $jobs{$uuid};
	return acl::delete_user($name) unless %jobs;
	}
my @vms = sort keys %jobs;
with_data_lock("$config_directory/$module_name/$name.acl", 1, sub {
	# Reread the permissions under lock to keep any recent grant changes.
	local %main::read_file_cache;
	my %policy = get_module_acl($name, $module_name, 1, 1);
	die "The Webmin login changed. Reload the login details and try again.\n"
		if grep { ($policy{$_} // '') ne ($login->{'policy'}->{$_} // '') }
			qw(login_id login_job vms admin api_id);
	$policy{'login_id'} = $login->{'id'};
	$policy{'vms'} = join(' ', @vms);
	$policy{'login_job'} = join(' ', @jobs{@vms});
	save_module_acl(\%policy, $name, $module_name, 1);
	});
}

# add_vm_login(uuid, job, request, [logins]) runs under the account lock.
# The editor just checked the login under this lock. A queued job must
# check again because the account may have changed since submission.
sub add_vm_login
{
my ($uuid, $job, $request, $logins) = @_;
my $name = $request->{'webmin_user'};
if (my $id = $request->{'webmin_login_id'}) {
	my $login = $logins ? $logins->{$name} : existing_vm_login($name, $id);
	return change_vm_assignment($login, $uuid, $job);
	}
die "This username is already in use by a Webmin or Unix account\n"
	if !$logins && (acl::get_user($name) || defined(getpwnam($name)));
my $grants = Cloudmin::Access::login_permissions($request->{'webmin_permissions'});
$grants->{'guest_keys'} = 0 unless has_ssh_key_manager();
create_cloudmin_login({ name => $name, pass => $request->{'webmin_user_hash'} },
	{ %$grants, admin => 0, noconfig => 1, vms => $uuid, login_job => $job,
	  login_id => substr(Cloudmin::Images::generate_id(), 0, 32) });
}

# create_vm_login(request, job) assigns a login after defining the VM.
sub create_vm_login
{
my ($request, $job) = @_;
local $main::error_must_die = 1;
foreign_require('acl');
lock_cloudmin_accounts(sub {
	add_vm_login($request->{'uuid'}, $job, $request);
	});
reload_miniserv();
plugin_server_event('create_webmin_login', { uuid => $request->{'uuid'}, webmin_user => $request->{'webmin_user'} });
}

# remove_vm_login(uuid, job) drops one assignment on deletion or rollback.
sub remove_vm_login
{
my ($uuid, $job) = @_;
local $main::error_must_die = 1;
foreign_require('acl');
my $removed = lock_cloudmin_accounts(sub {
	my $login = vm_login_assignments()->{$job}->{$uuid};
	return unless vm_login_user($login);
	change_vm_assignment($login, $uuid);
	return $login->{'name'};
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
my %logins;
my $login = vm_login_assignments(\%logins)->{$job}->{$uuid};
my $editor = { job => $job, uuid => $uuid };
if ($login) {
	$editor->{'login'} = $login;
	$editor->{'user'} = vm_login_user($login) ||
		die "Cloudmin cannot identify the customer login for this machine. Check the account's Webmin permissions.\n";
	$editor->{'shared'} = keys(%{$login->{'jobs'}}) > 1 ? 1 : 0;
	}
else {
	return unless ($config{'webmin_login'} // 0) eq '1';
	my $plan = vm_creation_plan($uuid, $job, 1);
	return unless $plan && $plan->{'allow_webmin_login'};
	$editor->{'logins'} = \%logins;
	$editor->{'webmin_permissions'} = $plan->{'webmin_permissions'};
	}
return $editor;
}

# vm_login_scope(editor, [removing]) ties a token to the caller, VM and login.
# A password or assignment change invalidates open forms, including any
# pending confirmation to remove access.
sub vm_login_scope
{
my ($editor, $removing) = @_;
my $user = $editor->{'user'} || {};
my $login = $editor->{'login'};
return join("\0", api_job_owner(), 'vm-login', @$editor{qw(uuid job)},
	    $user->{'name'} // '', $user->{'pass'} // '',
	    $login ? ($login->{'id'}, $login->{'policy'}->{'vms'}) : (),
	    $removing ? 'remove' : 'edit');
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
			$result->{'shared'} = $editor->{'shared'};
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
	foreign_require('acl');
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
			return { name => $name, vm => $vm->{'name'}, shared => $editor->{'shared'},
				 token => $forms->form_token(vm_login_scope($editor, 1)) }
				unless $confirmed;
			change_vm_assignment($editor->{'login'}, $uuid);
			$action = 'remove';
			}
		elsif ($user) {
			$name = $user->{'name'};
			die "Resetting the password for a shared login requires access to all virtual machines\n"
				if $editor->{'shared'} && $api_account &&
				   ($api_account->{'api_all_vms'} // '') ne '1';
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
			my $login = prepare_vm_login($input->{'webmin_user'}, $password, $input, $editor->{'logins'});
			$name = $login->{'webmin_user'};
			$login->{'webmin_permissions'} = $editor->{'webmin_permissions'};
			add_vm_login($uuid, $editor->{'job'}, $login, $editor->{'logins'});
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
