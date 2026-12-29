# Permissions for dedicated Cloudmin API accounts.
use strict;
use warnings;
our (%config, %text, $module_name, $module_root_directory, $remote_user, $api_account,
     $api_scope);

# api_action_catalog() lists the actions an account can be granted. An extra
# permission names the action it extends as its parent.
sub api_action_catalog
{
my @grants;
foreach my $group (
	[ 'monitoring', 'account', qw(machines) ],
	[ 'monitoring', 'vm', qw(statistics notifications settings) ],
	[ 'controls', 'vm', qw(start shutdown reboot suspend resume autostart
			 force_off reset reset_password power_cycle) ],
	[ 'controls', 'host', qw(update) ],
	[ 'devices', 'vm', qw(detach_disk delete_disk remove_interface) ],
	[ 'devices', 'host', qw(grow_disk add_disk attach_disk change_media
				add_interface update_interface) ],
	[ 'snapshots', 'vm', qw(snapshots snapshot_create snapshot_restore
				snapshot_delete) ],
	[ 'snapshots', 'host', qw(host_snapshots) ],
	[ 'guest_keys', 'vm', qw(guest_ssh_keys add_guest_ssh_key
				 remove_guest_ssh_key) ],
	[ 'provisioning', 'account', 'create', [ 'webmin_login', 'create' ],
	  'delete', [ 'delete_disks', 'delete' ] ],
	[ 'provisioning', 'host', qw(clone capture_image) ],
	[ 'webmin_logins', 'vm', qw(get_webmin_login create_webmin_login
				    reset_webmin_password delete_webmin_login) ],
	[ 'features', 'host', qw(features feature_machines modify_feature
				 plan_features modify_plan_features) ],
	[ 'jobs', 'account', qw(list status cancel cancel_cleanup recover
				discard) ],
	[ 'inventory', 'host', qw(capabilities images networks pools
				  host_statistics statistics_export
				  host_notifications) ],
	[ 'alerts', 'host', qw(notification_config save_notification_target
		delete_notification_target set_notification_target_enabled
		save_notification_rule delete_notification_rule
		set_notification_rule_enabled retry_notification
		test_notification_target mute_notifications
		unmute_notifications) ],
	[ 'backups', 'host', qw(backups backup backup_inspect restore) ],
	[ 'storage', 'host', qw(storage register_pool pool_start pool_stop
				pool_autostart delete_volume unregister_pool) ],
	[ 'bridges', 'host', qw(bridges bridge_status bridge_remove
				bridge_confirm bridge_rollback) ],
	[ 'keys', 'host', qw(ssh_keys save_ssh_key download_ssh_key
			     delete_ssh_key) ],
	[ 'licensing', 'host', qw(license check_license change_license
				  deregister_license) ],
	[ 'accounts', 'host', qw(api_accounts create_api_account
				 modify_api_account delete_api_account) ]) {
	my ($feature, $scope, @actions) = @$group;
	foreach my $action (@actions) {
		my ($id, $parent) = ref($action) ? @$action : ($action);
		push(@grants, { id => $id, parent => $parent,
				scope => $scope, feature => $feature,
				pro => $feature eq 'guest_keys' ||
				       $feature eq 'keys' ||
				       $id eq 'capture_image' ||
				       ($feature eq 'licensing' &&
					$id ne 'license') });
		}
	}
return @grants;
}

