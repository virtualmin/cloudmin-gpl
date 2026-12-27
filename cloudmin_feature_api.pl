# Cloudmin 10 plugin API
#
# In your Webmin module's cloudmin_feature.pl, define plugin_desc and at
# least one hook that provides a feature. Omit unused functions and end
# the file with 1. See docs/plugins.md and examples/cpu-policy/ for a
# working module. Cloudmin calls plugin_desc and feature_vms even when
# the plugin is disabled. Keep both free of side effects.

# plugin_desc()
# Return a short, plain-text name for this plugin. Required.
sub plugin_desc
{
}

# plugin_check()
# Check whether the host can use this plugin before enabling it.
# Return undef on success or an error message to cancel the entire save.
# Without this hook Cloudmin skips the check.
sub plugin_check
{
}

# feature_vms()
# Return a list of VM UUIDs assigned to this plugin. Cloudmin counts each
# existing VM once, including stopped VMs. Without this hook the count
# is zero. Raise an error if the assignments cannot be read.
sub feature_vms
{
}

# Navigation and dashboard
#
# Links require Webmin access to this module and must point inside it.
# Use a relative path such as 'report.cgi'. Both hooks open links in
# Cloudmin by default. Set target => '_blank' to open a new tab.
# Each destination must check its own permissions and VM access.

# server_actions(&server)
# Return a list of links for the selected VM. Each hash reference has
# a plain-text desc and a link to a script in this module.
# Example: { desc => 'VM report', link => 'report.cgi?id='.$server->{'uuid'},
#            target => '_blank' }
sub server_actions
{
}

# settings_links()
# Return a list of host settings links for administrators who can edit
# features. Each hash reference has a plain-text title and a link.
# Example: { title => 'Report settings', link => 'edit_config.cgi' }
sub settings_links
{
}

# theme_sections()
# Return a list of dashboard sections. Each hash reference has a unique
# name, a plain-text title and an html body. Escape user data in the body.
# Set for_master for host administrators, for_owner for delegated users,
# or both.
sub theme_sections
{
}

# Resource plans
#
# The plan hash contains only this plugin's settings. Store scalar values.
# The form hooks receive $new. It is true when creating or copying a plan.
# CLI and HTTP API requests update existing plans. Cloudmin saves all
# settings together after validation. Avoid writing to other files here.

# show_plan_inputs(&plan, new)
# Return HTML table rows for the plugin's plan settings. Prefix field
# names with the module name. Define parse_plan_inputs as well.
sub show_plan_inputs
{
}

# parse_plan_inputs(&plan, new, &input)
# Validate the submitted form fields and update the supplied plan hash.
# Raise an error to reject the entire save.
sub parse_plan_inputs
{
}

# list_plan_fields(&plan)
# Return a list of fields for the CLI and HTTP API. Each hash reference
# has an id unique within the module, a human-readable desc, the current
# value and a vdesc describing the format or units.
sub list_plan_fields
{
}

# save_plan_fields(&plan, &fields)
# The array reference contains only the submitted fields, in the format
# returned by list_plan_fields, with their proposed values. Validate them
# and update the plan hash. Return undef on success or an error message
# to cancel the save. Omit this hook for read-only fields.
sub save_plan_fields
{
}

# VM operations
#
# Enabled plugins receive these calls even when the caller lacks interactive
# access to the plugin. The server hash contains a copy of the available VM
# data. The id and uuid fields identify the same VM when present.

# validate_new_server(&server, &plan)
# Check a creation preview, new VM or clone against this plugin's settings
# in the selected or default plan. A VM may have no UUID yet. Return undef
# to allow the request or an error message to reject it. The check can run
# more than once, so do not allocate resources here.
sub validate_new_server
{
}

# on_server_operation_success(operation, &server, job_id)
# React to a successful operation. For power requests, success means the
# hypervisor accepted the request. The VM may still be changing state.
# Immediate changes have no job ID. Cloudmin ignores the return value.
# A callback failure leaves the operation intact. See docs/plugins.md.
sub on_server_operation_success
{
}

1;
