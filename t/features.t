use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/lib";
use CloudminTest;
use WebminCore;
use Test::More;
use File::Temp qw(tempdir);
use POSIX ();
our (%access, %config, %in, %module_info, %text, $module_config_directory,
     $module_name, $remote_user, $config_directory, $module_var_directory,
     $root_directory, $module_root_directory);
$module_name = 'server-manager';
$config_directory = tempdir(CLEANUP => 1);
$module_var_directory = tempdir(CLEANUP => 1);
$module_config_directory = "$config_directory/$module_name";
mkdir($module_config_directory) or die $!;
$module_root_directory = "$Bin/..";
$remote_user = 'admin';
$root_directory = $CloudminTest::webmin_root;
$module_info{'version'} = '10.0';
require "$module_root_directory/server-manager-lib-funcs.pl";
require "$module_root_directory/cloudmin-lib.pl";
require "$module_root_directory/cloudmin-pages.pl";
require "$module_root_directory/lib/Cloudmin/CLI.pm";
$INC{'./server-manager-lib.pl'} = 1;
open(my $lang, '<', "$Bin/../lang/en") or die $!;
while (<$lang>) { chomp; $text{$1} = $2 if /^([^=]+)=(.*)$/; }
close($lang);

# Render and submit the CGIs using isolated Webmin settings and a test plugin.
no warnings qw(redefine once);
my $readonly = 0;
my $file = "$module_config_directory/config";
local *main::is_readonly_mode = sub { $readonly };
local *main::get_image_jobs = sub { bless({}, 'FeatureJobs') };
local *FeatureJobs::form_token = sub { 'fixture' };
local *FeatureJobs::check_token = sub { die "Bad token\n" unless $_[2] eq 'fixture' };
local *main::ReadParse = local *main::error_setup = local *main::redirect =
	local *main::ui_print_header = local *main::ui_print_footer =
	local *main::webmin_log = sub {};
local *main::error_message = sub { $_[0] };
local *main::error = sub { die $_[0] };
# Load the fixtures through Webmin's module discovery and plugin APIs.
local @WebminCore::root_directories = ("$config_directory/modules");
local $WebminCore::var_directory = $config_directory;
local $WebminCore::null_file = '/dev/null';
mkdir($WebminCore::root_directories[0]) or die $!;
foreach my $dir (qw(sample hostonly)) {
	my $root = module_root_directory($dir);
	mkdir($root) or die $!;
	my $name = $dir eq 'sample' ? 'CPU policy' : 'Host settings';
	write_file("$root/module.info", { desc => $name, version => '1.2',
					  hidden => $dir eq 'hostonly' ? 1 : 0 });
	write_file_contents("$root/config.info", '');
	# Load the published example unchanged, with additional test hooks.
	my $source = $dir eq 'sample' ? read_file_contents("$module_root_directory/examples/cpu-policy/cloudmin_feature.pl")
		: "sub plugin_desc { '$name' }";
	my $hooks = $dir eq 'sample' ? q{
		# Refuse activation when a dependency is missing.
		sub plugin_check { $sample::error }
		# Include duplicate and stale machine IDs.
		sub feature_vms { qw(two two three gone) }
		sub server_actions {
			return { desc => 'View & edit', link => "edit.cgi?id=$_[0]->{id}" },
			       { desc => 'Report', link => "/sample/report.cgi?id=$_[0]->{uuid}", target => '_blank' },
			       { desc => 'External', link => 'https://example.invalid/' },
			       { desc => 'Outside', link => '../other/' };
			}
		sub theme_sections {
			return { name => 'admin', title => 'Backups & reports', html => 'Host data', for_master => 1 },
			       { name => 'user', title => 'User', html => 'My data', for_owner => 1 };
			}
		sub on_server_operation_success { push(@sample::events, [ @_ ]) }
		} : '';
	write_file_contents("$root/cloudmin_feature.pl", qq{
		$source
		sub settings_links { return { title => 'Plugin settings', link => '../$dir/edit.cgi', target => '_new' } }
		$hooks
		1;
		});
	}
local *main::get_libvirt = sub { bless({}, 'FeatureInventory') };
local *FeatureInventory::list_domains = sub { [
	{ uuid => 'one', name => 'A & B', state => 'running', cloudmin => { job => 'first' } },
	{ uuid => 'two', name => 'Second', state => 'shutoff', cloudmin => { job => 'second' } },
	{ uuid => 'three', name => 'Third', state => 'running' }
	] };
my %users = ( customer => { login_job => 'first', vms => 'one' },
	      previous => { login_job => 'old', vms => 'two' },
	      manual => { vms => 'two three' }, api => { api_id => 'api', vms => 'two' } );
local $main::no_miniserv_userdb = 1;
local $WebminCore::base_remote_user = $remote_user;
local $WebminCore::remote_user = $remote_user;
open(my $acl, '>', "$config_directory/webmin.acl") or die $!;
print $acl "$remote_user: $module_name sample hostonly broken\n";
foreach my $user (keys %users) {
	print $acl "$user: $module_name\n";
	write_file("$module_config_directory/$user.acl", $users{$user});
	}
