# Host settings shared by the feature editor, settings menu and API.
use strict;
use warnings;
use Cwd ();
use File::Basename ();
require(Cwd::abs_path(File::Basename::dirname(__FILE__).'/cloudmin-plugins-lib.pl'));
use Digest::SHA qw(sha256_hex);
our (%config, %access, %module_info, %text, $module_config_directory, $module_name,
     $module_root_directory, $api_account);

# can_edit_features() checks who may change host features and plugins.
sub can_edit_features
{
# For API accounts the dispatcher checks the host-wide feature permission.
# Interactive users also need access to the module configuration.
return can_access('manage') && ($api_account || !$access{'noconfig'}) && !$config{'noprefs'};
}

# vm_features() lists the features available for configuration and search.
sub vm_features
{
return ({ key => 'webmin_login', name => $text{'features_webmin_login'},
	  version => $module_info{'version'} }, feature_plugins());
}

# feature_inventory() builds the feature list shared by the browser, CLI
# and API.
sub feature_inventory
{
my %enabled = map { $_ => 1 } split(' ', $config{'feature_plugins'} // '');
my $domains = eval { get_libvirt()->list_domains(1) };
my @rows;
foreach my $feature (vm_features()) {
	my $dir = $feature->{'dir'};
	my $used = $domains && eval { feature_machines($feature, $domains) };
	my $row = { id => $feature->{'key'}, name => $feature->{'name'},
		    version => $feature->{'version'}, source => $dir ? 'plugin' : 'core',
		    enabled => ($dir ? $enabled{$dir} : ($config{'webmin_login'} // 0) eq '1') ? 1 : 0,
		    default => $dir ? undef : $config{'webmin_login_default'} ? 1 : 0,
		    machines => $used ? scalar(@$used) : undef };
	$row->{'hooks'} = $feature->{'hooks'} if $dir;
	# These links require a Webmin session with access to the plugin.
	if ($feature->{'unavailable'}) {
		$row->{'unavailable'} = 1;
		}
	elsif ($dir && !$api_account) {
		if ($feature->{'config'}) {
			my %acl = get_module_acl(undef, $dir);
			$row->{'configure_url'} = '../config.cgi?module='.urlize($dir, 1) unless $acl{'noconfig'};
			}
		$row->{'open_url'} = '../'.urlize($dir, 1).'/' unless $feature->{'hidden'};
		}
	push(@rows, $row);
	}
return @rows;
}

# feature_machines(feature, domains) finds machines for both counts and
# searches. Disabling a feature leaves its existing assignments in place.
sub feature_machines
{
my ($feature, $domains) = @_;
local $main::error_must_die = 1;
if (my $dir = $feature->{'dir'}) {
	die "Cannot load Cloudmin plugin $dir\n" if $feature->{'unavailable'};
	# Match against the host inventory to ignore duplicate and stale IDs.
	return [] unless foreign_defined($dir, 'feature_vms');
	my %used = map { lc($_) => 1 } foreign_call($dir, 'feature_vms');
	return [ grep { $used{lc($_->{'uuid'})} } @$domains ];
	}
require "$module_root_directory/cloudmin-accounts-lib.pl";
my $logins = vm_login_assignments();
return [ grep {
	my $job = ($_->{'cloudmin'} || {})->{'job'};
	$job && $logins->{$job}->{$_->{'uuid'}}
	} @$domains ];
}

# feature_revision(config) excludes unrelated settings so other module
# configuration changes do not invalidate an open form.
sub feature_revision
{
my ($cfg) = @_;
return sha256_hex(convert_to_json([
	($cfg->{'webmin_login'} // 0) eq '1' ? 1 : 0,
	($cfg->{'webmin_login_default'} // 0) eq '1' ? 1 : 0,
	$cfg->{'feature_plugins'} // ''
	], 0, 1));
}

# save_features(input, [key]) saves all visible features from the form or
# updates the single feature named by an API request.
sub save_features
{
my ($input, $key) = @_;
die "$text{'acl_denied'}\n" unless can_edit_features();
require_access('manage');
my %allowed = map { $_->{'key'} => $_ } vm_features();
my %selected;
if (defined $key) {
	die "Unknown feature or plugin\n" unless $allowed{$key};
	die "Specify enabled, default or both\n" unless exists $input->{'enabled'} || exists $input->{'default'};
	die "Only Webmin login supports the default setting\n" if $allowed{$key}->{'dir'} && exists $input->{'default'};
	}
else {
	%selected = map { $_ => 1 } split(/\0/, $input->{'enabled'} // '');
	die "Unknown feature or plugin\n" if grep { !$allowed{$_} } keys %selected;
	}
my $default = $input->{'webmin_login_default'} // 0;
die "Invalid default for Webmin login\n" unless $default =~ /\A[01]\z/;
my $path = "$module_config_directory/config";
with_data_lock($path, 0, sub {
	# Preserve unrelated settings and plugins unavailable to this user.
	my %current;
	read_file($path, \%current) || die "Cannot read Cloudmin configuration\n";
	my %enabled = map { $_ => 1 } split(' ', $current{'feature_plugins'} // '');
	if (defined $key) {
		# Omitted API fields keep their latest saved values.
		%selected = map { ("plugin:$_", 1) } keys %enabled;
		$selected{'webmin_login'} = $current{'webmin_login'} || 0;
		$selected{$key} = $input->{'enabled'} if exists $input->{'enabled'};
		$default = $input->{'default'} // $current{'webmin_login_default'} // 0;
		die "Enable Webmin login before making it the default\n"
			if $input->{'default'} && !$selected{'webmin_login'};
		}
	foreach my $feature (values %allowed) {
		my $dir = $feature->{'dir'} || next;
		if (!$selected{$feature->{'key'}}) {
			delete $enabled{$dir};
			next;
			}
		die "Cannot load Cloudmin plugin $dir\n" if !$enabled{$dir} && $feature->{'unavailable'};
		if (!$enabled{$dir} && foreign_defined($dir, 'plugin_check')) {
			local $main::error_must_die = 1;
			my $error = foreign_call($dir, 'plugin_check');
			die "$feature->{'name'}: $error\n" if $error;
			}
		$enabled{$dir} = 1;
		}
	my %values = ( webmin_login => $selected{'webmin_login'} || 0 );
	$values{'webmin_login_default'} = $values{'webmin_login'} && $default ? 1 : 0;
	$values{'feature_plugins'} = join(' ', sort keys %enabled);
	# A repeated save is safe if the requested settings already match.
	my $revision = feature_revision(\%current);
	if ($revision ne feature_revision(\%values)) {
		die "Feature settings have changed. Reload them before saving again.\n"
			unless ($input->{'revision'} // '') eq $revision;
		save_module_config({ %current, %values }, $module_name);
		}
	return \%values;
	});
}

# call_feature_api(action, input) reads or updates host features, plan
# login settings and plugin fields.
sub call_feature_api
{
my ($action, $input) = @_;
require_access('host');
if ($action eq 'plan_features' || $action eq 'modify_plan_features') {
	my $store = get_presets();
	my $plan = $store->get('plan', $input->{'plan'});
	my @grants = vm_login_grants();
	if ($action eq 'modify_plan_features') {
		require_access('manage');
		get_image_jobs()->check_token(api_job_owner(), $input->{'token'});
		my $fields = $input->{'plugin_field'} // [];
		my $changes = $input->{'webmin_permission'} // [];
		die "Expected a list of Webmin permissions\n" unless ref($changes) eq 'ARRAY';
		die "Expected a list of plugin fields\n" unless ref($fields) eq 'ARRAY';
		if (exists($input->{'allow_webmin_login'}) || @$changes) {
			die "Webmin login creation is disabled\n" unless $config{'webmin_login'};
			$plan->{'allow_webmin_login'} = $input->{'allow_webmin_login'}
				if exists $input->{'allow_webmin_login'};
			my %seen;
			foreach my $change (@$changes) {
				my ($grant, $value) = $change =~ /\A(\w+)=(yes|no)\z/;
				die "Use a supported Webmin permission in the form NAME=yes or NAME=no\n"
					unless defined($grant) && grep { $_ eq $grant } @grants;
				die "Repeated Webmin permission $grant\n" if $seen{$grant}++;
				$plan->{'webmin_permissions'}->{$grant} = $value eq 'yes' ? 1 : 0;
				}
			}
		elsif (!@$fields) {
			die "Specify a Webmin login setting or plugin field\n";
			}
		save_plugin_plan_fields($plan, $fields) if @$fields;
		$plan = $store->save('plan', { %$plan, plan_revision => $input->{'revision'} });
		}
	return { id => $plan->{'id'}, name => $plan->{'name'},
		 plugin_fields => [ plugin_plan_fields($plan) ],
		 webmin_login => $plan->{'allow_webmin_login'} ? 1 : 0,
		 webmin_permissions => { map { $_ => $plan->{'webmin_permissions'}->{$_} } @grants },
		 revision => Cloudmin::Presets::plan_revision($plan) };
	}
die "$text{'acl_denied'}\n" if $config{'noprefs'} || (!$api_account && $access{'noconfig'});
if ($action eq 'features') {
	return { features => [ feature_inventory() ], revision => feature_revision(\%config) };
	}
my $key = $input->{'feature'} // '';
if ($action eq 'feature_machines') {
	my ($feature) = grep { $_->{'key'} eq $key } vm_features();
	die "Unknown feature or plugin\n" unless $feature;
	my $used = feature_machines($feature, get_libvirt()->list_domains(1));
	return [ map { +{ id => $_->{'uuid'}, name => $_->{'name'}, state => $_->{'state'} } } @$used ];
	}
get_image_jobs()->check_token(api_job_owner(), $input->{'token'});
my $saved = save_features($input, $key);
webmin_log('save', 'features', undef, {});
return { id => $key, revision => feature_revision($saved) };
}
1;
