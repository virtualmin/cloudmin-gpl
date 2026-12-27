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
1;