# api_has(list, value) matches one complete saved permission or resource ID.
sub api_has
{
my ($list, $value) = @_;
return defined($value) && !ref($value) &&
       grep { $_ eq $value } split(' ', $list // '');
}

# api_account_presets(kind) returns the host default and the presets to offer.
# It marks templates that need settings the creation API cannot supply.
sub api_account_presets
{
my ($kind) = @_;
my $data = get_presets(1)->list($kind);
my ($base) = grep { $_->{'id'} eq Cloudmin::Presets::default_id() }
	@{$data->{'entries'}};
$data->{'entries'} = [ grep { !$_->{'disabled'} } @{$data->{'entries'}} ];
return $data if ($kind eq 'plan');
foreach my $entry (@{$data->{'entries'}}) {
	my %settings = ( %{$base->{'settings'}}, %{$entry->{'settings'}} );
	# ISO installers configure addresses inside the guest.
	$entry->{'api_error'} = 'Needs a static IP address for each virtual machine'
		if ($settings{'install_source'} // '') ne 'iso' &&
		   ($settings{'address_mode'} // '') eq 'static';
	}
return $data;
}

# api_preset_ids(kind, [clone]) returns usable grants. Unlike creation,
# a clone request can supply a static address for the guest.
sub api_preset_ids
{
my ($kind, $clone) = @_;
my $allowed = $api_account->{"api_${kind}s"};
return () unless length($allowed);
my @usable = map { $_->{'id'} } grep { $clone || !$_->{'api_error'} }
	@{api_account_presets($kind)->{'entries'}};
return @usable if $allowed eq '*';
my %usable = map { $_ => 1 } @usable;
return grep { $usable{$_} } split(' ', $allowed);
}

# check_api_presets(action, input) checks current choices only when preparing
# a new request. A retry uses the presets saved with the original job.
sub check_api_presets
{
my ($action, $input) = @_;
foreach my $kind (qw(template plan)) {
	# Cloning can omit either preset. Creation needs both.
	next if $action eq 'clone' && !length($input->{$kind} // '');
	$input->{$kind} //= $api_account->{'api_'.$kind};
	die "Select an allowed $kind\n"
		unless defined($input->{$kind}) &&
		       grep { $_ eq $input->{$kind} } api_preset_ids($kind, $action eq 'clone');
	}
}

# api_acl_enabled(acl) checks that the saved API policy is complete and active.
sub api_acl_enabled
{
my ($acl) = @_;
return ($acl->{'api_disabled'} // '') eq '0' &&
       ($acl->{'admin'} // '') eq '0' && ($acl->{'noconfig'} // '') eq '1' &&
       (!$acl->{'api_parent_name'} || $acl->{'api_parent'}) &&
       !(grep { !defined($acl->{$_}) }
	 qw(vms api_actions api_templates api_plans));
}

# request_api_account() reads the login's explicit grants without ACL defaults.
# A delegated login is limited to the grants its creators still hold.
sub request_api_account
{
die "Only dedicated API accounts can use the remote API\n"
	unless (webmin_user_api_only() // '') eq 'server-manager/api.cgi';
my %acl = get_module_acl(undef, $module_name, 1, 1);
die "API account access denied\n" unless
	($acl{'api_id'} // '') =~ /\A[a-f0-9]{32}\z/ &&
	api_acl_enabled(\%acl);
if ($acl{'api_parent'}) {
	require "$module_root_directory/api-access-admin-lib.pl";
	foreign_require('acl');
	my $account = api_account_record(acl::get_user($remote_user));
	die "API account access denied\n"
		unless $account && $account->{'enabled'} &&
		       $account->{'id'} eq $acl{'api_id'} &&
		       ($account->{'parent'} // '') eq $acl{'api_parent'};
	apply_api_parent_limits($account);
	@acl{qw(api_actions api_templates api_plans)} =
		@$account{qw(actions templates plans)};
	}
return \%acl;
}

# api_creation_id(uuid) returns the ID of the job in which this account
# created the VM, if it did.
sub api_creation_id
{
my ($uuid) = @_;
return unless defined($uuid) && !ref($uuid);
$api_scope->{'creations'} ||= get_vm_jobs()->creation_ids(api_job_owner());
return $api_scope->{'creations'}->{lc($uuid)};
}

# api_creation_job(uuid, job_id) returns the account's creation job for the
# VM when job_id, read from the VM's metadata, names that job.
sub api_creation_job
{
my ($uuid, $id) = @_;
return unless $id && $id eq (api_creation_id($uuid) // '');
return get_vm_jobs()->get($id, api_job_owner());
}

# api_include_vm(uuid, [vm]) adds an existing VM to this request's scope when
# the account is assigned all VMs or created the VM.
sub api_include_vm
{
my ($uuid, $vm) = @_;
return if $api_scope->{'vms'}->{lc($uuid)};
my $all = ($api_account->{'api_all_vms'} // '') eq '1';
my $job = $all ? undef : api_creation_id($uuid);
return unless $all || $job;
$vm ||= get_libvirt()->get_domain($uuid, 1);
return unless $vm && lc($vm->{'uuid'}) eq lc($uuid);
$api_scope->{'vms'}->{lc($uuid)} = 1
	if $all || $job eq (($vm->{'cloudmin'} || {})->{'job'} // '');
}

# api_created_volumes(job) lists disks allocated by creation or cloning.
sub api_created_volumes
{
my ($resources) = $_[0]->{'resources'};
return grep { $_ && $_->{'path'} && $_->{'key'} }
	@$resources{qw(disk seed)}, @{$resources->{'volumes'} || []};
}

# api_delete_options(uuid) returns what the VM's creator sends to delete it:
# its name, its revisions and the disks the account may remove.
sub api_delete_options
{
my ($uuid) = @_;
die "Virtual machine deletion is not allowed\n"
	unless api_has($api_account->{'api_actions'}, 'delete') &&
	       api_creation_id($uuid);
my (undef, $domain, $doc, $revision) = get_vm_manager()->get_guest($uuid);
my $xml = $doc->toString();
my $creation = api_creation_job(
	$domain->get_uuid_string(),
	Cloudmin::Libvirt::extract_metadata($xml)->{'job'}) ||
	die "Virtual machine deletion is not allowed\n";
my %paths = map { $_->{'path'} => 1 } api_created_volumes($creation);
return { revision => $revision, name => $domain->get_name(),
	 history_revision => (Cloudmin::VMManage::delete_history($domain))[1],
	 disks => api_has($api_account->{'api_actions'}, 'delete_disks')
		? [ map { $_->{'target'} } grep { $paths{$_->{'path'} // ''} }
		    Cloudmin::Libvirt::extract_disks($xml) ] : [ ] };
}

# Help and dispatch use the permission of the operation each review prepares.
my %reviews = ( review => 'create', clone_options => 'clone',
	image_options => 'capture_image', pool_review => 'unregister_pool',
	volume_review => 'delete_volume',
	bridge_remove_review => 'bridge_remove' );

# api_action_grant(action, input) checks the account before validating fields.
sub api_action_grant
{
my ($action, $input) = @_;
return if $action eq 'options';
my $permission = $reviews{$action} // $action;
if (($action eq 'statistics' || $action eq 'notifications') &&
    (!defined($input->{'id'}) || $input->{'id'} eq 'host')) {
	$permission = 'host_'.$action;
	}
$permission = 'host_snapshots'
	if $action eq 'snapshots' && !defined($input->{'id'});
my ($grant) = grep { !$_->{'parent'} && $_->{'id'} eq $permission }
	api_action_catalog();
die "Action not allowed for this API account\n"
	unless $grant && api_has($api_account->{'api_actions'}, $permission) &&
	       $action !~ /\A(?:host_statistics|host_notifications|host_snapshots|
				images|networks|pools|capabilities)\z/x;
if ($grant->{'scope'} eq 'host') {
	die "Host-wide actions require all virtual machines\n"
		unless ($api_account->{'api_all_vms'} // '') eq '1';
	# Existing host handlers repeat their ACL, read-only and license checks.
	$api_scope->{'host_command'} = 1;
	}
return $grant;
}

# check_api_action(action, input) translates HTTP fields in place and checks
# the requested resources before dispatch.
sub check_api_action
{
my ($action, $input) = @_;
my $grant = api_action_grant($action, $input);
%$input = %{Cloudmin::CLI::api_input($action, $input, 1)};
return unless $grant;
die "Saving a destination requires the save_notification_target permission\n"
	if $action eq 'save_notification_rule' && $input->{'target'} &&
	   !api_has($api_account->{'api_actions'}, 'save_notification_target');
if (($action eq 'add_guest_ssh_key' && $input->{'key'}) ||
    ($action eq 'clone' && $input->{'saved_ssh_keys'})) {
	die "Using a saved public key requires the ssh_keys permission\n"
		unless ($api_account->{'api_all_vms'} // '') eq '1' &&
		       api_has($api_account->{'api_actions'}, 'ssh_keys');
	}
die "Deleting virtual machine disks requires the delete_disks permission\n"
	if $action eq 'delete' && @{$input->{'disks'} || []} &&
	   !api_has($api_account->{'api_actions'}, 'delete_disks');
if ($grant->{'scope'} eq 'vm' || $action eq 'update' || $action eq 'grow_disk') {
	# Guest actions require a UUID even when all VMs are assigned.
	my $id = $input->{'id'};
	die "Select an assigned virtual machine UUID\n" unless defined($id) &&
		!ref($id) && $id =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i;
	api_include_vm($id);
	require_access('view', $id);
	}
return $grant;
}

# api_action_help([action]) describes HTTP requests using the account's
# effective grants. Help needs no VM lookup, job store or form token.
sub api_action_help
{
my ($action) = @_;
my $all = ($api_account->{'api_all_vms'} // '') eq '1';
my $pro = cloudmin_pro();
my %saved = map { $_ => 1 } split(' ', $api_account->{'api_actions'});
my %grant = map { $_->{'id'} => 1 } grep {
	$saved{$_->{'id'}} && ($all || $_->{'scope'} ne 'host') &&
	($pro || !$_->{'pro'})
	} api_action_catalog();
my %read = map { $_ => 1 } Cloudmin::CLI::read_actions();
my $readonly = is_readonly_mode();
my %help;
my $actions = Cloudmin::CLI::api_options(1);
delete $actions->{'options'}->{'id'} unless $grant{'delete'};
delete $actions->{'delete'}->{'disk'} unless $grant{'delete_disks'};
delete @{$actions->{'create'}}{qw(webmin-user webmin-password existing-webmin-user)}
	unless $grant{'webmin_login'} && ($config{'webmin_login'} // 0) eq '1';
if (!$all) {
	delete $actions->{$_}->{'existing-webmin-user'} for qw(create create_webmin_login);
	}
delete $actions->{'save_notification_rule'}->{'target'} unless $grant{'save_notification_target'};
unless ($grant{'ssh_keys'}) {
	delete $actions->{'clone'}->{'saved-key'};
	delete $actions->{'add_guest_ssh_key'}->{'key'};
	}
delete $actions->{'snapshots'}->{'id'} unless $grant{'snapshots'};
foreach my $name (keys %$actions) {
	my $permission = $reviews{$name} // $name;
	# Statistics, notifications and snapshots use one action for the host and
	# for a VM. The ID selects which grant applies.
	$permission = 'host_'.$name if !$grant{$name} && $grant{'host_'.$name};
	next unless $name eq 'options' || $grant{$permission};
	next if $readonly && !$read{$name};
	my $label = $permission eq 'host_'.$name ? $permission : $name;
	my $fields = api_help_parameters($name, $actions->{$name}, \%grant);
	$fields = length($fields) ? "token $fields" : 'token' unless $read{$name};
	$help{$name} = {
		description => $text{'apiaccess_action_'.$label},
		method => $read{$name} ? 'GET' : 'POST',
		parameters => $fields,
		};
	}
return { actions => \%help } if !defined($action) || $action eq '';
die "Action not allowed for this API account\n" unless $help{$action};
return { action => $action, %{$help{$action}} };
}

# api_help_parameters(action, options, grants) puts required fields first.
sub api_help_parameters
{
my ($action, $options, $grant) = @_;
my (@required, @optional);
foreach my $name (sort keys %$options) {
	my $opt = $options->{$name};
	my $required = $opt->{'required'};
	my $field = $name;
	if ($name eq 'id' && $action =~ /^(statistics|notifications|snapshots)$/) {
		$required = !$grant->{'host_'.$action};
		$field .= $grant->{$action} ? '=UUID' : '=host';
		$field .= '|host' if !$required && $grant->{$action} && $action ne 'snapshots';
		}
	elsif ($name eq 'yes') { $field .= '=1'; }
	elsif ($opt->{'unit'}) { $field .= '='.$opt->{'unit'}; }
	elsif ($opt->{'values'}) { $field .= '='.join('|', @{$opt->{'values'}}); }
	elsif ($opt->{'type'} =~ /^(yesno|flag)$/) { $field .= '=yes|no'; }
	elsif ($opt->{'type'} eq 's@') { $field .= '...'; }
	if ($required) { push(@required, $field); }
	else { push(@optional, "[$field]"); }
	}
return join(' ', @required, @optional);
}

1;