close($acl);
mkdir("$config_directory/hostonly") or die $!;
write_file("$config_directory/hostonly/admin.acl", { noconfig => 1 });
write_file($file, { unrelated => 'keep' });

# features(script, fields, method) opens a fresh CGI with saved configuration.
sub features
{
my ($script, $fields, $method) = @_;
local %config;
read_file($file, \%config);
local %in = ( token => 'fixture', %{$fields || {}} );
local $ENV{'REQUEST_METHOD'} = $method || ($script eq 'save' ? 'POST' : 'GET');
my $html = '';
open(local *STDOUT, '>', \$html) or die $!;
do ($script eq 'search' ? './search.cgi' : "./${script}_newfeatures.cgi");
die $@ if $@;
return $html;
}

my $html = features('edit');
like($html, qr/<table\b[^>]*\bdata-sortable=['"]1['"]/,
     'the features and plugins table requests DataTables');
like($html, qr/Webmin login/, 'shows the customer login feature');
like($html, qr/CPU policy/, 'discovers the installed Cloudmin plugin');
unlike($html, qr/virtualmin_enabled|Virtualmin installation/, 'Virtualmin installation is a template setting');
like($html, qr/name="webmin_login_default"[^>]*\sdisabled\b/, 'a disabled feature cannot be made the default');
my ($core, $host, $plugin) = grep { /name="enabled"/ } split(/<\/tr>/, $html);
like($core, qr/Webmin login.*?>1<.*?search\.cgi\?field=webmin_login.*?Show machines/s,
     'a disabled feature still shows existing customer logins');
unlike($core, qr/Configure|Open/, 'core feature has no module actions');
like($host, qr/Host settings.*?>0<.*?Show machines/s, 'settings-only plugin is searchable with zero assignments');
unlike($host, qr/Configure|Open/, 'hidden module without configuration access only shows machines');
like($plugin, qr/CPU policy.*?>2<.*?Show machines.*?config\.cgi\?module=sample.*?Configure.*?\.\.\/sample\/.*?Open/s,
     'a plugin shows distinct existing machines and available module actions');
my $results = features('search', { field => 'webmin_login', what => 1 });
like($results, qr/machine\.cgi\?id=one.*?A &amp; B/s, 'customer result links to the VM and escapes its name');
unlike($results, qr/Second|Third/, 'previous VM assignments, manual access and API grants do not count as customer logins');
$results = features('search', { field => 'plugin:sample', what => 1 });
like($results, qr/Second.*?Shut off.*?Third/s, 'plugin search includes stopped guests');
unlike($results, qr/id=one/, 'unassigned guest omitted');
like(features('search', { field => 'plugin:hostonly', what => 1 }), qr/No virtual machines use/,
     'zero matches have an explicit empty result');
{
	local *FeatureInventory::list_domains = sub { die "Host offline\n" };
	my $offline = features('edit');
	like($offline, qr/Webmin login.*?Unavailable/s, 'unavailable inventory is not reported as zero');
	unlike($offline, qr/Show machines/, 'unavailable actions are omitted');
	like($offline, qr/Configure.*?Open/s, 'module actions still work without an inventory');
	}
for my $key ('plugin:unavailable', 'virtualmin_enabled', '') {
	eval { features('search', { field => $key, what => 1 }) };
	like($@, qr/Unknown feature/, 'only listed features are searchable');
	}
unlike($html, qr/value="machine_(?:generate_password|host_ssh_key)"/,
       'password generation and managed keys stay in module configuration');
unlike($html, qr/value="webmin_login"[^>]*\schecked\b/, 'hosts without a saved setting start with logins disabled');
my ($revision) = $html =~ /name="revision"[^>]*value="([a-f0-9]+)"/;
ok($revision, 'form includes the revision');
my %post = ( revision => $revision, webmin_login_default => 1,
	enabled => join("\0", qw(webmin_login plugin:sample)) );
for my $invalid ({ webmin_login_default => 'other' }, { enabled => 'plugin:missing' },
		 { enabled => 'virtualmin_enabled' },
		 { enabled => 'machine_generate_password' }, { enabled => 'machine_host_ssh_key' },
		 { token => 'wrong' }) {
	ok(!eval { features('save', { %post, %$invalid }); 1 }, 'invalid selection rejected');
	}
ok(!eval { features('save', \%post, 'GET'); 1 }, 'saving requires POST');
lock_data_file($file) or die "Cannot take fixture lock";
eval { features('save', \%post) };
like($@, qr/Cannot lock/, 'saving requires a configuration lock');
ok(-e "$file.lock", 'a failed save leaves the existing lock alone');
unlock_data_file($file);
$sample::error = 'missing dependency';
eval { features('save', \%post) };
like($@, qr/missing dependency/, 'plugin check explains the failure');
read_file($file, \%config);
is_deeply(\%config, { unrelated => 'keep' }, 'no partial writes');
$sample::error = undef;
# Changes in Module Configuration while this form is open must survive a save.
write_file($file, { %config, machine_generate_password => 1, machine_host_ssh_key => 0,
		    virtualmin_enabled => 1 });
features('save', \%post);
features('save', \%post);
%config = ();
read_file($file, \%config);
is_deeply([ @config{qw(machine_generate_password machine_host_ssh_key
			virtualmin_enabled webmin_login webmin_login_default unrelated)} ],
	  [ 1, 0, 1, 1, 1, 'keep' ], 'saving twice preserves independent module settings');
{
	my $vms = FeatureInventory::list_domains();
	for my $selected (qw(one two)) {
		my @items = get_menu_items($vms, $selected, 0);
		is_deeply([ grep { ($_->{link} || '') =~ m{^/(sample|other)/} } @items ], [
			{ type => 'item', desc => 'View &amp; edit', link => "/sample/edit.cgi?id=$selected" },
			{ type => 'item', desc => 'Report', link => "/sample/report.cgi?id=$selected", target => 'new' }
			], "only links in the plugin module follow the selected VM $selected");
		}
	my ($settings) = grep { ($_->{id} || '') eq 'global_setting' } get_menu_items([], undef, 0);
	is_deeply([ grep { ($_->{link} || '') =~ m{^/sample/} } @{$settings->{members}} ],
		[ { type => 'item', desc => 'Plugin settings', link => '/sample/edit.cgi', target => 'new' } ],
		'host settings links work without a selected VM');
	is_deeply([ list_plugin_sections(0) ],
		[ { name => 'admin', title => 'Backups & reports', html => 'Host data', for_master => 1 } ],
		'the administrator dashboard receives the original section');
	my $dashboard = show_dashboard_page({
		counts => { hosts => 1, vms => 0, running => 0, jobs => 0 },
		host => {}, readiness => { checks => [] },
		});
	like($dashboard, qr/Backups &amp; reports/, 'the dashboard escapes a plugin title once');
	local $access{admin} = 0;
	is_deeply([ map { $_->{name} } list_plugin_sections(0) ], [ 'user' ], 'theme cannot elevate a delegated user');
	is_deeply([ plugin_menu_links($vms->[0]) ], [], 'no action for unassigned guest');
	local $WebminCore::base_remote_user = 'customer';
	is_deeply([ list_plugin_sections(4) ], [], 'sections require module access');
	is_deeply([ plugin_menu_links() ], [], 'settings require module access');
	}
{
	my $store = get_presets();
	my $id = Cloudmin::Presets::default_id();
	my $plan = $store->get('plan', $id);
	my $form = show_preset_form('plan', $plan, {}, 'fixture');
	like($form, qr/name="cpu_policy_limit"/, 'the plugin renders its plan fields');
	my %fields = $form =~ /name="(plugin_sample|plan_revision|token)"[^>]*value="([^"]+)"/g;
	ok($fields{plugin_sample}, 'the editor identifies displayed plugins');
	local %in = (%fields, id => $id, name => $plan->{name}, description => $plan->{description},
		     %{$plan->{settings}}, cpu_policy_limit => '3');
	local $ENV{REQUEST_METHOD} = 'POST';
	preset_page('plan', 'save');
	preset_page('plan', 'save');
	my $saved = $store->get('plan', $id);
	is_deeply($saved->{plugins}, { sample => { limit => 3 } }, 'the saved plan keeps plugin data separate');
	$in{plan_revision} = Cloudmin::Presets::plan_revision($saved);
	$in{cpus} = 5;
	$in{cpu_policy_limit} = 'bad';
	eval { preset_page('plan', 'save') };
	like($@, qr/CPU limit/, 'plugin rejects an invalid field');
	is_deeply($store->get('plan', $id), $saved, 'invalid plugin input leaves all plan fields unchanged');
	}
