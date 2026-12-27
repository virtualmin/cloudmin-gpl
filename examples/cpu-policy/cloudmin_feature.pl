# Limit the initial CPU count of new VMs and clones by resource plan.
use strict;
use warnings;
use WebminCore qw(ui_table_row ui_textbox);

# plugin_desc() names the plugin in Cloudmin.
sub plugin_desc
{
return 'CPU policy';
}

# show_plan_inputs(plan, new) returns Webmin table rows for this plugin.
sub show_plan_inputs
{
my ($plan, $new) = @_;
return ui_table_row('Maximum CPUs for a new machine',
	ui_textbox('cpu_policy_limit', $plan->{'limit'} // 0, 4).
	' Use 0 for no limit.');
}

# parse_plan_inputs(plan, new, input) saves the form value using the same
# check as the CLI and API.
sub parse_plan_inputs
{
my ($plan, $new, $input) = @_;
my $error = save_plan_fields($plan,
	[ { id => 'max', value => $input->{'cpu_policy_limit'} } ]);
die "$error\n" if $error;
}

# list_plan_fields(plan) describes the field to API and CLI users.
sub list_plan_fields
{
my ($plan) = @_;
return { id => 'max', desc => 'Maximum CPUs for a new machine',
	 value => $plan->{'limit'} // 0, vdesc => '0 to 1024' };
}

# save_plan_fields(plan, fields) validates the limit and stores it in the plan.
sub save_plan_fields
{
my ($plan, $fields) = @_;
my $limit = $fields->[0]->{'value'} // '';
return 'Enter a CPU limit from 0 to 1024' unless $limit =~ /\A[0-9]{1,4}\z/ && $limit <= 1024;
$plan->{'limit'} = 0 + $limit;
return undef;
}

# validate_new_server(server, plan) checks the initial CPU count for a
# new VM or clone.
sub validate_new_server
{
my ($server, $plan) = @_;
return "This plan allows up to $plan->{'limit'} CPUs for a new machine"
	if $plan->{'limit'} && $server->{'cpus'} > $plan->{'limit'};
return undef;
}

1;
