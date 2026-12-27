# Cloudmin plugins are Webmin modules with a cloudmin_feature.pl entry point.
use strict;
use warnings;
our (%config, $api_account);

# cloudmin_plugin_available(dir, host) checks for a readable plugin file.
# Host operations require an installed module that supports this OS.
# They skip the caller's module access check.
sub cloudmin_plugin_available
{
my ($dir, $host) = @_;
return unless $dir =~ /\A[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z/;
my $root = module_root_directory($dir);
return unless -r "$root/cloudmin_feature.pl";
return $host ? foreign_check($dir) : foreign_available($dir);
}

# load_cloudmin_plugin(dir) remembers failures because Webmin marks a file
# as loaded before compiling it. Never call a partially loaded plugin.
my %plugin_load_errors;
sub load_cloudmin_plugin
{
my ($dir) = @_;
die $plugin_load_errors{$dir} if $plugin_load_errors{$dir};
eval { foreign_require($dir, 'cloudmin_feature.pl') };
if ($@) {
	$plugin_load_errors{$dir} = $@;
	die $@;
	}
return foreign_defined($dir, 'plugin_desc');
}

# Discovery and dispatch must agree on which plan hooks can run.
my %hook_requires = (
	show_plan_inputs => 'parse_plan_inputs',
	parse_plan_inputs => 'show_plan_inputs',
	save_plan_fields => 'list_plan_fields',
	);

# plugin_has_hook(dir, hook) checks that a loaded plugin defines the hook and
# any hook it depends on.
sub plugin_has_hook
{
my ($dir, $hook) = @_;
my $required = $hook_requires{$hook};
return foreign_defined($dir, $hook) && (!$required || foreign_defined($dir, $required));
}

# feature_plugins() lists installed plugins visible to the caller.
sub feature_plugins
{
my @plugins;
my $host = $api_account && can_access('host');
local $main::error_must_die = 1;
foreach my $info (get_all_module_infos()) {
	my $dir = $info->{'dir'};
	next unless cloudmin_plugin_available($dir, $host);
	my $name = eval {
		load_cloudmin_plugin($dir) && foreign_call($dir, 'plugin_desc');
		};
	# An administrator must still be able to disable a broken plugin.
	if (!$name || ref($name)) {
		push(@plugins, { key => "plugin:$dir", dir => $dir, name => $dir,
			version => $info->{'version'}, hooks => [], unavailable => 1 });
		next;
		}
	# List only supported hooks, never arbitrary Perl functions.
	my @hooks = grep { plugin_has_hook($dir, $_) }
		qw(settings_links server_actions theme_sections feature_vms
		   show_plan_inputs parse_plan_inputs list_plan_fields save_plan_fields
		   validate_new_server on_server_operation_success);
	# If an update removed the last usable hook, keep the plugin removable.
	next unless @hooks || grep { $_ eq $dir } split(' ', $config{'feature_plugins'} // '');
	my $root = module_root_directory($dir);
	push(@plugins, { key => "plugin:$dir", dir => $dir, name => $name, hooks => \@hooks,
			 version => $info->{'version'}, hidden => $info->{'hidden'},
			 config => -r "$root/config.info" || -r "$root/config_info.pl" });
	}
return sort { $a->{'dir'} cmp $b->{'dir'} } @plugins;
}

# enabled_plugins(hook, [host]) lists enabled plugins that provide the hook.
# Skip unavailable modules. If loading a plugin throws an exception, stop
# VM validation so a creation rule cannot be silently dropped. Other hooks
# skip that plugin.
sub enabled_plugins
{
my ($hook, $host) = @_;
my @modules;
local $main::error_must_die = 1;
foreach my $dir (split(' ', $config{'feature_plugins'} // '')) {
	next unless cloudmin_plugin_available($dir, $host);
	my $loaded = eval { load_cloudmin_plugin($dir) };
	if ($@) {
		warn "Cannot load Cloudmin plugin $dir: $@";
		die "Cannot load Cloudmin plugin $dir for validation\n"
			if $hook eq 'validate_new_server';
		}
	push(@modules, $dir) if $loaded && plugin_has_hook($dir, $hook);
	}
return @modules;
}

# plugin_menu_links([vm]) returns a VM's action links, or the host settings
# links when no VM is given. A plugin can link only to its own Webmin module.
sub plugin_menu_links
{
my ($vm) = @_;
return () if $vm && !can_access('view', $vm->{'uuid'});
my $hook = $vm ? 'server_actions' : 'settings_links';
my @items;
local $main::error_must_die = 1;
foreach my $dir (enabled_plugins($hook)) {
	my @links = eval { foreign_call($dir, $hook, $vm ? (plugin_server($vm)) : ()) };
	warn "Cloudmin plugin $dir failed in $hook: $@" if $@;
	foreach my $link (@links) {
		next unless ref($link) eq 'HASH';
		my $title = $link->{$vm ? 'desc' : 'title'} || next;
		my $url = $link->{'link'} || next;
		next if ref($title) || ref($url) || $url =~ /\A[a-z][a-z0-9+.-]*:/i;
		# Cloudmin 9 plugins use /module/page.cgi or ../module/page.cgi.
		# Other relative paths resolve inside the plugin's module.
		$url =~ s{^\.\./}{/};
		$url = "/$dir/$url" unless $url =~ m{^/};
		next unless $url =~ m{^/\Q$dir\E/} && $url !~ m{\.\.|[\\\s<>"']|%2e|%5c}i;
		my $item = { type => 'item', desc => html_escape($title), link => $url };
		# Webmin menus open a new tab for the target 'new'.
		$item->{'target'} = 'new' if ($link->{'target'} // '') =~ /\A_(?:blank|new)\z/;
		push(@items, $item);
		}
	}
return @items;
}

# list_plugin_sections([level]) serves Webmin frame themes and Host Overview.
# A theme's level alone cannot authorize a host section.
sub list_plugin_sections
{
my ($level) = @_;
return () if $level && $level != 4;
my $audience = (!$level && can_access('host')) ? 'for_master' : 'for_owner';
my @sections;
local $main::error_must_die = 1;
foreach my $dir (enabled_plugins('theme_sections')) {
	my @items = eval { foreign_call($dir, 'theme_sections') };
	warn "Cloudmin plugin $dir failed in theme_sections: $@" if $@;
	foreach my $section (@items) {
		next unless ref($section) eq 'HASH' && $section->{$audience} &&
			$section->{'title'} && defined($section->{'html'});
		push(@sections, $section);
		}
	}
return @sections;
}

# plugin_plan_values(plan, dir) gives the caller a private copy of its fields.
sub plugin_plan_values
{
my ($plan, $dir) = @_;
return { %{($plan->{'plugins'} || {})->{$dir} || {}} };
}

# plugin_plan_inputs(plan) renders each plugin's table rows separately. Only
# sections that appeared in this form can be changed by its submission.
sub plugin_plan_inputs
{
my ($plan) = @_;
my $html = '';
local $main::error_must_die = 1;
foreach my $dir (enabled_plugins('show_plan_inputs')) {
	my $values = plugin_plan_values($plan, $dir);
	my $title = foreign_call($dir, 'plugin_desc');
	my $start = ui_hidden_table_start(html_escape($title), 'width=100%', 2, "plugin_$dir", 0);
	my $rows = foreign_call($dir, 'show_plan_inputs', $values, !$plan->{'id'});
	my $end = ui_hidden_table_end("plugin_$dir");
	$html .= $start.$rows.$end.ui_hidden("plugin_$dir", 1) if $rows;
	}
return $html;
}

# parse_plugin_plan_inputs(plan, input) lets each plugin change only its own
# settings. Validation finishes before the plan store takes its write lock.
sub parse_plugin_plan_inputs
{
my ($plan, $input) = @_;
local $main::error_must_die = 1;
foreach my $dir (enabled_plugins('parse_plan_inputs')) {
	next unless $input->{"plugin_$dir"};
	my $values = plugin_plan_values($plan, $dir);
	my %fields = %$input;
	delete @fields{qw(token plan_revision)};
	foreign_call($dir, 'parse_plan_inputs', $values, !$input->{'id'}, \%fields);
	$plan->{'plugins'}->{$dir} = $values;
	}
}

# plugin_plan_fields(plan) qualifies field IDs so modules can use the same
# short name. Only the fields the plugin publishes are editable over the API.
sub plugin_plan_fields
{
my ($plan) = @_;
my @fields;
local $main::error_must_die = 1;
foreach my $dir (enabled_plugins('list_plan_fields', $api_account)) {
	my $values = plugin_plan_values($plan, $dir);
	foreach my $field (foreign_call($dir, 'list_plan_fields', $values)) {
		next unless ref($field) eq 'HASH' && ($field->{'id'} // '') =~ /\A[\w.-]+\z/;
		push(@fields, { module => $dir,
			map { $_ => $field->{$_} } qw(id desc value vdesc) });
		}
	}
return @fields;
}

# save_plugin_plan_fields(plan, assignments) applies only supplied fields,
# using the same list of field records as Cloudmin 9.
sub save_plugin_plan_fields
{
my ($plan, $assignments) = @_;
my %fields = map { ("$_->{module}:$_->{id}", $_) } plugin_plan_fields($plan);
my %updates;
foreach my $item (@$assignments) {
	my ($name, $value) = split(/=/, $item, 2);
	my $field = delete $fields{$name};
	die "Unknown, repeated or invalid plugin field\n" unless $field && defined $value;
	my $dir = delete $field->{'module'};
	die "Plugin field is read-only\n" unless foreign_defined($dir, 'save_plan_fields');
	$field->{'value'} = $value;
	push(@{$updates{$dir}}, $field);
	}
local $main::error_must_die = 1;
foreach my $dir (sort keys %updates) {
	my $values = plugin_plan_values($plan, $dir);
	my $error = foreign_call($dir, 'save_plan_fields', $values, $updates{$dir});
	die "$dir: $error\n" if $error;
	$plan->{'plugins'}->{$dir} = $values;
	}
}

# plugin_server(request) builds a fresh record for each call. Worker requests
# also contain credentials, scripts and private guest XML, which stay private.
sub plugin_server
{
my ($request) = @_;
my %server = map { $_ => $request->{$_} } grep {
	exists($request->{$_}) && !ref($request->{$_})
	} qw(uuid name state active persistent autostart vcpus memory_kib
	     cpus memory_mib disk_gib pool network template plan source_uuid
	     install_source firmware start clone_mode snapshot webmin_user);
# Keep the Cloudmin 9 field names. In Cloudmin 10, status reports the VM's
# power state when available. In Cloudmin 9 it described Webmin connectivity.
$server{'id'} = $server{'uuid'} if $server{'uuid'};
$server{'host'} = $server{'name'} if $server{'name'};
$server{'manager'} = 'kvm';
$server{'status'} = $server{'state'} if $server{'state'};
return \%server;
}

# validate_plugin_server(request, presets) runs the same creation policy on
# preview and submission. Plugins receive only their own plan settings.
sub validate_plugin_server
{
my ($request, $presets) = @_;
my @plugins = enabled_plugins('validate_new_server', 1);
return unless @plugins;
my $store = get_presets(1);
my $id = $presets->{'plan'} || $store->list('plan')->{'default'};
my $plan = $store->get('plan', $id);
local $main::error_must_die = 1;
foreach my $dir (@plugins) {
	my $server = plugin_server($request);
	$server->{'plan'} = $id;
	$server->{'template'} = $presets->{'template'} if $presets->{'template'};
	my $values = plugin_plan_values($plan, $dir);
	my $error = foreign_call($dir, 'validate_new_server', $server, $values);
	die "$dir: $error\n" if $error;
	}
}

# plugin_server_event(operation, request, [job_id]) notifies enabled plugins
# after a successful change. One failed notification must not change the
# result of the operation or prevent the next plugin from running.
sub plugin_server_event
{
my ($operation, $request, $job_id) = @_;
return unless $request->{'uuid'};
local $main::error_must_die = 1;
foreach my $dir (enabled_plugins('on_server_operation_success', 1)) {
	eval {
		foreign_call($dir, 'on_server_operation_success', $operation,
			     plugin_server($request), $job_id);
		};
	warn "Cloudmin plugin $dir failed after $operation: $@" if $@;
	}
}

1;