eval { features('save', { revision => $revision }) };
like($@, qr/changed/, 'a stale edit cannot replace another save');
ok(!-e "$file.lock", 'lock released after errors');
$html = features('edit');
like($html, qr/name="webmin_login_default"[^>]*\schecked\b/, 'enabled login retains the default');
unlike($html, qr/name="webmin_login_default"[^>]*\sdisabled\b/, 'enabled login allows changing the default');
($revision) = $html =~ /name="revision"[^>]*value="([a-f0-9]+)"/;
features('save', { revision => $revision, webmin_login_default => 1 });
read_file($file, \%config);
ok(!$config{'webmin_login'} && !$config{'webmin_login_default'} &&
   !$config{'feature_plugins'}, 'disabling all features clears the login default and the enabled plugin list');
for my $acl ({ admin => 0 }, { noconfig => 1 }, { readonly => 1 }) {
	local %access = %$acl;
	$readonly = $acl->{'readonly'} || 0;
	for my $script (qw(edit save search)) {
		eval { features($script, \%post) };
		like($@, qr/\Q$text{'acl_denied'}\E/, "host configuration required for $script");
		}
	}
$readonly = 0;

# Run the local and remote parameter parsers against the same Webmin files.
for my $remote (0, 1) {
	local $main::api_account = $remote ? { api_all_vms => 1, api_id => 'a' x 32,
		api_actions => 'features feature_machines modify_feature plan_features modify_plan_features' } : undef;
	local %access = $remote ? ( admin => 0, noconfig => 1 ) : ( admin => 1 );
	local $WebminCore::base_remote_user = $remote ? 'api' : $remote_user;
	# request(action, fields) reloads the host settings for each request.
	my $request = sub {
		my ($action, %fields) = @_;
		local %config;
		read_file($file, \%config);
		my $input = $remote ? \%fields : Cloudmin::CLI::api_input($action, \%fields, 0);
		return call_vm_api(1, $action, $input);
		};
	my $all = $request->('features');
	is_deeply([ map { $_->{'id'} } @{$all->{'features'}} ],
		[ qw(webmin_login plugin:hostonly plugin:sample) ], 'host grant includes installed plugins');
	is_deeply([ map { $_->{'machines'} } @{$all->{'features'}} ], [ 1, 0, 2 ],
		'API counts include existing assignments of disabled features');
	my $sample = $all->{'features'}->[2];
	ok($remote ? !$sample->{'open_url'} && !$sample->{'configure_url'} :
		$sample->{'open_url'} && $sample->{'configure_url'},
		'only interactive module users receive plugin links');
	for my $row (@{$all->{'features'}}) {
		my $machines = $request->('feature_machines', feature => $row->{'id'});
		is(scalar(@$machines), $row->{'machines'}, 'search matches count');
		ok(!grep({ exists $_->{'cloudmin'} } @$machines), 'search omits private VM metadata');
		}
	my %change = ( token => 'fixture', revision => $all->{'revision'}, feature => 'webmin_login' );
	$readonly = 1;
	eval { $request->('modify_feature', %change, enabled => 1) };
	ok($@, 'read-only mode refuses feature changes');
	$readonly = 0;
	foreach my $invalid ({}, { enabled => 'no', default => 'yes' }, { enabled => 'bad' },
		{ enabled => 1, default => 'bad' }, { enabled => 1, token => 'bad' },
		{ enabled => 1, feature => 'unknown' }, { feature => 'plugin:sample', default => 'no' }) {
		eval { $request->('modify_feature', %change, %$invalid) };
		ok($@, 'invalid feature change rejected');
		}
	is($request->('features')->{'revision'}, $all->{'revision'}, 'invalid changes preserve all settings');
	my $saved = $request->('modify_feature', %change, enabled => 'yes', default => 'yes');
	is($request->('modify_feature', %change, enabled => 1, default => 1)->{'revision'},
		$saved->{'revision'}, 'identical feature change can be retried');
	eval { $request->('modify_feature', %change, default => 0) };
	like($@, qr/changed/, 'stale update cannot clear a new default');
	my %plugin = ( token => 'fixture', revision => $saved->{'revision'}, feature => 'plugin:sample' );
	$sample::error = 'missing dependency';
	eval { $request->('modify_feature', %plugin, enabled => 1) };
	like($@, qr/missing dependency/, 'API checks plugin dependencies');
	$sample::error = undef;
	$saved = $request->('modify_feature', %plugin, enabled => 'yes');
	my $rows = $request->('features')->{'features'};
	ok($rows->[0]->{'default'} && $rows->[2]->{'enabled'}, 'enabling a plugin keeps the login default');
	$saved = $request->('modify_feature', %change, revision => $saved->{'revision'}, default => 0);
	$rows = $request->('features')->{'features'};
	ok(!$rows->[0]->{'default'} && $rows->[0]->{'enabled'} && $rows->[2]->{'enabled'},
		'changing just the default preserves other settings');

	my $id = Cloudmin::Presets::default_id();
	my $plan = $request->('plan_features', plan => $id);
	my %plan = ( token => 'fixture', plan => $id, revision => $plan->{'revision'} );
	if (!$remote) {
		# Direct Perl calls skip the public API's list conversion.
		for my $field (qw(webmin_permission plugin_field)) {
			eval { call_vm_api(1, 'modify_plan_features', { %plan, $field => 'bad' }) };
			like($@, qr/Expected a list/, "direct calls require a list for $field");
			}
		}
	my $single = $request->('modify_plan_features', %plan, 'webmin-permission' => 'force=no');
	is_deeply($single->{webmin_permissions}, { %{$plan->{webmin_permissions}}, force => 0 },
		  'a single permission string changes only that permission');
	my $restored = $request->('modify_plan_features', %plan, revision => $single->{revision},
		'webmin-permission' => 'force=yes');
	is_deeply($restored, $plan, 'a second single permission restores the plan');
	eval { $request->('modify_plan_features', %plan, 'webmin-login' => 'no',
		'webmin-permission' => { force => 'no' }) };
	like($@, qr/Invalid webmin-permission/, 'a malformed permission list names the field');
	is_deeply($request->('plan_features', plan => $id), $plan, 'malformed input leaves the plan intact');
	{
		local *main::has_ssh_key_manager = sub { 0 };
		my $original = $request->('plan_features', plan => $id);
		ok(!exists($original->{webmin_permissions}->{guest_keys}), 'GPL omits the Pro key grant');
		for my $bad ('admin=yes', 'guest_keys=yes', 'edit_link=bad', 'console=no', 'force') {
			eval { $request->('modify_plan_features', %plan, 'webmin-login' => 'no',
				'webmin-permission' => [ 'console=no', $bad ]) };
			like($@, qr/Webmin permission/, "invalid or duplicate permission rejected: $bad");
			}
		is_deeply($request->('plan_features', plan => $id), $original, 'an invalid final permission cancels all changes');
		}
	{
		local *main::has_ssh_key_manager = sub { 1 };
		my $original = $request->('plan_features', plan => $id)->{webmin_permissions};
		my %inverse = map { $_ => 1 - $original->{$_} } Cloudmin::Access::grants();
		my @changes = map { "$_=".($inverse{$_} ? 'yes' : 'no') } keys %inverse;
		my $changed = $request->('modify_plan_features', %plan, 'webmin-permission' => \@changes);
		is_deeply($changed->{webmin_permissions}, \%inverse, 'all login defaults can be changed together');
		is_deeply($request->('modify_plan_features', %plan, 'webmin-permission' => \@changes),
			  $changed, 'a repeated grant update preserves the result');
		eval { $request->('modify_plan_features', %plan, 'webmin-login' => 'no') };
		like($@, qr/plan changed/, 'a stale plan edit cannot overwrite changed defaults');
		my $restored = $request->('modify_plan_features', %plan, revision => $changed->{revision},
			'webmin-permission' => [ map { "$_=".($original->{$_} ? 'yes' : 'no') } keys %inverse ]);
		is($restored->{revision}, $plan->{revision}, 'restoring all grants restores the original revision');
		}
	is($plan->{plugin_fields}->[0]->{module}, 'sample', 'the plan publishes the module ID');
	my $limit = $remote ? 5 : 4;
	my %edit = (%plan, 'plugin-field' => "sample:max=$limit");
	for my $bad ('sample:other=1', 'disabled:max=1', 'sample:max=wrong', [qw(sample:max=1 sample:max=2)]) {
		eval { $request->('modify_plan_features', %plan, 'webmin-login' => 'no', 'plugin-field' => $bad) };
		ok($@, 'invalid plugin update rejected');
		}
	is_deeply($request->('plan_features', plan => $id), $plan, 'no partial permission or field update');
	my $edited = $request->('modify_plan_features', %edit);
	is($edited->{plugin_fields}->[0]->{value}, $limit, 'API saves plugin fields without changing login permissions');
	is($request->('modify_plan_features', %edit)->{revision}, $edited->{revision}, 'same plugin request can be retried');
	eval { $request->('modify_plan_features', %plan, 'webmin-login' => 'no') };
	like($@, qr/plan changed/, 'plugin edits invalidate an older plan revision');
	$plan{revision} = $edited->{revision};
	my $resources = get_presets(1)->get('plan', $id)->{'settings'};
	eval { $request->('modify_plan_features', %plan, token => 'bad', 'webmin-login' => 'no') };
	like($@, qr/Bad token/, 'changing a plan requires a valid token');
	my $changed = $request->('modify_plan_features', %plan, 'webmin-login' => 'no');
	ok(!$request->('plan_features', plan => $id)->{'webmin_login'}, 'plan permission saved');
	is_deeply(get_presets(1)->get('plan', $id)->{'settings'}, $resources, 'plan resources preserved');
	eval { $request->('modify_plan_features', %plan, 'webmin-login' => 'yes') };
	like($@, qr/plan changed/, 'stale plan revision rejected');
	$changed = $request->('modify_plan_features', %plan, revision => $changed->{'revision'},
		'webmin-login' => 1);
	ok($changed->{'webmin_login'}, 'plan permission restored');
	$saved = $request->('modify_feature', %plugin, revision => $saved->{'revision'}, enabled => 'no');
	is_deeply($request->('plan_features', plan => $id)->{plugin_fields}, [], 'disabled plugin fields are hidden');
	eval { $request->('modify_plan_features', %edit, revision => $changed->{revision}) };
	like($@, qr/plugin field/, 'disabled plugin fields cannot be written');
	is(get_presets(1)->get('plan', $id)->{plugins}->{sample}->{limit}, $limit, 'disabled plugin settings survive');
	$request->('modify_feature', %change, revision => $saved->{'revision'}, enabled => 0);
	eval { $request->('modify_plan_features', %plan, revision => $changed->{'revision'},
		'webmin-login' => 0) };
	like($@, qr/disabled/, 'disabling host logins blocks API changes to the plan permission');
	eval { $request->('modify_plan_features', %plan, revision => $changed->{revision},
		'webmin-permission' => 'force=no') };
	like($@, qr/disabled/, 'disabled host logins preserve the default grants');
	}

