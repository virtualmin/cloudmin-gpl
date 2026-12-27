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
done_testing();
