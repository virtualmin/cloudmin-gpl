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
		qw(settings_links server_actions feature_vms);
	# If an update removed the last usable hook, keep the plugin removable.
	next unless @hooks || grep { $_ eq $dir } split(' ', $config{'feature_plugins'} // '');
	my $root = module_root_directory($dir);
	push(@plugins, { key => "plugin:$dir", dir => $dir, name => $name, hooks => \@hooks,
			 version => $info->{'version'}, hidden => $info->{'hidden'},
			 config => -r "$root/config.info" || -r "$root/config_info.pl" });
	}
return sort { $a->{'dir'} cmp $b->{'dir'} } @plugins;
}

1;