# A plan form needs both callbacks. Published fields can be read-only.
{
	my %plugins = (
		showonly => q{sub show_plan_inputs { die "Incomplete form" }},
		parseonly => q{sub parse_plan_inputs { die "Incomplete form" }},
		saveonly => q{sub save_plan_fields { die "Unpublished field" }},
		limits => q{
			sub show_plan_inputs { die "Incomplete form" }
			sub list_plan_fields {
				die "Expected only the plan" unless @_ == 1;
				return { id => 'max', desc => 'Maximum CPUs', value => 4, vdesc => 'CPUs' };
				}
			},
		);
	for my $dir (keys %plugins) {
		my $root = module_root_directory($dir);
		mkdir($root) or die $!;
		write_file("$root/module.info", { desc => $dir, version => '1.0' });
		write_file_contents("$root/cloudmin_feature.pl", "sub plugin_desc { '$dir' }\n$plugins{$dir}\n1;");
		}
	# Webmin can cache the module list across installations in the same
	# second.
	flush_webmin_caches();
	local $main::api_account = { api_id => 'b' x 32, api_all_vms => 1,
		api_actions => 'features plan_features modify_plan_features' };
	local $WebminCore::base_remote_user = 'api';
	local $config{feature_plugins} = 'limits';
	my $list = call_vm_api(1, 'features', {});
	my %hooks = map { $_->{id} => $_->{hooks} } @{$list->{features}};
	for my $dir (qw(showonly parseonly saveonly)) {
		ok(!exists $hooks{"plugin:$dir"}, "$dir has no usable hooks");
		}
	is_deeply($hooks{'plugin:limits'}, ['list_plan_fields'], 'only usable hooks are listed');
	my $id = Cloudmin::Presets::default_id();
	my $plan = call_vm_api(1, 'plan_features', { plan => $id });
	is($plan->{plugin_fields}->[0]->{value}, 4, 'list_plan_fields receives only the plan');
	eval { call_vm_api(1, 'modify_plan_features', { plan => $id, token => 'fixture',
		revision => $plan->{revision}, 'plugin-field' => 'limits:max=2' }) };
	like($@, qr/read-only/, 'a plugin without save_plan_fields publishes read-only values');
	$config{feature_plugins} = 'showonly';
	my ($old) = grep { $_->{id} eq 'plugin:showonly' } @{call_vm_api(1, 'features', {})->{features}};
	is_deeply($old->{hooks}, [], 'an enabled plugin that lost its last hook remains visible for removal');
	}

