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
	}
}
1;
