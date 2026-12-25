# Administration of Cloudmin's Webmin API-only logins.
use strict;
use warnings;
no warnings 'once';
use Fcntl qw(O_WRONLY O_CREAT O_NOFOLLOW LOCK_EX);
our ($module_name, $config_directory, $module_var_directory, $api_account,
     $remote_user);

# api_account_admin() checks the host grant and Webmin's API-only support.
sub api_account_admin
{
die "Host administrator access is required\n" unless can_access('manage');
die "API accounts require Webmin 2.680 or later\n"
	unless defined(&WebminCore::webmin_user_api_only);
foreign_require('acl', 'acl-lib.pl');
}

# api_account_record(user) returns only settings safe to display or log.
sub api_account_record
{
my ($user) = @_;
return unless $user && (webmin_user_api_only($user->{'name'}) // '')
	eq 'server-manager/api.cgi';
my %acl = get_module_acl($user->{'name'}, $module_name, 1, 1);
return unless ($acl{'api_id'} // '') =~ /\A[a-f0-9]{32}\z/;
return { name => $user->{'name'}, id => $acl{'api_id'},
	 ($acl{'api_parent'} ? ( parent => $acl{'api_parent'} ) : ()),
	 ($acl{'api_parent_name'}
		? ( parent_name => $acl{'api_parent_name'} ) : ()),
	 desc => $user->{'real'} // '',
	 enabled => api_acl_enabled(\%acl) ? 1 : 0,
	 ip_mode => $user->{'allow'} ? 'allow'
		 : $user->{'deny'} ? 'deny' : 'all',
	 ips => $user->{'allow'} || $user->{'deny'} || '',
	 api_account_grants(\%acl) };
}

# api_account_grants(acl) expresses saved and proposed permissions in the
# same form, including the separate flag for all virtual machines.
sub api_account_grants
{
my ($acl) = @_;
my $vms = ($acl->{'api_all_vms'} // '') eq '1' ? '*'
	: join(' ', grep { $_ ne '*' } split(' ', $acl->{'vms'} // ''));
return ( vms => $vms, map { $_ => $acl->{'api_'.$_} // '' }
		qw(actions templates plans template plan) );
}

# apply_api_parent_limits(account) limits this login's grants to those every
# creator still holds. It refuses the login if any creator is deleted,
# replaced, disabled or limited to selected VMs, or if a creator's address
# rule no longer matches this login's rule.
sub apply_api_parent_limits
{
my ($account) = @_;
my $child = $account;
my %seen = ($child->{'id'} => 1);
while (my $id = $child->{'parent'}) {
	my $parent = api_account_record(
		acl::get_user($child->{'parent_name'} // ''));
	die "Delegating API account is unavailable\n"
		unless !$seen{$id}++ && $parent && $parent->{'id'} eq $id &&
		       $parent->{'enabled'} && $parent->{'vms'} eq '*';
	die "Delegated client address restriction has changed\n"
		if $parent->{'ip_mode'} ne 'all' &&
		   ($parent->{'ip_mode'} ne $child->{'ip_mode'} ||
		    $parent->{'ips'} ne $child->{'ips'});
	foreach my $field (qw(actions templates plans)) {
		my $limit = $parent->{$field};
		next if $field ne 'actions' && $limit eq '*';
		$account->{$field} =
			$field ne 'actions' && $account->{$field} eq '*'
				? $limit
				: join(' ', grep { api_has($limit, $_) }
					    split(' ', $account->{$field}));
		}
	$child = $parent;
	}
}

# list_api_accounts() returns every API login to a host administrator. An API
# account sees only logins whose saved creator ID is its own.
sub list_api_accounts
{
api_account_admin();
my @accounts = map { api_account_record($_) } acl::list_users();
return \@accounts unless $api_account;
return [ grep { ($_->{'parent'} // '') eq $api_account->{'api_id'} } @accounts ];
}

# selected_api_accounts(ids) resolves every ID or rejects the list.
sub selected_api_accounts
{
my ($ids) = @_;
die "Select at least one API account\n" unless @$ids;
my %by_id = map { $_->{'id'} => $_ } @{list_api_accounts()};
return map { $by_id{$_} || die "API account has been removed or replaced\n" }
	unique(@$ids);
}

# api_account_selection(value, [choices]) sorts IDs and checks allowed values.
sub api_account_selection
{
my ($value, $choices) = @_;
die "Invalid selection\n" if ref($value);
my %chosen = map { $_ => 1 } grep { length } split(/[\0\s,]+/, $value // '');
# Preset callers pass no choices and check the IDs against the preset store.
if ($choices) {
	my %known = map { $_ => 1 } @$choices;
	die "Unknown API action or resource\n"
		if grep { !$known{$_} } keys %chosen;
	}
return join(' ', sort keys %chosen);
}

# api_account_preset_policy(kind, input, old, creating) checks a preset grant
# and its creation default. Unchanged presets are not checked again unless
# this save newly lets the account create VMs.
sub api_account_preset_policy
{
my ($kind, $input, $old, $creating) = @_;
my $previous = $old->{$kind.'s'} // '';
my $allowed = api_account_selection($input->{$kind.'s'} // $previous);
my $default = $input->{$kind} // $old->{$kind} // '';
die "Invalid default $kind\n" if ref($default);
my $unchanged = $allowed eq $previous && $default eq ($old->{$kind} // '');
if ($unchanged && (!$creating ||
    ($old->{'enabled'} && api_has($old->{'actions'}, 'create')))) {
	# A stale preset must not block disabling a login or changing its IPs.
	return ($previous, $default);
	}
my @presets = @{api_account_presets($kind)->{'entries'}};
my %presets = map { $_->{'id'} => $_ } @presets;
if ($allowed ne '*') {
	# Only a whole-list wildcard grants access to future presets.
	die "Select an available $kind\n"
		if grep { !$presets{$_} } split(' ', $allowed);
	die "Select an allowed default $kind\n"
		if length($default) && !api_has($allowed, $default);
	}
die "Select an available default $kind\n"
	if length($default) && !$presets{$default};
if ($creating) {
	# All mode skips unusable presets. An explicit selection must work.
	my @chosen = $allowed eq '*'
		? grep { !$_->{'api_error'} } @presets
		: @presets{split(' ', $allowed)};
	# Explain what to fix when even All finds no usable template.
	push(@chosen, $presets[0]) if !@chosen && @presets && $allowed eq '*';
	die "Choose an available $kind for virtual machine creation\n"
		unless @chosen;
	push(@chosen, $presets{$default})
		if length($default) && $allowed eq '*';
	foreach my $entry (@chosen) {
		die "$entry->{'name'}: $entry->{'api_error'}\n"
			if $entry->{'api_error'};
		}
	# Infer only a missing default. An explicit blank must still fail.
	$default = $chosen[0]->{'id'}
		if @chosen == 1 && !length($default) && !exists($input->{$kind});
	die "Choose a default $kind for virtual machine creation\n"
		unless length($default);
	}
return ($allowed, $default);
}

# check_api_delegation(parent, account) checks grants and address restrictions
# under the account lock. A password reset also triggers this check because
# the creator could sign in with the account's permissions.
sub check_api_delegation
{
my ($parent, $account) = @_;
foreach my $field (qw(actions templates plans)) {
	my $limit = $parent->{$field};
	next if $field ne 'actions' && $limit eq '*';
	die "Cannot delegate unassigned $field\n"
		if grep { !api_has($limit, $_) }
			split(' ', $account->{$field} // '');
	}
die "Delegated accounts must keep the same client address restriction\n"
	if $parent->{'ip_mode'} ne 'all' &&
	   ($parent->{'ip_mode'} ne $account->{'ip_mode'} ||
	    $parent->{'ips'} ne ($account->{'ips'} // ''));
}

# restore_api_login(user) puts back the login if a later Webmin write failed.
sub restore_api_login
{
my ($user) = @_;
my $name = $user->{'name'};
# A rollback must keep the original password history and expiry date.
local *acl::add_old_password = sub {};
return 1 if eval { acl::modify_user($name, $user); 1 };
# Webmin may have restored the login before hitting the same write error.
return eval {
	my $now = acl::get_user($name);
	$now && !grep { ($now->{$_} // '') ne ($user->{$_} // '') }
		      qw(pass allow deny);
	};
}

# lock_api_accounts(callback) serializes changes to Webmin's shared user files.
# Two writers can both find a PID file missing. Keep one file in place and
# hold its lock from the first read through the last write or rollback.
sub lock_api_accounts
{
my ($callback) = @_;
sysopen(my $lock, "$module_var_directory/api-accounts.lock",
	O_WRONLY | O_CREAT | O_NOFOLLOW, 0600) or die "Cannot open API account lock: $!\n";
flock($lock, LOCK_EX) or die "Cannot lock API accounts: $!\n";
return $callback->();
}

# save_api_account(operation, input) applies an account change under a lock.
# Deletion also accepts a list of account IDs from the selection form.
sub save_api_account
{
my ($operation, $input) = @_;
api_account_admin();
die "Unknown API account operation\n"
	unless $operation =~ /\A(?:create|modify|delete)\z/;
local $main::error_must_die = 1;
my $result = lock_api_accounts(sub {
	# Fetch fresh user and ACL records after taking the lock.
	local %main::read_file_cache;
	local %main::read_file_missing;
	local %main::acl_hash_cache;
	local %main::acl_array_cache;
	# Webmin saves descriptions and other login settings by rewriting its
	# whole global configuration. Reload it so a stale copy cannot undo
	# another change.
	local %acl::gconfig;
	read_file("$config_directory/config", \%acl::gconfig) ||
		die "Cannot read Webmin configuration\n";
	my $parent;
	if ($api_account) {
		# Recheck the delegating login after waiting for another save.
		$parent = api_account_record(acl::get_user($remote_user));
		die "API account administration is no longer allowed\n"
			unless $parent &&
			       $parent->{'id'} eq $api_account->{'api_id'} &&
			       $parent->{'enabled'} && $parent->{'vms'} eq '*';
		apply_api_parent_limits($parent);
		die "API account administration is no longer allowed\n"
			unless api_has($parent->{'actions'},
				       $operation.'_api_account');
		}
	my $bulk = $operation eq 'delete' && ref($input) eq 'ARRAY';
	my @names = $bulk ? map { $_->{'name'} } selected_api_accounts($input)
			  : ($input->{'name'} // '');
	foreach my $name (@names) {
		die "Invalid API account name\n"
			unless $name =~ /\A[a-z][a-z0-9_-]{0,63}\z/ &&
			       $name !~ /\A(?:root|admin|sysadm|webmin)\z/;
		}
	my $name = $names[0];
	my $user = $bulk ? undef : acl::get_user($name);
	my $old;
	if ($operation eq 'create') {
		# Webmin and local system users share the login namespace.
		die "Account name already in use\n"
			if $user || defined(getpwnam($name));
		}
	elsif (!$bulk) {
		# A stale form must not edit a replacement login.
		$old = api_account_record($user);
		die "API account has been removed or replaced\n" unless $old &&
			$old->{'id'} eq ($input->{'id'} // '');
		die "This account was created by a different administrator\n"
			if $parent && ($old->{'parent'} // '') ne $parent->{'id'};
		}
	if ($operation eq 'delete') {
		# Every selected ID has been checked under the account lock.
		foreach my $login (@names) {
			acl::delete_user($login);
			webmin_log('delete', 'apiaccount', $login, {});
			}
		return $bulk ? { names => \@names } : { name => $name };
		}
	else {
		# Partial CLI updates keep the saved values of omitted fields.
		my %values = ( %{$old || { vms => '*' }}, %$input );
		if ($parent && !$old && !exists $input->{'ip_mode'} &&
		    !exists $input->{'ips'}) {
			@values{qw(ip_mode ips)} = @$parent{qw(ip_mode ips)};
			}
		my $id = $old ? $old->{'id'} : acl::generate_random_id();
		die "Cannot generate account ID\n" unless $id;
		my $enabled = $values{'enabled'} // 1;
		die "Invalid account status\n" unless $enabled =~ /\A[01]\z/;
		my %policy = ( api_id => $id, api_disabled => $enabled ? 0 : 1,
			       admin => 0, noconfig => 1, terminal => 0,
			       console => 0 );
		# A host edit keeps the original creator.
		my ($creator, $creator_name) = $parent ? @$parent{qw(id name)}
			: $old ? @$old{qw(parent parent_name)} : ();
		$policy{'api_parent'} = $creator if $creator;
		$policy{'api_parent_name'} = $creator_name if $creator_name;
		my @catalog = api_action_catalog();
		my $actions = $policy{'api_actions'} = api_account_selection(
			$values{'actions'}, [ map { $_->{'id'} } @catalog ]);
		die "Host-wide actions require all virtual machines\n"
			if ($values{'vms'} // '') ne '*' && grep {
				$_->{'scope'} eq 'host' &&
				api_has($actions, $_->{'id'})
			} @catalog;
		foreach my $grant (grep { $_->{'parent'} } @catalog) {
			die "$grant->{'id'} requires $grant->{'parent'}\n"
				if api_has($actions, $grant->{'id'}) &&
				   !api_has($actions, $grant->{'parent'});
			}
		if (($values{'vms'} // '') eq '*') {
			# All is a separate API flag. The module's VM list
			# stays empty.
			$policy{'api_all_vms'} = 1;
			$policy{'vms'} = '';
			}
		else {
			# Keep existing assignments editable after a guest is
			# removed.
			my @vms = grep { $_ ne '*' }
				split(' ', ($old || {})->{'vms'} // '');
			push(@vms, map { $_->{'uuid'} }
				   @{get_libvirt()->list_domains(1)})
				if ($input->{'vms'} // '') =~ /\S/;
			$policy{'vms'} =
				api_account_selection($values{'vms'}, \@vms);
			}
		my $creating = $enabled && api_has($actions, 'create');
		foreach my $kind (qw(template plan)) {
			@policy{"api_${kind}s", "api_$kind"} =
				api_account_preset_policy($kind, $input,
					$old || { }, $creating);
			}
		my @actions = split(' ', $actions);
		# The VM handlers also check these underlying module grants.
		$policy{'power'} = (grep {
			/\A(?:start|shutdown|reboot|suspend|resume|autostart)\z/
			} @actions) ? 1 : 0;
		$policy{'force'} =
			(grep { /\A(?:reset|force_off)\z/ } @actions) ? 1 : 0;
		$policy{'password'} = api_has($actions, 'reset_password') ? 1 : 0;
		my $mode = $values{'ip_mode'} // 'all';
		# Never discard an explicit list or reuse it with the opposite
		# meaning.
		die "Choose whether to allow or deny the listed addresses\n"
			if $mode eq 'all' && ($input->{'ips'} // '') =~ /\S/;
		die "Enter the addresses for the new rule\n"
			if $old && $mode ne 'all' &&
			   $mode ne $old->{'ip_mode'} &&
			   !defined($input->{'ips'});
		my $ips = api_account_ips($mode, $values{'ips'}, $user);
		my $desc = $values{'desc'} // '';
		die "Invalid account description\n"
			if ref($desc) || $desc =~ /[\0\r\n]/;
		# Webmin stores descriptions as bytes. JSON supplies characters.
		utf8::encode($desc) if utf8::is_utf8($desc);
		# Compare the browser's original settings under the account lock.
		# A repeated save is safe if it keeps the newer values.
		if ($old) {
			my %submitted = ( desc => $desc, enabled => $enabled,
				ip_mode => $mode, ips => $ips // '',
				api_account_grants(\%policy) );
			foreach my $field (keys %submitted) {
				my $original = $input->{"original_$field"};
				next unless defined $original;
				die "This API account has changed. Reload it before saving again.\n"
					if $submitted{$field} ne $old->{$field} &&
					   $original ne sha256_hex($old->{$field});
				}
			}
		# A creator who loses a grant can still disable an account that
		# has it. Any other change requires checking the current grants.
		my $disable_only = $old && !$enabled && exists($input->{'enabled'}) &&
			!defined($input->{'password'}) &&
			!grep { $values{$_} ne $old->{$_} }
				qw(actions vms templates template plans plan ip_mode ips desc);
		check_api_delegation($parent, {
			actions => $actions,
			templates => $policy{'api_templates'},
			plans => $policy{'api_plans'}, ip_mode => $mode,
			ips => $ips,
			}) if $parent && !$disable_only;
		my $hash;
		if (!$old || defined($input->{'password'})) {
			# Count characters even when the form supplied UTF-8 bytes.
			my $password = $input->{'password'} // '';
			utf8::decode($password) unless ref($password) || utf8::is_utf8($password);
			die "Use a password of at least 24 characters without line breaks\n"
				if ref($password) || length($password) < 24 ||
				   $password =~ /[\0\r\n]/;
			# Webmin checks password history and hashes the bytes used at login.
			utf8::encode($password) if utf8::is_utf8($password);
			my $error =
				acl::check_password_restrictions($name, $password);
			die "$error\n" if $error;
			my $salt = acl::generate_random_id() ||
				die "Cannot generate password salt\n";
			$hash = acl::encrypt_password($password,
				'$6$'.substr($salt, 0, 16).'$');
			die "SHA-512 password hashing is unavailable\n"
				unless $hash =~ /^\$6\$/;
			}
		my %previous = $old ? get_module_acl($name, $module_name, 1, 1) : ();
		# A creator cannot re-enable an account disabled by a host
		# administrator.
		if ($old && !$old->{'enabled'} && $parent && $enabled &&
		    !$previous{'api_parent_can_enable'}) {
			die "Only a host administrator can enable this account\n";
			}
		if (!$enabled && $creator) {
			$policy{'api_parent_can_enable'} = 1
				if ($parent && (!$old || $old->{'enabled'})) ||
				   ($previous{'api_parent_can_enable'} &&
				    ($parent || !exists $input->{'enabled'}));
			}
		my ($before, $created);
		my $saved = eval {
			if (!$old) {
				# Identify our locked login if creation fails
				# partway through.
				$user = { name => $name, pass => '!'.$id,
					  modules => [ $module_name ],
					  nochange => 1 };
				acl::create_user($user);
				$created = 1;
				# Webmin's global ACL limits the login to api.cgi
				# and blocks RPC. Only creation writes it, so
				# later edits keep these limits.
				save_module_acl({
					rpc => 0,
					api_only => 'server-manager/api.cgi',
					fileunix => 'nobody' }, $name, '', 1);
				}
			save_module_acl(\%policy, $name, $module_name, 1);
			$before = { %$user,
				    olds => [ @{$user->{'olds'} || []} ] }
				if $old;
			$user->{'pass'} = $hash if defined($hash);
			$user->{'real'} = $desc;
			delete @$user{qw(allow deny)};
			$user->{$mode} = $ips if $mode ne 'all';
			acl::modify_user($name, $user);
			1;
			};
		if (!$saved) {
			my $error = $@;
			if ($old) {
				if ($before && !restore_api_login($before)) {
					# Only a host administrator may reopen
					# this login.
					$previous{'api_disabled'} = 1;
					delete $previous{'api_parent_can_enable'};
					$error .= "Webmin login could not be restored.\n";
					}
				eval { save_module_acl(\%previous, $name,
						       $module_name, 1) };
				$error .= "Could not restore the previous API grants.\n" if $@;
				}
			else {
				eval {
					my $partial = !$created &&
						      acl::get_user($name);
					acl::delete_user($name) if $created ||
						($partial &&
						 $partial->{'pass'} eq '!'.$id);
					};
				$error .= "Check the new Webmin login before retrying.\n" if $@;
				}
			die $error;
			}

		# End the login's open sessions so none continues with old
		# settings.
		my %mini;
		get_miniserv_config(\%mini);
		acl::delete_session_user(\%mini, $name) if $mini{'session'};
		}
	webmin_log($operation, 'apiaccount', $name, {});
	return { name => $name };
	});
reload_miniserv();
return $result;
}

# api_account_ips(mode, addresses, [user])
# Builds a Webmin login's allow or deny list. All mode clears the restriction.
sub api_account_ips
{
my ($mode, $addresses, $user) = @_;
return undef if ($mode eq 'all');
my @ips = split(' ', $addresses // '');
@ips && ($mode eq 'allow' || $mode eq 'deny') ||
	die "Enter an IPv4 or IPv6 address or network\n";
# Existing entries may use Webmin's hostname patterns or network shorthand.
my %saved = map { $_ => 1 } split(' ', $user ? $user->{$mode} // '' : '');
require Socket;
foreach my $ip (@ips) {
	next if ($saved{$ip});
	my ($addr, $prefix) = $ip =~ /\A([0-9a-fA-F:.]+)(?:\/([0-9]{1,3}))?\z/;
	defined($addr) || die "Enter an IPv4 or IPv6 address or network\n";
	my $v6 = $addr =~ /:/;
	my $packed = Socket::inet_pton(
		$v6 ? Socket::AF_INET6() : Socket::AF_INET(), $addr);
	defined($packed) &&
		(!defined($prefix) || $prefix <= ($v6 ? 128 : 32)) ||
		die "Enter an IPv4 or IPv6 address or network\n";
	# MiniServ checks IPv4-mapped clients as IPv4.
	if ($v6 && $packed =~ /^\0{10}\xff\xff/) {
		(!defined($prefix) || $prefix >= 96) ||
			die "Use separate IPv4 and IPv6 networks\n";
		$addr = Socket::inet_ntoa(substr($packed, 12));
		$prefix -= 96 if (defined($prefix));
		$v6 = 0;
		}
	# MiniServ uses hexadecimal for IPv6 rules and treats a bare trailing
	# IPv4 zero as a network. Keep a single address an exact match.
	$addr = lc($addr);
	$addr = join(':', map { sprintf('%x', $_) } unpack('n8', $packed))
		if ($v6 && $addr =~ /\./);
	$prefix = 32 if (!$v6 && !defined($prefix) && $addr =~ /\.0\z/);
	$ip = defined($prefix) ? $addr.'/'.int($prefix) : $addr;
	}
return join(' ', &unique(@ips));
}

1;