# Exercise the real Webmin loader with a plugin that has no settings links
# or VM assignments. The same disabled plugin must receive no callbacks.
{
	my $dir = 'eventonly';
	my $root = module_root_directory($dir);
	mkdir($root) or die $!;
	write_file("$root/module.info", { desc => 'Events', version => '1.0' });
	write_file_contents("$root/cloudmin_feature.pl", q{
		sub plugin_desc { 'Events' }
		sub validate_new_server { push(@eventonly::checks, $_[0]); return undef }
		sub on_server_operation_success { die "Test failure\n" }
		1;
		});
	flush_webmin_caches();
	local $main::api_account = { api_id => 'c' x 32, api_all_vms => 1, api_actions => 'features' };
	local $WebminCore::base_remote_user = 'api';
	my $list = call_vm_api(1, 'features', {});
	my ($plugin) = grep { $_->{id} eq 'plugin:eventonly' } @{$list->{features}};
	is_deeply($plugin->{hooks}, [ qw(validate_new_server on_server_operation_success) ],
		  'the API lists the supported hooks of a lifecycle plugin');
	}
{
	local $config{feature_plugins} = 'eventonly sample';
	my $id_plan = Cloudmin::Presets::default_id();
	my $plan = call_vm_api(1, 'plan_features', { plan => $id_plan });
	my $updated = call_vm_api(1, 'modify_plan_features', { plan => $id_plan, token => 'fixture',
		revision => $plan->{revision}, plugin_field => [ 'sample:max=3' ] });
	is($updated->{plugin_fields}->[0]->{value}, 3, 'plugin changes work while host logins are disabled');
	local $WebminCore::base_remote_user = 'customer';
	my $jobs = get_vm_jobs();
	my $service = bless({ jobs => $jobs, images => get_image_jobs() }, 'PluginService');
	local *main::get_vm_service = local *main::get_clone_service = sub { $service };
	local *PluginService::options = local *PluginService::choices = sub { +{} };
	for my $action (qw(options clone_options)) {
		my $choices = call_vm_api(1, $action, {});
		ok(!grep({ exists $_->{plugins} || exists $_->{webmin_permissions} } @{$choices->{presets}->{plan}->{entries}}),
		   "$action omits plugin settings and login defaults");
		}
	local *PluginService::prepare = sub {
		my ($self, $input) = @_;
		return { name => $input->{name}, cpus => $input->{cpus}, image => 'fixture',
			 password_hash => 'private', source_xml => 'private', ssh_keys => 'private' };
		};
	local *Cloudmin::Jobs::spawn = sub {};
	local *main::require_cloudmin_license = sub {};
	my %input = ( token => 'fixture', name => 'plugin-vm', image => 'fixture', cpus => 6 );
	for my $action (qw(review create clone)) {
		my %extra = $action eq 'clone' ? ( id => '11111111-2222-3333-4444-555555555555',
			clone_mode => 'unchanged', plan => $id_plan ) : ();
		eval { call_vm_api(1, $action, { %input, %extra }) };
		like($@, qr/plan allows up to 3 CPUs/, "plan policy rejects $action even without interactive plugin access");
		}
	is_deeply($jobs->list(), [], 'rejection submits no job');
	ok(!exists($eventonly::checks[0]->{password_hash}), 'validation receives no hash');
	$input{cpus} = 3;
	call_vm_api(1, 'review', { %input });
	my $created = call_vm_api(1, 'create', { %input });
	my $id = $created->{id};
	is(call_vm_api(1, 'create', { %input })->{id}, $id, 'retry reuses accepted job');
	is(scalar(@eventonly::checks), 5, 'retry skips validation after submission');
	is_deeply(\@sample::events, [], 'submission alone cannot trigger a completion hook');
	my $warnings = '';
	local $SIG{__WARN__} = sub { $warnings .= $_[0] };
	my $worker = Cloudmin::VMs->new(jobs => $jobs);
	$jobs->update($id, sub { push(@{$_[0]->{events}}, { step => 'define', state => 'running' }) });
	ok($worker->finish($id, undef), 'a failing plugin cannot undo a completed creation');
	like($warnings, qr/eventonly/, 'the warning identifies the failed plugin');
	is(scalar(@sample::events), 1, 'the next plugin still runs');
	my ($event, $vm, $job_id) = @{$sample::events[0]};
	is_deeply([ $event, $vm->{name}, $job_id ], [ 'create', 'plugin-vm', $id ], 'created guest and job identified');
	ok($vm->{uuid} && $vm->{uuid} eq $vm->{id}, 'VM action ID equals its UUID');
	ok(!grep({ exists $vm->{$_} } qw(password_hash source_xml ssh_keys console_password)),
		'no private request data in the event');
	call_vm_api(1, 'create', { %input });
	is(scalar(@sample::events), 1, 'completed retry sends no duplicate event');
	my $early = call_vm_api(1, 'create', { %input, name => 'cancel-early', attempt => 'a' x 32 });
	call_vm_api(1, 'cancel_cleanup', { job => $early->{id}, token => 'fixture', confirm => 1 });
	ok(!$worker->finish($early->{id}, undef), 'cleanup cancels creation before commit');
	is($jobs->get($early->{id})->{state}, 'cancelled', 'early cleanup completed');
	is(scalar(@sample::events), 1, 'an uncommitted VM sends neither create nor delete');
	my $manager = Cloudmin::VMManage->new(jobs => $jobs);
	for my $action (qw(update snapshot_create backup restore clone delete)) {
		my $new_id = substr(Cloudmin::Images::generate_id(), 0, 32);
		$jobs->submit($new_id, $remote_user, 'guest:'.$vm->{id}, { %$vm, operation => $action });
		$manager->complete($new_id);
		is($sample::events[-1]->[0], $action, "completed $action is reported");
		}
	local $config{feature_plugins} = '';
	plugin_server_event('start', $vm);
	is($sample::events[-1]->[0], 'delete', 'disabled plugin receives no event');
	}

# A broken plugin can block provisioning. Its administrator must still be
# able to disable it without changing other assignments or module access.
{
	my $root = module_root_directory('broken');
	mkdir($root) or die $!;
	write_file("$root/module.info", { desc => 'Broken plugin', version => '1.0' });
	write_file_contents("$root/cloudmin_feature.pl", q{
		sub plugin_desc { 'Partial plugin' }
		BEGIN { die "Cannot compile fixture\n" }
		1;
		});
	flush_webmin_caches();
	local %config = ( feature_plugins => 'broken sample' );
	write_file($file, \%config);
	my $form = features('edit');
	my ($row) = grep { /value="plugin:broken"/ } split(/<\/tr>/, $form);
	like($row, qr/name="enabled"[^>]*checked/, 'an enabled plugin that fails to load can be unchecked');
	unlike($row, qr/name="enabled"[^>]*disabled/, 'the recovery checkbox is active');
	like($row, qr/Failed to load broken/, 'the row names the failed module');
	like($row, qr/Unavailable/, 'no misleading machine count for a failed plugin');
	unlike($row, qr/Show machines|Configure|Open/, 'a failed plugin offers no module actions');
	{
		local $SIG{__WARN__} = sub { };
		eval { validate_plugin_server({}, {}) };
		like($@, qr/Cannot load Cloudmin plugin broken/, 'discovery cannot make a partial plugin pass validation');
		}
	{
		local $WebminCore::base_remote_user = 'customer';
		unlike(features('edit'), qr/plugin:broken/, 'the recovery row still requires module access');
		}
	my ($rev) = $form =~ /name="revision"[^>]*value="([a-f0-9]+)"/;
	features('save', { revision => $rev, enabled => 'plugin:sample' });
	read_file($file, \%config);
	is($config{feature_plugins}, 'sample', 'the form disables only the broken plugin');
	like(features('edit'), qr/value="plugin:broken"[^>]*disabled/, 'a broken plugin cannot be enabled');
	my $list = call_vm_api(1, 'features', {});
	my ($broken) = grep { $_->{id} eq 'plugin:broken' } @{$list->{features}};
	is_deeply([ @$broken{qw(name enabled unavailable hooks machines)} ], [ 'broken', 0, 1, [], undef ],
		'the API distinguishes a disabled broken module from a working plugin with no machines');
	my $retry = Cloudmin::CLI::api_input('modify_feature', {
		feature => 'plugin:broken', enabled => 'no', token => 'fixture', revision => $list->{revision} }, 0);
	is(call_vm_api(1, 'modify_feature', $retry)->{revision}, $list->{revision}, 'CLI can repeat the disable request');
	eval { call_vm_api(1, 'modify_feature', { %$retry, enabled => 1 }) };
	like($@, qr/Cannot load Cloudmin plugin broken/, 'the API also refuses to enable the broken plugin');
	read_file($file, \%config);
	is($config{feature_plugins}, 'sample', 'the saved selection stays intact');
	}

# Release two editors together after both have read the same plan revision.
{
	my $store = get_presets();
	my $id = Cloudmin::Presets::default_id();
	my $plan = $store->get('plan', $id);
	my $revision = Cloudmin::Presets::plan_revision($plan);
	pipe(my $ready, my $writer) or die $!;
	pipe(my $start, my $signal) or die $!;
	my @editors;
	for my $edit ({ allow_webmin_login => 0 },
		      { settings => { %{$plan->{'settings'}}, cpus => 3 } }) {
		my $pid = fork();
		die $! unless defined $pid;
		if (!$pid) {
			close($signal);
			alarm(10);
			close($writer);
			<$start>;
			eval { $store->save('plan', { %$plan, %$edit, plan_revision => $revision }) };
			POSIX::_exit(!$@ ? 0 : $@ =~ /plan changed/ ? 1 : 2);
			}
		push(@editors, $pid);
		}
	close($writer);
	<$ready>;
	close($signal);
	my @status = map { waitpid($_, 0); $? } @editors;
	is_deeply([ sort { $a <=> $b } @status ], [ 0, 1 << 8 ],
		  'only one simultaneous plan edit succeeds and the other reports a conflict');
	my $saved = $store->get('plan', $id);
	is($saved->{'allow_webmin_login'}, $status[0] ? 1 : 0, 'the winning login permission survives');
	is($saved->{'settings'}->{'cpus'}, $status[1] ? $plan->{'settings'}->{'cpus'} : 3,
	   'the winning CPU limit survives');
	}
# Two jobs assigning VMs to the same login must preserve both changes.
{
	local *main::foreign_require = local *main::reload_miniserv =
		local *main::plugin_server_event = sub {};
	local *acl::get_user = sub { +{ name => $_[0], modules => [ $module_name ] } };
	write_file("$config_directory/config", {});
	my @vms = map { "$_".'1111111-2222-3333-4444-555555555555' } (1 .. 3);
	my @jobs = map { $_ x 32 } qw(a b c);
	save_module_acl({ vms => $vms[0], login_job => $jobs[0], admin => 0,
			  console => 1 }, 'customer', $module_name, 1);
	my $assign = sub {
		my ($i) = @_;
		create_vm_login({ uuid => $vms[$i], webmin_user => 'customer',
				  webmin_login_id => $jobs[0] }, $jobs[$i]);
		};
	my $pid = fork();
	die $! unless defined $pid;
	if (!$pid) {
		alarm(10);
		eval { $assign->(1) };
		POSIX::_exit($@ ? 1 : 0);
		}
	$assign->(2);
	waitpid($pid, 0);
	is($?, 0, 'the second process also assigns its VM');
	local %main::read_file_cache;
	my $assigned = vm_login_assignments();
	is_deeply([ map { $assigned->{$jobs[$_]}->{$vms[$_]}->{'name'} } 0 .. 2 ],
		  [ ('customer') x 3 ], 'Webmin saved all three VM and job pairs');
	my %saved = get_module_acl('customer', $module_name, 1, 1);
	is($saved{'console'}, 1, 'sharing the login preserves console access');
}
done_testing();
